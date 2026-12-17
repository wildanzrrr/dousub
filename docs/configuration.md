# Configuration

dousub works without any configuration: the defaults transcribe Mandarin and expect Indonesian
translations with the installed turbo model. Settings exist for other language pairs, thread
counts, readability thresholds and review evidence.

## Settings files and precedence

Settings are JSON objects. dousub merges four layers, highest priority first:

1. **Command-line flags**: `--source`, `--target`, `--threads`, `--keep-wav` on `process` and
   `batch` (`config` accepts `--source` and `--target`).
2. **Workspace settings**: `<workspace>/.dousub/settings.json` (created as `{}` by `dousub init`).
3. **User settings**: `$DOUSUB_CONFIG_DIR/settings.json`, by default
   `$XDG_CONFIG_HOME/dousub/settings.json`, that is `~/.config/dousub/settings.json` (created as
   `{}` by the installer).
4. **Built-in defaults** (below).

Layers are merged key by key, so a file only needs the keys it changes. A file that is not a JSON
object stops every command that reads settings with exit 4 (`invalid settings file: PATH (must be a JSON object)`).
Unknown keys are ignored.

The model path has one extra rule. The effective `model` is, in order: the `DOUSUB_MODEL`
environment variable, then a non-empty `model` from the settings files, then
`<data dir>/models/<model_name>`. Note that `DOUSUB_MODEL` wins over the settings files.

Print the effective result at any time:

```bash
dousub config
dousub config --source ja --target id
```

```json
{
  "source": "zh",
  "target": "id",
  "model_name": "ggml-large-v3-turbo.bin",
  "model": "/home/you/.local/share/dousub/models/ggml-large-v3-turbo.bin",
  "threads": 0,
  "keep_wav": false,
  "cps_warn": 17,
  "cps_high": 20,
  "min_cue_ms": 700,
  "max_cue_ms": 7000,
  "evidence_fps": 1,
  "evidence_asr": true,
  "initial_prompt": "",
  "zh_initial_prompt": "以下是普通话的句子。"
}
```

## Settings keys

| Key | Default | Used by | Meaning |
|---|---|---|---|
| `source` | `"zh"` | `process`, `batch` | Spoken language, passed to whisper-cli as `-l`. Becomes part of the job. |
| `target` | `"id"` | `process`, `batch` | Translation language the reviewer writes. Becomes part of the job. |
| `model_name` | `"ggml-large-v3-turbo.bin"` | all | File name used to build the default model path. |
| `model` | `""` | `process`, `batch`, `review evidence`, `doctor` | Absolute path to a Whisper GGML model. Empty means `<data dir>/models/<model_name>`. |
| `threads` | `0` | `process`, `batch`, `review evidence`, `doctor --smoke` | whisper-cli `-t`. `0` leaves the choice to whisper-cli. |
| `keep_wav` | `false` | `process`, `batch` | Keep the extracted 16 kHz `audio.wav` in the job directory after a successful run. |
| `cps_warn` | `17` | `review submit`, `validate`, `finalize` | Warn when target text exceeds this many characters per second. |
| `cps_high` | `20` | same | Flag the warning as `high` above this rate. |
| `min_cue_ms` | `700` | same | Warn for cues shorter than this. |
| `max_cue_ms` | `7000` | same | Warn for cues longer than this. |
| `evidence_fps` | `1` | `review evidence` | Frames per second on the contact sheet. Long videos are capped at 60 tiles by lowering the rate. |
| `evidence_asr` | `true` | `review evidence` | Re-transcribe each cue's audio snippet on its own and store it as `asr_text`. Set `false` to save time; reviewers that cannot listen then cannot do the ASR cross-check. |
| `initial_prompt` | `""` | `process`, `batch` | Passed to whisper-cli as `--prompt` when non-empty. Use it for names or vocabulary that recur in your clips. |
| `zh_initial_prompt` | `"以下是普通话的句子。"` | `process`, `batch` | Used instead when `initial_prompt` is empty and the source is `zh`. The sentence ("The following are Mandarin sentences.") nudges Whisper toward Simplified Chinese with full-width punctuation. Set it to `""` to send no prompt. |

The per-cue ASR pass in `review evidence` never uses a prompt, so it stays independent of the
draft.

The job ID includes the video checksum, `source`, `target` and the model checksum. Changing any of
those creates new jobs on the next `batch`; existing jobs keep the settings they were created with.
The readability thresholds apply whenever a review is validated, so changing them affects later
`review submit` and `finalize` runs.

Example workspace settings for a set of clips with a recurring name and a slower server:

```json
{
  "threads": 4,
  "initial_prompt": "以下是普通话的句子。主角叫王师傅。",
  "evidence_asr": true
}
```

## Language pairs

dousub knows these language codes. The code is passed to Whisper, and the label is used in the
SRT file names:

| Code | Language | File label |
|---|---|---|
| `zh` | Chinese (Mandarin) | `zh-CN` |
| `en` | English | `en` |
| `id` | Indonesian | `id` |
| `ja` | Japanese | `ja` |
| `ko` | Korean | `ko` |
| `ms` | Malay | `ms` |
| `th` | Thai | `th` |
| `vi` | Vietnamese | `vi` |

Accepted source → target pairs:

| Pair | Status |
|---|---|
| `zh` → `id` | Default, tested end to end. |
| `zh` → `en` | Accepted, not yet tested end to end. |
| `en` → `id` | Accepted, not yet tested end to end. |
| `ja` → `id` | Accepted, not yet tested end to end. |
| `ko` → `id` | Accepted, not yet tested end to end. |

Any other pair, an unknown code or identical source and target fails with exit 2 before anything
is created, for example `unsupported language pair zh -> ja (supported: zh:id zh:en en:id ja:id
ko:id)`. The reviewer guide (`Review/REVIEW.md`) and the Hermes skill are written for Chinese to
Indonesian; for other pairs the reviewer follows the `target` in `request.json`.

Run a different pair per batch with flags, or per workspace with settings:

```bash
dousub batch Input/ --source en --target id
```

## Environment variables

| Variable | Effect |
|---|---|
| `DOUSUB_WORKSPACE` | Workspace to use, like `--workspace`. It must contain `.dousub/`. |
| `XDG_DATA_HOME` | Base of the data directory (`$XDG_DATA_HOME/dousub`, default `~/.local/share/dousub`). |
| `XDG_CONFIG_HOME` | Base of the settings directory (`$XDG_CONFIG_HOME/dousub`, default `~/.config/dousub`). |
| `DOUSUB_DATA_DIR` | Data directory, overriding the XDG location. Holds `bin/whisper-cli`, `models/` and `cache/`. |
| `DOUSUB_CONFIG_DIR` | Settings directory, overriding the XDG location. |
| `DOUSUB_MODEL` | Model file to use. Overrides `model` in the settings files. |
| `DOUSUB_WHISPER_BIN` | whisper-cli to run (a path, or a command name on `PATH`). Default: `<data dir>/bin/whisper-cli`, then `whisper-cli` on `PATH`. |
| `DOUSUB_FFMPEG`, `DOUSUB_FFPROBE` | ffmpeg and ffprobe to run (default from `PATH`). |
| `DOUSUB_JSON=1` | Same as `--json`. |
| `DOUSUB_QUIET=1` | Same as `--quiet`. |
| `DOUSUB_LOG_LEVEL` | `debug`, `info` (default), `warn` or `error`. `--verbose` sets `debug`. |
| `DOUSUB_SMOKE_TIMEOUT` | Seconds before `doctor --smoke` gives up (default 600). |
| `TMPDIR` | Temporary files for the installer, the doctor smoke test and command output capture. |

Installer-only variables (`DOUSUB_BIN_DIR`, `DOUSUB_GGML_NATIVE`, `DOUSUB_ALLOW_ROOT`,
`HERMES_HOME`) are described in [Installation](installation.md#options). `DOUSUB_VERSIONS_FILE`,
`DOUSUB_OS_RELEASE` and `DOUSUB_TEST_EUID` exist for the test suite.
