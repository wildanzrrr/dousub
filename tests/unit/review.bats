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
