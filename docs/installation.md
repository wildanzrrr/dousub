# Installation

dousub installs per user from an unpacked release tarball. One command installs the Debian
packages, builds a pinned whisper.cpp, downloads (or imports) the pinned Whisper model, copies the
program files and runs `dousub doctor`. No Git checkout is needed.

## Requirements

| Item | Requirement |
|---|---|
| OS | Debian 13 "trixie". Other Linux systems get a warning and are not tested. macOS and Windows are not supported (see [Development](development.md) for macOS testing through Docker). |
| Architecture | `amd64` or `arm64`. Anything else is refused. |
| Shell | Bash 5 or newer (Debian 13 ships 5.2). |
| Privileges | A normal user account. Installing APT packages needs root once (directly, through passwordless `sudo`, or by an administrator). |
| Network | HTTPS access to `github.com` (whisper.cpp source, about 10 MB) and `huggingface.co` (model, about 1.6 GB), unless you import the model with `--model-file`. |
| Disk | 2048 MB free in the data directory when the model must be downloaded, and 1024 MB free in `$TMPDIR` (default `/tmp`) for the whisper.cpp build. The installer checks both before it starts. Workspaces need extra room for portable video copies and review evidence. |
| Memory | Guidance, not a measured limit: the turbo model file is 1.6 GB and whisper.cpp loads it into memory for every transcription, so plan for at least 4 GB of RAM and prefer 8 GB. |
| CPU | Transcription runs on the CPU only. It is the slowest step, see [Troubleshooting](troubleshooting.md#transcription-is-slow). |

The installer installs these APT packages when they are missing (the list is pinned in
[`assets/versions.json`](../assets/versions.json)):

```text
bash coreutils findutils grep sed gawk util-linux ca-certificates curl tar gzip ffmpeg jq build-essential cmake
```

`build-essential` and `cmake` are only needed to build whisper.cpp. Everything else is used at
runtime.

## Install from a release

Download the tarball and its checksum from the
[GitHub releases page](https://github.com/wildanzrrr/dousub/releases), verify, unpack and install:

```bash
v=0.1.0
curl -fLO "https://github.com/wildanzrrr/dousub/releases/download/v${v}/dousub-${v}.tar.gz"
curl -fLO "https://github.com/wildanzrrr/dousub/releases/download/v${v}/dousub-${v}.tar.gz.sha256"
sha256sum -c "dousub-${v}.tar.gz.sha256"
tar -xzf "dousub-${v}.tar.gz"
cd "dousub-${v}"
bash install.sh
```

`sh install.sh` works too: the installer re-runs itself under bash. It only installs on Linux;
on macOS it stops with exit code 3 and points to the Docker workflow in
[development.md](development.md) (macOS ships Bash 3.2 and no `flock`).

A minimal Debian system may not have `curl` yet. Install it first (`sudo apt-get install curl`)
or copy the tarball to the server another way.

The installer prints a plan (packages, downloads, target directories) and asks `Continue? [y/N]`.
Without a terminal it refuses to continue unless you pass `--yes`.

When it finishes it prints the launcher, data and settings paths. If `~/.local/bin` is not on your
`PATH` it prints the line to add (it never edits shell startup files itself):

```text
/home/you/.local/bin is not on your PATH. Add this line to ~/.profile or ~/.bashrc:
  export PATH="$HOME/.local/bin:$PATH"
```

Then check the installation:

```bash
dousub --version
dousub doctor
```

## What the installer does

1. **Preflight.** Checks Bash 5, that the kernel is Linux, the Debian version (warning only), the
   architecture (`amd64`/`arm64`, otherwise exit 3) and that the data, config, launcher and
   temporary directories are writable.
2. **APT packages.** Lists the missing packages with `dpkg-query` and installs them with
   `apt-get install --no-install-recommends`:
   - as root, directly;
   - as a normal user with **passwordless** sudo, through `sudo -n`;
   - otherwise it stops (exit 3) and prints the command an administrator must run (see below).
3. **whisper.cpp.** Downloads the pinned source tarball over HTTPS, verifies its SHA-256 *before*
   extracting, builds only `whisper-cli` in Release mode with static libraries, removes the build
   directory and checks that the binary still runs. An already installed engine of the pinned tag
   that runs is reused, so reinstalling skips the build.
4. **Model.** Downloads `ggml-large-v3-turbo.bin` at a pinned Hugging Face revision into a
   resumable `.part` file, verifies size and SHA-256, then renames it into place. A verified model
   is reused. A smaller or quantized model is never substituted.
5. **Program files.** Copies the release into `app/<version>.new`, checks that its `dousub
   --version` works, runs its `dousub doctor --smoke` (plain `doctor` with `--skip-model`), and
   only then promotes it and switches the `current` symlink and the launcher. If any of this
   fails, the previous installation stays in use.
6. **Hermes skill** (only with `--hermes-skill`).

The user part runs under a lock (`<data dir>/.install.lock`), so two installers cannot run at
once.

## Options

Run `bash install.sh --help` for the summary. Every option:

| Option | Effect |
|---|---|
| `--yes`, `-y` | Unattended: do not ask for confirmation. Required when there is no terminal. |
| `--deps-only` | Install the missing APT packages and exit. Meant for root on systems without sudo. |
| `--model-file PATH` | Import an existing `ggml-large-v3-turbo.bin` instead of downloading. The file is verified (size, then SHA-256) before anything is copied; a wrong file changes nothing and exits 5. Cannot be combined with `--skip-model`. |
| `--skip-model` | Do not install a model (CI and testing). `doctor` then reports the model as missing, which the installer accepts in this mode. |
| `--whisper-bin PATH` | Use an existing `whisper-cli` instead of building one. It must run `--help` and `--version`. The installer links `<data dir>/bin/whisper-cli` to it. |
| `--hermes-skill` | Also install the Hermes Agent skill into `${HERMES_HOME:-~/.hermes}/skills/media/dousub/`. With `--uninstall`, remove it. |
| `--jobs N` | Build parallelism for whisper.cpp. Default: the number of CPUs, at most 4. |
| `--uninstall` | Remove the launcher, app versions and engine. Keeps settings, models, workspaces and APT packages. |
| `--purge-models` | With `--uninstall`, also delete the downloaded models. |
| `-h`, `--help` | Show the help. |

Environment variables the installer reads:

| Variable | Effect |
|---|---|
| `XDG_DATA_HOME`, `XDG_CONFIG_HOME` | Base directories (see [file locations](#where-files-go)). |
| `DOUSUB_DATA_DIR`, `DOUSUB_CONFIG_DIR` | Override the data and settings directories directly. |
| `DOUSUB_BIN_DIR` | Launcher directory instead of `~/.local/bin`. |
| `HERMES_HOME` | Hermes home for `--hermes-skill` (default `~/.hermes`). |
| `TMPDIR` | Where whisper.cpp is built (needs 1024 MB free). |
| `DOUSUB_GGML_NATIVE` | `ON` (default) builds whisper.cpp for this machine's CPU (AVX2/AVX-512 on amd64, dotprod/i8mm on arm64), which is markedly faster. Set `OFF` when the data directory will be copied to other hardware or a VM may migrate to an older CPU. |
| `DOUSUB_ALLOW_ROOT=1` | Allow the per-user install as root. Only for containers and CI. |

Installer exit codes: 0 ok, 2 usage (including running as root), 3 missing dependency or failed
download/build, 5 checksum or verification failure. A few other codes can occur: 1 when you
answer no at the prompt, 6 when another installer holds the lock, 7 when `--model-file` does not
exist, 8 when `~/.local/bin/dousub` exists and is not a symlink.

## Root, sudo and `--deps-only`

Never run the full install as root: it refuses with exit 2. Programs, the engine and the model
belong to the user who will run dousub.

The installer only uses `sudo -n` (non-interactive). If your sudo asks for a password, or there is
no sudo, install the packages first in a separate step:

```bash
# with sudo (asks for your password once)
sudo bash install.sh --deps-only

# without sudo, as root
su -c 'bash /home/you/dousub-0.1.0/install.sh --deps-only'

# then, as your normal user
bash install.sh
```

When packages are missing and APT cannot run, the installer prints exactly these commands with
the full path to your `install.sh`.

## Importing a model you already have

If the model is already on another machine (for example from an earlier whisper.cpp setup), copy
it over and import it to skip the 1.6 GB download:

```bash
bash install.sh --model-file /srv/models/ggml-large-v3-turbo.bin
```

The file must be exactly the pinned model: 1,624,555,275 bytes with SHA-256
`1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69`. The installer verifies the
source, copies it to a temporary file next to the destination, verifies the copy and renames it.

## Installing the Hermes skill

```bash
bash install.sh --hermes-skill
```

This copies `hermes/skills/dousub/` (the `SKILL.md` plus `references/review-format.md`) to
`~/.hermes/skills/media/dousub/`, replacing an older copy atomically. Set `HERMES_HOME` if your
Hermes home is elsewhere. You can rerun the installer with only this flag added; the engine and
model are reused. See [Operating with Hermes Agent](hermes.md).

## Where files go

| Path | Contents |
|---|---|
| `~/.local/bin/dousub` | Launcher: a symlink to `<data>/current/bin/dousub`. |
| `<data>` = `$XDG_DATA_HOME/dousub` (default `~/.local/share/dousub`) | Everything the installer manages: |
| `<data>/current` | Symlink to `app/<version>`, switched atomically on update. |
| `<data>/app/<version>/` | Program files: `bin/`, `lib/`, `assets/`, `hermes/`, `docs/`, `install.sh`, `VERSION`, `LICENSE`, `README.md`. |
| `<data>/engine/whisper.cpp-<tag>/whisper-cli` | The built engine. |
| `<data>/bin/whisper-cli` | Symlink to the engine in use. |
| `<data>/models/ggml-large-v3-turbo.bin` | The model, plus a hidden `.ggml-large-v3-turbo.bin.sha256-verified` marker. |
| `<data>/cache/model-sha256.json` | Cached model checksum, so a 1.6 GB file is not re-hashed on every run. |
| `$XDG_CONFIG_HOME/dousub/settings.json` (default `~/.config/dousub/settings.json`) | User settings. Created as `{}` only when missing; never overwritten. |
| `~/.hermes/skills/media/dousub/` | Hermes skill (with `--hermes-skill`). |

Your workspaces (created with `dousub init`) live wherever you choose and are never touched by the
installer.

## Updating

Unpack the new release and run its installer the same way:

```bash
tar -xzf dousub-0.2.0.tar.gz && cd dousub-0.2.0
bash install.sh
```

The engine is rebuilt only when the pinned whisper.cpp tag changed, the model is reused when it is
still the pinned one, and settings are kept. The new version is staged and checked with
`dousub doctor` before `current` and the launcher switch to it. A failed update leaves the old
version working. Earlier versions stay under `<data>/app/` until you uninstall.

## Uninstalling

```bash
bash install.sh --uninstall                 # keeps models (about 1.6 GB)
bash install.sh --uninstall --purge-models  # also deletes models
bash install.sh --uninstall --hermes-skill  # also removes the Hermes skill
```

You can run this from any unpacked release, or from the installed copy at
`~/.local/share/dousub/current/install.sh`. Uninstall removes the launcher (only if it is a
symlink), `current`, `app/`, `engine/` and `bin/`. It keeps your settings, your workspaces, the
APT packages and, without `--purge-models`, the models.

## What `dousub doctor` checks

```bash
dousub doctor            # quick checks
dousub doctor --smoke    # also transcribe 3 s of generated audio with the real model
dousub doctor --full     # also re-hash the model (slow) and refresh its verified marker
dousub --json doctor     # {ok, checks: [{name, status, detail}]}
```

Each line is `ok`, `warn` or `FAIL`. The exit status is 0 when nothing failed and 3 otherwise.

| Check | Fails or warns when |
|---|---|
| `bash` | Bash is older than 5. |
| `jq`, `ffmpeg`, `ffprobe`, `flock`, `sha256sum`, `curl` | The command is missing. The detail names the Debian package to install. |
| `settings` | A settings file is not a JSON object, or the configured languages are not supported. |
| `whisper-cli` | No engine is found (`DOUSUB_WHISPER_BIN`, `<data>/bin/whisper-cli`, then `PATH`), it does not run, or it lacks the `-ojf`, `-osrt` or `-of` flags. |
| `whisper-version` | Warning when the version differs from the pinned one (1.9.6). |
| `model` | The configured model is missing (fail), has the pinned name but the wrong size (fail), or is not the pinned model (warning). |
| `model-sha256` | Warning when the model has no verified marker or changed after verification. With `--full`, fail on a checksum mismatch. |
| `data-dir`, `config-dir` | The directory is not writable (fail) or does not exist yet (warning). |
| `workspace` | Only inside a workspace: its `.dousub/` is not writable. |
| `smoke` | With `--smoke`: whisper-cli failed or wrote no JSON. The timeout is 600 s (`DOUSUB_SMOKE_TIMEOUT`). |

Example on a working server:

```text
ok    bash             5.2.37(1)-release
ok    jq               /usr/bin/jq
ok    ffmpeg           /usr/bin/ffmpeg
ok    ffprobe          /usr/bin/ffprobe
ok    flock            /usr/bin/flock
ok    sha256sum        /usr/bin/sha256sum
ok    curl             /usr/bin/curl
ok    settings         /home/you/.config/dousub/settings.json
ok    whisper-cli      /home/you/.local/share/dousub/bin/whisper-cli
ok    whisper-version  1.9.6
ok    model            /home/you/.local/share/dousub/models/ggml-large-v3-turbo.bin
ok    model-sha256     verified (marker)
ok    data-dir         /home/you/.local/share/dousub
ok    config-dir       /home/you/.config/dousub
```

Next: [Usage](usage.md).
