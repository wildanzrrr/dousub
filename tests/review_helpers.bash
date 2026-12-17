# shellcheck shell=bash
# Helpers for review and finalize tests. Load after helpers.bash, setup_env,
# load_libs and make_workspace:
#   load '../helpers'; load '../review_helpers'
#
# Jobs are built directly with the record primitives in lib/jobs.sh, so these
# tests never need whisper (real or mock).
#
#   make_pending_job [NAME] [SECS] [CUES_JSON]   print the ID of a new PENDING_REVIEW job
#   make_review_for JOB_ID [JQ_FILTER]           print a valid reviewed.json for a job

# Default draft cues for a 3-second clip (times on the video timeline).
REVIEW_TEST_CUES='[
  {"start_ms": 200, "end_ms": 1200, "source_text": "大师，还记得我吗？", "target_text": ""},
  {"start_ms": 1400, "end_ms": 2300, "source_text": "你给我下毒了！", "target_text": ""},
  {"start_ms": 2400, "end_ms": 2900, "source_text": "这就是报应。", "target_text": ""}
]'

# Translations used by make_review_for, by cue position.
REVIEW_TEST_TARGETS='["Suhu, masih inget gue?", "Lo ngeracunin gue!", "Ini namanya karma."]'

# make_pending_job [NAME] [SECS] [CUES_JSON]: make a real video in Input/, a job
# record like tests/fixtures/contracts/job.json, a draft.json adapted from
# draft-valid.json, and move the job QUEUED -> TRANSCRIBING -> PENDING_REVIEW.
# Prints the job ID.
make_pending_job() {
  local name="${1:-clip 抽奖.mp4}" secs="${2:-3}" cues="${3:-${REVIEW_TEST_CUES}}"
  local ws="${DOUSUB_WORKSPACE:?make_workspace first}"
  local video="${ws}/Input/${name}"
  make_video "${video}" "${secs}" >&2
  local vsha size dur model_sha id stem
  vsha="$(sha256_file "${video}")"
  size="$(stat -c %s "${video}")"
  dur="$(media_probe "${video}" | jq .duration_ms)"
  model_sha="$(sha256_string "mock model")"
  id="$(job_id_compute "${vsha}" zh id "${model_sha}")"
  stem="$(safe_stem "${name}")"
  job_create "${ws}" "${id}" "$(jq -n \
    --arg path "${video}" --arg name "${name}" --arg stem "${stem}" --arg sha "${vsha}" \
    --argjson size "${size}" --argjson dur "${dur}" --arg model_sha "${model_sha}" '{
      state: "QUEUED",
      input: {path: $path, name: $name, stem: $stem, sha256: $sha, size_bytes: $size},
      media: {duration_ms: $dur, audio_stream_index: 1, audio_start_ms: 0, video_start_ms: 0, offset_ms: 0},
      settings: {source: "zh", target: "id", model: "/models/ggml-mock.bin", model_sha256: $model_sha,
                 engine_version: "1.8.2"},
      output_name: $stem,
      attempts: 1,
      stage: "transcribe"
    }')"
  job_set_state "${ws}" "${id}" TRANSCRIBING
  local draft
  draft="$(job_dir "${ws}" "${id}")/draft.json"
  jq --arg id "${id}" --arg sha "${vsha}" --arg name "${name}" --argjson dur "${dur}" \
    --arg model_sha "${model_sha}" --argjson cues "${cues}" '
    .job_id = $id | .video_sha256 = $sha | .media_name = $name | .duration_ms = $dur
    | .engine.model_sha256 = $model_sha
    | .flags.empty_result = ($cues | length == 0)
    | .cues = $cues
  ' "$(fixture contracts/draft-valid.json)" >"${draft}"
  job_update "${ws}" "${id}" '.draft_sha256 = $d | .stage = "normalize"' --arg d "$(sha256_file "${draft}")"
  job_set_state "${ws}" "${id}" PENDING_REVIEW "draft ready"
  printf '%s\n' "${id}"
}

# make_review_for JOB_ID [JQ_FILTER]: print a reviewed.json that passes
# validation for the job (echoes job.json, translates the draft cues), then
# apply JQ_FILTER to it.
make_review_for() {
  local id="$1" filter="${2:-.}" ws="${DOUSUB_WORKSPACE:?make_workspace first}"
  local dir
  dir="$(job_dir "${ws}" "${id}")"
  jq -n --slurpfile job "${dir}/job.json" --slurpfile draft "${dir}/draft.json" \
    --argjson targets "${REVIEW_TEST_TARGETS}" '
    $job[0] as $j
    | ($draft[0].cues) as $cues
    | {
        schema_version: 1,
        job_id: $j.job_id,
        video_sha256: $j.input.sha256,
        draft_sha256: $j.draft_sha256,
        source: $j.settings.source,
        target: $j.settings.target,
        duration_ms: $j.media.duration_ms,
        review: ({audio_checked: true, frames_checked: true, timing_checked: true,
                  reviewer: "bats", unresolved: []}
                 + (if ($cues | length) == 0 then {no_dialogue: true} else {} end)),
        cues: [range(0; $cues | length) as $i
               | $cues[$i] | .target_text = ($targets[$i] // "Baris \($i + 1)")]
      }' | jq "${filter}"
}
