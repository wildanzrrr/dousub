#!/usr/bin/env bats
# Tests for the review hand-off in lib/review.sh

setup() {
  load '../helpers'
  load '../review_helpers'
  setup_env
  load_libs
  make_workspace
  WS="${DOUSUB_WORKSPACE}"
}

# ---------------------------------------------------------------------------
# request.json and help
# ---------------------------------------------------------------------------

@test "review_request_json echoes the job record per the contract" {
  local id
  id="$(make_pending_job "Clip 抽奖.MP4")"
  run --separate-stderr review_request_json "${WS}" "${id}"
  [ "$status" -eq 0 ]
  jq -e --slurpfile j "$(job_file "${WS}" "${id}")" '
    $j[0] as $j
    | . == {
        schema_version: 1, job_id: $j.job_id, media_name: "Clip 抽奖.MP4",
        video_file: "video.mp4", video_sha256: $j.input.sha256,
        draft_file: "draft.json", draft_sha256: $j.draft_sha256,
        source: "zh", target: "id", duration_ms: $j.media.duration_ms,
        instructions: "REVIEW.md"
      }
    and (keys_unsorted == ["schema_version", "job_id", "media_name", "video_file", "video_sha256",
                           "draft_file", "draft_sha256", "source", "target", "duration_ms", "instructions"])
  ' <<<"$output"
}

@test "review with no subcommand or --help prints help" {
  run dousub review
  [ "$status" -eq 0 ]
  [[ "$output" == *"next"*"evidence"*"prepare"*"submit"* ]]
  run dousub review --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: dousub review"* ]]
  run dousub review frobnicate
  [ "$status" -eq "${E_USAGE}" ]
}

# ---------------------------------------------------------------------------
# review next
# ---------------------------------------------------------------------------

@test "review next with nothing to review" {
  run --separate-stderr dousub --json review next
  [ "$status" -eq 0 ]
  [ "$(jq -c . <<<"$output")" = '{"job_id":null,"remaining":0}' ]
  run --separate-stderr dousub review next
  [ "$status" -eq 0 ]
  [ "$output" = "nothing to review" ]
}

@test "review next --json gives the oldest job with every in-place path" {
  local first second
  first="$(make_pending_job "first 第一.mp4")"
  sleep 1
  second="$(make_pending_job "second.mov")"
  run --separate-stderr dousub --json review next
  [ "$status" -eq 0 ]
  local rdir="${WS}/Review/${first}"
  jq -e --arg id "${first}" --arg ws "${WS}" --arg rdir "${rdir}" '
    .job_id == $id and .state == "PENDING_REVIEW" and .media_name == "first 第一.mp4"
    and .video_path == "\($ws)/Input/first 第一.mp4"
    and .draft_path == "\($rdir)/draft.json"
    and .request_path == "\($rdir)/request.json"
    and .request.job_id == $id and .request.video_file == "video.mp4"
    and .evidence_dir == null
    and .instructions_path == "\($ws)/Review/REVIEW.md"
    and .review_output_path == "\($rdir)/reviewed.json"
    and .submit_command == "dousub review submit \($id)"
    and .remaining == 2
  ' <<<"$output"
  # The folder has request.json and the draft, but no copy of the video.
  [ -f "${rdir}/request.json" ]
  cmp "${rdir}/draft.json" "$(job_dir "${WS}" "${first}")/draft.json"
  [ "$(jq -c . "${rdir}/request.json")" = "$(review_request_json "${WS}" "${first}" | jq -c .)" ]
  run find "${rdir}" -name 'video.*'
  [ -z "$output" ]
  # The job did not change state.
  [ "$(job_get "${WS}" "${first}" .state)" = PENDING_REVIEW ]
}

@test "review next skips PREPARED jobs that have an accepted review" {
  local id
  id="$(make_pending_job)"
  job_set_state "${WS}" "${id}" PREPARED
  run --separate-stderr dousub --json review next
  [ "$(jq -r .job_id <<<"$output")" = "${id}" ]
  [ "$(jq -r .state <<<"$output")" = PREPARED ]
  make_review_for "${id}" >"$(job_dir "${WS}" "${id}")/reviewed.json"
  run --separate-stderr dousub --json review next
  [ "$(jq -c . <<<"$output")" = '{"job_id":null,"remaining":0}' ]
}

@test "review next human output and local --json flag" {
  local id
  id="$(make_pending_job)"
  run --separate-stderr dousub review next
  [ "$status" -eq 0 ]
  [[ "$output" == *"Next job:     ${id} (PENDING_REVIEW) clip 抽奖.mp4"* ]]
  [[ "$output" == *"Then run:     dousub review submit ${id}"* ]]
  [[ "$output" == *"Remaining:    1"* ]]
  run --separate-stderr cmd_review_next --json
  [ "$status" -eq 0 ]
  [ "$(jq -r .job_id <<<"$output")" = "${id}" ]
  run cmd_review_next --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: dousub review next"* ]]
}
