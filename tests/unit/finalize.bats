#!/usr/bin/env bats
# Tests for `dousub finalize` in lib/review.sh

setup() {
  load '../helpers'
  load '../review_helpers'
  setup_env
  load_libs
  make_workspace
  WS="${DOUSUB_WORKSPACE}"
}

# submitted_job [NAME] [SECS]: a job with an accepted review. Prints its ID.
submitted_job() {
  local id
  id="$(make_pending_job "$@")"
  make_review_for "${id}" >"${BATS_TEST_TMPDIR}/${id}.json"
  dousub -q review submit "${id}" "${BATS_TEST_TMPDIR}/${id}.json" >/dev/null
  printf '%s\n' "${id}"
}

@test "finalize publishes one job with the expected file names" {
  local id out
  id="$(submitted_job)"
  run --separate-stderr dousub --json finalize "${id}"
  [ "$status" -eq 0 ]
  out="${WS}/Output/clip 抽奖"
  jq -e --arg id "${id}" --arg out "${out}" '
    .completed == 1 and .failed == 0 and (.jobs | length) == 1
    and .jobs[0].job_id == $id and .jobs[0].ok and .jobs[0].state == "COMPLETED"
    and .jobs[0].dir == $out
    and .jobs[0].files == ["clip 抽奖.zh-CN.srt", "clip 抽奖.id.srt", "clip 抽奖.bilingual.srt", "review.json"]
  ' <<<"$output"
  run ls -A "${out}"
  [ "$output" = "$(printf '%s\n' "clip 抽奖.bilingual.srt" "clip 抽奖.id.srt" "clip 抽奖.zh-CN.srt" review.json)" ]
  [ "$(job_get "${WS}" "${id}" .state)" = COMPLETED ]
  [ "$(job_get "${WS}" "${id}" .stage)" = finalize ]
  jq -e --arg out "${out}" '.published.dir == $out and (.published.files | length) == 4
    and (.published.at | test("Z$"))' "$(job_file "${WS}" "${id}")"
  [ "$(jq -r .review_sha256 "${out}/review.json")" = "$(job_get "${WS}" "${id}" .review_sha256)" ]
  [ "$(jq -r .job_id "${out}/review.json")" = "${id}" ]
  [ "$(jq .cue_count "${out}/review.json")" -eq 3 ]
  [ "$(sed -n 3p "${out}/clip 抽奖.id.srt")" = "Suhu, masih inget gue?" ]
  [ "$(sed -n 3p "${out}/clip 抽奖.zh-CN.srt")" = "大师，还记得我吗？" ]
}

@test "finalize puts Indonesian above Chinese in the bilingual file" {
  local id
  id="$(submitted_job)"
  dousub -q finalize "${id}" >/dev/null
  local bi="${WS}/Output/clip 抽奖/clip 抽奖.bilingual.srt"
  [ "$(sed -n 1,5p "${bi}")" = "$(printf '%s\n' 1 "00:00:00,200 --> 00:00:01,200" "Suhu, masih inget gue?" "大师，还记得我吗？" "")" ]
  [ "$(sed -n 8,9p "${bi}")" = "$(printf '%s\n' "Lo ngeracunin gue!" "你给我下毒了！")" ]
}

@test "finalize human output and a second finalize of a COMPLETED job is refused" {
  local id
  id="$(submitted_job)"
  run --separate-stderr dousub finalize "${id}"
  [ "$status" -eq 0 ]
  [[ "$output" == "completed  ${id}  ${WS}/Output/clip 抽奖"* ]]
  [[ "$output" == *"finalize: 1 completed, 0 failed" ]]
  local before
  before="$(cat "${WS}/Output/clip 抽奖/review.json")"
  run --separate-stderr dousub finalize "${id}"
  [ "$status" -eq "${E_STATE}" ]
  [[ "$output" == *"already COMPLETED"* ]]
  [ "$(cat "${WS}/Output/clip 抽奖/review.json")" = "${before}" ]
  [ "$(job_get "${WS}" "${id}" .state)" = COMPLETED ]
}

@test "finalize never overwrites existing output" {
  local id
  id="$(submitted_job)"
  mkdir -p "${WS}/Output/clip 抽奖"
  printf 'keep me\n' >"${WS}/Output/clip 抽奖/old.srt"
  run --separate-stderr dousub --json finalize "${id}"
  [ "$status" -eq "${E_VALIDATION}" ]
  jq -e '.completed == 0 and .failed == 1 and .jobs[0].state == "NEEDS_ATTENTION"
    and (.jobs[0].error | test("output already exists"))
    and (.jobs[0].recovery | test("move Output/clip 抽奖 aside"))' <<<"$output"
  [ "$(ls -A "${WS}/Output/clip 抽奖")" = old.srt ]
  [ "$(cat "${WS}/Output/clip 抽奖/old.srt")" = "keep me" ]
  [ "$(ls -A "${WS}/Output")" = "clip 抽奖" ]
  # Once the old output is moved aside, the same job can be finalized.
  mv "${WS}/Output/clip 抽奖" "${WS}/old"
  run --separate-stderr dousub finalize "${id}"
  [ "$status" -eq 0 ]
  [ "$(job_get "${WS}" "${id}" .state)" = COMPLETED ]
  [ -z "$(job_get "${WS}" "${id}" .error)" ]
}

@test "finalize --ready continues past a bad job and exits nonzero" {
  local good bad imported waiting
  good="$(submitted_job "good.mp4" 3)"
  sleep 1
  bad="$(make_pending_job "bad.mp4" 4)"
  dousub -q review prepare "${bad}" >/dev/null
  make_review_for "${bad}" '.review.unresolved = [{"at_ms": 1400, "reason": "cannot hear the second line"}]' \
    >"${WS}/Review/${bad}/reviewed.json"
  sleep 1
  imported="$(make_pending_job "imported 导入.mp4" 5)"
  dousub -q review prepare "${imported}" >/dev/null
  make_review_for "${imported}" >"${WS}/Review/${imported}/reviewed.json"
  waiting="$(make_pending_job "waiting.mp4" 6)"

  run --separate-stderr dousub --json finalize --ready
  [ "$status" -eq "${E_VALIDATION}" ]
  jq -e --arg good "${good}" --arg bad "${bad}" --arg imp "${imported}" '
    .completed == 2 and .failed == 1
    and ([.jobs[].job_id] == [$good, $bad, $imp])
    and .jobs[1].ok == false and .jobs[1].state == "NEEDS_ATTENTION"
    and (.jobs[1].error | test("unresolved: at 1400 ms: cannot hear the second line"))
    and .jobs[2].ok and .jobs[2].state == "COMPLETED"
  ' <<<"$output"
  [ "$(job_get "${WS}" "${good}" .state)" = COMPLETED ]
  [ "$(job_get "${WS}" "${bad}" .state)" = NEEDS_ATTENTION ]
  [ "$(job_get "${WS}" "${imported}" .state)" = COMPLETED ]
  [ "$(job_get "${WS}" "${waiting}" .state)" = PENDING_REVIEW ]
  [ -d "${WS}/Output/good" ] && [ -d "${WS}/Output/imported 导入" ]
  [ ! -e "${WS}/Output/bad" ] && [ ! -e "${WS}/Output/waiting" ]
  # The imported review was stored in the job directory through submit.
  cmp "$(job_dir "${WS}" "${imported}")/reviewed.json" "${WS}/Review/${imported}/reviewed.json"
  [ "$(job_get "${WS}" "${imported}" .review_sha256)" = "$(sha256_file "${WS}/Review/${imported}/reviewed.json")" ]
  [ -f "${WS}/Output/imported 导入/imported 导入.id.srt" ]

  # Only the bad job is left, and it is not PREPARED, so nothing is ready.
  run --separate-stderr dousub finalize --ready
  [ "$status" -eq 0 ]
  [ "$output" = "nothing ready to finalize" ]
}

@test "finalize --ready with nothing ready exits 0" {
  run --separate-stderr dousub --json finalize --ready
  [ "$status" -eq 0 ]
  [ "$(jq -c . <<<"$output")" = '{"completed":0,"failed":0,"jobs":[]}' ]
  make_pending_job >/dev/null
  run --separate-stderr dousub finalize --ready
  [ "$status" -eq 0 ]
  [ "$output" = "nothing ready to finalize" ]
}

@test "finalize --ready imports a review for a job still in PENDING_REVIEW" {
  local id
  id="$(make_pending_job)"
  [ "$(job_get "${WS}" "${id}" .state)" = PENDING_REVIEW ]
  mkdir -p "${WS}/Review/${id}"
  make_review_for "${id}" >"${WS}/Review/${id}/reviewed.json"
  run --separate-stderr dousub --json finalize --ready
  [ "$status" -eq 0 ]
  [ "$(jq -r .completed <<<"$output")" = 1 ]
  [ "$(job_get "${WS}" "${id}" .state)" = COMPLETED ]
}

@test "finalize JOB_ID imports Review/<id>/reviewed.json" {
  local id
  id="$(make_pending_job)"
  mkdir -p "${WS}/Review/${id}"
  make_review_for "${id}" >"${WS}/Review/${id}/reviewed.json"
  run --separate-stderr dousub --json finalize "${id}"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.jobs[0].state' <<<"$output")" = COMPLETED ]
  [ -f "$(job_dir "${WS}" "${id}")/reviewed.json" ]
}

@test "finalize marks NEEDS_ATTENTION when the input video changed" {
  local id
  id="$(submitted_job)"
  printf 'x' >>"${WS}/Input/clip 抽奖.mp4"
  run --separate-stderr dousub --json finalize "${id}"
  [ "$status" -eq "${E_VALIDATION}" ]
  [[ "$(jq -r '.jobs[0].error' <<<"$output")" == *"input video changed since transcription"* ]]
  [ "$(job_get "${WS}" "${id}" .state)" = NEEDS_ATTENTION ]
  [ ! -e "${WS}/Output/clip 抽奖" ]
}

@test "finalize detects an accepted review edited after submission" {
  local id accepted
  id="$(submitted_job)"
  accepted="$(job_dir "${WS}" "${id}")/reviewed.json"
  jq '.cues[0].target_text = "diubah"' "${accepted}" >"${accepted}.new"
  mv "${accepted}.new" "${accepted}"
  run --separate-stderr dousub finalize "${id}"
  [ "$status" -eq "${E_VALIDATION}" ]
  [[ "$output" == *"accepted review changed since it was submitted"* ]]
  [ "$(job_get "${WS}" "${id}" .state)" = NEEDS_ATTENTION ]
  [ ! -e "${WS}/Output/clip 抽奖" ]
}

@test "finalize without a review, with bad usage and while locked" {
  local id
  id="$(make_pending_job)"
  run --separate-stderr dousub finalize "${id}"
  [ "$status" -eq "${E_NOT_FOUND}" ]
  [ "$(job_get "${WS}" "${id}" .state)" = PENDING_REVIEW ]
  run dousub finalize
  [ "$status" -eq "${E_USAGE}" ]
  run dousub finalize "${id}" --ready
  [ "$status" -eq "${E_USAGE}" ]
  run dousub finalize --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: dousub finalize"* ]]

  make_review_for "${id}" >"${BATS_TEST_TMPDIR}/r.json"
  dousub -q review submit "${id}" "${BATS_TEST_TMPDIR}/r.json" >/dev/null
  exec {fd}>>"$(job_lock_path "${WS}" "${id}")"
  flock -n "${fd}"
  run --separate-stderr dousub finalize "${id}"
  exec {fd}>&-
  [ "$status" -eq "${E_LOCKED}" ]
  [ "$(job_get "${WS}" "${id}" .state)" = PREPARED ]
}

@test "finalize publishes a reviewed no-dialogue clip" {
  local id
  id="$(make_pending_job "quiet.mp4" 3 '[]')"
  make_review_for "${id}" >"${BATS_TEST_TMPDIR}/r.json"
  dousub -q review submit "${id}" "${BATS_TEST_TMPDIR}/r.json" >/dev/null
  run --separate-stderr dousub finalize "${id}"
  [ "$status" -eq 0 ]
  [ -f "${WS}/Output/quiet/quiet.id.srt" ] && [ ! -s "${WS}/Output/quiet/quiet.id.srt" ]
  [ "$(jq .cue_count "${WS}/Output/quiet/review.json")" -eq 0 ]
}

# assert_one_json: $output is exactly one JSON document.
assert_one_json() {
  [ -n "$output" ]
  [ "$(jq -s length <<<"$output")" -eq 1 ]
}

@test "every --json output of the review flow is pure JSON on stdout" {
  local id
  id="$(make_pending_job)"
  run --separate-stderr dousub --json review next
  [ "$status" -eq 0 ] && assert_one_json
  run --separate-stderr dousub --json review evidence "${id}"
  [ "$status" -eq 0 ] && assert_one_json
  run --separate-stderr dousub --json review prepare "${id}"
  [ "$status" -eq 0 ] && assert_one_json
  run --separate-stderr dousub --json review prepare --pending
  [ "$status" -eq 0 ] && assert_one_json
  make_review_for "${id}" '.review.timing_checked = false' >"${WS}/Review/${id}/reviewed.json"
  run --separate-stderr dousub --json validate "${id}"
  [ "$status" -eq "${E_VALIDATION}" ] && assert_one_json
  run --separate-stderr dousub --json review submit "${id}"
  [ "$status" -eq "${E_VALIDATION}" ] && assert_one_json
  make_review_for "${id}" >"${WS}/Review/${id}/reviewed.json"
  run --separate-stderr dousub --json review submit "${id}"
  [ "$status" -eq 0 ] && assert_one_json
  [ -n "$stderr" ]
  run --separate-stderr dousub --json finalize --ready
  [ "$status" -eq 0 ] && assert_one_json
  run --separate-stderr dousub --json finalize "${id}"
  [ "$status" -eq "${E_STATE}" ] && assert_one_json
  run --separate-stderr dousub --json review next
  [ "$status" -eq 0 ] && assert_one_json
}
