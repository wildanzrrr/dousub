#!/usr/bin/env bash
# install.sh: install dousub for the current user from an unpacked release.
# Run `bash install.sh --help` for options. No git checkout is needed.

# --- POSIX prelude: must also parse under sh/dash (`sh install.sh`) ----------
if [ -z "${BASH_VERSION:-}" ]; then
  if command -v bash >/dev/null 2>&1; then
    exec bash "$0" "$@"
  fi
  echo "error: dousub needs bash (on Debian: sudo apt-get install bash)" >&2
  exit 3
fi
case "${DOUSUB_UNAME_S:-$(uname -s)}" in
  Linux) ;;
  Darwin)
    cat >&2 <<'EOF_MAC'
error: dousub runs on Linux servers (Debian 13), not on macOS.
To try it on this Mac, use Docker from a source checkout:
  make docker-test                 # lint + unit tests in debian:trixie
  docker/run-e2e.sh --keep         # real install + transcription in a container
  (E2E_MEDIA_DIR=/path/to/videos to transcribe your own clips)
See docs/development.md.
EOF_MAC
    exit 3
    ;;
  *)
    echo "error: dousub runs on Linux (Debian 13); found $(uname -s)" >&2
    exit 3
    ;;
esac
# --- end of POSIX prelude ---------------------------------------------------

set -Eeuo pipefail
shopt -s inherit_errexit 2>/dev/null || true

if ((BASH_VERSINFO[0] < 5)); then
  printf 'error: dousub requires Bash 5 or newer (found %s)\n' "${BASH_VERSION}" >&2
  exit 3
fi

DOUSUB_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
export DOUSUB_ROOT

# shellcheck source=lib/common.sh
source "${DOUSUB_ROOT}/lib/common.sh"
# shellcheck source=lib/config.sh
source "${DOUSUB_ROOT}/lib/config.sh"
# shellcheck source=lib/install.sh
source "${DOUSUB_ROOT}/lib/install.sh"

trap install_cleanup EXIT
install_main "$@"
