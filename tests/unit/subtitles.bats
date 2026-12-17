#!/usr/bin/env bats
# Tests for lib/subtitles.sh: timestamps, SRT rendering and parsing, review
# validation and atomic publication.

setup() {
  load '../helpers'
  setup_env
  load_libs
}

# ---------------------------------------------------------------------------
# Timestamps
# ---------------------------------------------------------------------------

@test "subs_ms_to_ts formats HH:MM:SS,mmm" {
  [ "$(subs_ms_to_ts 0)" = "00:00:00,000" ]
  [ "$(subs_ms_to_ts 5080)" = "00:00:05,080" ]
  [ "$(subs_ms_to_ts 59999)" = "00:00:59,999" ]
  [ "$(subs_ms_to_ts 3723004)" = "01:02:03,004" ]
}

@test "subs_ms_to_ts handles more than one hour and more than 99 hours" {
  [ "$(subs_ms_to_ts 5400000)" = "01:30:00,000" ]
  [ "$(subs_ms_to_ts 86399999)" = "23:59:59,999" ]
  [ "$(subs_ms_to_ts 360000001)" = "100:00:00,001" ]
}

@test "subs_ts_to_ms accepts comma and dot separators" {
  [ "$(subs_ts_to_ms 00:00:05,080)" = 5080 ]
  [ "$(subs_ts_to_ms 00:00:05.080)" = 5080 ]
  [ "$(subs_ts_to_ms 01:02:03,004)" = 3723004 ]
  [ "$(subs_ts_to_ms 100:00:00,001)" = 360000001 ]
  [ "$(subs_ts_to_ms 09:08:07,009)" = 32887009 ]
}

@test "timestamps round-trip for many values" {
  local ms values=(0 1 9 10 99 100 999 1000 1001 59999 60000 60001 3599999 3600000 3600001 7262626 86400000 359999999 360000000)
  local i
  for i in $(seq 1 200); do
    values+=($((RANDOM * RANDOM + i)))
  done
  for ms in "${values[@]}"; do
    [ "$(subs_ts_to_ms "$(subs_ms_to_ts "${ms}")")" = "${ms}" ]
  done
}

@test "subs_ms_to_ts rejects invalid input with E_INPUT" {
  local bad
  for bad in "" -1 1.5 abc "12 3"; do
    run subs_ms_to_ts "${bad}"
    [ "$status" -eq "${E_INPUT}" ]
  done
}

@test "subs_ts_to_ms rejects invalid input with E_INPUT" {
  local bad
  for bad in "" 00:00:05 0:00:05,080 00:60:00,000 00:00:60,000 00:00:05,08 "00:00:05,080 " 00-00-05,080; do
    run subs_ts_to_ms "${bad}"
    [ "$status" -eq "${E_INPUT}" ]
  done
}

# ---------------------------------------------------------------------------
# SRT rendering
# ---------------------------------------------------------------------------

valid_cues() {
  jq -c .cues "$(fixture contracts/review-valid.json)"
}

@test "subs_render_srt renders target text with numbering and blank separators" {
  run subs_render_srt "$(valid_cues)" target
  [ "$status" -eq 0 ]
  local want
  want="$(printf '%s\n' \
    1 '00:00:05,080 --> 00:00:07,050' 'Suhu, masih inget gue?' '' \
    2 '00:00:07,300 --> 00:00:09,800' 'Lo ngeracunin gue!' '' \
    3 '00:00:21,000 --> 00:00:23,900' 'Ini namanya karma.')"
  [ "$output" = "${want}" ]
}

@test "subs_render_srt source output uses LF only and ends with one newline" {
  local out="${BATS_TEST_TMPDIR}/source.srt"
  subs_render_srt "$(valid_cues)" source >"${out}"
  run ! grep -q $'\r' "${out}"
  [ "$(tail -c 1 "${out}" | od -An -c | tr -d ' ')" = '\n' ]
  [ "$(tail -c 2 "${out}" | od -An -c | tr -d ' ')" != '\n\n' ]
  grep -qx '大师，还记得我吗？' "${out}"
  [ "$(grep -c -- '-->' "${out}")" -eq 3 ]
  [ "$(sed -n 1p "${out}")" = 1 ]
}

@test "subs_render_srt bilingual puts target first, then source, in one block" {
  run subs_render_srt "$(valid_cues)" bilingual
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = 1 ]
  [ "${lines[1]}" = '00:00:05,080 --> 00:00:07,050' ]
  [ "${lines[2]}" = 'Suhu, masih inget gue?' ]
  [ "${lines[3]}" = '大师，还记得我吗？' ]
  [ "${lines[4]}" = 2 ]
}

@test "subs_render_srt keeps multi-line text and collapses blank lines" {
  local cues
  cues="$(jq -cn '[{start_ms: 0, end_ms: 1500, source_text: "第一行\r\n\r\n第二行", target_text: "  line one  \n\n \nline two\n"}]')"
  run subs_render_srt "${cues}" bilingual
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '%s\n' 1 '00:00:00,000 --> 00:00:01,500' 'line one' 'line two' '第一行' '第二行')" ]
}

@test "subs_render_srt formats times beyond one hour like subs_ms_to_ts" {
  local cues
  cues='[{"start_ms":3725042,"end_ms":360000001,"source_text":"a","target_text":"b"}]'
  run subs_render_srt "${cues}" target
  [ "${lines[1]}" = "$(subs_ms_to_ts 3725042) --> $(subs_ms_to_ts 360000001)" ]
  [ "${lines[1]}" = '01:02:05,042 --> 100:00:00,001' ]
}

@test "subs_render_srt prints nothing for an empty cue list" {
  run subs_render_srt '[]' bilingual
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "subs_render_srt rejects a bad mode and bad cues" {
  run subs_render_srt '[]' both
  [ "$status" -eq "${E_USAGE}" ]
  run subs_render_srt '{not json' target
  [ "$status" -eq "${E_INPUT}" ]
  run subs_render_srt '' target
  [ "$status" -eq "${E_INPUT}" ]
  run subs_render_srt '{"cues":[]}' target
  [ "$status" -eq "${E_INPUT}" ]
  run subs_render_srt '[{"start_ms":-5,"end_ms":10,"source_text":"a","target_text":"b"}]' target
  [ "$status" -eq "${E_INPUT}" ]
}

# ---------------------------------------------------------------------------
# SRT parsing
# ---------------------------------------------------------------------------

@test "subs_parse_srt round-trips rendered tracks with identical timings" {
  local mode out
  for mode in source target bilingual; do
    out="${BATS_TEST_TMPDIR}/${mode}.srt"
    subs_render_srt "$(valid_cues)" "${mode}" >"${out}"
    run subs_parse_srt "${out}"
    [ "$status" -eq 0 ]
    jq -e --slurpfile r "$(fixture contracts/review-valid.json)" '
      length == 3
      and (map(.index) == [1, 2, 3])
      and (map([.start_ms, .end_ms]) == ($r[0].cues | map([.start_ms, .end_ms])))
    ' <<<"$output"
  done
  run subs_parse_srt "${BATS_TEST_TMPDIR}/bilingual.srt"
  [ "$(jq -r '.[0].text' <<<"$output")" = $'Suhu, masih inget gue?\n大师，还记得我吗？' ]
}

@test "subs_parse_srt tolerates a BOM, CRLF, extra blank lines and dot separators" {
  local f="${BATS_TEST_TMPDIR}/crlf 字幕.srt"
  printf '\xef\xbb\xbf\r\n1\r\n00:00:01.000 --> 00:00:02,500\r\nHello\r\nworld  \r\n\r\n\r\n\r\n2\r\n01:00:00,000 --> 100:00:00,001\r\n你好\r\n\r\n' >"${f}"
  run subs_parse_srt "${f}"
  [ "$status" -eq 0 ]
  [ "$output" = '[{"index":1,"start_ms":1000,"end_ms":2500,"text":"Hello\nworld"},{"index":2,"start_ms":3600000,"end_ms":360000001,"text":"你好"}]' ]
}

@test "subs_parse_srt returns an empty array for an empty file" {
  : >"${BATS_TEST_TMPDIR}/empty.srt"
  run subs_parse_srt "${BATS_TEST_TMPDIR}/empty.srt"
  [ "$status" -eq 0 ]
  [ "$output" = '[]' ]
}

@test "subs_parse_srt rejects malformed SRT with E_INPUT" {
  local f="${BATS_TEST_TMPDIR}/bad.srt" body
  for body in \
    $'1\n00:00:01,000 --> 00:00:02,000\n' \
    $'one\n00:00:01,000 --> 00:00:02,000\ntext\n' \
    $'1\n00:00:01,000 -> 00:00:02,000\ntext\n' \
    $'1\n00:00:01 --> 00:00:02,000\ntext\n' \
    $'1\n00:61:01,000 --> 00:62:02,000\ntext\n' \
    $'just some text\nwithout structure\n'; do
    printf '%s' "${body}" >"${f}"
    run subs_parse_srt "${f}"
    [ "$status" -eq "${E_INPUT}" ]
  done
}

@test "subs_parse_srt fails with E_NOT_FOUND for a missing file" {
  run subs_parse_srt "${BATS_TEST_TMPDIR}/missing.srt"
  [ "$status" -eq "${E_NOT_FOUND}" ]
}
