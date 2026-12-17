# shellcheck shell=bash
# Shared setup for the queue tests (jobs_queue, jobs_retry, jobs_status).
# Load after '../helpers' with: load 'jobs_common'

# jobs_setup: workspace, mock whisper call log and a counting ffmpeg wrapper.
#   WS, IN            workspace root and its Input/ folder
#   whisper_calls     number of transcriptions the mock ran
#   ffmpeg_calls      number of audio extractions dousub ran
jobs_setup() {
  setup_env
  load_libs
  make_workspace
  WS="${DOUSUB_WORKSPACE}"
  IN="${WS}/Input"
  export DOUSUB_MOCK_WHISPER_LOG="${BATS_TEST_TMPDIR}/whisper.log"
  FFMPEG_LOG="${BATS_TEST_TMPDIR}/ffmpeg.log"
  local real
  real="$(command -v ffmpeg)"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>%q\nexec %q "$@"\n' "${FFMPEG_LOG}" "${real}" \
    >"${BATS_TEST_TMPDIR}/bin/ffmpeg-counting"
  chmod +x "${BATS_TEST_TMPDIR}/bin/ffmpeg-counting"
  export DOUSUB_FFMPEG="${BATS_TEST_TMPDIR}/bin/ffmpeg-counting"
}

whisper_calls() {
  local n=0
  [[ -f "${DOUSUB_MOCK_WHISPER_LOG}" ]] && n="$(grep -cx -- -osrt "${DOUSUB_MOCK_WHISPER_LOG}" || true)"
  printf '%s\n' "${n}"
}

ffmpeg_calls() {
  local n=0
  [[ -f "${FFMPEG_LOG}" ]] && n="$(grep -c . "${FFMPEG_LOG}" || true)"
  printf '%s\n' "${n}"
}

# job_for NAME: print the job ID whose input.name is NAME (first match).
job_for() {
  local f
  for f in "${WS}"/.dousub/jobs/*/job.json; do
    [[ -f "${f}" ]] || continue
    if [[ "$(jq -r .input.name "${f}")" == "$1" ]]; then
      jq -r .job_id "${f}"
      return 0
    fi
  done
  return 1
}

# jf ID FILTER: read a field from a job record.
jf() {
  jq -r "$2" "${WS}/.dousub/jobs/$1/job.json"
}

# jdir ID: the job folder.
jdir() {
  printf '%s/.dousub/jobs/%s\n' "${WS}" "$1"
}

# expected_id VIDEO [SOURCE] [TARGET]: the job ID dousub will compute.
expected_id() {
  job_id_compute "$(sha256sum "$1" | cut -d' ' -f1)" "${2:-zh}" "${3:-id}" \
    "$(sha256sum "${DOUSUB_MODEL}" | cut -d' ' -f1)"
}
