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
