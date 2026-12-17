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

# ---------------------------------------------------------------------------
# Review validation
# ---------------------------------------------------------------------------

# make_case: build a job record whose input video really exists.
# Sets CASE (dir), VIDEO, VSHA and JOB. The fixture job.json points at a path
# that does not exist, so copy it and point .input.path at a temp file.
make_case() {
  CASE="${BATS_TEST_TMPDIR}/case 案例"
  mkdir -p "${CASE}"
  VIDEO="${CASE}/chouju karma 抽奖.mp4"
  printf 'not really a video\n' >"${VIDEO}"
  VSHA="$(sha256_file "${VIDEO}")"
  JOB="${CASE}/job.json"
  jq --arg p "${VIDEO}" --arg s "${VSHA}" '.input.path = $p | .input.sha256 = $s' \
    "$(fixture contracts/job.json)" >"${JOB}"
}

# case_review FIXTURE [JQ_FILTER [JQ_ARGS...]]: copy a review fixture into
# CASE, rewrite its video_sha256 to the case video (unless it was deliberately
# stale) and apply an optional jq filter. Prints the new path.
case_review() {
  local name="$1" filter="${2:-.}" out="${CASE}/${1%.json}.${RANDOM}${RANDOM}.json"
  jq --arg s "${VSHA}" --arg orig "$(jq -r .input.sha256 "$(fixture contracts/job.json)")" \
    'if .video_sha256 == $orig then .video_sha256 = $s else . end' \
    "$(fixture "contracts/${name}")" | jq "${@:3}" "${filter}" >"${out}"
  printf '%s\n' "${out}"
}

# validate REVIEW [DRAFT]: run subs_validate_review against the case job.
validate() {
  run --separate-stderr subs_validate_review "$1" "${JOB}" "${@:2}"
}

# has_error CUE FIELD REASON_REGEX: assert an error in $output. CUE is JSON
# (a number or null); FIELD "null" matches a null field.
has_error() {
  jq -e --argjson cue "$1" --arg field "$2" --arg re "$3" \
    'any(.errors[]; .cue == $cue and (.field == $field or ($field == "null" and .field == null)) and (.reason | test($re)))' <<<"$output" >/dev/null
}

@test "validate: review-valid passes with no errors or warnings" {
  make_case
  validate "$(case_review review-valid.json)" "$(fixture contracts/draft-valid.json)"
  [ "$status" -eq 0 ]
  [ "$output" = '{"ok":true,"errors":[],"warnings":[]}' ]
}

@test "validate: review-no-dialogue is valid" {
  make_case
  validate "$(case_review review-no-dialogue.json)"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.ok, .errors]' <<<"$output")" = '[true,[]]' ]
}

@test "validate: review-stale fails on video_sha256" {
  make_case
  validate "$(case_review review-stale.json)"
  [ "$status" -eq "${E_VALIDATION}" ]
  has_error null video_sha256 'does not match the job record'
  [ "$(jq '.errors | length' <<<"$output")" -eq 1 ]
}

@test "validate: review-unresolved fails with the reason and time" {
  make_case
  validate "$(case_review review-unresolved.json)"
  [ "$status" -eq "${E_VALIDATION}" ]
  has_error null review.unresolved '7300 ms: cannot confirm 毒'
  [ "$(jq '.errors | length' <<<"$output")" -eq 1 ]
}

@test "validate: review-placeholder fails on cue 3" {
  make_case
  validate "$(case_review review-placeholder.json)"
  [ "$status" -eq "${E_VALIDATION}" ]
  has_error 3 target_text 'placeholder'
  [ "$(jq '.errors | length' <<<"$output")" -eq 1 ]
}

@test "validate: review-overlap fails on cue 2" {
  make_case
  validate "$(case_review review-overlap.json)"
  [ "$status" -eq "${E_VALIDATION}" ]
  has_error 2 start_ms 'overlaps cue 1'
  [ "$(jq '.errors | length' <<<"$output")" -eq 1 ]
}

@test "validate: review-beyond-duration fails on cue 3" {
  make_case
  validate "$(case_review review-beyond-duration.json)"
  [ "$status" -eq "${E_VALIDATION}" ]
  has_error 3 end_ms 'after the media duration of 24660 ms'
  [ "$(jq '.errors | length' <<<"$output")" -eq 1 ]
}

@test "validate: invalid JSON gives a single error instead of a crash" {
  make_case
  local f="${CASE}/broken.json" body
  for body in '{"schema_version": 1,' '' '{} {}' 'not json'; do
    printf '%s' "${body}" >"${f}"
    validate "${f}"
    [ "$status" -eq "${E_VALIDATION}" ]
    [ "$(jq -c '[.ok, (.errors | length), .errors[0].cue, .errors[0].field]' <<<"$output")" = '[false,1,null,null]' ]
    has_error null null 'invalid JSON'
  done
  printf '[1, 2]' >"${f}"
  validate "${f}"
  [ "$status" -eq "${E_VALIDATION}" ]
  has_error null null 'must be a JSON object'
}

@test "validate: unknown top-level, review and cue fields are rejected" {
  make_case
  validate "$(case_review review-valid.json '.output_dir = "/tmp/x" | .review.extra = 1 | .cues[1].speaker = "A"')"
  [ "$status" -eq "${E_VALIDATION}" ]
  has_error null output_dir 'unknown field'
  has_error null review.extra 'unknown field'
  has_error 2 speaker 'unknown field'
  [ "$(jq '.errors | length' <<<"$output")" -eq 3 ]
}

@test "validate: missing fields and a wrong schema_version are rejected" {
  make_case
  validate "$(case_review review-valid.json 'del(.draft_sha256) | .schema_version = 2 | del(.review.unresolved) | del(.cues[0].target_text)')"
  [ "$status" -eq "${E_VALIDATION}" ]
  has_error null draft_sha256 'missing field'
  has_error null schema_version 'must be 1'
  has_error null review.unresolved 'missing field'
  has_error 1 target_text 'missing field'
}

@test "validate: identifiers must match the job record" {
  make_case
  validate "$(case_review review-valid.json '.job_id = "0123456789abcdef" | .draft_sha256 = ("1" * 64) | .source = "en" | .target = "en" | .duration_ms = 30000')"
  [ "$status" -eq "${E_VALIDATION}" ]
  local f
  for f in job_id draft_sha256 source target duration_ms; do
    has_error null "${f}" 'does not match the job record'
  done
}

@test "validate: a missing input video is an error" {
  make_case
  local review
  review="$(case_review review-valid.json)"
  rm "${VIDEO}"
  validate "${review}"
  [ "$status" -eq "${E_VALIDATION}" ]
  has_error null video_sha256 'input video missing'
}

@test "validate: a changed input video is an error" {
  make_case
  local review
  review="$(case_review review-valid.json)"
  printf 'edited\n' >>"${VIDEO}"
  validate "${review}"
  [ "$status" -eq "${E_VALIDATION}" ]
  has_error null video_sha256 'changed since transcription'
}

@test "validate: a changed or missing draft is an error when a draft is given" {
  make_case
  local review draft="${CASE}/draft.json"
  review="$(case_review review-valid.json)"
  jq '.cues[0].source_text = "x"' "$(fixture contracts/draft-valid.json)" >"${draft}"
  validate "${review}" "${draft}"
  [ "$status" -eq "${E_VALIDATION}" ]
  has_error null draft_sha256 'draft changed'
  validate "${review}" "${CASE}/no-draft.json"
  [ "$status" -eq "${E_VALIDATION}" ]
  has_error null draft_sha256 'draft file missing'
}

@test "validate: review checks must all be true" {
  make_case
  validate "$(case_review review-valid.json '.review.audio_checked = false | .review.frames_checked = "yes" | del(.review.timing_checked)')"
  [ "$status" -eq "${E_VALIDATION}" ]
  has_error null review.audio_checked 'must be true'
  has_error null review.frames_checked 'must be true'
  has_error null review.timing_checked 'must be true'
}

@test "validate: placeholders are matched case-insensitively after trimming" {
  make_case
  local p
  for p in 'todo' '  TBD ' '...' '…' '???' '[Translate]' '<TARGET>' 'Translation' 'XXX'; do
    validate "$(case_review review-valid.json ".cues[1].target_text = $(jq -Rn --arg p "${p}" '$p')")"
    [ "$status" -eq "${E_VALIDATION}" ]
    has_error 2 target_text 'placeholder'
  done
}

@test "validate: blank text and untranslated text are rejected" {
  make_case
  validate "$(case_review review-valid.json '.cues[0].source_text = " \n " | .cues[1].target_text = "" | .cues[2].target_text = " 这就是报应。 "')"
  [ "$status" -eq "${E_VALIDATION}" ]
  has_error 1 source_text 'is blank'
  has_error 2 target_text 'is blank'
  has_error 3 target_text 'identical to source_text'
}

@test "validate: invalid times and out-of-order cues are rejected" {
  make_case
  validate "$(case_review review-valid.json '.cues[0].start_ms = -1 | .cues[1].end_ms = 7300 | .cues[2].start_ms = "21000"')"
  [ "$status" -eq "${E_VALIDATION}" ]
  has_error 1 start_ms 'non-negative integer'
  has_error 2 end_ms 'must be greater than start_ms'
  has_error 3 start_ms 'non-negative integer'
  validate "$(case_review review-valid.json '.cues[0].end_ms = 5080.5')"
  has_error 1 end_ms 'non-negative integer'
  validate "$(case_review review-valid.json '.cues |= [.[1], .[0], .[2]]')"
  [ "$status" -eq "${E_VALIDATION}" ]
  has_error 2 start_ms 'out of order'
}

@test "validate: empty cues need no_dialogue, and no_dialogue needs empty cues" {
  make_case
  validate "$(case_review review-no-dialogue.json 'del(.review.no_dialogue)')"
  [ "$status" -eq "${E_VALIDATION}" ]
  has_error null cues 'no_dialogue'
  validate "$(case_review review-valid.json '.review.no_dialogue = true')"
  [ "$status" -eq "${E_VALIDATION}" ]
  has_error null review.no_dialogue 'cues is not empty'
}

@test "validate: CPS warnings count Unicode code points without whitespace" {
  make_case
  # 1000 ms cues: 18 CJK characters -> 18 cps (warn); 21 emoji -> 21 cps (high);
  # 20 Latin letters plus spaces -> 20 cps (exactly the high threshold, so warn).
  local cjk emoji
  cjk="$(printf '好%.0s' $(seq 1 18))"
  emoji="$(printf '😀%.0s' $(seq 1 21))"
  validate "$(case_review review-valid.json '
    .cues = [
      {start_ms: 1000, end_ms: 2000, source_text: "一", target_text: $cjk},
      {start_ms: 3000, end_ms: 4000, source_text: "二", target_text: $emoji},
      {start_ms: 5000, end_ms: 6000, source_text: "三", target_text: "abcde fghij  klmno\tpqrst"},
      {start_ms: 7000, end_ms: 9000, source_text: "四", target_text: "short line"}
    ]' --arg cjk "${cjk}" --arg emoji "${emoji}")"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.warnings[] | select(.kind == "cps") | [.cue, .level, .value]]' <<<"$output")" = '[[1,"warn",18],[2,"high",21],[3,"warn",20]]' ]
}

@test "validate: short and long cues are warnings, not errors" {
  make_case
  validate "$(case_review review-valid.json '.cues[0].end_ms = 5500 | .cues[2].start_ms = 10000 | .cues[2].end_ms = 18000')"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.warnings[] | select(.kind != "cps") | [.cue, .kind, .level, .value]]' <<<"$output")" = '[[1,"short","warn",420],[3,"long","warn",8000]]' ]
  jq -e 'all(.warnings[]; .message | length > 0)' <<<"$output"
}

@test "validate: thresholds come from the effective config when loaded" {
  make_case
  local review
  review="$(case_review review-valid.json)"
  DOUSUB_CFG_JSON="$(jq -c '.cps_warn = 5 | .cps_high = 9 | .min_cue_ms = 2000 | .max_cue_ms = 2600' <<<"${DOUSUB_DEFAULTS_JSON}")"
  validate "${review}"
  [ "$status" -eq 0 ]
  # Cue 1: 19 chars / 1.97 s = 9.6 cps (high) and 1970 ms (short).
  # Cue 2: 16 chars / 2.5 s = 6.4 cps (warn). Cue 3: 2900 ms (long), 16 chars / 2.9 s = 5.5 cps (warn).
  [ "$(jq -c '[.warnings[] | [.cue, .kind, .level, .value]]' <<<"$output")" = '[[1,"cps","high",9.6],[1,"short","warn",1970],[2,"cps","warn",6.4],[3,"cps","warn",5.5],[3,"long","warn",2900]]' ]
}

@test "validate: a missing job record or review file fails clearly" {
  make_case
  run subs_validate_review "${CASE}/missing.json" "${JOB}"
  [ "$status" -eq "${E_NOT_FOUND}" ]
  run subs_validate_review "$(case_review review-valid.json)" "${CASE}/no-job.json"
  [ "$status" -eq "${E_NOT_FOUND}" ]
  printf 'nope' >"${CASE}/bad-job.json"
  run subs_validate_review "$(case_review review-valid.json)" "${CASE}/bad-job.json"
  [ "$status" -eq "${E_INPUT}" ]
}

# ---------------------------------------------------------------------------
# Output naming
# ---------------------------------------------------------------------------

@test "subs_output_files labels languages and keeps spaces and CJK" {
  run subs_output_files "chouju karma 抽奖" zh id
  [ "$status" -eq 0 ]
  [ "$output" = '{"source":"chouju karma 抽奖.zh-CN.srt","target":"chouju karma 抽奖.id.srt","bilingual":"chouju karma 抽奖.bilingual.srt"}' ]
  run subs_output_files clip en id
  [ "$(jq -r .source <<<"$output")" = clip.en.srt ]
}

@test "subs_output_name_valid rejects anything but one safe path component" {
  local bad
  for bad in "" . .. a/b ../x /abs .hidden $'line\nbreak' "$(printf 'x%.0s' $(seq 1 201))"; do
    run subs_output_name_valid "${bad}"
    [ "$status" -ne 0 ]
  done
  subs_output_name_valid "chouju karma 抽奖-5ede26"
  subs_output_name_valid "a..b"
  run subs_output_files ../evil zh id
  [ "$status" -eq "${E_INPUT}" ]
}

# ---------------------------------------------------------------------------
# Publication
# ---------------------------------------------------------------------------

teardown() {
  # Read-only test directories must be writable again for cleanup.
  chmod -R u+w "${BATS_TEST_TMPDIR}" 2>/dev/null || true
}

# assert_root_entries ROOT EXPECTED...: ROOT holds exactly these entries
# (hidden ones included), so no staging directory was left behind.
assert_root_entries() {
  local root="$1" got want
  shift
  got="$(find "${root}" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort)"
  want="$(if (($#)); then printf '%s\n' "$@" | sort; fi)"
  [ "${got}" = "${want}" ]
}

@test "publish: writes all tracks and provenance with spaces and CJK names" {
  make_case
  local review root="${CASE}/Output 输出" name="chouju karma 抽奖"
  review="$(case_review review-valid.json)"
  run --separate-stderr subs_publish "${JOB}" "${review}" "${root}" "${name}"
  [ "$status" -eq 0 ]
  [ "$(jq -r .dir <<<"$output")" = "${root}/${name}" ]
  [ "$(jq -c .files <<<"$output")" = '["chouju karma 抽奖.zh-CN.srt","chouju karma 抽奖.id.srt","chouju karma 抽奖.bilingual.srt","review.json"]' ]
  assert_root_entries "${root}" "${name}"
  assert_root_entries "${root}/${name}" "${name}.zh-CN.srt" "${name}.id.srt" "${name}.bilingual.srt" review.json

  local dir="${root}/${name}"
  [ "$(cat "${dir}/${name}.id.srt")" = "$(subs_render_srt "$(valid_cues)" target)" ]
  [ "$(cat "${dir}/${name}.zh-CN.srt")" = "$(subs_render_srt "$(valid_cues)" source)" ]
  [ "$(cat "${dir}/${name}.bilingual.srt")" = "$(subs_render_srt "$(valid_cues)" bilingual)" ]
  [ "$(stat -c %a "${dir}")" = 755 ]
  [ "$(stat -c %a "${dir}/review.json")" = 644 ]

  local prov="${dir}/review.json"
  [ "$(jq -r .review_sha256 "${prov}")" = "$(sha256_file "${review}")" ]
  [ "$(jq -r .dousub_version "${prov}")" = "$(cat "${DOUSUB_ROOT}/VERSION")" ]
  [ "$(jq -r .video_sha256 "${prov}")" = "${VSHA}" ]
  jq -e --slurpfile j "${JOB}" '
    .schema_version == 1
    and .job_id == $j[0].job_id
    and .draft_sha256 == $j[0].draft_sha256
    and .media_name == "chouju karma 抽奖.mp4"
    and .source == "zh" and .target == "id" and .duration_ms == 24660
    and .engine == {name: "whisper.cpp", version: "1.8.2", model_sha256: $j[0].settings.model_sha256}
    and .reviewer == "fixture"
    and .files == {source: "chouju karma 抽奖.zh-CN.srt", target: "chouju karma 抽奖.id.srt", bilingual: "chouju karma 抽奖.bilingual.srt"}
    and .cue_count == 3
    and .warnings == []
    and (.published_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))
    and (keys == (["schema_version", "job_id", "video_sha256", "draft_sha256", "review_sha256", "media_name",
                   "source", "target", "duration_ms", "engine", "reviewer", "files", "cue_count", "warnings",
                   "published_at", "dousub_version"] | sort))
  ' "${prov}"
}

@test "publish: published tracks reparse to the reviewed timings" {
  make_case
  local root="${CASE}/Output"
  subs_publish "${JOB}" "$(case_review review-valid.json)" "${root}" clip >/dev/null
  local f
  for f in clip.zh-CN.srt clip.id.srt clip.bilingual.srt; do
    [ "$(subs_parse_srt "${root}/clip/${f}" | jq -c 'map([.start_ms, .end_ms])')" = '[[5080,7050],[7300,9800],[21000,23900]]' ]
  done
}

@test "publish: records warnings without their messages" {
  make_case
  local root="${CASE}/Output" review
  review="$(case_review review-valid.json '.cues[0].end_ms = 5500')"
  subs_publish "${JOB}" "${review}" "${root}" computed >/dev/null
  [ "$(jq -c .warnings "${root}/computed/review.json")" = '[{"cue":1,"kind":"cps","level":"high","value":45.2},{"cue":1,"kind":"short","level":"warn","value":420}]' ]
  subs_publish "${JOB}" "${review}" "${root}" given '[{"cue":2,"kind":"cps","level":"warn","value":18.2,"message":"m"}]' >/dev/null
  [ "$(jq -c .warnings "${root}/given/review.json")" = '[{"cue":2,"kind":"cps","level":"warn","value":18.2}]' ]
}

@test "publish: a no-dialogue review publishes empty tracks" {
  make_case
  local root="${CASE}/Output"
  subs_publish "${JOB}" "$(case_review review-no-dialogue.json)" "${root}" quiet >/dev/null
  [ ! -s "${root}/quiet/quiet.id.srt" ]
  [ ! -s "${root}/quiet/quiet.bilingual.srt" ]
  [ "$(jq .cue_count "${root}/quiet/review.json")" -eq 0 ]
}

@test "publish: refuses to overwrite an existing output directory" {
  make_case
  local root="${CASE}/Output"
  mkdir -p "${root}/clip"
  printf 'keep me\n' >"${root}/clip/old.srt"
  run subs_publish "${JOB}" "$(case_review review-valid.json)" "${root}" clip
  [ "$status" -eq "${E_STATE}" ]
  [ "$(cat "${root}/clip/old.srt")" = 'keep me' ]
  assert_root_entries "${root}/clip" old.srt
  assert_root_entries "${root}" clip
  # A second publish of the same name is refused too.
  subs_publish "${JOB}" "$(case_review review-valid.json)" "${root}" fresh >/dev/null
  run subs_publish "${JOB}" "$(case_review review-valid.json)" "${root}" fresh
  [ "$status" -eq "${E_STATE}" ]
  assert_root_entries "${root}" clip fresh
}

@test "publish: rejects unsafe output names before touching the disk" {
  make_case
  local root="${CASE}/Output" bad
  mkdir -p "${root}"
  for bad in "" . .. ../escape a/b .hidden; do
    run subs_publish "${JOB}" "$(case_review review-valid.json)" "${root}" "${bad}"
    [ "$status" -eq "${E_INPUT}" ]
  done
  assert_root_entries "${root}"
  [ ! -e "${CASE}/escape" ]
}

@test "publish: an invalid review publishes nothing" {
  make_case
  local root="${CASE}/Output"
  mkdir -p "${root}"
  run subs_publish "${JOB}" "$(case_review review-overlap.json)" "${root}" clip
  [ "$status" -eq "${E_VALIDATION}" ]
  [[ "$output" == *"cue 2 start_ms: overlaps cue 1"* ]]
  assert_root_entries "${root}"
}

@test "publish: a read-only output root is left untouched" {
  [[ "${EUID}" -ne 0 ]] || skip "root ignores directory permissions"
  make_case
  local root="${CASE}/Output"
  mkdir -p "${root}"
  chmod 0555 "${root}"
  run subs_publish "${JOB}" "$(case_review review-valid.json)" "${root}" clip
  [ "$status" -eq "${E_GENERAL}" ]
  assert_root_entries "${root}"
}

@test "publish: a failure while reparsing leaves no output and no staging dir" {
  make_case
  local root="${CASE}/Output" review
  review="$(case_review review-valid.json)"
  mkdir -p "${root}"
  # Fail after the staged files were written, and record what was seen.
  subs_parse_srt() {
    [[ -s "$1" ]] && printf '%s\n' "$1" >>"${CASE}/seen"
    return "${E_INPUT}"
  }
  run subs_publish "${JOB}" "${review}" "${root}" clip
  [ "$status" -eq "${E_GENERAL}" ]
  grep -q '/Output/\.staging-[^/]*/clip\.zh-CN\.srt$' "${CASE}/seen"
  assert_root_entries "${root}"
}

@test "publish: a reparse mismatch leaves no output and no staging dir" {
  make_case
  local root="${CASE}/Output" review
  review="$(case_review review-valid.json)"
  mkdir -p "${root}"
  subs_parse_srt() { printf '%s\n' '[{"index":1,"start_ms":5080,"end_ms":7050,"text":"wrong"}]'; }
  run subs_publish "${JOB}" "${review}" "${root}" clip
  [ "$status" -eq "${E_GENERAL}" ]
  [[ "$output" == *"does not match the review after reparsing"* ]]
  assert_root_entries "${root}"
}

@test "publish: a failed final rename leaves no output and no staging dir" {
  make_case
  local root="${CASE}/Output" review
  review="$(case_review review-valid.json)"
  mkdir -p "${root}"
  mv() { return 1; }
  run subs_publish "${JOB}" "${review}" "${root}" clip
  [ "$status" -eq "${E_GENERAL}" ]
  unset -f mv
  assert_root_entries "${root}"
}

@test "publish: the review file cannot choose where output goes" {
  make_case
  local root="${CASE}/Output" review
  review="$(case_review review-valid.json '.output_name = "../../evil" | .dir = "/tmp"')"
  mkdir -p "${root}"
  run subs_publish "${JOB}" "${review}" "${root}" clip
  [ "$status" -eq "${E_VALIDATION}" ]
  assert_root_entries "${root}"
  [ ! -e "${CASE}/evil" ]
}
