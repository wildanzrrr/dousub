#!/usr/bin/env bats
# Tests for `dousub status` (lib/jobs.sh).

setup() {
  load '../helpers'
  load 'jobs_common'
  jobs_setup
}

# two_jobs: one PENDING_REVIEW job (GOOD) and one FAILED job (BAD).
two_jobs() {
  make_video "${IN}/good 好.mp4" 2
  make_video "${IN}/mute.mp4" 2 0 noaudio
  dousub -q batch "${IN}" >/dev/null 2>&1 || true
  GOOD="$(job_for "good 好.mp4")"
  BAD="$(job_for mute.mp4)"
}

@test "status: an empty workspace" {
  run --separate-stderr dousub status
  [ "$status" -eq 0 ]
  [[ "$output" == "No jobs in ${WS}." ]]
  run --separate-stderr dousub --json status
  [ "$status" -eq 0 ]
  [ "$(jq -r .workspace <<<"$output")" = "${WS}" ]
  [ "$(jq -c '.jobs' <<<"$output")" = "[]" ]
  [ "$(jq -c '.counts | [keys[], (add)]' <<<"$output")" = '["COMPLETED","FAILED","NEEDS_ATTENTION","PENDING_REVIEW","PREPARED","QUEUED","TRANSCRIBING",0]' ]
}

@test "status --json follows the contract" {
  two_jobs
  run --separate-stderr dousub --json status
  [ "$status" -eq 0 ]
  [ "$(jq -r 'keys | join(",")' <<<"$output")" = "counts,jobs,workspace" ]
  [ "$(jq -c '.counts | {PENDING_REVIEW, FAILED, QUEUED, COMPLETED}' <<<"$output")" = '{"PENDING_REVIEW":1,"FAILED":1,"QUEUED":0,"COMPLETED":0}' ]
  [ "$(jq '.jobs | length' <<<"$output")" = 2 ]
  [ "$(jq -r '.jobs[0] | keys | join(",")' <<<"$output")" = "error,has_review,interrupted,job_id,media_name,output_name,recovery,state,updated_at" ]
  local good bad
  good="$(jq -c --arg id "${GOOD}" '.jobs[] | select(.job_id == $id)' <<<"$output")"
  bad="$(jq -c --arg id "${BAD}" '.jobs[] | select(.job_id == $id)' <<<"$output")"
  [ "$(jq -c '[.state, .media_name, .output_name, .error, .recovery, .has_review, .interrupted]' <<<"${good}")" = '["PENDING_REVIEW","good 好.mp4","good 好",null,null,false,false]' ]
  [ "$(jq -r .state <<<"${bad}")" = FAILED ]
  [[ "$(jq -r .error <<<"${bad}")" == *"no audio stream"* ]]
  [ "$(jq -r '.recovery | type' <<<"${bad}")" = string ]
}

@test "status --state filters the list but not the counts" {
  two_jobs
  run --separate-stderr dousub --json status --state failed
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.jobs[].job_id] | join(",")' <<<"$output")" = "${BAD}" ]
  [ "$(jq '.counts.PENDING_REVIEW' <<<"$output")" = 1 ]
  run dousub status --state BOGUS
  [ "$status" -eq "${E_USAGE}" ]
}

@test "status: has_review looks in the job folder and in Review/" {
  two_jobs
  run dousub --json status
  [ "$(jq '[.jobs[].has_review] | any' <<<"$output")" = false ]
  mkdir -p "${WS}/Review/${GOOD}"
  printf '{}' >"${WS}/Review/${GOOD}/reviewed.json"
  run dousub --json status
  [ "$(jq -r --arg id "${GOOD}" '.jobs[] | select(.job_id == $id) | .has_review' <<<"$output")" = true ]
  [ "$(jq -r --arg id "${BAD}" '.jobs[] | select(.job_id == $id) | .has_review' <<<"$output")" = false ]
  printf '{}' >"$(jdir "${BAD}")/reviewed.json"
  run dousub --json status
  [ "$(jq -r --arg id "${BAD}" '.jobs[] | select(.job_id == $id) | .has_review' <<<"$output")" = true ]
}

@test "status table shows short IDs, errors and next steps" {
  two_jobs
  run --separate-stderr dousub status
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "ID "*"STATE"*"UPDATED"*"NAME" ]]
  [[ "$output" == *"${GOOD:0:8}  PENDING_REVIEW "*"good 好.mp4"* ]]
  [[ "$output" == *"${BAD:0:8}  FAILED "*"mute.mp4"* ]]
  [[ "$output" == *"error: no audio stream in mute.mp4"* ]]
  [[ "$output" == *"next: "* ]]
  [ "${lines[-1]}" = "2 jobs: 1 PENDING_REVIEW, 1 FAILED" ]
  [[ "$output" != *"${GOOD}"* ]]
}

@test "status marks an interrupted job" {
  two_jobs
  job_update "${WS}" "${GOOD}" '.state = "TRANSCRIBING"'
  run dousub --json status
  [ "$(jq -r --arg id "${GOOD}" '.jobs[] | select(.job_id == $id) | .interrupted' <<<"$output")" = true ]
  run dousub status
  [[ "$output" == *"interrupted: run dousub retry ${GOOD:0:8}"* ]]
  run dousub status "${GOOD}"
  [[ "$output" == *"State:     TRANSCRIBING (interrupted)"* ]]
}

@test "status JOB_ID: summary, full record with --json, prefix and errors" {
  two_jobs
  run --separate-stderr dousub status "${BAD:0:5}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Job:       ${BAD}"* ]]
  [[ "$output" == *"State:     FAILED"* ]]
  [[ "$output" == *"Media:     mute.mp4"* ]]
  [[ "$output" == *"Error:     no audio stream in mute.mp4"* ]]
  [[ "$output" == *"Next:      "* ]]
  run --separate-stderr dousub --json status "${GOOD}"
  [ "$status" -eq 0 ]
  [ "$(jq -S . <<<"$output")" = "$(jq -S . "$(jdir "${GOOD}")/job.json")" ]
  run dousub status ffffffffffffffff
  [ "$status" -eq "${E_NOT_FOUND}" ]
  run dousub status "${GOOD}" "${BAD}"
  [ "$status" -eq "${E_USAGE}" ]
}

@test "status: help, and outside a workspace" {
  run dousub status --help
  [ "$status" -eq 0 ]
  [[ "$output" == "Usage: dousub status"* ]]
  unset DOUSUB_WORKSPACE
  cd "${BATS_TEST_TMPDIR}"
  run dousub status
  [ "$status" -eq "${E_NOT_FOUND}" ]
}
