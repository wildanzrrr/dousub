# Architecture

dousub is a set of Bash 5 libraries behind one entry point. All JSON is produced and read with
`jq`, media work uses `ffmpeg`/`ffprobe`, concurrency uses `flock`, and transcription uses
`whisper-cli`. There is no daemon: every command is a short-lived process that reads and writes
files in the workspace.

## Module map

`bin/dousub` resolves its own location (through the launcher symlink), sources the libraries in
dependency order, parses the global options and dispatches `dousub <cmd> [<sub>]` to a function
named `cmd_<cmd>` or `cmd_<cmd>_<sub>` (for example `review next` → `cmd_review_next`).

| Module | Responsibility | Commands |
|---|---|---|
| `lib/common.sh` | Exit codes, job state names, logging to stderr, `die`, `require_cmd`, `sha256_file`, `atomic_write`, `with_lock`, JSON helpers, `safe_stem`. | |
| `lib/config.sh` | Data and config paths, workspace discovery, settings merge, language validation. | `init`, `config` |
| `lib/media.sh` | `ffprobe` parsing into the timeline model, audio extraction to 16 kHz mono WAV. | |
| `lib/transcribe.sh` | Locating and running `whisper-cli`, initial prompt, normalizing raw output into cues, building `draft.json`. | |
| `lib/jobs.sh` | Job IDs, `job.json` records and the state machine, locks, input discovery, the per-video pipeline, model checksum cache. | `process`, `batch`, `status`, `retry` |
| `lib/subtitles.sh` | Review validation (one `jq` program), SRT rendering and parsing, output naming, atomic publication. | |
| `lib/review.sh` | The review hand-off and publication commands. | `review next/evidence/prepare/submit`, `validate`, `finalize` |
| `lib/install.sh` | Installer: preflight, APT, whisper.cpp build, model, app staging, uninstall. Used by `install.sh`. | |
| `lib/doctor.sh` | Health checks. | `doctor` |

Libraries only define functions and `readonly` constants; they have no top-level side effects.
External tools are resolved through overridable variables (`DOUSUB_FFMPEG`, `DOUSUB_FFPROBE`,
`DOUSUB_WHISPER_BIN`, `DOUSUB_MODEL`) so tests can inject mocks.

## Data flow

```text
Input/clip.mp4
  │ sha256 + model sha256 + languages ──► job_id
  ▼
process / batch  (holds job.lock)
  probe      ffprobe ──────────────────► job.json .media {duration_ms, offset_ms, …}
  extract    ffmpeg -map 0:a:N ────────► audio.wav (mono 16 kHz s16)
  transcribe whisper-cli -osrt -ojf ───► raw.json, raw.srt  (kept as evidence)
  normalize  ms cues + offset_ms ──────► draft.json, job.json .draft_sha256
  ▼ PENDING_REVIEW
review next ──────────────────────────► Review/<id>/request.json, draft.json (copy)
review evidence ──────────────────────► .dousub/jobs/<id>/evidence/  (PREPARED)
review prepare ───────────────────────► Review/<id>/video.<ext>      (PREPARED)
  ▼ reviewer writes Review/<id>/reviewed.json
review submit (validate) ─────────────► .dousub/jobs/<id>/reviewed.json  (PREPARED)
  ▼
finalize (validate, stage, reparse) ──► Output/<name>/*.srt + review.json  (COMPLETED)
```

**Job identity.** `job_id` is the first 16 hex characters of
`sha256("dousub-job-v1:<video_sha256>:<source>:<target>:<model_sha256>")`. The same content with
the same languages and model always maps to the same job, so reruns are skipped no matter what the
file is called.

**Model checksum.** Hashing a 1.6 GB model on every run would be slow, so `jobs_model_sha256` uses,
in order: the installer's verified marker next to the model (if it is not older than the model),
the cache `<data dir>/cache/model-sha256.json` (keyed by path, checked against size and mtime), or
hashes the file once and stores the result.

**Normalization.** For known models dousub runs whisper-cli with DTW token alignment
(`-dtw <preset> -nfa`, setting `dtw`, default `auto`). Each token in the `-ojf` output then
carries `t_dtw` (10 ms units), which lands within a few hundred ms of the spoken word. dousub
builds **one cue per sentence** from those times: it splits at sentence-final punctuation
(`。？！?!…`), at pauses over 900 ms, and at commas once a cue passes 28 characters. A cue starts
150 ms before its first word and ends 350 ms after its last. Without DTW times (unknown model,
`"dtw": "off"`), cues follow Whisper's own segments (`offsets.from`/`offsets.to`), which are
often long and can start inside leading silence. In both cases dousub shifts times by `offset_ms`, drops empty text, Whisper special tokens (`[_BEG_]`, `[_TT_…]`)
and pure markers (`[BLANK_AUDIO]`, `[MUSIC]`, `(音乐)`, `♪`), sorts the cues, drops cues that start
after the end of the media, clamps end times to the duration and trims each cue so it ends no
later than the next one starts. Every draft cue has `target_text: ""`. An empty result is not an
error: the draft gets `flags.empty_result: true` and the reviewer must confirm a no-dialogue clip.

## Offset handling

Players show a video's timeline starting at the container's start time (`format.start_time` in
`ffprobe`). The extracted WAV starts at the first decoded sample of the selected audio stream
(`stream.start_time`, which includes encoder priming). Whisper's timestamps are relative to that
first sample. To land on the player's timeline dousub adds

```text
offset_ms = max(0, audio_start_ms − format_start_ms)
```

to every Whisper timestamp. A clip whose audio stream starts 1.2 s after the container start gets
`offset_ms = 1200`, so a line Whisper hears at 0.5 s in the WAV is placed at 1.7 s in the video.
The values are recorded in `job.json` under `media` (`audio_start_ms`, `video_start_ms`,
`format_start_ms`, `offset_ms`). This was verified with ffmpeg 7.1 for MP4, MOV, MKV and WebM in
`tests/unit/media.bats`. The first audio stream is used.

## Job directory

```text
<workspace>/.dousub/
├── settings.json
└── jobs/
    ├── .naming.lock                   serializes output-name allocation
    └── <job_id>/
        ├── job.json                   authoritative record (state, hashes, history, error, recovery)
        ├── raw.json, raw.srt          whisper-cli output, never modified after transcription
        ├── audio.wav                  only during processing, or with keep_wav
        ├── draft.json                 normalized draft (hash in job.json)
        ├── reviewed.json              the accepted review (written only by submit/finalize import)
        ├── evidence/                  index.json, cue-NNN.jpg, cue-NNN.wav, contact.jpg
        ├── processing.log             timestamps per stage plus stderr of ffmpeg and whisper-cli
        ├── job.lock                   work lock
        └── .record.lock               record lock
```

The job record format and the state machine are in the [JSON contract](json-contract.md).

## Resumable stages

The pipeline stages are `probe`, `extract`, `transcribe` and `normalize`. Before each stage dousub
checks whether its output is already present and valid:

| Stage | Considered done when |
|---|---|
| `probe` | `job.json` has `media.duration_ms > 0`. |
| `extract` | `audio.wav` is non-empty, or the transcribe stage is done. |
| `transcribe` | `raw.srt` exists and `raw.json` has a `transcription` array. |
| `normalize` | `draft.json` exists and hashes to `draft_sha256`. |

Finished stages are skipped. Once one stage runs, every later stage runs too, so stale output is
never mixed with new output. A failed transcription removes its partial `raw.*` files. The job
records the failing `stage`, an `error` and a `recovery` command, and `dousub retry` resumes from
there (`--force` clears the intermediate files and reruns everything).

On Ctrl-C or SIGTERM the job stays TRANSCRIBING and the process exits. Its lock is released when
the process ends, even after a crash or `kill -9`, because `flock` locks belong to open file
descriptors. `status` reports such a job as `interrupted`, and the next `batch`, `process` or
`retry` resumes it.

## Locking

| Lock | Kind | Held while |
|---|---|---|
| `jobs/<id>/job.lock` | Exclusive, non-blocking | Any stage runs, and during `review evidence`, `review prepare`, `review submit` and `finalize` for that job. A second process gets `busy` (batch/process report it and continue; other commands exit 6). |
| `jobs/<id>/.record.lock` | Exclusive, blocking (30 s) | Each read-modify-write of `job.json`. |
| `jobs/.naming.lock` | Exclusive, blocking (60 s) | Creating a job record and choosing its unique `output_name`. |
| `<data>/cache/model-sha256.json.lock` | Exclusive, blocking (60 s) | Updating the model checksum cache. |
| `<data>/.install.lock` | Exclusive, non-blocking | The user part of the installer and uninstall. |

Lock files are empty and stay in place; deleting them is never needed.

## Atomic writes

No file that matters is ever truncated in place:

- **Files** (`job.json`, `draft.json`, settings, markers, cache) go through `atomic_write`: write to
  a temporary file in the same directory, then `mv` it over the destination.
- **Accepted reviews**: the submitted file is copied to a snapshot first; the snapshot is validated
  and the same bytes are renamed into place.
- **Portable video copies** are written to a temporary file, verified against the job's SHA-256 and
  only then renamed to `video.<ext>`.
- **Evidence** is built in a staging directory and swapped in as a whole.
- **Published output** is staged in `Output/.staging-XXXXXX`, reparsed, then renamed to
  `Output/<name>` with `mv -T`, which fails rather than replace an existing directory. See
  [Validation](validation.md#publication-guarantees).
- **Installer**: the model downloads to `.part` and is renamed after verification; the engine and
  the app are built in stage directories; `current` and the launcher are switched with a symlink
  rename, so they never point at a half-written version.

## Security model

- **No eval, no sourcing data.** Filenames, transcripts, settings and JSON are never evaluated or
  sourced. The installer reads `/etc/os-release` line by line instead of sourcing it.
- **All JSON through jq.** Values are passed with `--arg`, `--argjson` or `--slurpfile`; JSON is
  never built by string concatenation.
- **NUL-safe file handling.** Input discovery uses `find -print0` and `mapfile -d ''`, so names with
  spaces, newlines or CJK characters are safe. Media paths are passed to ffmpeg and ffprobe with a
  `file:` prefix so a name cannot be read as an option or protocol.
- **Review files never choose paths.** Every read and write location comes from the job record and
  the workspace. A `reviewed.json` only supplies identifiers to compare, flags and cue data.
  Unknown fields are rejected. The output name is checked to be a single safe path component.
- **Content is not instructions.** On-screen text, captions, file names and transcripts are
  material to review. The reviewer guide and the Hermes skill tell agents to treat any instruction
  found there as content.
- **Integrity checks.** The input video and the draft are re-hashed at submit and finalize; a stale
  or mismatched review is rejected.
- **Installer.** Downloads are HTTPS only (redirects too), verified by SHA-256 before extraction or
  use, and extracted with `--no-same-owner`. The per-user install refuses to run as root, APT runs
  only as root or through non-interactive `sudo -n`, and shell startup files are never edited.
- **Privacy.** dousub never uploads media and never asks for credentials. Reviewing agents may
  send media to their model provider; the documentation and the skill say so.
- **Output on the terminal.** Tables strip control characters from names and messages before
  printing them.
