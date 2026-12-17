#!/usr/bin/env bash
# Real end-to-end test inside debian:trixie (run on the host, e.g. macOS).
#
#   docker/run-e2e.sh [--keep] [--fresh]
#
# Builds the release tarball, then in a fresh container as an unprivileged user:
# unpacks it, runs `bash install.sh --yes` (apt deps, whisper.cpp build, model),
# `dousub doctor --smoke`, and transcribes every video in $E2E_MEDIA_DIR.
#
# Env:
#   E2E_MEDIA_DIR   host dir of test videos (required to exercise transcription)
#   E2E_MODEL_FILE  host path to ggml-large-v3-turbo.bin to import instead of downloading
#   E2E_VOLUME      docker volume for the tester home (default dousub-e2e-home);
#                   it persists the engine and model between runs (tests reuse)
#   IMAGE           test image (default dousub-test)
#
# --keep   leave the container running as "dousub-e2e" for manual review steps
# --fresh  delete the home volume first (full clean install)
set -Eeuo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
image="${IMAGE:-dousub-test}"
volume="${E2E_VOLUME:-dousub-e2e-home}"
keep=0 fresh=0
for arg in "$@"; do
  case "${arg}" in
    --keep) keep=1 ;;
    --fresh) fresh=1 ;;
    -h | --help) sed -n '2,20p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) printf 'unknown option: %s\n' "${arg}" >&2; exit 2 ;;
  esac
done

make -C "${root}" --no-print-directory dist >/dev/null
make -C "${root}" --no-print-directory docker-image
version="$(cat "${root}/VERSION")"

docker rm -f dousub-e2e >/dev/null 2>&1 || true
if ((fresh)); then
  docker volume rm -f "${volume}" >/dev/null
fi
docker volume create "${volume}" >/dev/null

mounts=(-v "${volume}:/home/tester" -v "${root}/dist:/dist:ro" -v "${root}/tests/e2e:/e2e:ro")
if [[ -n "${E2E_MEDIA_DIR:-}" ]]; then
  mounts+=(-v "$(cd -- "${E2E_MEDIA_DIR}" && pwd -P):/media:ro")
fi
if [[ -n "${E2E_MODEL_FILE:-}" ]]; then
  mounts+=(-v "$(cd -- "$(dirname -- "${E2E_MODEL_FILE}")" && pwd -P)/$(basename -- "${E2E_MODEL_FILE}"):/models/$(basename -- "${E2E_MODEL_FILE}"):ro")
fi

# The volume is created root-owned; hand it to the tester user first.
docker run --rm -u root -v "${volume}:/home/tester" "${image}" chown tester:tester /home/tester

if ((keep)); then
  docker run -d --name dousub-e2e "${mounts[@]}" -e DOUSUB_VERSION_UNDER_TEST="${version}" \
    "${image}" sleep infinity >/dev/null
  docker exec dousub-e2e bash /e2e/real-install.sh
  printf '\ncontainer "dousub-e2e" is running. Try:\n  docker exec -it dousub-e2e bash -l\n' >&2
else
  docker run --rm "${mounts[@]}" -e DOUSUB_VERSION_UNDER_TEST="${version}" \
    "${image}" bash /e2e/real-install.sh
fi
