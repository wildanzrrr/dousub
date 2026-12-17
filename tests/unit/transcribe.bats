#!/usr/bin/env bats
# Tests for lib/transcribe.sh (mock whisper-cli; no model, no network).

setup() {
  load '../helpers'
  setup_env
  load_libs
  T="${BATS_TEST_TMPDIR}/t"
  mkdir -p "${T}"
  WAV="${T}/audio 音频.wav"
  printf 'RIFF fake wav' >"${WAV}"
  export DOUSUB_MOCK_WHISPER_LOG="${T}/argv.log"
}

# raw_json FILE JQ_ARRAY: write a -ojf-like file with the given transcription.
raw_json() {
  jq -n "{transcription: ($2)}" >"$1"
}

# seg FROM TO TEXT: one -ojf transcription entry.
seg() {
  jq -cn --argjson f "$1" --argjson t "$2" --arg x "$3" \
    '{timestamps: {from: "", to: ""}, offsets: {from: $f, to: $t}, text: $x, tokens: []}'
}

# ---------------------------------------------------------------------------
# transcribe_whisper_bin / transcribe_engine_version
# ---------------------------------------------------------------------------

@test "transcribe_whisper_bin prefers DOUSUB_WHISPER_BIN" {
  [ "$(transcribe_whisper_bin)" = "${DOUSUB_ROOT}/tests/mocks/whisper-cli" ]
}

@test "transcribe_whisper_bin falls back to the data dir, then PATH" {
  unset DOUSUB_WHISPER_BIN
  # PATH holds tests/mocks, so the mock is found there.
  [ "$(transcribe_whisper_bin)" = "${DOUSUB_ROOT}/tests/mocks/whisper-cli" ]
  local own
  own="$(config_data_dir)/bin/whisper-cli"
  mkdir -p "$(dirname "${own}")"
  cp "${DOUSUB_ROOT}/tests/mocks/whisper-cli" "${own}"
  [ "$(transcribe_whisper_bin)" = "${own}" ]
}

@test "transcribe_whisper_bin: nothing found is E_DEPENDENCY" {
  unset DOUSUB_WHISPER_BIN
  PATH="/usr/bin:/bin"
  run transcribe_whisper_bin
  [ "$status" -eq "${E_DEPENDENCY}" ]
  DOUSUB_WHISPER_BIN="${T}/missing-whisper"
  run transcribe_whisper_bin
  [ "$status" -eq "${E_DEPENDENCY}" ]
}

@test "transcribe_engine_version parses the version line" {
  [ "$(transcribe_engine_version)" = 1.8.2-mock ]
}

@test "transcribe_engine_version reads stderr and falls back to unknown" {
  local fake="${T}/fake-whisper"
  printf '#!/usr/bin/env bash\necho "noise" ; echo "whisper.cpp version: 1.9.2" >&2\n' >"${fake}"
  chmod +x "${fake}"
  DOUSUB_WHISPER_BIN="${fake}"
  [ "$(transcribe_engine_version)" = 1.9.2 ]
  printf '#!/usr/bin/env bash\necho "usage: whisper-cli"; exit 1\n' >"${fake}"
  [ "$(transcribe_engine_version)" = unknown ]
}

# ---------------------------------------------------------------------------
# transcribe_prompt_for
# ---------------------------------------------------------------------------

@test "transcribe_prompt_for gives the zh prompt by default and nothing for en" {
  [ "$(transcribe_prompt_for zh)" = "以下是普通话的句子。" ]
  [ -z "$(transcribe_prompt_for en)" ]
}

@test "transcribe_prompt_for prefers a configured initial_prompt" {
  config_set_flag initial_prompt "人名：大师"
  config_load
  [ "$(transcribe_prompt_for zh)" = "人名：大师" ]
  [ "$(transcribe_prompt_for en)" = "人名：大师" ]
}

@test "transcribe_prompt_for: an empty zh_initial_prompt disables the prompt" {
  config_set_flag zh_initial_prompt ""
  config_load
  [ -z "$(transcribe_prompt_for zh)" ]
}

# ---------------------------------------------------------------------------
# transcribe_run
# ---------------------------------------------------------------------------

@test "transcribe_run writes JSON and SRT with -l SOURCE and no --translate" {
  local out="${T}/job dir 任务/raw"
  run transcribe_run "${WAV}" "${out}" zh "${DOUSUB_MODEL}"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  jq -e '.transcription | length == 2' "${out}.json"
  grep -q '大师' "${out}.srt"
  local log="${DOUSUB_MOCK_WHISPER_LOG}"
  [ "$(grep -A1 -x -- '-l' "${log}" | tail -n 1)" = zh ]
  [ "$(grep -A1 -x -- '-of' "${log}" | tail -n 1)" = "${out}" ]
  grep -qx -- '-ojf' "${log}"
  grep -qx -- '-osrt' "${log}"
  grep -qxF -- "${WAV}" "${log}"
  [ "$(grep -cx -e '--translate' -e '-tr' -e '-t' -e '--prompt' "${log}")" = 0 ]
  [ -z "$(find "${T}/job dir 任务" -name '.whisper.*')" ]
}

@test "transcribe_run passes threads and prompt when given" {
  transcribe_run "${WAV}" "${T}/raw" zh "${DOUSUB_MODEL}" 4 "以下是普通话的句子。"
  grep -A1 -x -- '-t' "${DOUSUB_MOCK_WHISPER_LOG}" | tail -n 1 | grep -qx 4
  grep -A1 -x -- '--prompt' "${DOUSUB_MOCK_WHISPER_LOG}" | tail -n 1 | grep -qx "以下是普通话的句子。"
}

@test "transcribe_run sends tool output to DOUSUB_TOOL_LOG" {
  export DOUSUB_TOOL_LOG="${T}/processing.log"
  run transcribe_run "${WAV}" "${T}/raw" zh "${DOUSUB_MODEL}"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  grep -q 'mock whisper: wrote' "${DOUSUB_TOOL_LOG}"
}

@test "transcribe_run: empty transcription still succeeds" {
  DOUSUB_MOCK_WHISPER_EMPTY=1 transcribe_run "${WAV}" "${T}/raw" zh "${DOUSUB_MODEL}"
  jq -e '.transcription == []' "${T}/raw.json"
  [ -f "${T}/raw.srt" ]
}

@test "transcribe_run: whisper failure is E_GENERAL with the log tail" {
  export DOUSUB_TOOL_LOG="${T}/processing.log"
  DOUSUB_MOCK_WHISPER_FAIL=1 run transcribe_run "${WAV}" "${T}/raw" zh "${DOUSUB_MODEL}"
  [ "$status" -eq "${E_GENERAL}" ]
  [[ "$output" == *"whisper-cli failed (exit 1)"*"forced failure"* ]]
  grep -q 'forced failure' "${DOUSUB_TOOL_LOG}"
  [ ! -e "${T}/raw.json" ]
}

@test "transcribe_run: stale output from an earlier run is not reused" {
  printf '{"transcription":[]}' >"${T}/raw.json"
  : >"${T}/raw.srt"
  local fake="${T}/silent-whisper"
  printf '#!/usr/bin/env bash\nexit 0\n' >"${fake}"
  chmod +x "${fake}"
  DOUSUB_WHISPER_BIN="${fake}" run transcribe_run "${WAV}" "${T}/raw" zh "${DOUSUB_MODEL}"
  [ "$status" -eq "${E_GENERAL}" ]
  [[ "$output" == *"no valid JSON"* ]]
}

@test "transcribe_run: missing model is E_DEPENDENCY, missing wav E_NOT_FOUND" {
  run transcribe_run "${WAV}" "${T}/raw" zh "${T}/no-model.bin"
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [[ "$output" == *"model not found"* ]]
  run transcribe_run "${T}/none.wav" "${T}/raw" zh "${DOUSUB_MODEL}"
  [ "$status" -eq "${E_NOT_FOUND}" ]
}

@test "transcribe_run: bad threads or language is E_USAGE" {
  run transcribe_run "${WAV}" "${T}/raw" zh "${DOUSUB_MODEL}" -2
  [ "$status" -eq "${E_USAGE}" ]
  run transcribe_run "${WAV}" "${T}/raw" "zh; rm" "${DOUSUB_MODEL}"
  [ "$status" -eq "${E_USAGE}" ]
}
