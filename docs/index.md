# dousub documentation

dousub is a Bash 5 command-line tool for Debian 13 (amd64 and arm64). It turns short videos into
reviewed, synchronized subtitle files in three steps:

1. It transcribes each video locally with [whisper.cpp](https://github.com/ggml-org/whisper.cpp)
   and the `ggml-large-v3-turbo` model into a timed draft.
2. It hands each draft to a reviewing agent, which corrects the source text and timing against
   the real audio and picture and writes the translation.
3. It validates the agent's `reviewed.json` and publishes a source SRT, a target SRT and a
   bilingual SRT, plus a provenance record.

The main operator is **Hermes Agent** running on the same server. It drives the CLI with the
bundled skill and reviews each job in place. The secondary path is a **portable review folder**
that Codex desktop or a person reviews on another machine.

The first tested language pair is Mandarin Chinese (`zh`) to Indonesian (`id`), aimed at short
Douyin clips.

dousub never uploads media and never asks for credentials. Its runtime needs only packaged Debian
tools (`bash`, `coreutils`, `jq`, `ffmpeg`, `flock` and similar) plus the `whisper-cli` binary the
installer builds. No Python, Node.js or Docker is needed at runtime.

## Workflow

```mermaid
flowchart LR
    A["Input/<br>videos"] --> B["dousub batch<br>(whisper.cpp)"]
    B --> C["draft.json<br>PENDING_REVIEW"]
    C --> D["review<br>Hermes in place<br>or portable folder"]
    D --> E["dousub review submit<br>PREPARED"]
    E --> F["dousub finalize<br>COMPLETED"]
    F --> G["Output/&lt;name&gt;/<br>3 SRT files + review.json"]
    D -. "unresolved or invalid" .-> H["NEEDS_ATTENTION"]
```

The same flow as text:

```text
Input/*.mp4 ─► batch ─► draft (PENDING_REVIEW) ─► review (Hermes) ─► submit (PREPARED) ─► finalize ─► Output/<name>/
                 │                                       │
                 └─► FAILED (retry)                       └─► NEEDS_ATTENTION (fix, resubmit)
```

A typical session on the server:

```bash
dousub init ~/subs && cd ~/subs        # once
cp ~/Downloads/*.mp4 Input/
dousub batch Input/                    # transcribe (slow on CPU)
# Hermes: review next -> review evidence -> write reviewed.json -> review submit, per job
dousub finalize --ready                # publish every accepted review
dousub status
```

## Pages

| Page | What it covers |
|---|---|
| [Installation](installation.md) | Requirements, `install.sh` options, file locations, update, uninstall, `doctor` |
| [Usage](usage.md) | Every command and option, exit codes, workspace layout, job states, JSON output |
| [Configuration](configuration.md) | Settings files and precedence, every key, language pairs, environment variables |
| [Operating with Hermes Agent](hermes.md) | Installing the skill, the review loop, evidence, ASR cross-check, privacy |
| [Portable review](review-portable.md) | Codex desktop or a person reviewing a copied `Review/` folder |
| [Validation and output](validation.md) | Blocking rules, readability warnings, SRT format, `review.json` provenance |
| [Architecture](architecture.md) | Modules, data flow, job directory, locking, atomic writes, security model |
| [Troubleshooting](troubleshooting.md) | Real error messages and how to fix them |
| [Development](development.md) | Repository layout, tests on macOS through Docker, lint, CI, commit rules |
| [Release](release.md) | Versioning, `make dist`, tagging, pinning whisper.cpp and model versions |
| [JSON contract](json-contract.md) | Exact shape of `job.json`, `draft.json`, `request.json`, `reviewed.json` and status |
| [Original plan](plan.md) | The historical v0.1 plan. Some details changed; the pages above follow the code. |

The reviewer guide that ships with every workspace is
[`assets/REVIEW.md`](../assets/REVIEW.md) (copied to `Review/REVIEW.md`). The Hermes skill is
[`hermes/skills/dousub/SKILL.md`](../hermes/skills/dousub/SKILL.md).
