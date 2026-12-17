# Development

This page is for contributors. The coding rules that reviews enforce are in
[`AGENTS.md`](../AGENTS.md); read it before changing code.

## Repository layout

| Path | Purpose |
|---|---|
| `bin/dousub` | Entry point: resolves `DOUSUB_ROOT`, sources `lib/*.sh`, parses global options, dispatches `cmd_*` functions. |
| `lib/*.sh` | One module per concern, see [Architecture](architecture.md#module-map). |
| `install.sh` | Installer entry point; the logic is in `lib/install.sh`. |
| `assets/versions.json` | Pinned whisper.cpp tag and model with checksums, APT packages, disk needs. |
| `assets/REVIEW.md` | Reviewer guide copied into each workspace. |
| `assets/schema/` | JSON schemas for `draft.json` and `reviewed.json`. |
| `hermes/skills/dousub/` | Hermes Agent skill and its `references/`. |
| `tests/unit/*.bats` | bats-core unit tests, roughly one file per module (`jobs_*.bats` split by topic). |
| `tests/helpers.bash`, `tests/review_helpers.bash`, `tests/unit/jobs_common.bash` | Shared test helpers. |
| `tests/mocks/whisper-cli` | Fake whisper-cli, on `PATH` in every test. |
| `tests/stubs/` | Installer-only fakes: `apt-get`, `sudo`, `dpkg-query`, `cmake`, `c++`. |
| `tests/fixtures/` | `contracts/` (job, draft and review samples, valid and invalid) and `whisper/real-sample.json` (real whisper.cpp `-ojf` output). |
| `tests/e2e/` | `pipeline.sh` (mock end-to-end) and `real-install.sh` (real install inside Docker). |
| `docker/` | `Dockerfile.test` (Debian 13 test image) and `run-e2e.sh`. |
| `docs/` | This documentation. |
| `.github/workflows/` | `ci.yml` and `release.yml`. |

## Requirements

Native development needs Debian 13 (or another Linux with Bash 5) with `bash jq ffmpeg util-linux
(flock) gawk coreutils findutils make shellcheck bats`. The unit tests generate tiny videos with
`ffmpeg -f lavfi` and never need the network, a real model or a Hermes or Codex account.

### macOS: use Docker

macOS ships Bash 3.2 and has no `flock`, so native runs are not supported. Every target has a
Docker variant that runs inside the `debian:trixie-slim` test image as an unprivileged user with
passwordless sudo (like a typical server account):

```bash
make docker-image        # build the dousub-test image (the other targets do this too)
make docker-test         # make lint test inside Debian 13
make docker-e2e-mock     # make e2e-mock inside Debian 13
```

The repository is mounted read-only at `/home/tester/dousub`, so tests cannot change your
checkout. To run one command in the image:

```bash
docker run --rm -v "$PWD":/home/tester/dousub:ro dousub-test bats tests/unit/review.bats
docker run --rm -v "$PWD":/home/tester/dousub:ro dousub-test bash -c 'bin/dousub review --help'
```

## Make targets

| Target | What it does |
|---|---|
| `make lint` | `bash -n` on every script and library, ShellCheck, and `jq empty` on every JSON asset and fixture. |
| `make test` | `bats --print-output-on-failure tests/unit`. |
| `make e2e-mock` | `tests/e2e/pipeline.sh`: init, batch, rerun skip, status, review next, evidence, a stale review rejected, a valid review submitted, a second review picked up by finalize, `finalize --ready`, bilingual order and published output preserved. Uses the mock whisper. |
| `make check` | `lint`, `test` and `e2e-mock`. |
| `make dist` | Release tarball, see [Release](release.md). |
| `make clean` | Remove `dist/`. |
| `make docker-image`, `docker-test`, `docker-e2e-mock` | Docker variants (above). |
| `make e2e` | Real end-to-end in Docker (below). |
| `make help` | List targets. |

## Real end-to-end test

`make e2e` runs `docker/run-e2e.sh`. It builds the tarball and the test image, then in a fresh
container unpacks the release as an unprivileged user, runs `bash install.sh --yes` (APT packages,
whisper.cpp build, model), `dousub doctor`, a reinstall that must reuse the engine, and finally
transcribes every video in the media folder with the real model and prints the drafts.

```bash
E2E_MODEL_FILE=~/models/ggml-large-v3-turbo.bin \
E2E_MEDIA_DIR=~/clips \
make e2e
```

| Variable | Effect |
|---|---|
| `E2E_MEDIA_DIR` | Host folder with test videos (`.mp4 .mov .mkv .webm`), mounted read-only. Without it, transcription is skipped. |
| `E2E_MODEL_FILE` | Host path to `ggml-large-v3-turbo.bin`, imported with `--model-file` instead of downloading 1.6 GB. |
| `E2E_VOLUME` | Docker volume for the tester's home (default `dousub-e2e-home`). It keeps the engine and model between runs, which also tests reuse. |
| `IMAGE` | Test image (default `dousub-test`). |

`docker/run-e2e.sh` also takes flags (call it directly to use them): `--fresh` deletes the home
volume first for a clean install, and `--keep` leaves the container running as `dousub-e2e` so you
can try the review steps by hand (`docker exec -it dousub-e2e bash -l`).

## Testing approach

- **Unit tests** load `tests/helpers.bash`. `setup_env` gives each test an isolated `HOME` and XDG
  directories, puts `tests/mocks` on `PATH`, points `DOUSUB_WHISPER_BIN` at the mock and creates a
  fake model file. `make_workspace` runs `dousub init`; `make_video PATH [SECS] [DELAY_MS]
  [noaudio|shift]` generates tiny videos, including ones without audio and with a delayed audio
  stream for the offset tests. `load_libs` sources every module so functions can be tested
  directly.
- **Review tests** use `tests/review_helpers.bash`: `make_pending_job` builds a PENDING_REVIEW job
  from record primitives (no whisper at all) and `make_review_for JOB_ID [JQ_FILTER]` prints a valid
  review, optionally broken by a jq filter.
- **Mock whisper-cli** (`tests/mocks/whisper-cli`) accepts the flags dousub uses and writes `-ojf`
  JSON and an SRT. It is controlled by `DOUSUB_MOCK_WHISPER_FIXTURE` (a JSON file with a
  `transcription` array), `DOUSUB_MOCK_WHISPER_EMPTY=1`, `DOUSUB_MOCK_WHISPER_FAIL=1` and
  `DOUSUB_MOCK_WHISPER_LOG` (records every call's arguments).
- **Installer tests** put `tests/stubs` on `PATH` (APT, sudo, dpkg-query and a fake compiler) and a
  manifest with `file://` URLs through `DOUSUB_VERSIONS_FILE`, so the whole install, reinstall and
  uninstall flow runs offline. `DOUSUB_TEST_EUID` simulates root.
- **Contract fixtures** in `tests/fixtures/contracts/` cover a valid review, a stale one, unresolved
  cues, overlaps, placeholders, a cue beyond the duration and a no-dialogue clip.

Every new library function gets a test in the module's `.bats` file. Cover file names with spaces
and CJK characters, invalid JSON, stale hashes and interrupted state.

## Lint rules

- Every script and library must pass `bash -n`.
- Executables (`bin/dousub`, `install.sh`, `tests/mocks/*`, `tests/stubs/*`, `tests/e2e/*.sh`,
  `docker/*.sh`) are checked with `shellcheck -x` so sourced libraries resolve.
- Libraries and test helpers are checked standalone with SC2034 and SC2154 excluded, because the
  shared globals (`E_*`, `S_*`, `DOUSUB_ROOT`) are defined in other files.
- `.shellcheckrc` enables the optional checks `check-unassigned-uppercase`, `deprecate-which` and
  `avoid-nullary-conditions`, and disables SC2016 globally (jq filters use `$var` inside single
  quotes on purpose).
- No blanket disables. A targeted `# shellcheck disable=SCxxxx` needs a comment explaining why.
- Every JSON file under `assets/` and `tests/fixtures/` must parse with `jq`.
- `.editorconfig`: UTF-8, LF, final newline, two-space indentation, tabs in the Makefile.

## Commits

- Small commits, one logical change each.
- [Conventional Commits](https://www.conventionalcommits.org/): `feat(media): …`, `fix(jobs): …`,
  `test(subtitles): …`, `docs: …`, `ci: …`, `chore: …`, `build: …`.
- `make lint test` (or `make docker-test` on macOS) must pass before you push.
- Never commit videos, models, workspaces or secrets. `.gitignore` excludes `*.mp4 *.mov *.mkv
  *.webm *.bin *.wav`, workspace folders, `.dousub/` and `dist/`.
- `main` must stay green in CI.

## Continuous integration

`.github/workflows/ci.yml` runs on pushes to `main`, on pull requests and on demand. Every job runs
in a `debian:trixie-slim` container.

| Job | Steps |
|---|---|
| Lint (ShellCheck) | Installs `shellcheck jq make`, runs `make lint`. |
| Unit tests (bats on Debian 13) | Installs the runtime and test tools, then as an unprivileged `tester` user runs `make test` and `make e2e-mock`. |
| Installer | After lint. On a minimal system with a sudo-enabled unprivileged user: `bash install.sh --yes --skip-model` (real APT packages and a real amd64 whisper.cpp build), checks the launcher, `whisper-cli --version` and the doctor's `whisper-cli` check, reinstalls (must skip the build), and uninstalls (settings must survive). |
| Build release tarball | After lint and tests: `make dist`, verifies the checksum, unpacks the tarball, checks `bin/dousub --version`, uploads `dist/` as an artifact. |

Tag pushes run `.github/workflows/release.yml`; see [Release](release.md).
