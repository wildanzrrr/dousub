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

# ---------------------------------------------------------------------------
# transcribe_normalize
# ---------------------------------------------------------------------------

@test "transcribe_normalize converts the real whisper.cpp sample" {
  run transcribe_normalize "$(fixture whisper/real-sample.json)" 0 24660
  [ "$status" -eq 0 ]
  [ "$(jq -c '.' <<<"$output")" = '[{"start_ms":0,"end_ms":3300,"source_text":"大师,还记得我们,你给我下毒了","target_text":""}]' ]
}

@test "transcribe_normalize adds the offset and trims text" {
  raw_json "${T}/r.json" "[$(seg 100 900 '  你好  '), $(seg 1000 2000 $'　再见\n')]"
  run transcribe_normalize "${T}/r.json" 1436 10000
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.[] | [.start_ms, .end_ms, .source_text]]' <<<"$output")" = '[[1536,2336,"你好"],[2436,3436,"再见"]]' ]
}

@test "transcribe_normalize drops empty text and pure Whisper markers" {
  raw_json "${T}/r.json" "[
    $(seg 0 500 '[BLANK_AUDIO]'), $(seg 500 900 ' [MUSIC] '), $(seg 900 1200 '(音乐)'),
    $(seg 1200 1500 '（笑）'), $(seg 1500 1800 '[_BEG_]'), $(seg 1800 2000 '♪ ♪'),
    $(seg 2000 2200 '   '), $(seg 2200 2400 ''), $(seg 2400 3000 '[_BEG_]大师(笑)')
  ]"
  run transcribe_normalize "${T}/r.json" 0 10000
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.[] | .source_text]' <<<"$output")" = '["大师(笑)"]' ]
}

@test "transcribe_normalize sorts and removes overlaps" {
  raw_json "${T}/r.json" "[$(seg 3000 4000 'c'), $(seg 0 2500 'a'), $(seg 2000 3500 'b')]"
  run transcribe_normalize "${T}/r.json" 0 10000
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.[] | [.start_ms, .end_ms, .source_text]]' <<<"$output")" = '[[0,2000,"a"],[2000,3000,"b"],[3000,4000,"c"]]' ]
}

@test "transcribe_normalize drops a cue left empty by an overlap" {
  raw_json "${T}/r.json" "[$(seg 1000 2000 'first'), $(seg 1000 3000 'second')]"
  run transcribe_normalize "${T}/r.json" 0 10000
  [ "$(jq -c '[.[] | [.start_ms, .end_ms, .source_text]]' <<<"$output")" = '[[1000,3000,"second"]]' ]
}

@test "transcribe_normalize clamps to the duration and drops cues beyond it" {
  raw_json "${T}/r.json" "[$(seg 1000 2500 'in'), $(seg 2500 4000 'edge'), $(seg 3000 3500 'after'), $(seg 1800 1800 'zero')]"
  run transcribe_normalize "${T}/r.json" 0 3000
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.[] | [.start_ms, .end_ms, .source_text]]' <<<"$output")" = '[[1000,2500,"in"],[2500,3000,"edge"]]' ]
  jq -e 'all(.end_ms > .start_ms and .end_ms <= 3000)' <<<"$output"
}

@test "transcribe_normalize: the offset can push cues past the end" {
  raw_json "${T}/r.json" "[$(seg 0 1000 'a'), $(seg 1500 2500 'b')]"
  run transcribe_normalize "${T}/r.json" 1500 3000
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.[] | [.start_ms, .end_ms, .source_text]]' <<<"$output")" = '[[1500,2500,"a"]]' ]
}

@test "transcribe_normalize: empty transcription gives []" {
  raw_json "${T}/r.json" '[]'
  run transcribe_normalize "${T}/r.json" 0 3000
  [ "$status" -eq 0 ]
  [ "$output" = '[]' ]
}

@test "transcribe_normalize: invalid input and arguments" {
  printf 'not json' >"${T}/bad.json"
  run transcribe_normalize "${T}/bad.json" 0 3000
  [ "$status" -eq "${E_INPUT}" ]
  printf '{"result":{}}' >"${T}/nokey.json"
  run transcribe_normalize "${T}/nokey.json" 0 3000
  [ "$status" -eq "${E_INPUT}" ]
  run transcribe_normalize "${T}/missing.json" 0 3000
  [ "$status" -eq "${E_NOT_FOUND}" ]
  raw_json "${T}/r.json" '[]'
  run transcribe_normalize "${T}/r.json" -5 3000
  [ "$status" -eq "${E_USAGE}" ]
  run transcribe_normalize "${T}/r.json" 0 abc
  [ "$status" -eq "${E_USAGE}" ]
}

@test "transcribe_normalize works on mock whisper output" {
  transcribe_run "${WAV}" "${T}/raw" zh "${DOUSUB_MODEL}"
  run transcribe_normalize "${T}/raw.json" 5080 24660
  [ "$(jq -c '[.[] | [.start_ms, .end_ms, .source_text]]' <<<"$output")" = '[[5080,7050,"大师，还记得我吗？"],[7180,9280,"你给我下毒了！"]]' ]
}

# ---------------------------------------------------------------------------
# transcribe_build_draft
# ---------------------------------------------------------------------------

@test "transcribe_build_draft reproduces the contract fixture" {
  local cues
  cues="$(jq -c '.cues' "$(fixture contracts/draft-valid.json)")"
  run transcribe_build_draft "$(fixture contracts/job.json)" "${cues}"
  [ "$status" -eq 0 ]
  [ "$(jq -S . <<<"$output")" = "$(jq -S . "$(fixture contracts/draft-valid.json)")" ]
}

@test "transcribe_build_draft flags an empty result" {
  run transcribe_build_draft "$(fixture contracts/job.json)" '[]'
  [ "$status" -eq 0 ]
  [ "$(jq -r .flags.empty_result <<<"$output")" = true ]
  [ "$(jq -r '.cues | length' <<<"$output")" = 0 ]
  [ "$(jq -r .engine.model <<<"$output")" = ggml-large-v3-turbo.bin ]
}

@test "transcribe_build_draft handles a long cue list" {
  local cues
  cues="$(jq -cn '[range(0; 4000) | {start_ms: (. * 10), end_ms: (. * 10 + 5),
    source_text: "这是一个很长的测试句子，用来检查参数长度限制。", target_text: ""}]')"
  run transcribe_build_draft "$(fixture contracts/job.json)" "${cues}"
  [ "$status" -eq 0 ]
  [ "$(jq '.cues | length' <<<"$output")" = 4000 ]
}

@test "transcribe_build_draft: bad job or cues" {
  run transcribe_build_draft "${T}/nope.json" '[]'
  [ "$status" -eq "${E_NOT_FOUND}" ]
  printf '{"job_id":"x"}' >"${T}/job.json"
  run transcribe_build_draft "${T}/job.json" '[]'
  [ "$status" -eq "${E_STATE}" ]
  run transcribe_build_draft "$(fixture contracts/job.json)" '{"cues":1}'
  [ "$status" -eq "${E_INPUT}" ]
  run transcribe_build_draft "$(fixture contracts/job.json)" 'not json'
  [ "$status" -eq "${E_INPUT}" ]
}

# ---------------------------------------------------------------------------
# DTW token timestamps -> one cue per sentence
# ---------------------------------------------------------------------------

@test "transcribe_dtw_for maps model files to presets and honours dtw=off" {
  [ "$(transcribe_dtw_for /m/ggml-large-v3-turbo.bin)" = large.v3.turbo ]
  [ "$(transcribe_dtw_for ggml-large-v3.bin)" = large.v3 ]
  [ "$(transcribe_dtw_for ggml-small.en.bin)" = small.en ]
  [ "$(transcribe_dtw_for ggml-tiny.bin)" = tiny ]
  [ -z "$(transcribe_dtw_for custom-model.bin)" ]
  config_set_flag dtw off
  config_load
  [ -z "$(transcribe_dtw_for ggml-large-v3-turbo.bin)" ]
}

@test "transcribe_run passes -dtw and -nfa only when a preset is given" {
  local wav="${BATS_TEST_TMPDIR}/a.wav" log="${BATS_TEST_TMPDIR}/argv"
  printf 'RIFF' >"${wav}"
  DOUSUB_MOCK_WHISPER_LOG="${log}" transcribe_run "${wav}" "${BATS_TEST_TMPDIR}/r" zh "${DOUSUB_MODEL}" 0 "" large.v3.turbo
  grep -qx -- '-dtw' "${log}"
  grep -qx -- 'large.v3.turbo' "${log}"
  grep -qx -- '-nfa' "${log}"
  : >"${log}"
  DOUSUB_MOCK_WHISPER_LOG="${log}" transcribe_run "${wav}" "${BATS_TEST_TMPDIR}/r" zh "${DOUSUB_MODEL}"
  run grep -cx -- '-dtw' "${log}"
  [ "$output" = 0 ]
  run transcribe_run "${wav}" "${BATS_TEST_TMPDIR}/r" zh "${DOUSUB_MODEL}" 0 "" 'x;y'
  [ "$status" -eq "${E_USAGE}" ]
}

@test "real DTW output is cut into one cue per sentence within 400 ms of the truth" {
  run transcribe_normalize "$(fixture whisper/real-dtw-turbo.json)" 0 20006
  [ "$status" -eq 0 ]
  [ "$(jq length <<<"$output")" = 4 ]
  [ "$(jq -r '.[0].source_text' <<<"$output")" = "大师,还记得我吗?" ]
  [ "$(jq -r '.[2].source_text' <<<"$output")" = "你是不是给我下毒了?" ]
  # Truth from the TTS line boundaries used to build the clip.
  jq -e '
    [[5000, 6990], [7990, 11210], [12410, 14340], [16340, 18510]] as $truth
    | [range(0; 4) as $i
       | (.[$i].start_ms - $truth[$i][0] | fabs) <= 400
         and (.[$i].end_ms - $truth[$i][1] | fabs) <= 400]
    | all' <<<"$output"
}

@test "DTW cues are shifted by the offset and never overlap" {
  run transcribe_normalize "$(fixture whisper/real-dtw-turbo.json)" 2000 22006
  [ "$status" -eq 0 ]
  jq -e '.[0].start_ms >= 6500 and .[0].start_ms <= 7400' <<<"$output"
  jq -e '[range(1; length) as $i | .[$i - 1].end_ms <= .[$i].start_ms] | all' <<<"$output"
}

@test "DTW tokens without punctuation are split at long pauses" {
  local raw="${BATS_TEST_TMPDIR}/raw.json"
  jq -n '{transcription: [{offsets: {from: 0, to: 9000}, text: "一二三四", tokens: [
    {text: "[_BEG_]", t_dtw: -1},
    {text: "一", t_dtw: 100}, {text: "二", t_dtw: 140},
    {text: "三", t_dtw: 500}, {text: "四", t_dtw: 540}]}]}' >"${raw}"
  run transcribe_normalize "${raw}" 0 10000
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.[].source_text]' <<<"$output")" = '["一二","三四"]' ]
  [ "$(jq -c '[.[0].start_ms, .[1].start_ms]' <<<"$output")" = '[850,4850]' ]
}

@test "without DTW times the segment offsets are used as before" {
  run transcribe_normalize "$(fixture whisper/real-sample.json)" 0 5000
  [ "$status" -eq 0 ]
  [ "$(jq length <<<"$output")" = 1 ]
  [ "$(jq -r '.[0].start_ms' <<<"$output")" = 0 ]
}
