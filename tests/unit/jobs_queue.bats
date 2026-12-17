#!/usr/bin/env bats
# Tests for `dousub process` and `dousub batch` (lib/jobs.sh) with the mock
# whisper-cli and tiny generated videos.

setup() {
  load '../helpers'
  load 'jobs_common'
  jobs_setup
}

# ---------------------------------------------------------------------------
# process
# ---------------------------------------------------------------------------

@test "process: happy path writes an offset draft and PENDING_REVIEW" {
  make_video "${IN}/clip.mp4" 3 500 shift
  local before
  before="$(sha256sum "${IN}/clip.mp4")"
  run --separate-stderr dousub process "${IN}/clip.mp4"
  [ "$status" -eq 0 ]
  local id="$output"
  [[ "${id}" =~ ^[a-f0-9]{16}$ ]]
  [ "${id}" = "$(expected_id "${IN}/clip.mp4")" ]
  [ "$(jf "${id}" .state)" = PENDING_REVIEW ]
  [ "$(jf "${id}" .attempts)" = 1 ]
  [ "$(jf "${id}" .stage)" = normalize ]
  [ "$(jf "${id}" .input.path)" = "${IN}/clip.mp4" ]
  [ "$(jf "${id}" .input.name)" = clip.mp4 ]
  [ "$(jf "${id}" .input.stem)" = clip ]
  [ "$(jf "${id}" .input.size_bytes)" = "$(stat -c %s "${IN}/clip.mp4")" ]
  [ "$(jf "${id}" .settings.source)" = zh ]
  [ "$(jf "${id}" .settings.engine_version)" = 1.8.2-mock ]
  [[ "$(jf "${id}" .settings.model_sha256)" =~ ^[a-f0-9]{64}$ ]]
  [ "$(jf "${id}" .output_name)" = clip ]
  # Draft cues sit on the video timeline: shifted by the audio offset.
  local dir offset
  dir="$(jdir "${id}")"
  offset="$(jf "${id}" .media.offset_ms)"
  ((offset >= 400 && offset <= 600))
  [ "$(jq '.cues | length' "${dir}/draft.json")" = 2 ]
  [ "$(jq '.cues[0].start_ms' "${dir}/draft.json")" = "${offset}" ]
  [ "$(jq '.cues[1].start_ms' "${dir}/draft.json")" = "$((2100 + offset))" ]
  [ "$(jq -r .flags.empty_result "${dir}/draft.json")" = false ]
  [ "$(jf "${id}" .draft_sha256)" = "$(sha256sum "${dir}/draft.json" | cut -d' ' -f1)" ]
  # Raw evidence kept, WAV removed, tool output logged.
  [ -f "${dir}/raw.json" ]
  [ -f "${dir}/raw.srt" ]
  [ ! -e "${dir}/audio.wav" ]
  grep -q 'mock whisper: wrote' "${dir}/processing.log"
  # The input video is untouched.
  [ "$(sha256sum "${IN}/clip.mp4")" = "${before}" ]
}

@test "process --keep-wav keeps audio.wav; --json prints only the result" {
  make_video "${IN}/clip.mp4" 2
  run --separate-stderr dousub --json process "${IN}/clip.mp4" --keep-wav --threads 2
  [ "$status" -eq 0 ]
  jq -e . <<<"$output" >/dev/null
  [ "$(jq -r 'keys | join(",")' <<<"$output")" = "action,job_id,message,state" ]
  [ "$(jq -r .action <<<"$output")" = processed ]
  [ "$(jq -r .state <<<"$output")" = PENDING_REVIEW ]
  local id
  id="$(jq -r .job_id <<<"$output")"
  [ -s "$(jdir "${id}")/audio.wav" ]
  grep -qx -- -t "${DOUSUB_MOCK_WHISPER_LOG}"
}

@test "process: a rerun is skipped without transcribing again" {
  make_video "${IN}/clip.mp4" 2
  dousub -q process "${IN}/clip.mp4"
  [ "$(whisper_calls)" = 1 ]
  run --separate-stderr dousub --json process "${IN}/clip.mp4"
  [ "$status" -eq 0 ]
  [ "$(jq -r .action <<<"$output")" = skipped ]
  [[ "$(jq -r .message <<<"$output")" == *"already processed"* ]]
  [ "$(whisper_calls)" = 1 ]
  [ "$(ffmpeg_calls)" = 1 ]
}

@test "process: other languages make a different job" {
  make_video "${IN}/clip.mp4" 2
  local a b
  a="$(dousub -q process "${IN}/clip.mp4")"
  b="$(dousub -q process "${IN}/clip.mp4" --source zh --target en)"
  [ "${a}" != "${b}" ]
  [ "$(jf "${b}" .settings.target)" = en ]
  [ "$(jf "${b}" .output_name)" = "clip-${b:0:6}" ]
}

@test "process: an empty transcription is PENDING_REVIEW with empty_result" {
  make_video "${IN}/quiet.mp4" 2
  DOUSUB_MOCK_WHISPER_EMPTY=1 run --separate-stderr dousub process "${IN}/quiet.mp4"
  [ "$status" -eq 0 ]
  local id="$output"
  [ "$(jf "${id}" .state)" = PENDING_REVIEW ]
  [ "$(jq -r .flags.empty_result "$(jdir "${id}")/draft.json")" = true ]
  [ "$(jq '.cues | length' "$(jdir "${id}")/draft.json")" = 0 ]
  [[ "$stderr" == *"confirm the clip has no dialogue"* ]]
}

@test "process: a video without audio is FAILED with a clear error" {
  make_video "${IN}/silent film.mp4" 2 0 noaudio
  run --separate-stderr dousub --json process "${IN}/silent film.mp4"
  [ "$status" -eq "${E_INPUT}" ]
  [ "$(jq -r .action <<<"$output")" = failed ]
  local id
  id="$(jq -r .job_id <<<"$output")"
  [ "$(jf "${id}" .state)" = FAILED ]
  [ "$(jf "${id}" .stage)" = probe ]
  [[ "$(jf "${id}" .error)" == "no audio stream in silent film.mp4" ]]
  [[ "$(jf "${id}" .recovery)" == *"no audio track"* ]]
  [ "$(whisper_calls)" = 0 ]
}

@test "process: a corrupt file is FAILED; a rerun skips it with a retry hint" {
  printf 'this is not a video' >"${IN}/broken.mkv"
  run --separate-stderr dousub process "${IN}/broken.mkv"
  [ "$status" -eq "${E_INPUT}" ]
  local id="$output"
  [ "$(jf "${id}" .state)" = FAILED ]
  [[ "$(jf "${id}" .error)" == *"cannot read media"* ]]
  [[ "$stderr" == *"cannot read media"* ]]
  run --separate-stderr dousub --json process "${IN}/broken.mkv"
  [ "$status" -eq 0 ]
  [ "$(jq -r .action <<<"$output")" = skipped ]
  [[ "$(jq -r .message <<<"$output")" == *"dousub retry ${id}"* ]]
}

@test "process: missing, unsupported and wrong-usage inputs create no job" {
  run dousub process "${IN}/nope.mp4"
  [ "$status" -eq "${E_NOT_FOUND}" ]
  printf 'x' >"${IN}/notes.txt"
  run dousub process "${IN}/notes.txt"
  [ "$status" -eq "${E_INPUT}" ]
  run dousub process "${IN}"
  [ "$status" -eq "${E_INPUT}" ]
  run dousub process
  [ "$status" -eq "${E_USAGE}" ]
  run dousub process a.mp4 b.mp4
  [ "$status" -eq "${E_USAGE}" ]
  run dousub process "${IN}/x.mp4" --bogus
  [ "$status" -eq "${E_USAGE}" ]
  run dousub process "${IN}/x.mp4" --threads lots
  [ "$status" -eq "${E_USAGE}" ]
  [ -z "$(ls -A "${WS}/.dousub/jobs")" ]
}

@test "process: a missing model is E_DEPENDENCY and creates no job" {
  make_video "${IN}/clip.mp4" 2
  DOUSUB_MODEL="${BATS_TEST_TMPDIR}/missing.bin" run --separate-stderr dousub process "${IN}/clip.mp4"
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [[ "$stderr" == *"run install.sh or set model in settings"* ]]
  [ -z "$(ls -A "${WS}/.dousub/jobs")" ]
}

@test "process: the installer's model marker supplies the checksum" {
  local marker digest
  marker="$(dirname "${DOUSUB_MODEL}")/.$(basename "${DOUSUB_MODEL}").sha256-verified"
  digest="$(printf 'c%.0s' {1..64})"
  printf '%s\n' "${digest}" >"${marker}"
  make_video "${IN}/clip.mp4" 2
  local id
  id="$(dousub -q process "${IN}/clip.mp4")"
  [ "$(jf "${id}" .settings.model_sha256)" = "${digest}" ]
}

@test "process: outside a workspace is E_NOT_FOUND" {
  make_video "${BATS_TEST_TMPDIR}/loose.mp4" 2
  unset DOUSUB_WORKSPACE
  cd "${BATS_TEST_TMPDIR}"
  run dousub process loose.mp4
  [ "$status" -eq "${E_NOT_FOUND}" ]
}

@test "process -h and batch -h print usage" {
  run dousub process -h
  [ "$status" -eq 0 ]
  [[ "$output" == "Usage: dousub process FILE"* ]]
  run dousub batch --help
  [ "$status" -eq 0 ]
  [[ "$output" == "Usage: dousub batch DIR"* ]]
}

# ---------------------------------------------------------------------------
# Names and output_name collisions
# ---------------------------------------------------------------------------

@test "same name, different content: two jobs and a suffixed output_name" {
  make_video "${IN}/a/clip.mp4" 2
  make_video "${IN}/b/clip.mp4" 3
  run --separate-stderr dousub --json batch "${IN}"
  [ "$status" -eq 0 ]
  [ "$(jq .processed <<<"$output")" = 2 ]
  local first second
  first="$(jq -r '.jobs[0].job_id' <<<"$output")"
  second="$(jq -r '.jobs[1].job_id' <<<"$output")"
  [ "${first}" != "${second}" ]
  [ "$(jf "${first}" .output_name)" = clip ]
  [ "$(jf "${second}" .output_name)" = "clip-${second:0:6}" ]
}

@test "an existing Output/<stem> folder also gets the suffix" {
  mkdir -p "${WS}/Output/clip"
  make_video "${IN}/clip.mp4" 2
  local id
  id="$(dousub -q process "${IN}/clip.mp4")"
  [ "$(jf "${id}" .output_name)" = "clip-${id:0:6}" ]
}

@test "file names with spaces, Chinese and a newline" {
  make_video "${IN}/chouju karma 抽奖.mp4" 2
  local nl="${IN}/line"$'\n'"break.mov"
  make_video "${nl}" 2
  run --separate-stderr dousub --json batch "${IN}"
  [ "$status" -eq 0 ]
  [ "$(jq .processed <<<"$output")" = 2 ]
  local id
  id="$(job_for "chouju karma 抽奖.mp4")"
  [ "$(jf "${id}" .state)" = PENDING_REVIEW ]
  [ "$(jf "${id}" .output_name)" = "chouju karma 抽奖" ]
  [ "$(jq -r .media_name "$(jdir "${id}")/draft.json")" = "chouju karma 抽奖.mp4" ]
  id="$(job_for "line"$'\n'"break.mov")"
  [ "$(jf "${id}" .state)" = PENDING_REVIEW ]
  [ "$(jf "${id}" .input.path)" = "${nl}" ]
  [ "$(jf "${id}" .output_name)" = linebreak ]
}

# ---------------------------------------------------------------------------
# batch
# ---------------------------------------------------------------------------

@test "batch: a failure does not stop the batch; exit 1 with a summary" {
  make_video "${IN}/0-no-audio.mp4" 2 0 noaudio
  make_video "${IN}/1-good.mp4" 2
  printf 'garbage' >"${IN}/2-corrupt.webm"
  run --separate-stderr dousub --json batch "${IN}"
  [ "$status" -eq "${E_GENERAL}" ]
  jq -e . <<<"$output" >/dev/null
  [ "$(jq -c '[.processed, .skipped, .resumed, .busy, .failed]' <<<"$output")" = "[1,0,0,0,2]" ]
  [ "$(jq -r '[.jobs[].action] | join(",")' <<<"$output")" = "failed,processed,failed" ]
  [ "$(jq -r '.jobs[0].media_name' <<<"$output")" = 0-no-audio.mp4 ]
  [ "$(jq -r '.jobs[1].state' <<<"$output")" = PENDING_REVIEW ]
  [[ "$(jq -r '.jobs[0].message' <<<"$output")" == *"no audio stream"* ]]
  [ "$(jq -r '.jobs[0] | keys | join(",")' <<<"$output")" = "action,job_id,media_name,message,state" ]
  # Progress is on stderr only.
  [[ "$stderr" == *"[1/3] 0-no-audio.mp4 ..."* ]]
  [[ "$stderr" == *"[3/3] 2-corrupt.webm ..."* ]]
  # A second run skips everything and succeeds.
  run --separate-stderr dousub --json batch "${IN}"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.processed, .skipped, .failed]' <<<"$output")" = "[0,3,0]" ]
  [ "$(whisper_calls)" = 1 ]
}

@test "batch: human summary table" {
  make_video "${IN}/good.mp4" 2
  make_video "${IN}/mute.mp4" 2 0 noaudio
  run --separate-stderr dousub batch "${IN}"
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "JOB "*"STATE"*"ACTION"*"NAME" ]]
  [[ "$output" == *"processed  good.mp4"* ]]
  [[ "$output" == *"failed: no audio stream in mute.mp4"* ]]
  [[ "${lines[-1]}" == "2 videos: 1 processed, 0 resumed, 0 skipped, 0 busy, 1 failed" ]]
}

@test "batch --retry-failed reruns FAILED jobs" {
  make_video "${IN}/clip.mp4" 2
  DOUSUB_MOCK_WHISPER_FAIL=1 run dousub -q batch "${IN}"
  [ "$status" -eq 1 ]
  run --separate-stderr dousub --json batch "${IN}"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.jobs[0].action' <<<"$output")" = skipped ]
  run --separate-stderr dousub --json batch "${IN}" --retry-failed
  [ "$status" -eq 0 ]
  [ "$(jq -r '.jobs[0].action' <<<"$output")" = resumed ]
  [ "$(jq -r '.jobs[0].state' <<<"$output")" = PENDING_REVIEW ]
}

@test "batch: Review/ and Output/ are never processed" {
  make_video "${IN}/in.mp4" 2
  make_video "${WS}/Review/0123456789abcdef/video.mp4" 2
  make_video "${WS}/Output/in/in.mp4" 2
  run --separate-stderr dousub --json batch "${WS}"
  [ "$status" -eq 0 ]
  [ "$(jq '.jobs | length' <<<"$output")" = 1 ]
  [ "$(jq -r '.jobs[0].media_name' <<<"$output")" = in.mp4 ]
}

@test "batch: an empty folder is a clear no-op" {
  mkdir -p "${BATS_TEST_TMPDIR}/empty"
  run --separate-stderr dousub batch "${BATS_TEST_TMPDIR}/empty"
  [ "$status" -eq 0 ]
  [[ "$output" == "No videos"* ]]
  run --separate-stderr dousub --json batch "${BATS_TEST_TMPDIR}/empty"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.processed, .failed, (.jobs | length)]' <<<"$output")" = "[0,0,0]" ]
}

@test "batch: a missing folder or no argument is an error" {
  run dousub batch "${BATS_TEST_TMPDIR}/missing"
  [ "$status" -eq "${E_NOT_FOUND}" ]
  run dousub batch
  [ "$status" -eq "${E_USAGE}" ]
}
