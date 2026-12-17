#!/usr/bin/env bats
# Tests for `dousub retry`, crash recovery and the per-job work lock.

setup() {
  load '../helpers'
  load 'jobs_common'
  jobs_setup
}

teardown() {
  if [[ -n "${HOLDER:-}" ]]; then
    kill "${HOLDER}" 2>/dev/null || true
    wait "${HOLDER}" 2>/dev/null || true
  fi
}

# hold_lock FILE: hold an exclusive flock on FILE in the background (HOLDER).
hold_lock() {
  mkdir -p "$(dirname "$1")"
  # exec sleep keeps the lock in a single process, so killing HOLDER frees it.
  (
    exec 9>>"$1"
    flock 9
    exec sleep 60
  ) 3>&- &
  HOLDER=$!
  local i
  for i in $(seq 1 50); do
    jobs_lock_free "$1" || return 0
    sleep 0.1
  done
  return 1
}

# wait_for COMMAND...: poll for up to 15 s until COMMAND succeeds.
wait_for() {
  local i
  for i in $(seq 1 150); do
    "$@" && return 0
    sleep 0.1
  done
  return 1
}

# ---------------------------------------------------------------------------
# retry
# ---------------------------------------------------------------------------

@test "retry after a whisper failure reuses the probe and the WAV" {
  make_video "${IN}/clip.mp4" 2
  DOUSUB_MOCK_WHISPER_FAIL=1 run --separate-stderr dousub process "${IN}/clip.mp4"
  [ "$status" -eq "${E_GENERAL}" ]
  local id="$output" dir
  dir="$(jdir "${id}")"
  [ "$(jf "${id}" .state)" = FAILED ]
  [ "$(jf "${id}" .stage)" = transcribe ]
  [[ "$(jf "${id}" .error)" == *"whisper-cli failed"* ]]
  [ "$(jf "${id}" .recovery)" = "dousub retry ${id}" ]
  [ -s "${dir}/audio.wav" ]
  [ ! -e "${dir}/raw.json" ]
  [ "$(ffmpeg_calls)" = 1 ]

  run --separate-stderr dousub retry "${id:0:6}"
  [ "$status" -eq 0 ]
  [ "$output" = "${id}" ]
  [ "$(jf "${id}" .state)" = PENDING_REVIEW ]
  [ "$(jf "${id}" .attempts)" = 2 ]
  [ "$(jf "${id}" .error)" = null ]
  [ "$(ffmpeg_calls)" = 1 ]
  [ "$(whisper_calls)" = 2 ]
  grep -q 'stage probe: reusing' "${dir}/processing.log"
  grep -q 'stage extract: reusing' "${dir}/processing.log"
  [ ! -e "${dir}/audio.wav" ]
  [ "$(jf "${id}" '[.history[].state] | join(",")')" = "QUEUED,TRANSCRIBING,FAILED,QUEUED,TRANSCRIBING,PENDING_REVIEW" ]
}

@test "retry --force reruns every stage" {
  make_video "${IN}/clip.mp4" 2
  local id
  id="$(DOUSUB_MOCK_WHISPER_FAIL=1 dousub -q process "${IN}/clip.mp4" 2>/dev/null)" || true
  [ "$(ffmpeg_calls)" = 1 ]
  run --separate-stderr dousub --json retry "${id}" --force
  [ "$status" -eq 0 ]
  [ "$(jq -r .action <<<"$output")" = resumed ]
  [ "$(ffmpeg_calls)" = 2 ]
  [ "$(jf "${id}" .state)" = PENDING_REVIEW ]
}

@test "retry keeps the job's languages" {
  make_video "${IN}/clip.mp4" 2
  local id
  id="$(DOUSUB_MOCK_WHISPER_FAIL=1 dousub -q process "${IN}/clip.mp4" --target en 2>/dev/null)" || true
  [ "$(jf "${id}" .settings.target)" = en ]
  run --separate-stderr dousub retry "${id}"
  [ "$status" -eq 0 ]
  [ "$output" = "${id}" ]
  [ "$(jf "${id}" .state)" = PENDING_REVIEW ]
}

@test "retry refuses a changed or missing input and keeps FAILED" {
  make_video "${IN}/clip.mp4" 2
  local id
  id="$(DOUSUB_MOCK_WHISPER_FAIL=1 dousub -q process "${IN}/clip.mp4" 2>/dev/null)" || true
  make_video "${IN}/clip.mp4" 3
  run --separate-stderr dousub retry "${id}"
  [ "$status" -eq "${E_INPUT}" ]
  [[ "$stderr" == *"sha256 mismatch"* ]]
  [ "$(jf "${id}" .state)" = FAILED ]
  [[ "$(jf "${id}" .error)" == *"changed since the job was created"* ]]
  rm -f "${IN}/clip.mp4"
  run --separate-stderr dousub retry "${id}"
  [ "$status" -eq "${E_INPUT}" ]
  [ "$(jf "${id}" .state)" = FAILED ]
  [[ "$(jf "${id}" .error)" == "input video is missing: ${IN}/clip.mp4" ]]
  [[ "$(jf "${id}" .recovery)" == *"restore the video"* ]]
  [ "$(whisper_calls)" = 1 ]
}

@test "retry refuses jobs that are not FAILED or interrupted" {
  make_video "${IN}/clip.mp4" 2
  local id
  id="$(dousub -q process "${IN}/clip.mp4")"
  run --separate-stderr dousub retry "${id}"
  [ "$status" -eq "${E_STATE}" ]
  [[ "$stderr" == *"PENDING_REVIEW"*"nothing to retry"* ]]
  job_set_state "${WS}" "${id}" NEEDS_ATTENTION "review rejected" "unresolved cue"
  run --separate-stderr dousub retry "${id}"
  [ "$status" -eq "${E_STATE}" ]
  [[ "$stderr" == *"NEEDS_ATTENTION"* ]]
  job_set_state "${WS}" "${id}" PREPARED
  job_set_state "${WS}" "${id}" COMPLETED
  run --separate-stderr dousub retry "${id}"
  [ "$status" -eq "${E_STATE}" ]
  [ "$(whisper_calls)" = 1 ]
}

@test "retry: usage errors, unknown jobs and help" {
  run dousub retry
  [ "$status" -eq "${E_USAGE}" ]
  run dousub retry ffffffffffffffff
  [ "$status" -eq "${E_NOT_FOUND}" ]
  run dousub retry abcd --bogus
  [ "$status" -eq "${E_USAGE}" ]
  run dousub retry -h
  [ "$status" -eq 0 ]
  [[ "$output" == "Usage: dousub retry JOB_ID"* ]]
}

# ---------------------------------------------------------------------------
# Crash recovery
# ---------------------------------------------------------------------------

@test "an interrupted job (TRANSCRIBING, lock free) is resumed by batch" {
  make_video "${IN}/clip.mp4" 2
  local id dir
  id="$(dousub -q process "${IN}/clip.mp4" --keep-wav)"
  dir="$(jdir "${id}")"
  # Simulate a crash during normalize: draft missing, state TRANSCRIBING.
  job_update "${WS}" "${id}" '.state = "TRANSCRIBING" | .stage = "normalize" | .draft_sha256 = null'
  rm -f "${dir}/draft.json"
  [ "$(dousub --json status | jq -r '.jobs[0].interrupted')" = true ]

  run --separate-stderr dousub --json batch "${IN}"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.jobs[0].action' <<<"$output")" = resumed ]
  [ "$(jq .resumed <<<"$output")" = 1 ]
  [ "$(jf "${id}" .state)" = PENDING_REVIEW ]
  [ -f "${dir}/draft.json" ]
  [ "$(jf "${id}" .draft_sha256)" = "$(sha256sum "${dir}/draft.json" | cut -d' ' -f1)" ]
  # Only the missing stage ran: no new transcription or extraction.
  [ "$(whisper_calls)" = 1 ]
  [ "$(ffmpeg_calls)" = 1 ]
}

@test "an invalid raw.json is redone, never trusted" {
  make_video "${IN}/clip.mp4" 3
  local id dir
  id="$(dousub -q process "${IN}/clip.mp4" --keep-wav)"
  dir="$(jdir "${id}")"
  job_update "${WS}" "${id}" '.state = "TRANSCRIBING" | .draft_sha256 = null'
  printf '{"transcription": [' >"${dir}/raw.json"
  rm -f "${dir}/draft.json"
  run --separate-stderr dousub retry "${id}"
  [ "$status" -eq 0 ]
  [ "$(whisper_calls)" = 2 ]
  [ "$(ffmpeg_calls)" = 1 ]
  jq -e '.transcription | length == 2' "${dir}/raw.json"
  [ "$(jq '.cues | length' "${dir}/draft.json")" = 2 ]
}

@test "SIGTERM during transcription leaves TRANSCRIBING; retry resumes" {
  make_video "${IN}/clip.mp4" 2
  local slow="${BATS_TEST_TMPDIR}/bin/slow-whisper"
  printf '#!/usr/bin/env bash\n[[ "$1" == --version ]] && exec %q --version\nexec sleep 60\n' \
    "${DOUSUB_ROOT}/tests/mocks/whisper-cli" >"${slow}"
  chmod +x "${slow}"
  local id pid
  id="$(expected_id "${IN}/clip.mp4")"
  DOUSUB_WHISPER_BIN="${slow}" setsid "${DOUSUB_BIN}" -q process "${IN}/clip.mp4" >/dev/null 2>&1 3>&- &
  pid=$!
  wait_for test -f "$(jdir "${id}")/job.json"
  wait_for bash -c '[[ "$(jq -r .stage "$1")" == transcribe ]]' _ "$(jdir "${id}")/job.json"
  run jobs_lock_free "$(jdir "${id}")/job.lock"
  [ "$status" -ne 0 ]
  [ "$(dousub --json status | jq -r '.jobs[0].interrupted')" = false ]

  kill -TERM -- "-${pid}"
  wait "${pid}" || true
  wait_for jobs_lock_free "$(jdir "${id}")/job.lock"
  [ "$(jf "${id}" .state)" = TRANSCRIBING ]
  [ "$(dousub --json status | jq -r '.jobs[0].interrupted')" = true ]
  grep -q interrupted "$(jdir "${id}")/processing.log"

  run --separate-stderr dousub --json retry "${id}"
  [ "$status" -eq 0 ]
  [ "$(jq -r .action <<<"$output")" = resumed ]
  [ "$(jf "${id}" .state)" = PENDING_REVIEW ]
  [ "$(ffmpeg_calls)" = 1 ]
}

# ---------------------------------------------------------------------------
# Concurrency
# ---------------------------------------------------------------------------

@test "a second process of the same video reports busy, not failure" {
  make_video "${IN}/clip.mp4" 2
  local id
  id="$(expected_id "${IN}/clip.mp4")"
  hold_lock "$(jdir "${id}")/job.lock"
  run --separate-stderr dousub --json process "${IN}/clip.mp4"
  [ "$status" -eq 0 ]
  [ "$(jq -r .action <<<"$output")" = busy ]
  [ "$(jq -r .job_id <<<"$output")" = "${id}" ]
  run --separate-stderr dousub --json batch "${IN}"
  [ "$status" -eq 0 ]
  [ "$(jq .busy <<<"$output")" = 1 ]
  [ "$(whisper_calls)" = 0 ]

  kill "${HOLDER}"
  wait "${HOLDER}" || true
  HOLDER=""
  run --separate-stderr dousub --json process "${IN}/clip.mp4"
  [ "$status" -eq 0 ]
  [ "$(jq -r .action <<<"$output")" = processed ]
}

@test "a running job is neither interrupted nor retryable" {
  make_video "${IN}/clip.mp4" 2
  local id
  id="$(DOUSUB_MOCK_WHISPER_FAIL=1 dousub -q process "${IN}/clip.mp4" 2>/dev/null)" || true
  job_update "${WS}" "${id}" '.state = "TRANSCRIBING"'
  hold_lock "$(jdir "${id}")/job.lock"
  [ "$(dousub --json status | jq -r '.jobs[0].interrupted')" = false ]
  run --separate-stderr dousub retry "${id}"
  [ "$status" -eq "${E_LOCKED}" ]
  run --separate-stderr dousub --json process "${IN}/clip.mp4"
  [ "$status" -eq 0 ]
  [ "$(jq -r .action <<<"$output")" = busy ]
}
