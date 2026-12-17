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

# ---------------------------------------------------------------------------
# review evidence
# ---------------------------------------------------------------------------

# assert_jpeg FILE: the file decodes as a JPEG image.
assert_jpeg() {
  [ "$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 "$1")" = mjpeg ]
}

@test "review_contact_plan caps the tile count for long videos" {
  [ "$(review_contact_plan 3000 1)" = '{"rate":"1","tiles":3,"cols":3,"rows":1}' ]
  [ "$(review_contact_plan 20000 1)" = '{"rate":"1","tiles":20,"cols":6,"rows":4}' ]
  [ "$(review_contact_plan 600000 1)" = '{"rate":"60/600","tiles":60,"cols":6,"rows":10}' ]
  [ "$(review_contact_plan 10000 0.5 | jq -c '[.rate, .tiles]')" = '["0.5",5]' ]
  [ "$(review_contact_plan 3000 bogus | jq -r .rate)" = 1 ]
}

@test "review evidence writes frames, audio, a contact sheet and index.json" {
  local id
  id="$(make_pending_job)"
  run --separate-stderr dousub review evidence "${id}"
  [ "$status" -eq 0 ]
  local ev
  ev="$(job_dir "${WS}" "${id}")/evidence"
  [ "$output" = "${ev}" ]
  local n
  for n in 001 002 003; do
    assert_jpeg "${ev}/cue-${n}.jpg"
    [ "$(ffprobe -v error -show_entries stream=sample_rate,channels -of csv=p=0 "${ev}/cue-${n}.wav")" = "16000,1" ]
  done
  assert_jpeg "${ev}/contact.jpg"
  # Three seconds at one frame per second: three 240x180 tiles in one row.
  [ "$(ffprobe -v error -show_entries stream=width,height -of csv=p=0 "${ev}/contact.jpg")" = "720,180" ]
  [ ! -e "${ev}/cue-004.jpg" ]
  # Cue 1 is 200-1200 ms: the snippet spans 0-1500 ms (start clamped at 0).
  local secs
  secs="$(ffprobe -v error -show_entries format=duration -of csv=p=0 "${ev}/cue-001.wav")"
  awk -v d="${secs}" 'BEGIN { exit !(d > 1.4 && d < 1.6) }'
  # Cue 3 is 2400-2900 ms in a 3000 ms video: 2100-3000 ms (end clamped).
  secs="$(ffprobe -v error -show_entries format=duration -of csv=p=0 "${ev}/cue-003.wav")"
  awk -v d="${secs}" 'BEGIN { exit !(d > 0.8 && d < 1.0) }'
  jq -e --arg id "${id}" '
    .job_id == $id and .contact_sheet == "contact.jpg" and (.cues | length) == 3
    and .cues[0] == {n: 1, start_ms: 200, end_ms: 1200, source_text: "大师，还记得我吗？",
                     frame: "cue-001.jpg", audio: "cue-001.wav",
                     asr_text: "大师，还记得我吗？ 你给我下毒了！"}
    and ([.cues[].n] == [1, 2, 3])
  ' "${ev}/index.json"
  [ "$(job_get "${WS}" "${id}" .state)" = PREPARED ]
  # Nothing is left behind in the job directory.
  run find "$(job_dir "${WS}" "${id}")" -maxdepth 1 -name '.evidence*'
  [ -z "$output" ]
}

@test "review evidence re-transcribes each cue snippet without a prompt" {
  local id log="${BATS_TEST_TMPDIR}/whisper.log"
  id="$(make_pending_job)"
  DOUSUB_MOCK_WHISPER_LOG="${log}" run --separate-stderr dousub review evidence "${id}"
  [ "$status" -eq 0 ]
  [ "$(grep -c -- '-ojf' "${log}")" = 3 ]
  run grep -c -- '--prompt' "${log}"
  [ "$output" = 0 ]
  # No re-transcription leftovers in the evidence dir.
  run find "$(job_dir "${WS}" "${id}")/evidence" -name '*.asr*'
  [ -z "$output" ]
}

@test "review evidence with evidence_asr false leaves asr_text null" {
  local id
  id="$(make_pending_job)"
  echo '{"evidence_asr": false}' >"${WS}/.dousub/settings.json"
  DOUSUB_MOCK_WHISPER_FAIL=1 run --separate-stderr dousub review evidence "${id}"
  [ "$status" -eq 0 ]
  jq -e '[.cues[].asr_text] == [null, null, null]' "$(job_dir "${WS}" "${id}")/evidence/index.json"
}

@test "a failing re-transcription leaves an empty asr_text but keeps the evidence" {
  local id
  id="$(make_pending_job)"
  DOUSUB_MOCK_WHISPER_FAIL=1 run --separate-stderr dousub review evidence "${id}"
  [ "$status" -eq 0 ]
  jq -e '[.cues[].asr_text] == ["", "", ""] and [.cues[].audio] == ["cue-001.wav", "cue-002.wav", "cue-003.wav"]' \
    "$(job_dir "${WS}" "${id}")/evidence/index.json"
}

@test "review evidence frames are at most 720 px on the long side" {
  local id ev
  id="$(make_pending_job)"
  ffmpeg -nostdin -v error -y -f lavfi -i "testsrc=size=1080x1920:rate=10:duration=3" \
    -f lavfi -i "sine=frequency=440:sample_rate=16000:duration=3" -map 0:v -map 1:a \
    -c:v libx264 -preset ultrafast -pix_fmt yuv420p -c:a aac -shortest "${WS}/tall.mp4"
  job_update "${WS}" "${id}" '.input.path = $p | .input.sha256 = $s' \
    --arg p "${WS}/tall.mp4" --arg s "$(sha256_file "${WS}/tall.mp4")"
  dousub -q review evidence "${id}" >/dev/null
  ev="$(job_dir "${WS}" "${id}")/evidence"
  [ "$(ffprobe -v error -show_entries stream=width,height -of csv=p=0 "${ev}/cue-001.jpg")" = "405,720" ]
}

@test "review evidence is idempotent unless --force" {
  local id ev before
  id="$(make_pending_job)"
  dousub -q review evidence "${id}" >/dev/null
  ev="$(job_dir "${WS}" "${id}")/evidence"
  before="$(stat -c %i:%Y "${ev}/index.json")"
  touch -d '2020-01-01' "${ev}/cue-001.jpg"
  run --separate-stderr dousub review evidence "${id}"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"already extracted"* ]]
  [ "$(stat -c %i:%Y "${ev}/index.json")" = "${before}" ]
  [ "$(stat -c %Y "${ev}/cue-001.jpg")" = "$(date -d '2020-01-01' +%s)" ]
  run --separate-stderr dousub review evidence "${id}" --force
  [ "$status" -eq 0 ]
  [ "$(stat -c %Y "${ev}/cue-001.jpg")" != "$(date -d '2020-01-01' +%s)" ]
  assert_jpeg "${ev}/cue-001.jpg"
  [ "$(job_get "${WS}" "${id}" .state)" = PREPARED ]
}

@test "review evidence for a draft with zero cues writes only the contact sheet" {
  local id ev
  id="$(make_pending_job "quiet.mp4" 3 '[]')"
  run --separate-stderr dousub --json review evidence "${id}"
  [ "$status" -eq 0 ]
  ev="$(job_dir "${WS}" "${id}")/evidence"
  jq -e --arg ev "${ev}" '.evidence_dir == $ev and .state == "PREPARED"
    and .index.cues == [] and .index.contact_sheet == "contact.jpg"' <<<"$output"
  assert_jpeg "${ev}/contact.jpg"
  run find "${ev}" -name 'cue-*'
  [ -z "$output" ]
}

@test "review evidence --json is pure JSON and review next reports the dir" {
  local id
  id="$(make_pending_job)"
  run --separate-stderr dousub --json review evidence "${id}"
  [ "$status" -eq 0 ]
  jq -e --arg id "${id}" '.job_id == $id and (.index.cues | length) == 3
    and (.index_path | endswith("/evidence/index.json"))' <<<"$output"
  run --separate-stderr dousub --json review next
  [ "$(jq -r .evidence_dir <<<"$output")" = "$(job_dir "${WS}" "${id}")/evidence" ]
}

@test "review evidence refuses a changed video, a busy job and a job without a draft" {
  local id
  id="$(make_pending_job)"
  printf 'x' >>"${WS}/Input/clip 抽奖.mp4"
  run --separate-stderr dousub review evidence "${id}"
  [ "$status" -eq "${E_INPUT}" ]
  [ ! -e "$(job_dir "${WS}" "${id}")/evidence" ]
  [ "$(job_get "${WS}" "${id}" .state)" = PENDING_REVIEW ]

  exec {fd}>>"$(job_lock_path "${WS}" "${id}")"
  flock -n "${fd}"
  run --separate-stderr dousub review evidence "${id}"
  exec {fd}>&-
  [ "$status" -eq "${E_LOCKED}" ]

  job_create "${WS}" 0123456789abcdef '{"input":{"name":"q.mp4"}}'
  run --separate-stderr dousub review evidence 0123456789abcdef
  [ "$status" -eq "${E_STATE}" ]
  run dousub review evidence
  [ "$status" -eq "${E_USAGE}" ]
}

# ---------------------------------------------------------------------------
# review prepare
# ---------------------------------------------------------------------------

@test "review prepare builds a portable folder with a verified video copy" {
  local id rdir
  id="$(make_pending_job "Clip 抽奖.MOV")"
  run --separate-stderr dousub review prepare "${id}"
  [ "$status" -eq 0 ]
  rdir="${WS}/Review/${id}"
  [ "$output" = "${rdir}" ]
  [ -f "${rdir}/video.mov" ] && [ ! -L "${rdir}/video.mov" ]
  cmp "${rdir}/video.mov" "${WS}/Input/Clip 抽奖.MOV"
  [ "$(sha256_file "${rdir}/video.mov")" = "$(job_get "${WS}" "${id}" .input.sha256)" ]
  cmp "${rdir}/draft.json" "$(job_dir "${WS}" "${id}")/draft.json"
  [ "$(jq -r .video_file "${rdir}/request.json")" = video.mov ]
  cmp "${WS}/Review/REVIEW.md" "${DOUSUB_ROOT}/assets/REVIEW.md"
  run find "${WS}/Review" -type l
  [ -z "$output" ]
  run find "${rdir}" -name '.*'
  [ -z "$output" ]
  [ "$(job_get "${WS}" "${id}" .state)" = PREPARED ]
}

@test "review prepare is idempotent and never touches reviewed.json" {
  local id rdir inode
  id="$(make_pending_job)"
  dousub -q review prepare "${id}" >/dev/null
  rdir="${WS}/Review/${id}"
  inode="$(stat -c %i "${rdir}/video.mp4")"
  printf '{"mine": true}\n' >"${rdir}/reviewed.json"
  run --separate-stderr dousub review prepare "${id}"
  [ "$status" -eq 0 ]
  [ "$(stat -c %i "${rdir}/video.mp4")" = "${inode}" ]
  [ "$(cat "${rdir}/reviewed.json")" = '{"mine": true}' ]
  [ "$(job_get "${WS}" "${id}" .state)" = PREPARED ]
  # A damaged copy is replaced by a verified one.
  printf 'junk' >"${rdir}/video.mp4"
  dousub -q review prepare "${id}" >/dev/null
  cmp "${rdir}/video.mp4" "${WS}/Input/clip 抽奖.mp4"
}

@test "review prepare deletes a corrupted copy and fails" {
  local id
  id="$(make_pending_job)"
  _review_copy_file() { printf 'corrupted\n' >"$2"; }
  run --separate-stderr cmd_review_prepare "${id}"
  [ "$status" -eq "${E_INPUT}" ]
  [[ "$stderr" == *"copied video does not match the job record"* ]]
  run find "${WS}/Review/${id}" -name '*video*'
  [ -z "$output" ]
  [ "$(job_get "${WS}" "${id}" .state)" = PENDING_REVIEW ]
}

@test "review prepare fails when the input changed since transcription" {
  local id
  id="$(make_pending_job)"
  printf 'x' >>"${WS}/Input/clip 抽奖.mp4"
  run --separate-stderr dousub review prepare "${id}"
  [ "$status" -eq "${E_INPUT}" ]
  [ ! -e "${WS}/Review/${id}/video.mp4" ]
}

@test "review prepare --pending prepares every pending job and reports failures" {
  local a b c
  a="$(make_pending_job "a.mp4")"
  b="$(make_pending_job "b 视频.mkv")"
  c="$(make_pending_job "c.webm")"
  rm -f "${WS}/Input/c.webm"
  run --separate-stderr dousub --json review prepare --pending
  [ "$status" -eq "${E_GENERAL}" ]
  jq -e --arg a "${a}" --arg b "${b}" --arg c "${c}" '
    .prepared == 2 and .failed == 1
    and ([.jobs[] | select(.ok) | .job_id] | sort) == ([$a, $b] | sort)
    and ([.jobs[] | select(.ok | not) | .job_id] == [$c])
    and ([.jobs[] | select(.ok | not) | .error][0] | test("input video missing"))
  ' <<<"$output"
  [ -f "${WS}/Review/${b}/video.mkv" ]
  [ "$(job_get "${WS}" "${a}" .state)" = PREPARED ]
  [ "$(job_get "${WS}" "${c}" .state)" = PENDING_REVIEW ]
  # Nothing pending any more except the failed job.
  run --separate-stderr dousub review prepare --pending
  [ "$status" -eq "${E_GENERAL}" ]
  [[ "$output" == *"prepare: 0 prepared, 1 failed"* ]]
}

@test "review prepare usage errors and refused states" {
  run dousub review prepare
  [ "$status" -eq "${E_USAGE}" ]
  local id
  id="$(make_pending_job)"
  run dousub review prepare "${id}" --pending
  [ "$status" -eq "${E_USAGE}" ]
  job_create "${WS}" 0123456789abcdef '{"input":{"name":"q.mp4"}}'
  run dousub review prepare 0123456789abcdef
  [ "$status" -eq "${E_STATE}" ]
  run --separate-stderr dousub --json review prepare "${id}"
  [ "$status" -eq 0 ]
  jq -e --arg id "${id}" '.job_id == $id and .ok and .video_file == "video.mp4" and .state == "PREPARED"' <<<"$output"
}

# ---------------------------------------------------------------------------
# review submit
# ---------------------------------------------------------------------------

@test "review submit stores a valid review and moves the job to PREPARED" {
  local id file
  id="$(make_pending_job)"
  mkdir -p "${WS}/Review/${id}"
  file="${WS}/Review/${id}/reviewed.json"
  make_review_for "${id}" >"${file}"
  run --separate-stderr dousub --json review submit "${id}"
  [ "$status" -eq 0 ]
  jq -e --arg id "${id}" '.ok and .errors == [] and .job_id == $id and .state == "PREPARED"
    and (.warnings | type) == "array"' <<<"$output"
  local accepted
  accepted="$(job_dir "${WS}" "${id}")/reviewed.json"
  cmp "${accepted}" "${file}"
  [ "$(job_get "${WS}" "${id}" .review_sha256)" = "$(sha256_file "${file}")" ]
  [ "$(job_get "${WS}" "${id}" .state)" = PREPARED ]
  [ "$(job_get "${WS}" "${id}" .stage)" = review ]
  jq -e --argjson w "$(jq -c .warnings <<<"$output")" '.warnings == $w' "$(job_file "${WS}" "${id}")"
  run find "$(job_dir "${WS}" "${id}")" -maxdepth 1 -name '.reviewed*'
  [ -z "$output" ]
}

@test "review submit accepts an explicit FILE and prints a readable result" {
  local id
  id="$(make_pending_job)"
  make_review_for "${id}" >"${BATS_TEST_TMPDIR}/my review.json"
  run --separate-stderr dousub review submit "${id}" "${BATS_TEST_TMPDIR}/my review.json"
  [ "$status" -eq 0 ]
  [[ "$output" == "review OK: ${id} (PREPARED)"* ]]
  [[ "$output" == *"warning: cue 3"* ]]
  cmp "$(job_dir "${WS}" "${id}")/reviewed.json" "${BATS_TEST_TMPDIR}/my review.json"
}

@test "review submit rejects a stale hash with NEEDS_ATTENTION and E_VALIDATION" {
  local id
  id="$(make_pending_job)"
  make_review_for "${id}" '.draft_sha256 = ("0" * 64)' >"${BATS_TEST_TMPDIR}/stale.json"
  run --separate-stderr dousub --json review submit "${id}" "${BATS_TEST_TMPDIR}/stale.json"
  [ "$status" -eq "${E_VALIDATION}" ]
  jq -e '(.ok | not) and .state == "NEEDS_ATTENTION"
    and ([.errors[].field] | index("draft_sha256"))' <<<"$output"
  [ "$(job_get "${WS}" "${id}" .state)" = NEEDS_ATTENTION ]
  [[ "$(job_get "${WS}" "${id}" .error)" == *"draft_sha256: does not match the job record"* ]]
  [ "$(job_get "${WS}" "${id}" .recovery)" = "fix the review and run: dousub review submit ${id} ${BATS_TEST_TMPDIR}/stale.json" ]
  [ ! -e "$(job_dir "${WS}" "${id}")/reviewed.json" ]
  [ -z "$(job_get "${WS}" "${id}" .review_sha256)" ]
  # Fixing the review and resubmitting recovers the job.
  make_review_for "${id}" >"${BATS_TEST_TMPDIR}/stale.json"
  run --separate-stderr dousub review submit "${id}" "${BATS_TEST_TMPDIR}/stale.json"
  [ "$status" -eq 0 ]
  [ "$(job_get "${WS}" "${id}" .state)" = PREPARED ]
  [ -z "$(job_get "${WS}" "${id}" .error)" ]
}

@test "review submit treats unresolved entries as invalid" {
  local id
  id="$(make_pending_job)"
  make_review_for "${id}" '.review.unresolved = [{"at_ms": 1400, "reason": "name unclear: 王 or 黄?"}]' \
    >"${BATS_TEST_TMPDIR}/r.json"
  run --separate-stderr dousub review submit "${id}" "${BATS_TEST_TMPDIR}/r.json"
  [ "$status" -eq "${E_VALIDATION}" ]
  [[ "$output" == "review REJECTED: ${id} (NEEDS_ATTENTION)"* ]]
  [[ "$output" == *"fix the review and run: dousub review submit ${id}"* ]]
  [ "$(job_get "${WS}" "${id}" .state)" = NEEDS_ATTENTION ]
  [ "$(job_get "${WS}" "${id}" .error)" = "review rejected: unresolved: at 1400 ms: name unclear: 王 or 黄?" ]
}

@test "review submit refuses to replace a different accepted review without --replace" {
  local id accepted
  id="$(make_pending_job)"
  make_review_for "${id}" >"${BATS_TEST_TMPDIR}/a.json"
  make_review_for "${id}" '.cues[0].target_text = "Guru, masih ingat aku?"' >"${BATS_TEST_TMPDIR}/b.json"
  dousub -q review submit "${id}" "${BATS_TEST_TMPDIR}/a.json" >/dev/null
  accepted="$(job_dir "${WS}" "${id}")/reviewed.json"
  # The same bytes again are fine.
  dousub -q review submit "${id}" "${BATS_TEST_TMPDIR}/a.json" >/dev/null
  run --separate-stderr dousub review submit "${id}" "${BATS_TEST_TMPDIR}/b.json"
  [ "$status" -eq "${E_STATE}" ]
  [[ "$stderr" == *"--replace"* ]]
  cmp "${accepted}" "${BATS_TEST_TMPDIR}/a.json"
  [ "$(job_get "${WS}" "${id}" .state)" = PREPARED ]
  run --separate-stderr dousub review submit "${id}" "${BATS_TEST_TMPDIR}/b.json" --replace
  [ "$status" -eq 0 ]
  cmp "${accepted}" "${BATS_TEST_TMPDIR}/b.json"
  [ "$(job_get "${WS}" "${id}" .review_sha256)" = "$(sha256_file "${BATS_TEST_TMPDIR}/b.json")" ]
}

@test "review submit refuses COMPLETED jobs" {
  local id
  id="$(make_pending_job)"
  make_review_for "${id}" >"${BATS_TEST_TMPDIR}/r.json"
  job_set_state "${WS}" "${id}" PREPARED
  job_set_state "${WS}" "${id}" COMPLETED
  run --separate-stderr dousub review submit "${id}" "${BATS_TEST_TMPDIR}/r.json"
  [ "$status" -eq "${E_STATE}" ]
  [ ! -e "$(job_dir "${WS}" "${id}")/reviewed.json" ]
  [ "$(job_get "${WS}" "${id}" .state)" = COMPLETED ]
}

@test "review submit never uses a path from inside the review" {
  local id
  id="$(make_pending_job)"
  mkdir -p "${BATS_TEST_TMPDIR}/elsewhere"
  local target="${BATS_TEST_TMPDIR}/elsewhere/pwned.srt"
  make_review_for "${id}" ". + {output: \"${target}\", output_name: \"../../escape\", path: \"${target}\"}" \
    >"${BATS_TEST_TMPDIR}/evil.json"
  run --separate-stderr dousub --json review submit "${id}" "${BATS_TEST_TMPDIR}/evil.json"
  [ "$status" -eq "${E_VALIDATION}" ]
  jq -e '[.errors[] | select(.reason == "unknown field") | .field] | sort == ["output", "output_name", "path"]' <<<"$output"
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/elsewhere")" ]
  [ ! -e "$(job_dir "${WS}" "${id}")/reviewed.json" ]
  [ "$(job_get "${WS}" "${id}" .output_name)" = "clip 抽奖" ]
}

@test "review submit handles invalid JSON, missing files and bad usage" {
  local id
  id="$(make_pending_job)"
  printf '{not json' >"${BATS_TEST_TMPDIR}/bad.json"
  run --separate-stderr dousub --json review submit "${id}" "${BATS_TEST_TMPDIR}/bad.json"
  [ "$status" -eq "${E_VALIDATION}" ]
  [[ "$(jq -r '.errors[0].reason' <<<"$output")" == "invalid JSON"* ]]
  [ "$(job_get "${WS}" "${id}" .state)" = NEEDS_ATTENTION ]
  run dousub review submit "${id}" "${BATS_TEST_TMPDIR}/missing.json"
  [ "$status" -eq "${E_NOT_FOUND}" ]
  run dousub review submit "${id}"
  [ "$status" -eq "${E_NOT_FOUND}" ]
  run dousub review submit
  [ "$status" -eq "${E_USAGE}" ]
  run dousub review submit "${id}" a b
  [ "$status" -eq "${E_USAGE}" ]
}

@test "review submit holds the work lock" {
  local id
  id="$(make_pending_job)"
  make_review_for "${id}" >"${BATS_TEST_TMPDIR}/r.json"
  exec {fd}>>"$(job_lock_path "${WS}" "${id}")"
  flock -n "${fd}"
  run --separate-stderr dousub review submit "${id}" "${BATS_TEST_TMPDIR}/r.json"
  exec {fd}>&-
  [ "$status" -eq "${E_LOCKED}" ]
  [ "$(job_get "${WS}" "${id}" .state)" = PENDING_REVIEW ]
}

# ---------------------------------------------------------------------------
# validate
# ---------------------------------------------------------------------------

@test "validate checks Review/<id>/reviewed.json without changing state" {
  local id before
  id="$(make_pending_job)"
  run --separate-stderr dousub validate "${id}"
  [ "$status" -eq "${E_NOT_FOUND}" ]
  mkdir -p "${WS}/Review/${id}"
  make_review_for "${id}" >"${WS}/Review/${id}/reviewed.json"
  before="$(cat "$(job_file "${WS}" "${id}")")"
  run --separate-stderr dousub --json validate "${id}"
  [ "$status" -eq 0 ]
  jq -e --arg f "${WS}/Review/${id}/reviewed.json" '.ok and .file == $f and .state == "PENDING_REVIEW"' <<<"$output"
  make_review_for "${id}" '.review.frames_checked = false' >"${WS}/Review/${id}/reviewed.json"
  run --separate-stderr dousub validate "${id}"
  [ "$status" -eq "${E_VALIDATION}" ]
  [[ "$output" == *"error:   review.frames_checked: must be true"* ]]
  [ "$(cat "$(job_file "${WS}" "${id}")")" = "${before}" ]
  [ ! -e "$(job_dir "${WS}" "${id}")/reviewed.json" ]
}

@test "validate prefers the accepted review in the job directory" {
  local id
  id="$(make_pending_job)"
  make_review_for "${id}" >"${BATS_TEST_TMPDIR}/r.json"
  dousub -q review submit "${id}" "${BATS_TEST_TMPDIR}/r.json" >/dev/null
  mkdir -p "${WS}/Review/${id}"
  printf 'junk' >"${WS}/Review/${id}/reviewed.json"
  run --separate-stderr dousub --json validate "${id}"
  [ "$status" -eq 0 ]
  [ "$(jq -r .file <<<"$output")" = "$(job_dir "${WS}" "${id}")/reviewed.json" ]
  [ "$(job_get "${WS}" "${id}" .state)" = PREPARED ]
}

# ---------------------------------------------------------------------------
# Reviewer guide and Hermes skill
# ---------------------------------------------------------------------------

# first_json_block FILE: the first ```json fenced block in a Markdown file.
first_json_block() {
  awk '/^```json$/ { on = 1; next } on && /^```$/ { exit } on { print }' "$1"
}

@test "REVIEW.md and the skill reference show a complete, well-formed review" {
  local doc
  for doc in "${DOUSUB_ROOT}/assets/REVIEW.md" "${DOUSUB_ROOT}/hermes/skills/dousub/references/review-format.md"; do
    first_json_block "${doc}" | jq -e --slurpfile f "$(fixture contracts/review-valid.json)" '
      (keys | sort) == ($f[0] | keys | sort)
      and (.review | has("audio_checked") and has("frames_checked") and has("timing_checked") and has("unresolved"))
      and (.cues[0] | keys | sort) == ["end_ms", "source_text", "start_ms", "target_text"]
      and (.video_sha256 | test("^[a-f0-9]{64}$")) and (.draft_sha256 | test("^[a-f0-9]{64}$"))'
  done
}

@test "the Hermes skill has the required frontmatter and sections" {
  local skill="${DOUSUB_ROOT}/hermes/skills/dousub/SKILL.md" desc
  [ "$(sed -n 1p "${skill}")" = "---" ]
  grep -qx 'name: dousub' "${skill}"
  grep -qx 'version: 0.1.0' "${skill}"
  grep -qx 'license: MIT' "${skill}"
  grep -qx 'platforms: \[linux\]' "${skill}"
  grep -qx '    category: media' "${skill}"
  desc="$(sed -n 's/^description: //p' "${skill}")"
  [ -n "${desc}" ] && [ "${#desc}" -le 60 ] && [[ "${desc}" == *. ]]
  [[ "${desc,,}" != *dousub* ]]
  [ "$(grep -E '^#{1,2} ' "${skill}" | tr '\n' '|')" = \
    "# Dousub Skill|## When to Use|## Prerequisites|## How to Run|## Quick Reference|## Procedure|## Pitfalls|## Verification|" ]
  [ -f "${DOUSUB_ROOT}/hermes/skills/dousub/references/review-format.md" ]
}
