# dousub

Turn short videos into reviewed, synchronized subtitles on a Debian server.

dousub is a Bash command-line tool for Debian 13 (amd64 and arm64). It transcribes each video
locally with [whisper.cpp](https://github.com/ggml-org/whisper.cpp) and the `large-v3-turbo`
model, hands the timed draft to a reviewing agent that corrects it against the real audio and
picture and translates it, then validates the review and publishes source, translated and bilingual
SRT files. It is built to be operated by [Hermes Agent](docs/hermes.md) on the same server; Codex
desktop or a person can review through a portable folder instead. The first profile is Mandarin to
casual Indonesian for short Douyin clips.

## Features

- **Local transcription.** A pinned, checksum-verified whisper.cpp build and model. Media never
  leaves the server because of dousub.
- **Agent hand-off.** `review next` gives an agent every path it needs; `review evidence` extracts
  a frame, an audio snippet and an independent re-transcription per cue, so agents that cannot
  listen can still cross-check the audio.
- **Strict validation.** Reviews must echo the job's hashes, confirm their checks and pass timing,
  text and placeholder rules. Unverifiable lines hold the job for a person instead of being
  guessed.
- **Safe publication.** Three SRT files plus a provenance `review.json`, staged, reparsed and
  renamed into place in one step. Existing output is never overwritten.
- **Resumable queue.** Content-addressed job IDs, per-job locks, atomic writes, crash recovery and
  `retry` from the failed stage. Batches continue past bad files.
- **Small footprint.** Bash 5, `jq`, `ffmpeg`, `flock` and coreutils at runtime. No Python, Node.js
  or Docker. Every command has `--json` output and documented exit codes.

## Quick start

Install from a release as your normal user (the installer asks for sudo only for APT packages):

```bash
v=0.1.0
curl -fLO "https://github.com/wildanzrrr/dousub/releases/download/v${v}/dousub-${v}.tar.gz"
curl -fLO "https://github.com/wildanzrrr/dousub/releases/download/v${v}/dousub-${v}.tar.gz.sha256"
sha256sum -c "dousub-${v}.tar.gz.sha256"
tar -xzf "dousub-${v}.tar.gz" && cd "dousub-${v}"
bash install.sh --hermes-skill     # packages, whisper.cpp build, 1.6 GB model, Hermes skill
dousub doctor
```

Create a workspace and transcribe:

```bash
dousub init ~/subs && cd ~/subs
cp /path/to/videos/*.mp4 Input/
dousub batch Input/
dousub status
```

Ask Hermes to review, for example:

> Use the dousub skill in ~/subs. Review every pending job following Review/REVIEW.md, submit each
> review, finalize everything that passes, and tell me which jobs need my attention.

Hermes loops over `dousub review next`, `dousub review evidence`, writes `reviewed.json` and runs
`dousub review submit`. Then publish (Hermes does this too):

```bash
dousub finalize --ready
ls Output/
```

Each video gets `Output/<name>/` with `<name>.zh-CN.srt`, `<name>.id.srt`,
`<name>.bilingual.srt` (Indonesian above Chinese) and `review.json`.

## Documentation

| Page | Contents |
|---|---|
| [Overview](docs/index.md) | What dousub is and the workflow |
| [Installation](docs/installation.md) | Requirements, installer options, file locations, update, uninstall |
| [Usage](docs/usage.md) | Every command, exit codes, workspace layout, job states |
| [Configuration](docs/configuration.md) | Settings, language pairs, environment variables |
| [Operating with Hermes Agent](docs/hermes.md) | The skill, the review loop, ASR cross-check, privacy, NEEDS_ATTENTION |
| [Portable review](docs/review-portable.md) | Codex desktop or a person with a copied `Review/` folder |
| [Validation and output](docs/validation.md) | Blocking rules, warnings, SRT format, provenance |
| [Architecture](docs/architecture.md) | Modules, data flow, locking, atomic writes, security model |
| [Troubleshooting](docs/troubleshooting.md) | Common errors and fixes |
| [Development](docs/development.md) | Tests (Docker on macOS), lint, CI, commit rules |
| [Release](docs/release.md) | Versioning, tarball, tags, pinning whisper.cpp and the model |
| [JSON contract](docs/json-contract.md) | File formats and the job state machine |

Contributors: read [AGENTS.md](AGENTS.md) first.

## Status

Version **0.1.0**, the first release. CI runs the unit tests, a mock end-to-end pipeline and a real
installer build on Debian 13. Chinese → Indonesian is the primary, tested profile; the other
accepted pairs (`zh→en`, `en→id`, `ja→id`, `ko→id`) are not yet tested end to end. Transcription is
CPU only.

## License

[MIT](LICENSE)
