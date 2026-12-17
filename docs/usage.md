# Usage

```text
dousub [global options] <command> [options]
```

Every command has `--help` (for example `dousub review submit --help`). Results go to stdout and
progress, warnings and errors go to stderr, so `--json` output can be piped straight into `jq`.

## Global options

Global options can appear anywhere on the command line before a literal `--`.

| Option | Effect |
|---|---|
| `--workspace DIR` | Use `DIR` as the workspace. Default: search upward from the current directory for a folder that contains `.dousub/`. |
| `--json` | Machine-readable JSON on stdout. Accepted by every command (also after the subcommand). |
| `-q`, `--quiet` | Only warnings and errors on stderr. |
| `-v`, `--verbose` | Debug logging on stderr. |
| `-h`, `--help` | Help for dousub or for a command. |
| `-V`, `--version` | Print `dousub 0.1.0` (or `{"version": "0.1.0"}` with `--json`). |

Job IDs are 16 lowercase hex characters. Wherever a command takes `JOB_ID`, a unique prefix of at
least 4 characters is enough (`dousub status 9aa4`). An ambiguous prefix is a usage error.

## Exit codes

| Code | Name | Meaning |
|---|---|---|
| 0 | ok | Success. |
| 1 | error | General failure, for example whisper-cli failed or a batch had failures. |
| 2 | usage | Bad arguments, unknown command, unsupported language pair, ambiguous job prefix. |
| 3 | dependency | A required tool, whisper-cli or the model is missing or broken. |
| 4 | input | Bad input: unsupported or corrupt video, no audio stream, input changed, invalid settings file. |
| 5 | validation | A review was rejected, or finalize could not publish one or more jobs. |
| 6 | locked | Another dousub process holds the job's lock. Wait and retry. |
| 7 | not found | No workspace, job, review file or video where one was expected. |
| 8 | state conflict | The job is in the wrong state for this command (for example finalizing a COMPLETED job). |
| 130 | interrupted | Ctrl-C or SIGTERM during processing (the shell may report the signal instead). The job resumes on the next run. |

## Workspace layout

`dousub init DIR` creates a workspace. Run commands from inside it, or pass `--workspace DIR`.

```text
subs/                                   workspace root
├── Input/                              put videos here (any folder works for batch)
├── Review/
│   ├── REVIEW.md                       reviewer guide (copy of assets/REVIEW.md)
│   └── <job_id>/
│       ├── request.json                identifiers the review must echo back
│       ├── draft.json                  copy of the job's draft
│       ├── video.<ext>                 verified copy (only after `review prepare`)
│       └── reviewed.json               written by the reviewer
├── Output/
│   └── <name>/
│       ├── <name>.zh-CN.srt            source
│       ├── <name>.id.srt               target
│       ├── <name>.bilingual.srt        target line above source line
│       └── review.json                 provenance
└── .dousub/
    ├── settings.json                   workspace settings ({} after init)
    └── jobs/<job_id>/                  one directory per job (see Architecture)
```

Supported inputs are `.mp4`, `.mov`, `.mkv` and `.webm`, in any letter case. File names can
contain spaces and CJK characters.

**Keep each input video where it is, unchanged, until its job is COMPLETED.** The job records the
video's absolute path and SHA-256, and `review evidence`, `review prepare`, `review submit` and
`finalize` all check that the file is still there and identical.

## Job states

| State | Meaning | What to do |
|---|---|---|
| `QUEUED` | Job record created, processing not started. | Nothing; processing starts right away. |
| `TRANSCRIBING` | A stage is running, or a run was interrupted. `status` marks an interrupted job. | If interrupted: `dousub retry JOB_ID` or rerun `batch`. |
| `PENDING_REVIEW` | The draft is ready. | Review it (`review next`), or `review prepare` it for a portable reviewer. |
| `PREPARED` | Review material exists (evidence or a portable folder), or a review was accepted. | Without a review: review it. With an accepted review: `dousub finalize --ready`. |
| `COMPLETED` | Validated and published to `Output/`. Terminal. | Nothing. |
| `NEEDS_ATTENTION` | A review was rejected, or publication failed. `error` and `recovery` say why. | Follow `recovery`: fix `reviewed.json` and `review submit` again, or move an existing output folder aside and `finalize JOB_ID`. |
| `FAILED` | Probing, audio extraction or transcription failed. | Follow `recovery`; for transient errors `dousub retry JOB_ID`. |

`status` prints `error` and the next step (`recovery`) for every FAILED and NEEDS_ATTENTION job.
Only `review submit` and `finalize` decide whether a review is good. Never edit `job.json`.

## Commands

### init

```text
dousub init [DIR]
```

Creates `Input/`, `Review/`, `Output/` and `.dousub/jobs/` in `DIR` (default `.`), an empty
`.dousub/settings.json` if none exists, and copies the reviewer guide to `Review/REVIEW.md`. Safe
to rerun. Prints the absolute workspace path (`{"workspace": ...}` with `--json`).

```bash
dousub init ~/subs
cd ~/subs
```

### config

```text
dousub config [--source X] [--target Y]
```

Prints the effective settings as JSON after merging defaults, user settings, workspace settings and
the given flags. Use it to check what a `batch` would use. See [Configuration](configuration.md).

### process

```text
dousub process FILE [--source LANG] [--target LANG] [--threads N] [--keep-wav] [--retry-failed]
```

Transcribes one video into a draft and leaves the job in `PENDING_REVIEW`.

| Option | Effect |
|---|---|
| `--source LANG` | Spoken language (default from settings, `zh`). |
| `--target LANG` | Translation language (default from settings, `id`). |
| `--threads N` | whisper-cli threads; `0` uses whisper-cli's own default. |
| `--keep-wav` | Keep the extracted `audio.wav` in the job directory. |
| `--retry-failed` | Rerun the job if it previously FAILED (otherwise it is skipped). |

The job ID is derived from the video content, the languages and the model checksum. Processing the
same content again (even under another file name) with the same settings is a `skipped` no-op. A
different language pair or model makes a different job. An interrupted job is resumed.

Prints the job ID. With `--json`:

```json
{"job_id": "9aa4322a021f9f9a", "state": "PENDING_REVIEW", "action": "processed", "message": "draft ready: 2 cues"}
```

`action` is `processed`, `resumed`, `skipped`, `busy` (another process is working on it; exit 0)
or `failed`. Exit codes on failure: 7 file not found, 4 unsupported, unreadable or corrupt video
or no audio, 3 missing whisper-cli or model, 1 whisper-cli failed.

### batch

```text
dousub batch DIR [--source LANG] [--target LANG] [--threads N] [--keep-wav] [--retry-failed]
```

Transcribes every supported video under `DIR`, recursively and one at a time, in byte order of the
path. Hidden files and folders and any folder named `Review` or `Output` are skipped. Finished jobs
are skipped, interrupted jobs resume, and a failure does not stop the batch. The options are the
same as for `process`.

```text
$ dousub batch Input/
JOB       STATE            ACTION     NAME
3fbb7bf7  FAILED           failed     broken.mkv
          failed: cannot read media (corrupt or unsupported): broken.mkv
9aa4322a  PENDING_REVIEW   processed  chouju karma.mp4
cc18d55b  PENDING_REVIEW   processed  pet shop.mov

3 videos: 2 processed, 0 resumed, 0 skipped, 0 busy, 1 failed
```

Exit status is 1 when any video failed, else 0. With `--json`:

```json
{
  "processed": 2, "skipped": 0, "resumed": 0, "busy": 0, "failed": 1,
  "jobs": [{"job_id": "…", "media_name": "broken.mkv", "state": "FAILED", "action": "failed", "message": "…"}]
}
```

A FAILED job is reported as `skipped` on later batches (with a `dousub retry` hint) unless you pass
`--retry-failed`.

### status

```text
dousub status [JOB_ID] [--state STATE]
```

Without a job ID it lists every job, oldest first, with the error and next step where one applies:

```text
ID        STATE            UPDATED               NAME
3fbb7bf7  FAILED           2026-12-17T15:34:57Z  broken.mkv
          error: cannot read media (corrupt or unsupported): broken.mkv
          next: the video cannot be decoded; re-export or re-download it and run dousub process again (it becomes a new job)
9aa4322a  PENDING_REVIEW   2026-12-17T15:34:58Z  chouju karma.mp4

2 jobs: 1 PENDING_REVIEW, 1 FAILED
```

`--state STATE` (case-insensitive) filters the list. With `--json` it prints `{workspace, counts,
jobs}`; `counts` always covers every job, even when `--state` filters `jobs`. Each job has
`job_id, state, media_name, output_name, updated_at, error, recovery, has_review, interrupted`.

With a job ID it prints a readable summary (input path, languages, duration, output name, stage,
attempts, error and next step), or the complete `job.json` with `--json`.

### retry

```text
dousub retry JOB_ID [--force]
```

Reruns a FAILED job, or resumes an interrupted one (TRANSCRIBING with no process holding its lock).
Stages whose output is still valid are reused, so only the failed stage onwards runs again. The job
keeps the languages it was created with. The input must still exist and match its recorded
checksum; otherwise the job is marked FAILED with an explanation and retry exits 4.

`--force` deletes `audio.wav`, `raw.json`, `raw.srt` and `draft.json` and reruns every stage. It
never touches a review or `Output/`.

Retry refuses jobs that already have a draft: PENDING_REVIEW and PREPARED (nothing to retry),
NEEDS_ATTENTION (the review needs fixing, not the transcription) and COMPLETED, all with exit 8.
If the model or language settings changed since the job was created, retry fails with exit 8;
run `dousub process` to start a new job instead.

### review next

```text
dousub review next [--json]
```

Shows the oldest job awaiting review: a PENDING_REVIEW job, or a PREPARED job without an accepted
review. It writes `Review/<job_id>/request.json` and a copy of `draft.json`, but does not copy the
video and does not change the job state. The reviewer works on the original video in place.

```text
Next job:     9aa4322a021f9f9a (PENDING_REVIEW) chouju karma.mp4
Video:        /home/you/subs/Input/chouju karma.mp4
Draft:        /home/you/subs/Review/9aa4322a021f9f9a/draft.json
Request:      /home/you/subs/Review/9aa4322a021f9f9a/request.json
Evidence:     not extracted (run: dousub review evidence 9aa4322a021f9f9a)
Instructions: /home/you/subs/Review/REVIEW.md
Write review: /home/you/subs/Review/9aa4322a021f9f9a/reviewed.json
Then run:     dousub review submit 9aa4322a021f9f9a
Remaining:    2
```

JSON fields: `job_id, state, media_name, video_path, draft_path, request_path, request` (the
request object), `evidence_dir` (null until evidence exists), `instructions_path,
review_output_path, submit_command, remaining` (including this job). With nothing to review it
prints `{"job_id": null, "remaining": 0}` (or `nothing to review`).

NEEDS_ATTENTION jobs are not in this queue. Find them with `dousub status --state NEEDS_ATTENTION`.

### review evidence

```text
dousub review evidence JOB_ID [--force] [--json]
```

Extracts review evidence into `.dousub/jobs/<job_id>/evidence/`:

| File | Contents |
|---|---|
| `cue-NNN.jpg` | One frame at the middle of each draft cue, at most 720 px on the long side. |
| `cue-NNN.wav` | The cue's audio from 300 ms before to 300 ms after, mono 16 kHz. |
| `contact.jpg` | A contact sheet of the whole video (`evidence_fps` frames per second, at most 60 tiles in rows of 6). |
| `index.json` | `{schema_version, job_id, video_sha256, draft_sha256, contact_sheet, cues: [{n, start_ms, end_ms, source_text, frame, audio, asr_text}]}`. File names are relative to the evidence directory. |

`asr_text` is a second, independent Whisper pass over each cue's audio snippet alone. It is `""`
when Whisper heard nothing there and `null` when the cross-check is disabled
(`evidence_asr: false`). This runs whisper-cli once per cue, so evidence takes a while on CPU.

Evidence for the current draft is reused unless you pass `--force`. Works for PENDING_REVIEW,
PREPARED and NEEDS_ATTENTION jobs; a PENDING_REVIEW job moves to PREPARED. The input video must be
unchanged (exit 4) and present (exit 7). Prints the evidence directory, or with `--json`
`{job_id, state, evidence_dir, index_path, index}`.

### review prepare

```text
dousub review prepare JOB_ID | --pending [--json]
```

Builds a self-contained `Review/<job_id>/` folder for a reviewer on another machine: a real copy of
the video as `video.<ext>` (verified against the job's SHA-256, no symlinks), `request.json`,
`draft.json`, and `Review/REVIEW.md`. Rerunning is safe: a verified copy is not copied again and an
existing `Review/<job_id>/reviewed.json` is never touched. PENDING_REVIEW jobs move to PREPARED.

`--pending` prepares every PENDING_REVIEW job and prints a summary (`{prepared, failed, jobs}` with
`--json`); it exits 1 when any job failed. Jobs that are already PREPARED (for example after
`review evidence`) are not included; prepare them by ID. See [Portable review](review-portable.md).

### review submit

```text
dousub review submit JOB_ID [FILE] [--replace] [--json]
```

Validates a `reviewed.json` against the job and, when it passes, stores it as the job's accepted
review (`.dousub/jobs/<job_id>/reviewed.json`). `FILE` defaults to `Review/<job_id>/reviewed.json`.

- **Valid:** the job becomes PREPARED, ready to finalize. Exit 0.
- **Invalid:** the job becomes NEEDS_ATTENTION with the reasons in `error`. Exit 5.

```text
$ dousub review submit 9aa4322a021f9f9a bad.json
review REJECTED: 9aa4322a021f9f9a (NEEDS_ATTENTION)
  error:   review.frames_checked: must be true
  error:   review.unresolved: unresolved issue at 100 ms: name unclear
  error:   cue 1 target_text: placeholder translation "TODO"
fix the review and run: dousub review submit 9aa4322a021f9f9a /home/you/subs/bad.json
```

With `--json` it prints `{job_id, state, ok, errors: [{cue, field, reason}], warnings: [{cue, kind,
level, value, message}]}`. `cue` is 1-based or `null` for the whole file.

Only jobs in PENDING_REVIEW, PREPARED or NEEDS_ATTENTION accept a review. A different accepted
review is only replaced with `--replace` (exit 8 otherwise), and a COMPLETED job never accepts one
(exit 8). The rules are in [Validation and output](validation.md).

### validate

```text
dousub validate JOB_ID [--json]
```

Checks the job's accepted review, or `Review/<job_id>/reviewed.json` when none was accepted yet,
without changing anything. Prints `{job_id, state, file, ok, errors, warnings}` with `--json`. Exit
0 valid, 5 invalid, 7 no review found.

### finalize

```text
dousub finalize JOB_ID | --ready [--json]
```

Validates each review again and publishes `Output/<name>/` with the three SRT files and
`review.json`, then marks the job COMPLETED.

`--ready` finalizes every PREPARED or PENDING_REVIEW job that has an accepted review, or a
`Review/<job_id>/reviewed.json` that was not submitted yet (it is imported through `review submit`
first). A failing job becomes NEEDS_ATTENTION and the remaining jobs still run.

```text
$ dousub finalize --ready
completed  f0d205fca724750d  /home/you/subs/Output/chouju karma
completed  56f7afc261845224  /home/you/subs/Output/pet shop
failed     9aa4322a021f9f9a  NEEDS_ATTENTION: publication failed: output already exists, refusing to overwrite: /home/you/subs/Output/chouju karma-9aa432
           next: move Output/chouju karma-9aa432 aside, then run: dousub finalize 9aa4322a021f9f9a
finalize: 2 completed, 1 failed
```

With `--json`: `{completed, failed, jobs}`, where each job is `{job_id, ok: true, state, dir, files,
warnings}` (warnings is a count) or `{job_id, ok: false, state, error, recovery}`. With nothing
ready it prints `nothing ready to finalize` and exits 0.

Exit status with `--ready`: 0 when every job was published, 5 when any failed. With a single
`JOB_ID` the job's own code is kept: 8 if it is already COMPLETED or has no draft yet (QUEUED,
TRANSCRIBING, FAILED), 7 if no review exists, 6 if it is locked, 5 if validation or publication failed. Existing output is never
overwritten.

`finalize JOB_ID` also accepts a NEEDS_ATTENTION job, which is how you publish a job after fixing
the reason it failed.

### doctor

```text
dousub doctor [--smoke] [--full] [--json]
```

Checks dependencies, settings, whisper-cli, the model and writable directories. Exit 0 when nothing
failed, 3 otherwise. See [Installation](installation.md#what-dousub-doctor-checks).

## JSON output

Every command supports `--json`. The shapes of `job.json`, `draft.json`, `request.json`,
`reviewed.json`, `review.json` and `status --json` are specified in the
[JSON contract](json-contract.md). In scripts:

```bash
dousub --json status | jq -r '.jobs[] | select(.state == "NEEDS_ATTENTION") | "\(.job_id) \(.recovery)"'
id="$(dousub --json review next | jq -r .job_id)"
```

Logs never go to stdout, so these pipes are safe even when dousub prints progress.
