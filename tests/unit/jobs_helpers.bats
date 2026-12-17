#!/usr/bin/env bats
# Tests for the queue helpers in lib/jobs.sh: model checksum cache and
# input discovery.

setup() {
  load '../helpers'
  setup_env
  load_libs
  T="${BATS_TEST_TMPDIR}/t"
  mkdir -p "${T}/bin"
  # Count sha256sum calls on the model by wrapping the real binary.
  HASH_LOG="${T}/hash.log"
  local real
  real="$(command -v sha256sum)"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>%q\nexec %q "$@"\n' "${HASH_LOG}" "${real}" >"${T}/bin/sha256sum"
  chmod +x "${T}/bin/sha256sum"
  PATH="${T}/bin:${PATH}"
}

model_hashes() {
  grep -c -F -- "${DOUSUB_MODEL}" "${HASH_LOG}" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# jobs_model_sha256
# ---------------------------------------------------------------------------

@test "jobs_model_sha256 hashes once, then reuses the cache" {
  local want
  want="$(sha256sum "${DOUSUB_MODEL}" | cut -d' ' -f1)"
  : >"${HASH_LOG}"
  [ "$(jobs_model_sha256 "${DOUSUB_MODEL}")" = "${want}" ]
  [ "$(model_hashes)" = 1 ]
  [ "$(jobs_model_sha256 "${DOUSUB_MODEL}")" = "${want}" ]
  [ "$(model_hashes)" = 1 ]
  local cache
  cache="$(config_data_dir)/cache/model-sha256.json"
  [ "$(jq -r --arg k "$(readlink -f "${DOUSUB_MODEL}")" '.[$k].sha256' "${cache}")" = "${want}" ]
}

@test "jobs_model_sha256 rehashes when the model changes" {
  jobs_model_sha256 "${DOUSUB_MODEL}" >/dev/null
  printf 'a different, longer mock model\n' >"${DOUSUB_MODEL}"
  local want
  want="$(sha256sum "${DOUSUB_MODEL}" | cut -d' ' -f1)"
  : >"${HASH_LOG}"
  [ "$(jobs_model_sha256 "${DOUSUB_MODEL}")" = "${want}" ]
  [ "$(model_hashes)" = 1 ]
}

@test "jobs_model_sha256 trusts a fresh installer marker without hashing" {
  local marker fake
  marker="$(dirname "${DOUSUB_MODEL}")/.$(basename "${DOUSUB_MODEL}").sha256-verified"
  fake="$(printf 'a%.0s' {1..64})"
  printf '%s  %s\n' "${fake}" "$(basename "${DOUSUB_MODEL}")" >"${marker}"
  : >"${HASH_LOG}"
  [ "$(jobs_model_sha256 "${DOUSUB_MODEL}")" = "${fake}" ]
  [ "$(model_hashes)" = 0 ]
}

@test "jobs_model_sha256 ignores a stale or malformed marker" {
  local marker want
  marker="$(dirname "${DOUSUB_MODEL}")/.$(basename "${DOUSUB_MODEL}").sha256-verified"
  want="$(sha256sum "${DOUSUB_MODEL}" | cut -d' ' -f1)"
  printf '%s\n' "$(printf 'b%.0s' {1..64})" >"${marker}"
  touch -d '2000-01-01' "${marker}"
  [ "$(jobs_model_sha256 "${DOUSUB_MODEL}")" = "${want}" ]
  printf 'not-a-digest\n' >"${marker}"
  [ "$(jobs_model_sha256 "${DOUSUB_MODEL}")" = "${want}" ]
}

@test "jobs_model_sha256 replaces a corrupt cache" {
  local cache want
  cache="$(config_data_dir)/cache/model-sha256.json"
  mkdir -p "$(dirname "${cache}")"
  printf '{broken' >"${cache}"
  want="$(sha256sum "${DOUSUB_MODEL}" | cut -d' ' -f1)"
  [ "$(jobs_model_sha256 "${DOUSUB_MODEL}")" = "${want}" ]
  jq -e . "${cache}" >/dev/null
}

@test "jobs_model_sha256: a missing model is E_DEPENDENCY with a hint" {
  run jobs_model_sha256 "${T}/nope.bin"
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [[ "$output" == *"run install.sh or set model in settings"* ]]
  run jobs_model_sha256 ""
  [ "$status" -eq "${E_DEPENDENCY}" ]
}

# ---------------------------------------------------------------------------
# jobs_discover
# ---------------------------------------------------------------------------

# discover DIR: print discovered paths relative to DIR, one per line, with
# newlines inside names shown as '\n'.
discover() {
  local -a found=()
  mapfile -d '' found < <(jobs_discover "$1")
  local f
  for f in "${found[@]}"; do
    f="${f#"$1"/}"
    printf '%s\n' "${f//$'\n'/\\n}"
  done
}

@test "jobs_discover finds supported files recursively in a stable order" {
  local d="${T}/in"
  mkdir -p "${d}/sub dir/深" "${d}/b"
  touch "${d}/b/z.mp4" "${d}/a clip 抽奖.MOV" "${d}/sub dir/深/x.mkv" "${d}/w.webm" \
    "${d}/notes.txt" "${d}/clip.avi" "${d}/.hidden.mp4"
  run discover "${d}"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 4 ]
  [ "${lines[0]}" = "a clip 抽奖.MOV" ]
  [ "${lines[1]}" = "b/z.mp4" ]
  [ "${lines[2]}" = "sub dir/深/x.mkv" ]
  [ "${lines[3]}" = "w.webm" ]
}

@test "jobs_discover skips Review, Output, .dousub and hidden folders" {
  make_workspace "${T}/ws"
  local w="${T}/ws"
  mkdir -p "${w}/Input/Output" "${w}/Review/abc" "${w}/Output/x" "${w}/.cache" "${w}/Input/.trash"
  touch "${w}/Input/keep.mp4" "${w}/Input/Output/no.mp4" "${w}/Review/abc/video.mp4" \
    "${w}/Output/x/no.mp4" "${w}/.cache/no.mp4" "${w}/Input/.trash/no.mp4" "${w}/.dousub/no.mp4"
  run discover "${w}"
  [ "$status" -eq 0 ]
  [ "$output" = "Input/keep.mp4" ]
}

@test "jobs_discover keeps names with newlines intact" {
  local d="${T}/nl"
  mkdir -p "${d}"
  touch "${d}/line"$'\n'"break.mp4" "${d}/plain.mp4"
  local -a found=()
  mapfile -d '' found < <(jobs_discover "${d}")
  [ "${#found[@]}" -eq 2 ]
  [ "${found[0]}" = "${d}/line"$'\n'"break.mp4" ]
  [ -f "${found[0]}" ]
}

@test "jobs_discover: empty folder prints nothing, missing folder is E_NOT_FOUND" {
  mkdir -p "${T}/empty"
  run discover "${T}/empty"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run jobs_discover "${T}/missing"
  [ "$status" -eq "${E_NOT_FOUND}" ]
}
