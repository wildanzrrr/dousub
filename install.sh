#!/usr/bin/env bash
# install.sh: install dousub for the current user from an unpacked release.
# Run `bash install.sh --help` for options. No git checkout is needed.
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
