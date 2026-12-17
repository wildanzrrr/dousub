# Release

## Versioning

dousub uses [semantic versioning](https://semver.org/). The single source of truth is the
`VERSION` file at the repository root (currently `0.1.0`). `dousub --version`, the installer, the
app directory name (`<data>/app/<version>/`), `review.json` (`dousub_version`) and the tarball name
all read it.

Two other files carry the version and must match it:

| File | Field | Enforced by |
|---|---|---|
| `assets/versions.json` | `"dousub"` | `tests/unit/install.bats` (must equal `VERSION`) |
| `hermes/skills/dousub/SKILL.md` | `version:` in the front matter | `tests/unit/review.bats` (currently checks for the literal `version: 0.1.0`, so update that test too) |

## Building the tarball

```bash
make dist
```

This writes `dist/dousub-<version>.tar.gz` and `dist/dousub-<version>.tar.gz.sha256` (in
`sha256sum` format, so `sha256sum -c` verifies it). It works on macOS too (it falls back to
`shasum -a 256`).

The tarball contains one top-level directory, `dousub-<version>/`, with exactly what the installer
needs:

```text
dousub-0.1.0/
├── VERSION
├── LICENSE
├── README.md
├── install.sh
├── bin/dousub
├── lib/*.sh
├── assets/          versions.json, REVIEW.md, schema/
├── hermes/          the Hermes skill
└── docs/            this documentation
```

Tests, Docker files, the Makefile, `AGENTS.md` and CI configuration are not shipped. The installer
copies the same set of paths into `<data>/app/<version>/`.

CI builds the tarball on every push and pull request (the "Build release tarball" job) and checks
that it unpacks, that its checksum verifies and that `bin/dousub --version` prints the version.

## Cutting a release

1. Update `VERSION`, the `"dousub"` field in `assets/versions.json`, the skill's `version:` and the
   version check in `tests/unit/review.bats`.
2. Run the checks: `make docker-test docker-e2e-mock` on macOS, or `make check` on Debian. For
   changes to the installer, the engine pin or transcription, also run the real end-to-end test
   (`make e2e`, see [Development](development.md#real-end-to-end-test)).
3. Commit (`chore: release v0.2.0`) and merge to `main` once CI is green.
4. Tag the commit on `main` and push the tag:

   ```bash
   git tag -a v0.2.0 -m "dousub 0.2.0"
   git push origin v0.2.0
   ```

### The release workflow

Pushing a tag that starts with `v` runs `.github/workflows/release.yml` in a `debian:trixie-slim`
container. It:

1. checks that the tag equals `v` + the contents of `VERSION` and fails otherwise;
2. runs `make lint test e2e-mock` as an unprivileged user;
3. runs `make dist`;
4. creates a GitHub release for the tag with generated release notes and attaches
   `dousub-<version>.tar.gz` and `dousub-<version>.tar.gz.sha256`.

Users then install with the commands in [Installation](installation.md#install-from-a-release).

## Pinning whisper.cpp

The engine is pinned in `assets/versions.json`:

```json
"whisper_cpp": {
  "tag": "v1.9.6",
  "version": "1.9.6",
  "url": "https://github.com/ggml-org/whisper.cpp/archive/refs/tags/v1.9.6.tar.gz",
  "sha256": "7ab15dc88022d2425ad94dcffd8abbf1b6d7018089b4e48d6b40780738e0b445",
  "size_bytes": 10064959,
  "target": "whisper-cli"
}
```

To move to a new release:

1. Download the source tarball for the new tag and measure it:

   ```bash
   tag=v1.9.7
   curl -fL -o whisper.tar.gz "https://github.com/ggml-org/whisper.cpp/archive/refs/tags/${tag}.tar.gz"
   sha256sum whisper.tar.gz
   stat -c %s whisper.tar.gz      # on macOS: stat -f %z
   ```

2. Update `tag`, `version` (what `whisper-cli --version` prints, without the `v`), `url`, `sha256`
   and `size_bytes`. `doctor` warns when the installed version differs from `version`.
3. Check that the new `whisper-cli` still accepts the flags dousub uses (`-m -l -f -t --prompt
   -osrt -ojf -of`) and that its `-ojf` output still has `transcription[].offsets.from/to` and
   `.text`. If the format changed, update `transcribe_normalize` and refresh
   `tests/fixtures/whisper/real-sample.json` from a real run.
4. Run `make e2e` with real media.

The engine is installed in `<data>/engine/whisper.cpp-<tag>/`, so on update the installer builds
the new tag once and switches `<data>/bin/whisper-cli` to it. The old engine directory stays until
uninstall.

## Pinning the model

```json
"model": {
  "name": "ggml-large-v3-turbo.bin",
  "repo": "ggerganov/whisper.cpp",
  "revision": "5359861c739e955e79d9a303bcbc70fb988958b1",
  "url": "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-large-v3-turbo.bin",
  "size_bytes": 1624555275,
  "sha256": "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69"
}
```

Always pin a commit `revision` in the URL, never `main`, so the file cannot change under the
checksum. Take `size_bytes` and `sha256` from a downloaded copy (Hugging Face also shows the
SHA-256 of LFS files on the file page) and verify they agree.

Changing the model has consequences:

- The model checksum is part of every job ID, so the same videos become new jobs. Jobs that are
  not finished can no longer be resumed with `retry` (it reports that the model changed); finish or
  reprocess them.
- A new `name` changes the default model path (`<data>/models/<name>`) and what `doctor` treats as
  the pinned model. Users who imported the old model with `--model-file` need the new file.
- The installer never substitutes a different model, so a wrong pin fails verification instead of
  installing something unexpected.

## Other manifest fields

| Field | Meaning |
|---|---|
| `apt_packages` | Debian packages the installer ensures. Must match `INSTALL_APT_PACKAGES` in `lib/install.sh` (a unit test enforces it, because the installer needs the list before `jq` is available). |
| `min_free_mb.data` | Free space required in the data directory when the model must be downloaded (2048). |
| `min_free_mb.tmp` | Free space required in `$TMPDIR` for the whisper.cpp build (1024). |
