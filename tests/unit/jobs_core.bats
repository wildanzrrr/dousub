#!/usr/bin/env bats
# Tests for the job record primitives in lib/jobs.sh

setup() {
  load '../helpers'
  setup_env
  load_libs
  make_workspace
  WS="${DOUSUB_WORKSPACE}"
  ID="$(job_id_compute "$(sha256_string v)" zh id "$(sha256_string m)")"
}

new_job() {
  job_create "${WS}" "${ID}" '{"input":{"name":"a b 视频.mp4"}}'
}

@test "job_id_compute is 16 hex and depends on every input" {
  [[ "${ID}" =~ ^[a-f0-9]{16}$ ]]
  local other
  other="$(job_id_compute "$(sha256_string v)" zh en "$(sha256_string m)")"
  [ "${other}" != "${ID}" ]
  [ "$(job_id_compute "$(sha256_string v)" zh id "$(sha256_string m)")" = "${ID}" ]
}

@test "job_id_valid rejects traversal and wrong lengths" {
  job_id_valid "${ID}"
  run job_id_valid "../../etc"
  [ "$status" -ne 0 ]
  run job_id_valid "abc"
  [ "$status" -ne 0 ]
}

@test "job_create writes a QUEUED record with history" {
  new_job
  [ "$(job_get "${WS}" "${ID}" .state)" = QUEUED ]
  [ "$(job_get "${WS}" "${ID}" .job_id)" = "${ID}" ]
  [ "$(job_get "${WS}" "${ID}" '.history | length')" = 1 ]
  [ "$(job_get "${WS}" "${ID}" .input.name)" = "a b 视频.mp4" ]
}

@test "job_create refuses to overwrite an existing job" {
  new_job
  run new_job
  [ "$status" -eq "${E_STATE}" ]
}

@test "job_update applies a filter with args and bumps updated_at" {
  new_job
  job_update "${WS}" "${ID}" '.draft_sha256 = $d' --arg d abc
  [ "$(job_get "${WS}" "${ID}" .draft_sha256)" = abc ]
  [ -n "$(job_get "${WS}" "${ID}" .updated_at)" ]
}

@test "job_get prints false and 0 rather than empty" {
  new_job
  job_update "${WS}" "${ID}" '.flag = false | .n = 0'
  [ "$(job_get "${WS}" "${ID}" .flag)" = false ]
  [ "$(job_get "${WS}" "${ID}" .n)" = 0 ]
  [ -z "$(job_get "${WS}" "${ID}" .missing)" ]
}

@test "job_set_state follows the state machine and records errors" {
  new_job
  job_set_state "${WS}" "${ID}" TRANSCRIBING
  job_set_state "${WS}" "${ID}" FAILED "whisper failed" "exit 1" "dousub retry ${ID}"
  [ "$(job_get "${WS}" "${ID}" .error)" = "exit 1" ]
  [ "$(job_get "${WS}" "${ID}" .recovery)" = "dousub retry ${ID}" ]
  job_set_state "${WS}" "${ID}" QUEUED
  [ -z "$(job_get "${WS}" "${ID}" .error)" ]
  [ "$(job_get "${WS}" "${ID}" '.history | length')" = 4 ]
}

@test "job_set_state rejects illegal transitions with E_STATE" {
  new_job
  run job_set_state "${WS}" "${ID}" COMPLETED
  [ "$status" -eq "${E_STATE}" ]
  [ "$(job_get "${WS}" "${ID}" .state)" = QUEUED ]
}

@test "COMPLETED is terminal" {
  run job_transition_allowed COMPLETED PREPARED
  [ "$status" -ne 0 ]
  job_transition_allowed PREPARED COMPLETED
}

@test "job_resolve accepts a unique prefix and rejects unknown IDs" {
  new_job
  [ "$(job_resolve "${WS}" "${ID:0:6}")" = "${ID}" ]
  run job_resolve "${WS}" ffffffffffffffff
  [ "$status" -eq "${E_NOT_FOUND}" ]
  run job_resolve "${WS}" '../x'
  [ "$status" -eq "${E_USAGE}" ]
}

@test "job_list filters by state, oldest first" {
  new_job
  local id2
  id2="$(job_id_compute "$(sha256_string v2)" zh id "$(sha256_string m)")"
  job_create "${WS}" "${id2}" '{"created_at":"2099-01-01T00:00:00Z"}'
  job_set_state "${WS}" "${id2}" TRANSCRIBING
  run job_list "${WS}"
  [ "${lines[0]}" = "${ID}" ]
  [ "${lines[1]}" = "${id2}" ]
  run job_list "${WS}" TRANSCRIBING
  [ "$output" = "${id2}" ]
  run job_list "${WS}" COMPLETED
  [ -z "$output" ]
}

@test "concurrent job_update calls do not lose writes" {
  new_job
  job_update "${WS}" "${ID}" '.n = 0'
  for _ in 1 2 3 4 5 6 7 8; do
    job_update "${WS}" "${ID}" '.n += 1' &
  done
  wait
  [ "$(job_get "${WS}" "${ID}" .n)" = 8 ]
}
