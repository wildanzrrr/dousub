# Troubleshooting

Start with these two commands. They answer most questions:

```bash
dousub doctor          # is the installation healthy?
dousub status          # what state is each job in, why, and what to run next
```

For one job, `dousub status JOB_ID` shows the stage, attempts, error and next step, and
`.dousub/jobs/<job_id>/processing.log` has timestamps per stage and the stderr of ffmpeg and
whisper-cli. Add `-v` to any command for debug logging.

Error messages below are quoted as dousub prints them.

## Installation

### `dousub: command not found`

The launcher is `~/.local/bin/dousub`, which is not on every account's `PATH`. The installer prints
the fix at the end; add it to `~/.profile` or `~/.bashrc` and open a new shell:

```bash
export PATH="$HOME/.local/bin:$PATH"
```

If Hermes runs commands, its environment needs the same `PATH`.

### `missing APT packages: …  Ask an administrator to run one of these`

The installer could not install packages: you are not root and `sudo -n` (non-interactive) is not
allowed, which includes a sudo that asks for a password. Install the packages in a separate step,
then rerun as yourself:

```bash
sudo bash install.sh --deps-only                       # sudo with a password
su -c 'bash /home/you/dousub-0.1.0/install.sh --deps-only'   # no sudo, as root
bash install.sh
```

### `do not run the dousub install as root`

The program files, engine and model belong to the user who runs dousub. Run only `--deps-only` as
root. `DOUSUB_ALLOW_ROOT=1` exists for containers and CI.

### `no terminal to confirm on; rerun with --yes for an unattended install`

The installer asks for confirmation. Over a non-interactive session (scripts, an agent) pass
`--yes`.

### `not enough disk space for the model in DIR: N MB free, M MB needed`

The data directory needs 2048 MB free for the model download, and `$TMPDIR` needs 1024 MB for the
whisper.cpp build. Free space, point `XDG_DATA_HOME` or `TMPDIR` elsewhere, or import the model with
`--model-file`.

### Model checksum or size errors

| Message | Meaning and fix |
|---|---|
| `model download failed; rerun the installer to resume (… .part is kept)` | Network failure. Rerun `bash install.sh`; the download continues where it stopped. |
| `the downloaded model failed verification and was deleted; any previous model is unchanged` | The download was corrupt or the server sent something else. Rerun the installer. |
| `PATH is not the pinned ggml-large-v3-turbo.bin; nothing was changed` | `--model-file` points at a different or damaged file. Only the exact pinned model is accepted (1,624,555,275 bytes, SHA-256 `1fc70f77…2bc69`). |
| `whisper.cpp v1.9.6 source failed checksum verification; nothing was built` | The source download was altered or truncated. Rerun; if it persists, check for a proxy rewriting downloads. |
| doctor: `model-sha256  FAIL checksum mismatch: expected …, got … (reinstall the model)` | The model file changed on disk. Rerun `bash install.sh` (it verifies and downloads a fresh copy) or `--model-file` a good copy. |
| doctor: `model  FAIL … has N bytes, expected M` | Truncated model. Same fix. |
| doctor: `model-sha256  warn not verified yet (run dousub doctor --full)` | No verification marker. `dousub doctor --full` re-hashes once and writes it. |

### `~/.local/bin/dousub exists and is not a symlink; move it away and rerun the installer`

Something else is installed under that name. Move it, then rerun the installer.

### `Illegal instruction` from whisper-cli

The engine is built for the CPU of the machine that ran the installer (`GGML_NATIVE=ON`). If the
data directory was copied to other hardware or the VM moved to an older CPU, rerun the installer
on the new machine: it rebuilds an engine that does not run. Set `DOUSUB_GGML_NATIVE=OFF` if the
hardware may change again.

### `dousub requires Bash 5 or newer (found 3.2.57…)`

You are running it on macOS or another system with an old Bash. dousub targets Debian 13; for
development on a Mac use the Docker targets in [Development](development.md).

## Transcription

### `no audio stream in clip.mp4`

The file has no audio track, so there is nothing to transcribe. The job is FAILED with the recovery
"use a version with sound (it becomes a new job)". Retrying will not help. A new file with sound has
different content and therefore a new job ID.

### `cannot read media (corrupt or unsupported): clip.mkv`

ffprobe could not read the file, or it has no streams or no duration
(`cannot read media (no streams or unknown duration)`). Typical causes are an incomplete download
or a file that is not really a video. Re-download or re-export it and run `dousub process` on the
new file. `audio extraction failed: clip.mp4` has the same cause at the next stage.

### `not a supported video file (mp4 mov mkv webm): clip.avi`

Only `.mp4`, `.mov`, `.mkv` and `.webm` are accepted (any letter case). Convert other formats with
ffmpeg first. `batch` silently ignores unsupported files.

### `whisper model not found: … (run install.sh or set model in settings)`

The configured model path does not exist. Check `dousub config` (the `model` key), the
`DOUSUB_MODEL` environment variable, and that the installer finished the model step. The message
`whisper-cli not found (run 'dousub install' or set DOUSUB_WHISPER_BIN)` likewise means the engine
is missing; the fix is to rerun `bash install.sh` (there is no `dousub install` command).

### `whisper-cli failed (exit N): …`

The last lines of whisper-cli's output follow the colon, and the full output is in the job's
`processing.log`. Common causes are running out of memory (see the RAM guidance in
[Installation](installation.md#requirements)) or an engine built for another CPU. Fix the cause,
then `dousub retry JOB_ID`.

### Interrupted jobs

When a run is stopped (Ctrl-C, SIGTERM, a reboot, a killed process), the job stays TRANSCRIBING:

```text
warning: interrupted: job 9aa4322a021f9f9a will resume on the next 'dousub batch', 'dousub process' or 'dousub retry 9aa4322a021f9f9a'
```

`dousub status` marks it `interrupted: run dousub retry 9aa4322a or rerun the batch to resume`.
Resuming reuses every finished stage.

### `model or language settings changed since the job was created`

`retry` recomputes the job ID from the current model and the job's languages. If the model changed
(for example after importing a different file) the old job cannot be resumed. Run
`dousub process FILE` to create a new job.

### `no speech was recognised in clip.mp4`

A warning, not an error. The draft has no cues and `flags.empty_result: true`. The reviewer
confirms a clip without dialogue with `"cues": []` and `"no_dialogue": true`, or writes the cues
Whisper missed.

### Transcription is slow

whisper.cpp runs on the CPU, and the turbo model is large. Things that help:

- Run `dousub doctor --smoke`: it reports how long 3 seconds of audio took, a quick measure of the
  machine.
- Set `threads` in the settings (or `--threads N`) to the number of physical cores.
- Keep the default `DOUSUB_GGML_NATIVE=ON` build, which uses the CPU's vector instructions.
- Run long batches in `tmux` or `screen`, or let Hermes run `batch` as a long command. An interrupted
  batch resumes where it stopped.
- `review evidence` runs Whisper once per cue for the ASR cross-check. If your reviewer can listen to
  audio, `"evidence_asr": false` in the workspace settings skips it.

## Locks

### `busy: …/job.lock is locked by another dousub process` (exit 6)

Another dousub process is working on that job right now: a batch, an evidence extraction, a submit
or a finalize. Wait for it and run the command again. `batch` and `process` report such a job as
`busy` and move on. Do not delete lock files; they are released automatically when the process
ends.

`job … is being processed by another dousub process; check again with dousub status` is the same
situation for `retry`. `timed out waiting for job record lock` means a process held the record lock
for over 30 seconds, which only happens if a process hangs; check for stuck `dousub` processes.

## Review and publication

### Stale or mismatched review

| Error | Meaning and fix |
|---|---|
| `video_sha256: does not match the job record (expected "…", got "…")` (or `draft_sha256`, `job_id`, `duration_ms`) | The identifiers were not copied from this job's `request.json`, or the review belongs to another job. Copy them from `Review/<job_id>/request.json`. |
| `video_sha256: input video changed since transcription: PATH` | The input file was edited or replaced after transcription. Restore the original, or process the new file as a new job. |
| `video_sha256: input video missing: PATH` | The input was moved or deleted. Put it back at the recorded path (see `dousub status JOB_ID`). |
| `draft_sha256: draft changed since transcription` | Someone edited `.dousub/jobs/<id>/draft.json`. Restore the original bytes (for example from `Review/<job_id>/draft.json` if that copy still matches `draft_sha256`). There is no command that regenerates the draft of a job that already passed transcription. |
| `accepted review changed since it was submitted` | The stored review was modified after acceptance. Resubmit: `dousub review submit JOB_ID FILE --replace`. |

All other review errors are explained in [Validation](validation.md#blocking-rules).

### `job … already has a different accepted review; use --replace to replace it`

A review was already accepted for this job. Use `--replace` only if you mean to replace it.

### `output already exists, refusing to overwrite: …/Output/<name>`

`Output/<name>/` already exists, for example from an earlier manual export. dousub never overwrites
or deletes it. Move the folder aside, then publish:

```bash
mv "Output/chouju karma-9aa432" "Output/chouju karma-9aa432.old"
dousub finalize 9aa4322a
```

### `nothing ready to finalize`

`finalize --ready` only takes PREPARED jobs that have an accepted review or a
`Review/<job_id>/reviewed.json`. If a review file exists but the job is still PENDING_REVIEW (no
evidence, prepare or submit was run), submit it: `dousub review submit JOB_ID`. NEEDS_ATTENTION jobs
are never picked up automatically; see [NEEDS_ATTENTION](hermes.md#7-needs_attention-what-it-means-and-how-to-resolve-it).

### `job … has no review yet (write PATH or run: dousub review submit … FILE)`

`finalize JOB_ID` found neither an accepted review nor `Review/<job_id>/reviewed.json`.

### `job … is COMPLETED; its published review cannot change`

Published jobs are final. To publish a different version, move the output folder aside and process
the video as a new job, for example with a different target language.

## Workspace and settings

### `not inside a dousub workspace (run 'dousub init' or pass --workspace DIR)`

`cd` into the workspace (any subfolder works) or pass `--workspace DIR`. A directory only counts as
a workspace if it contains `.dousub/`.

### `invalid settings file: PATH (must be a JSON object)`

Fix the JSON in that file (`jq . PATH` shows the parse error). An empty settings file must contain
`{}`.

### `unsupported language pair zh -> ja (supported: zh:id zh:en en:id ja:id ko:id)`

Only the listed pairs are accepted. See [Configuration](configuration.md#language-pairs).
