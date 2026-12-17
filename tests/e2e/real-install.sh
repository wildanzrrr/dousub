#!/usr/bin/env bash
# Runs INSIDE the debian:trixie test container (see docker/run-e2e.sh).
# Installs the release tarball as an unprivileged user with the real
# whisper.cpp build and turbo model, then transcribes /media/* if mounted.
set -Eeuo pipefail

v="${DOUSUB_VERSION_UNDER_TEST:?}"
step() { printf '\n==> %s\n' "$*" >&2; }

step "unpack release ${v}"
rm -rf "${HOME}/release"
mkdir -p "${HOME}/release"
tar -C "${HOME}/release" -xzf "/dist/dousub-${v}.tar.gz"
cd "${HOME}/release/dousub-${v}"

args=(--yes)
model="/models/ggml-large-v3-turbo.bin"
if [[ -f "${model}" ]]; then
  args+=(--model-file "${model}")
fi

step "install (${args[*]})"
time bash install.sh "${args[@]}"
export PATH="${HOME}/.local/bin:${PATH}"

step "doctor"
dousub doctor

step "reinstall reuses engine and model"
bash install.sh "${args[@]}" 2>&1 | tee "${HOME}/reinstall.log" >&2
grep -qiE 'skipping the build|already installed' "${HOME}/reinstall.log" ||
  { echo "reinstall did not reuse the engine" >&2; exit 1; }

if [[ -d /media ]] && compgen -G "/media/*" >/dev/null; then
  step "transcribe /media with the real model"
  ws="${HOME}/subs"
  rm -rf -- "${ws}" # fresh workspace each run; the engine and model stay cached
  dousub -q init "${ws}" >/dev/null
  find /media -maxdepth 1 -type f \( -iname '*.mp4' -o -iname '*.mov' -o -iname '*.mkv' -o -iname '*.webm' \) \
    -exec cp -t "${ws}/Input/" {} +
  cd "${ws}"
  time dousub batch Input/
  dousub status
  for d in .dousub/jobs/*/; do
    printf '\n--- %s (%s)\n' "$(jq -r .input.name "${d}job.json")" "$(jq -r .state "${d}job.json")"
    jq -r '.cues[] | "\(.start_ms)-\(.end_ms)  \(.source_text)"' "${d}draft.json" 2>/dev/null || true
  done
fi
printf '\nE2E OK: real install passed\n' >&2
