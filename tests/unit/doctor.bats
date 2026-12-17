#!/usr/bin/env bats
# Tests for `dousub doctor` (lib/doctor.sh) with the mock whisper-cli and a
# fake model pinned by a test manifest.

setup() {
  load '../helpers'
  setup_env
  load_libs
  # CI images may lack curl; doctor only checks that it exists.
  if ! command -v curl >/dev/null 2>&1; then
    mkdir -p "${BATS_TEST_TMPDIR}/bin"
    printf '#!/bin/sh\nexit 0\n' >"${BATS_TEST_TMPDIR}/bin/curl"
    chmod +x "${BATS_TEST_TMPDIR}/bin/curl"
    export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
  fi
  # Pin the mock model and mock whisper version in a test manifest.
  export DOUSUB_VERSIONS_FILE="${BATS_TEST_TMPDIR}/versions.json"
  jq --arg sha "$(sha256_file "${DOUSUB_MODEL}")" --argjson size "$(stat -c %s "${DOUSUB_MODEL}")" \
    '.model.name = "ggml-mock.bin" | .model.sha256 = $sha | .model.size_bytes = $size
     | .whisper_cpp.version = "1.8.2-mock"' \
    "${DOUSUB_ROOT}/assets/versions.json" >"${DOUSUB_VERSIONS_FILE}"
  MARKER="$(dirname "${DOUSUB_MODEL}")/.ggml-mock.bin.sha256-verified"
}

mark_verified() {
  sha256_file "${DOUSUB_MODEL}" >"${MARKER}"
}

# status_of NAME: the status of check NAME in JSON output held in $output.
status_of() {
  jq -r --arg n "$1" '.checks[] | select(.name == $n) | .status' <<<"$output"
}

@test "doctor --help and unknown options" {
  run dousub doctor --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--smoke"* ]]
  run dousub doctor --bogus
  [ "$status" -eq 2 ]
}

@test "a healthy setup passes with one ok line per check" {
  mark_verified
  run --separate-stderr dousub doctor
  [ "$status" -eq 0 ]
  local line
  while IFS= read -r line; do
    [[ "${line}" == "ok "* ]]
  done <<<"$output"
  [[ "$output" == *"whisper-cli"*"${DOUSUB_ROOT}/tests/mocks/whisper-cli"* ]]
  [[ "$output" == *"model-sha256"*"verified (marker)"* ]]
}

@test "--json reports every check and ok: true" {
  mark_verified
  run --separate-stderr dousub --json doctor
  [ "$status" -eq 0 ]
  [ "$(jq -r .ok <<<"$output")" = true ]
  local n
  for n in bash jq ffmpeg ffprobe flock sha256sum curl settings whisper-cli whisper-version \
    model model-sha256 data-dir config-dir; do
    [ "$(status_of "$n")" = ok ]
  done
  [ "$(jq '[.checks[] | select(.status | IN("ok","warn","fail") | not)] | length' <<<"$output")" -eq 0 ]
}

@test "a missing model fails with exit 3 and FAIL in human output" {
  rm -f "${DOUSUB_MODEL}"
  run --separate-stderr dousub doctor
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [[ "$output" == *"FAIL  model"*"not found"* ]]
  run --separate-stderr dousub --json doctor
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [ "$(jq -r .ok <<<"$output")" = false ]
  [ "$(status_of model)" = fail ]
}

@test "a model with the wrong size fails" {
  printf 'grown\n' >>"${DOUSUB_MODEL}"
  run --separate-stderr dousub --json doctor
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [ "$(status_of model)" = fail ]
}

@test "an unpinned model is a warning" {
  local other="${XDG_DATA_HOME}/dousub/models/ggml-other.bin"
  printf 'x\n' >"${other}"
  DOUSUB_MODEL="${other}" run --separate-stderr dousub --json doctor
  [ "$status" -eq 0 ]
  [ "$(status_of model)" = warn ]
}

@test "the configured model setting is honoured" {
  unset DOUSUB_MODEL
  printf '{"model":"%s/elsewhere/ggml-mock.bin"}\n' "${BATS_TEST_TMPDIR}" >"${XDG_CONFIG_HOME}/dousub/settings.json"
  run --separate-stderr dousub --json doctor
  [[ "$(jq -r '.checks[] | select(.name == "model") | .detail' <<<"$output")" == "${BATS_TEST_TMPDIR}/elsewhere/ggml-mock.bin"* ]]
}

@test "without a marker the checksum is a warning; --full verifies and writes it" {
  run --separate-stderr dousub --json doctor
  [ "$status" -eq 0 ]
  [ "$(status_of model-sha256)" = warn ]
  [ ! -e "${MARKER}" ]
  run --separate-stderr dousub --json doctor --full
  [ "$status" -eq 0 ]
  [ "$(status_of model-sha256)" = ok ]
  [ "$(cat "${MARKER}")" = "$(sha256_file "${DOUSUB_MODEL}")" ]
}

@test "--full fails on a corrupted model of the right size" {
  mark_verified
  printf 'MOCK model\n' >"${DOUSUB_MODEL}"
  touch -d '+1 minute' "${DOUSUB_MODEL}"
  run --separate-stderr dousub --json doctor
  [ "$(status_of model-sha256)" = warn ]
  run --separate-stderr dousub --json doctor --full
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [ "$(status_of model-sha256)" = fail ]
}

@test "whisper-cli resolves from DOUSUB_WHISPER_BIN, then the data dir, then PATH" {
  unset DOUSUB_WHISPER_BIN
  run doctor_resolve_whisper
  [ "$output" = "${DOUSUB_ROOT}/tests/mocks/whisper-cli" ]
  mkdir -p "${XDG_DATA_HOME}/dousub/bin"
  ln -s "${DOUSUB_ROOT}/tests/mocks/whisper-cli" "${XDG_DATA_HOME}/dousub/bin/whisper-cli"
  run doctor_resolve_whisper
  [ "$output" = "${XDG_DATA_HOME}/dousub/bin/whisper-cli" ]
  DOUSUB_WHISPER_BIN=/opt/w/whisper-cli run doctor_resolve_whisper
  [ "$output" = /opt/w/whisper-cli ]
}

@test "a missing or broken whisper-cli fails" {
  DOUSUB_WHISPER_BIN="${BATS_TEST_TMPDIR}/none" run --separate-stderr dousub --json doctor
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [ "$(status_of whisper-cli)" = fail ]
  printf '#!/bin/sh\nexit 1\n' >"${BATS_TEST_TMPDIR}/broken"
  chmod +x "${BATS_TEST_TMPDIR}/broken"
  DOUSUB_WHISPER_BIN="${BATS_TEST_TMPDIR}/broken" run --separate-stderr dousub --json doctor
  [ "$(status_of whisper-cli)" = fail ]
  [[ "$(jq -r '.checks[] | select(.name == "whisper-cli") | .detail' <<<"$output")" == *"does not run"* ]]
}

@test "a whisper-cli without the required flags fails" {
  printf '#!/bin/sh\necho "usage: whisper-cli -osrt"\n' >"${BATS_TEST_TMPDIR}/old"
  chmod +x "${BATS_TEST_TMPDIR}/old"
  DOUSUB_WHISPER_BIN="${BATS_TEST_TMPDIR}/old" run --separate-stderr dousub --json doctor
  [ "$(status_of whisper-cli)" = fail ]
  [[ "$(jq -r '.checks[] | select(.name == "whisper-cli") | .detail' <<<"$output")" == *"-ojf -of"* ]]
}

@test "a whisper.cpp version other than the pinned one is a warning" {
  local tmp="${DOUSUB_VERSIONS_FILE}.tmp"
  jq '.whisper_cpp.version = "1.9.6"' "${DOUSUB_VERSIONS_FILE}" >"${tmp}"
  mv "${tmp}" "${DOUSUB_VERSIONS_FILE}"
  run --separate-stderr dousub --json doctor
  [ "$status" -eq 0 ]
  [ "$(status_of whisper-version)" = warn ]
  [[ "$(jq -r '.checks[] | select(.name == "whisper-version") | .detail' <<<"$output")" == *"tested with 1.9.6"* ]]
}

@test "a missing command fails" {
  DOUSUB_FFPROBE="${BATS_TEST_TMPDIR}/no-ffprobe" run --separate-stderr dousub --json doctor
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [ "$(status_of ffprobe)" = fail ]
  [[ "$(jq -r '.checks[] | select(.name == "ffprobe") | .detail' <<<"$output")" == *"apt-get install ffmpeg"* ]]
}

@test "invalid settings fail the settings check" {
  printf 'not json\n' >"${XDG_CONFIG_HOME}/dousub/settings.json"
  run --separate-stderr dousub --json doctor
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [ "$(status_of settings)" = fail ]
  [ "$(status_of whisper-cli)" = ok ]
}

@test "missing data dir is a warning and a workspace is checked when inside one" {
  rm -rf "${XDG_CONFIG_HOME}/dousub"
  make_workspace "${BATS_TEST_TMPDIR}/ws"
  run --separate-stderr dousub --json doctor
  [ "$(status_of config-dir)" = warn ]
  [ "$(status_of workspace)" = ok ]
}

@test "--smoke transcribes generated audio with the mock whisper" {
  export DOUSUB_MOCK_WHISPER_LOG="${BATS_TEST_TMPDIR}/whisper.log"
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  mkdir -p "${TMPDIR}"
  run --separate-stderr dousub --json doctor --smoke
  [ "$status" -eq 0 ]
  [ "$(status_of smoke)" = ok ]
  grep -qx -- -ojf "${DOUSUB_MOCK_WHISPER_LOG}"
  grep -qx -- "${DOUSUB_MODEL}" "${DOUSUB_MOCK_WHISPER_LOG}"
  [ -z "$(find "${TMPDIR}" -mindepth 1)" ]
}

@test "--smoke fails when whisper-cli fails" {
  DOUSUB_MOCK_WHISPER_FAIL=1 run --separate-stderr dousub --json doctor --smoke
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [ "$(status_of smoke)" = fail ]
  [[ "$(jq -r '.checks[] | select(.name == "smoke") | .detail' <<<"$output")" == *"forced failure"* ]]
}
