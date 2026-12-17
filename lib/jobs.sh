# shellcheck shell=bash
# lib/jobs.sh: job records, IDs, state machine and the queue commands.
#
# Job layout: <workspace>/.dousub/jobs/<job_id>/
#   job.json         authoritative job record (see docs/json-contract.md)
#   raw.json raw.srt whisper output (never modified after transcription)
#   draft.json       normalized draft
#   reviewed.json    accepted review (written only by `review submit`/import)
#   processing.log   stderr of external tools
#   job.lock         work lock (held while a stage runs; non-blocking)
#   .record.lock     short read-modify-write lock for job.json (blocking)

readonly JOB_ID_RE='^[a-f0-9]{16}$'
readonly JOB_STATES="QUEUED TRANSCRIBING PENDING_REVIEW PREPARED COMPLETED NEEDS_ATTENTION FAILED"

# Allowed transitions: "FROM:TO1,TO2,...". Same-state updates are always allowed.
readonly JOB_TRANSITIONS="
QUEUED:TRANSCRIBING,FAILED
TRANSCRIBING:PENDING_REVIEW,NEEDS_ATTENTION,FAILED,QUEUED
PENDING_REVIEW:PREPARED,NEEDS_ATTENTION,FAILED
PREPARED:COMPLETED,NEEDS_ATTENTION,PENDING_REVIEW
NEEDS_ATTENTION:PREPARED,PENDING_REVIEW,QUEUED,COMPLETED
FAILED:QUEUED,TRANSCRIBING
COMPLETED:
"

# job_id_compute VIDEO_SHA256 SOURCE TARGET MODEL_SHA256: 16-hex job ID derived
# from content and the settings that change the transcript.
job_id_compute() {
  local id
  id="$(sha256_string "dousub-job-v1:$1:$2:$3:$4")"
  printf '%s\n' "${id:0:16}"
}

# job_id_valid ID
job_id_valid() {
  [[ "$1" =~ ${JOB_ID_RE} ]]
}

# job_state_valid STATE
job_state_valid() {
  [[ " ${JOB_STATES} " == *" $1 "* ]]
}

# job_transition_allowed FROM TO
job_transition_allowed() {
  local from="$1" to="$2" line allowed
  [[ "${from}" == "${to}" ]] && return 0
  while IFS= read -r line; do
    [[ "${line}" == "${from}:"* ]] || continue
    allowed=",${line#*:},"
    [[ "${allowed}" == *",${to},"* ]] && return 0
    return 1
  done <<<"${JOB_TRANSITIONS}"
  return 1
}

job_dir() { printf '%s/%s\n' "$(ws_jobs_dir "$1")" "$2"; }
job_file() { printf '%s/job.json\n' "$(job_dir "$1" "$2")"; }
job_lock_path() { printf '%s/job.lock\n' "$(job_dir "$1" "$2")"; }

# job_exists WS ID
job_exists() {
  job_id_valid "$2" && [[ -f "$(job_file "$1" "$2")" ]]
}

# job_resolve WS ID_OR_PREFIX: print the full job ID for an ID or a unique
# prefix (>= 4 hex chars). Dies with E_NOT_FOUND or E_USAGE.
job_resolve() {
  local ws="$1" want="$2"
  [[ "${want}" =~ ^[a-f0-9]{4,16}$ ]] || die "${E_USAGE}" "invalid job ID: ${want}"
  if job_exists "${ws}" "${want}"; then
    printf '%s\n' "${want}"
    return 0
  fi
  local -a matches=()
  local d
  for d in "$(ws_jobs_dir "${ws}")/${want}"*/; do
    [[ -f "${d}job.json" ]] || continue
    d="${d%/}"
    matches+=("${d##*/}")
  done
  case "${#matches[@]}" in
    0) die "${E_NOT_FOUND}" "no job matches ${want}" ;;
    1) printf '%s\n' "${matches[0]}" ;;
    *) die "${E_USAGE}" "job ID prefix ${want} is ambiguous (${matches[*]})" ;;
  esac
}

# job_read WS ID: print job.json.
job_read() {
  local f
  f="$(job_file "$1" "$2")"
  [[ -f "${f}" ]] || die "${E_NOT_FOUND}" "job not found: $2"
  jq -e . "${f}" 2>/dev/null || die "${E_STATE}" "corrupt job record: ${f}"
}

# job_get WS ID FILTER: print a raw field from job.json ('' for null).
job_get() {
  job_read "$1" "$2" >/dev/null
  jq -r "($3) | if . == null then empty else . end" "$(job_file "$1" "$2")"
}

# job_create WS ID JOB_JSON: write a new job record. Fails with E_STATE if it exists.
job_create() {
  local ws="$1" id="$2" json="$3" dir
  job_id_valid "${id}" || die "${E_USAGE}" "invalid job ID: ${id}"
  dir="$(job_dir "${ws}" "${id}")"
  mkdir -p -- "${dir}"
  _job_record_locked "${ws}" "${id}" _job_create_unlocked "${ws}" "${id}" "${json}"
}

_job_create_unlocked() {
  local ws="$1" id="$2" json="$3" now f
  f="$(job_file "${ws}" "${id}")"
  [[ ! -e "${f}" ]] || die "${E_STATE}" "job already exists: ${id}"
  now="$(now_iso)"
  jq -e --arg id "${id}" --arg now "${now}" --argjson v "${DOUSUB_SCHEMA_VERSION}" '
    . + {schema_version: $v, job_id: $id}
    | .state = (.state // "QUEUED")
    | .created_at = (.created_at // $now)
    | .updated_at = $now
    | .attempts = (.attempts // 0)
    | .error = (.error // null)
    | .recovery = (.recovery // null)
    | .history = ((.history // []) + [{at: $now, state: .state, note: "created"}])
  ' <<<"${json}" | atomic_write "${f}"
}

# _job_record_locked WS ID CMD...: run CMD holding the blocking record lock.
_job_record_locked() {
  local ws="$1" id="$2" lock fd rc=0
  shift 2
  lock="$(job_dir "${ws}" "${id}")/.record.lock"
  mkdir -p -- "$(dirname -- "${lock}")"
  exec {fd}>>"${lock}"
  if ! flock -w 30 "${fd}"; then
    exec {fd}>&-
    die "${E_LOCKED}" "timed out waiting for job record lock: ${id}"
  fi
  ("$@") || rc=$?
  exec {fd}>&-
  return "${rc}"
}

# job_update WS ID JQ_FILTER [jq args...]: atomically apply a jq filter to
# job.json and bump updated_at. Extra args are passed to jq before the filter,
# e.g. job_update "$ws" "$id" '.draft_sha256 = $d' --arg d "$sha".
job_update() {
  local ws="$1" id="$2" filter="$3"
  shift 3
  job_read "${ws}" "${id}" >/dev/null
  _job_record_locked "${ws}" "${id}" _job_update_unlocked "${ws}" "${id}" "${filter}" "$@"
}

_job_update_unlocked() {
  local ws="$1" id="$2" filter="$3" f out
  shift 3
  f="$(job_file "${ws}" "${id}")"
  out="$(jq -e "$@" --arg __now "$(now_iso)" "(${filter}) | .updated_at = \$__now" "${f}")" ||
    die "${E_GENERAL}" "failed to update job ${id}"
  printf '%s\n' "${out}" | atomic_write "${f}"
}

# job_set_state WS ID STATE [NOTE] [ERROR] [RECOVERY]: transition with history.
# ERROR/RECOVERY are recorded for FAILED and NEEDS_ATTENTION and cleared otherwise.
job_set_state() {
  local ws="$1" id="$2" to="$3" note="${4:-}" err="${5:-}" rec="${6:-}" from
  job_state_valid "${to}" || die "${E_GENERAL}" "internal: invalid state ${to}"
  from="$(job_get "${ws}" "${id}" .state)"
  job_transition_allowed "${from}" "${to}" ||
    die "${E_STATE}" "job ${id}: cannot move from ${from} to ${to}"
  job_update "${ws}" "${id}" '
    .state = $to
    | .error = (if ($to == "FAILED" or $to == "NEEDS_ATTENTION") and $err != "" then $err
                elif ($to == "FAILED" or $to == "NEEDS_ATTENTION") then .error
                else null end)
    | .recovery = (if ($to == "FAILED" or $to == "NEEDS_ATTENTION") and $rec != "" then $rec
                   elif ($to == "FAILED" or $to == "NEEDS_ATTENTION") then .recovery
                   else null end)
    | .history += [{at: $__now, state: $to, note: (if $note == "" then null else $note end)}]
  ' --arg to "${to}" --arg note "${note}" --arg err "${err}" --arg rec "${rec}" || return "$?"
  log_debug "job ${id}: ${from} -> ${to}${note:+ (${note})}"
}

# job_list WS [STATE...]: print job IDs (oldest first), optionally filtered by state.
job_list() {
  local ws="$1" dir
  shift
  dir="$(ws_jobs_dir "${ws}")"
  [[ -d "${dir}" ]] || return 0
  local -a files=()
  mapfile -d '' files < <(find "${dir}" -mindepth 2 -maxdepth 2 -name job.json -type f -print0)
  ((${#files[@]})) || return 0
  local states_json
  states_json="$(jq -cn '$ARGS.positional' --args "$@")"
  jq -r --argjson want "${states_json}" -s '
    map(select(($want | length) == 0 or (.state as $s | $want | index($s))))
    | sort_by(.created_at, .job_id) | .[].job_id
  ' "${files[@]}"
}

# ---------------------------------------------------------------------------
# Queue helpers
# ---------------------------------------------------------------------------

# _jobs_wait_lock LOCKFILE CMD...: run CMD in a subshell while holding a
# blocking exclusive flock on LOCKFILE (waits up to 60 s). For short critical
# sections such as cache updates and output-name allocation.
_jobs_wait_lock() {
  local lock="$1" fd rc=0
  shift
  mkdir -p -- "$(dirname -- "${lock}")"
  exec {fd}>>"${lock}"
  if ! flock -w 60 "${fd}"; then
    exec {fd}>&-
    die "${E_LOCKED}" "timed out waiting for lock: ${lock}"
  fi
  ("$@") || rc=$?
  exec {fd}>&-
  return "${rc}"
}

# ---------------------------------------------------------------------------
# Model checksum (cached: the model is about 1.6 GB)
# ---------------------------------------------------------------------------

# jobs_model_sha256 MODEL: print the model's SHA-256 without re-hashing it on
# every run. Sources, in order:
#   1. the installer's marker <model_dir>/.<model_name>.sha256-verified when it
#      is not older than the model and starts with a 64-hex digest;
#   2. $(config_data_dir)/cache/model-sha256.json, keyed by absolute path and
#      checked against size and mtime;
#   3. hashing the file, then storing the result in that cache.
# Dies E_DEPENDENCY when the model is missing.
jobs_model_sha256() {
  local model="${1:-}" marker tok="" abs meta size mtime cache sha=""
  if [[ -z "${model}" || ! -f "${model}" || ! -r "${model}" ]]; then
    die "${E_DEPENDENCY}" "whisper model not found: ${model:-<unset>} (run install.sh or set model in settings)"
  fi
  marker="$(dirname -- "${model}")/.$(basename -- "${model}").sha256-verified"
  if [[ -f "${marker}" && ! "${marker}" -ot "${model}" ]]; then
    read -r tok _ <"${marker}" || true
    if [[ "${tok}" =~ ^[a-f0-9]{64}$ ]]; then
      printf '%s\n' "${tok}"
      return 0
    fi
  fi
  abs="$(readlink -f -- "${model}")" || die "${E_DEPENDENCY}" "cannot resolve model path: ${model}"
  meta="$(stat -L -c '%s %Y' -- "${abs}")" || die "${E_DEPENDENCY}" "cannot stat model: ${abs}"
  size="${meta% *}"
  mtime="${meta#* }"
  cache="$(config_data_dir)/cache/model-sha256.json"
  if [[ -f "${cache}" ]]; then
    sha="$(jq -r --arg k "${abs}" --argjson s "${size}" --argjson m "${mtime}" '
      (.[$k] // {}) | select(.size == $s and .mtime == $m) | .sha256 // empty
    ' "${cache}" 2>/dev/null)" || sha=""
    if [[ "${sha}" =~ ^[a-f0-9]{64}$ ]]; then
      printf '%s\n' "${sha}"
      return 0
    fi
  fi
  log_info "computing the model checksum once for ${abs##*/} (cached afterwards)"
  sha="$(sha256_file "${abs}")" || exit "$?"
  _jobs_wait_lock "${cache}.lock" _jobs_model_cache_store "${cache}" "${abs}" "${size}" "${mtime}" "${sha}" ||
    log_warn "could not update the model checksum cache: ${cache}"
  printf '%s\n' "${sha}"
}

# _jobs_model_cache_store CACHE KEY SIZE MTIME SHA: merge one entry into the
# cache file. An unreadable or invalid cache is replaced.
_jobs_model_cache_store() {
  local cache="$1" key="$2" size="$3" mtime="$4" sha="$5" cur='{}' out
  if [[ -f "${cache}" ]] && jq -e 'type == "object"' "${cache}" >/dev/null 2>&1; then
    cur="$(<"${cache}")"
  fi
  out="$(jq --arg k "${key}" --argjson s "${size}" --argjson m "${mtime}" --arg h "${sha}" \
    '.[$k] = {size: $s, mtime: $m, sha256: $h}' <<<"${cur}")" || return "${E_GENERAL}"
  printf '%s\n' "${out}" | atomic_write "${cache}"
}

# ---------------------------------------------------------------------------
# Input discovery
# ---------------------------------------------------------------------------

# jobs_discover DIR: print the supported videos under DIR (recursive) as
# NUL-terminated paths in a stable byte order. Skips hidden files and
# directories (so .dousub/) and anything inside Review/ or Output/. Paths may
# contain spaces, newlines or CJK; read them with `mapfile -d ''`.
jobs_discover() {
  local dir="${1:-}" f
  [[ -d "${dir}" ]] || die "${E_NOT_FOUND}" "directory not found: ${dir}"
  {
    find "${dir}" -mindepth 1 \
      \( -type d \( -name Review -o -name Output -o -name '.*' \) -prune \) -o \
      \( -type f ! -name '.*' -print0 \) ||
      log_warn "some folders under ${dir} could not be read"
  } | while IFS= read -r -d '' f; do
    if media_is_supported "${f}"; then
      printf '%s\0' "${f}"
    fi
  done | LC_ALL=C sort -z
}

# ---------------------------------------------------------------------------
# Per-video pipeline
# ---------------------------------------------------------------------------

# Stages in order. Each is skipped when its output is already valid, and once
# a stage runs every later stage runs too, so a resume redoes only what is
# missing and never mixes stale output with new output.
readonly JOBS_STAGES="probe extract transcribe normalize"

# Last "error:" message captured by _jobs_capture.
JOBS_ERR=""

# jobs_lock_free LOCKFILE: succeed when no process holds the lock.
jobs_lock_free() {
  local lock="$1" fd
  [[ -e "${lock}" ]] || return 0
  exec {fd}<"${lock}" || return 0
  if flock -n "${fd}"; then
    exec {fd}>&-
    return 0
  fi
  exec {fd}>&-
  return 1
}

# _jobs_capture VAR CMD...: run CMD in a subshell (so `die` only ends CMD),
# store its stdout in VAR, replay its stderr and keep the last "error:" line
# in JOBS_ERR. Returns CMD's status.
_jobs_capture() {
  local __var="$1" __errf __out="" __rc=0
  shift
  __errf="$(mktemp)" || return "${E_GENERAL}"
  __out="$("$@" 2>"${__errf}")" || __rc=$?
  cat -- "${__errf}" >&2
  JOBS_ERR="$(sed -n 's/^error: //p' -- "${__errf}" | tail -n 1)"
  JOBS_ERR="${JOBS_ERR%"${JOBS_ERR##*[![:space:]]}"}"
  rm -f -- "${__errf}"
  printf -v "${__var}" '%s' "${__out}"
  return "${__rc}"
}

# _jobs_result JOB_ID STATE ACTION MESSAGE MEDIA_NAME: print one compact
# result line. Empty JOB_ID, STATE or MEDIA_NAME become null.
_jobs_result() {
  jq -cn --arg id "$1" --arg state "$2" --arg action "$3" --arg msg "$4" --arg name "$5" '
    def nul: if . == "" then null else . end;
    {job_id: ($id | nul), state: ($state | nul), action: $action, message: $msg,
     media_name: ($name | nul)}'
}

# _jobs_log WS ID MESSAGE: append a timestamped line to processing.log.
_jobs_log() {
  printf '%s %s\n' "$(now_iso)" "$3" >>"$(job_dir "$1" "$2")/processing.log" 2>/dev/null || true
}

# _jobs_output_name WS STEM ID: STEM, or STEM-<first 6 of ID> when another
# job already uses STEM or Output/STEM exists. Call under the naming lock.
_jobs_output_name() {
  local ws="$1" stem="$2" id="$3" taken=""
  local -a files=()
  mapfile -d '' files < <(find "$(ws_jobs_dir "${ws}")" -mindepth 2 -maxdepth 2 -name job.json -type f -print0 2>/dev/null)
  if ((${#files[@]})); then
    taken="$(jq -r --arg id "${id}" 'select(.job_id != $id) | .output_name // empty' "${files[@]}" 2>/dev/null)" || true
  fi
  if grep -Fxq -- "${stem}" <<<"${taken}" || [[ -e "$(ws_output_dir "${ws}")/${stem}" ]]; then
    printf '%s-%s\n' "${stem}" "${id:0:6}"
  else
    printf '%s\n' "${stem}"
  fi
}

# _jobs_create_record WS ID PATH VIDEO_SHA MODEL_SHA ENGINE_VERSION: write a
# new QUEUED job.json with input, settings and a unique output_name.
_jobs_create_record() {
  local ws="$1" id="$2" path="$3" vsha="$4" msha="$5" engine="$6" name stem size out json
  name="${path##*/}"
  stem="$(safe_stem "${name}")"
  size="$(stat -L -c %s -- "${path}")" || die "${E_INPUT}" "cannot stat ${path}"
  out="$(_jobs_output_name "${ws}" "${stem}" "${id}")"
  json="$(jq -cn --arg path "${path}" --arg name "${name}" --arg stem "${stem}" --arg sha "${vsha}" \
    --argjson size "${size}" --arg src "$(cfg source)" --arg tgt "$(cfg target)" \
    --arg model "$(cfg model)" --arg msha "${msha}" --arg engine "${engine}" --arg out "${out}" '{
      state: "QUEUED",
      input: {path: $path, name: $name, stem: $stem, sha256: $sha, size_bytes: $size},
      media: null,
      settings: {source: $src, target: $tgt, model: $model, model_sha256: $msha, engine_version: $engine},
      draft_sha256: null,
      output_name: $out,
      stage: null
    }')" || die "${E_GENERAL}" "failed to build job record"
  job_create "${ws}" "${id}" "${json}"
}

# _jobs_stage_done WS ID STAGE: succeed when STAGE's output is present and valid.
_jobs_stage_done() {
  local ws="$1" id="$2" dir f want
  dir="$(job_dir "${ws}" "${id}")"
  f="${dir}/job.json"
  case "$3" in
    probe) jq -e '.media.duration_ms | type == "number" and . > 0' "${f}" >/dev/null 2>&1 ;;
    extract) [[ -s "${dir}/audio.wav" ]] || _jobs_stage_done "${ws}" "${id}" transcribe ;;
    transcribe)
      [[ -f "${dir}/raw.srt" ]] &&
        jq -e '.transcription | type == "array"' "${dir}/raw.json" >/dev/null 2>&1
      ;;
    normalize)
      [[ -f "${dir}/draft.json" ]] || return 1
      want="$(jq -r '.draft_sha256 // ""' "${f}" 2>/dev/null)" || return 1
      [[ -n "${want}" && "$(sha256_file "${dir}/draft.json")" == "${want}" ]]
      ;;
    *) return 1 ;;
  esac
}

# Stage runners. Each runs in its own subshell through _jobs_capture, so a
# `die` ends only the stage; failures are explicit because errexit is off there.

_jobs_stage_probe() {
  local ws="$1" id="$2" path probe
  path="$(job_get "${ws}" "${id}" .input.path)" || exit "$?"
  probe="$(media_probe "${path}")" || exit "$?"
  media_require_audio "${probe}" "${path##*/}"
  job_update "${ws}" "${id}" '.media = ($p | {duration_ms, audio_stream_index, audio_ordinal,
    audio_start_ms, video_start_ms, format_start_ms, offset_ms})' --argjson p "${probe}"
}

_jobs_stage_extract() {
  local ws="$1" id="$2" path ordinal
  path="$(job_get "${ws}" "${id}" .input.path)" || exit "$?"
  ordinal="$(job_get "${ws}" "${id}" '.media.audio_ordinal // 0')" || exit "$?"
  media_extract_audio "${path}" "$(job_dir "${ws}" "${id}")/audio.wav" "${ordinal}"
}

_jobs_stage_transcribe() {
  local ws="$1" id="$2" dir src threads prompt model
  dir="$(job_dir "${ws}" "${id}")"
  src="$(job_get "${ws}" "${id}" .settings.source)" || exit "$?"
  model="$(cfg model)" || exit "$?"
  threads="$(cfg threads)" || exit "$?"
  prompt="$(transcribe_prompt_for "${src}")" || exit "$?"
  transcribe_run "${dir}/audio.wav" "${dir}/raw" "${src}" "${model}" "${threads:-0}" "${prompt}" \
    "$(transcribe_dtw_for "${model}")"
}

_jobs_stage_normalize() {
  local ws="$1" id="$2" dir offset duration cues draft sha
  dir="$(job_dir "${ws}" "${id}")"
  offset="$(job_get "${ws}" "${id}" '.media.offset_ms // 0')" || exit "$?"
  duration="$(job_get "${ws}" "${id}" .media.duration_ms)" || exit "$?"
  cues="$(transcribe_normalize "${dir}/raw.json" "${offset}" "${duration}")" || exit "$?"
  # Build the whole draft first: piping straight into atomic_write would
  # publish an empty draft.json if building failed.
  draft="$(transcribe_build_draft "${dir}/job.json" "${cues}")" || exit "$?"
  printf '%s\n' "${draft}" | atomic_write "${dir}/draft.json" || exit "$?"
  sha="$(sha256_file "${dir}/draft.json")" || exit "$?"
  job_update "${ws}" "${id}" '.draft_sha256 = $d' --arg d "${sha}"
}

# _jobs_stage_failed WS ID STAGE RC MESSAGE: clean up partial output, record
# FAILED with an error and a recovery hint, print the result line and return
# the exit code (E_INPUT for bad input, E_DEPENDENCY, else E_GENERAL).
_jobs_stage_failed() {
  local ws="$1" id="$2" stage="$3" rc="$4" msg="$5" dir rec code path
  dir="$(job_dir "${ws}" "${id}")"
  [[ -n "${msg}" ]] || msg="${stage} failed (exit ${rc})"
  if [[ "${stage}" == transcribe ]]; then
    rm -f -- "${dir}/raw.json" "${dir}/raw.srt"
  fi
  path="$(job_get "${ws}" "${id}" .input.path 2>/dev/null)" || path=""
  case "${rc}" in
    "${E_INPUT}")
      code="${E_INPUT}"
      if [[ "${msg}" == "no audio stream"* ]]; then
        rec="the video has no audio track, so there is nothing to transcribe; use a version with sound (it becomes a new job)"
      else
        rec="the video cannot be decoded; re-export or re-download it and run dousub process again (it becomes a new job)"
      fi
      ;;
    "${E_NOT_FOUND}")
      code="${E_INPUT}"
      rec="restore ${path:-the input video}, then run: dousub retry ${id}"
      ;;
    "${E_DEPENDENCY}")
      code="${E_DEPENDENCY}"
      rec="run dousub doctor, fix the dependency, then run: dousub retry ${id}"
      ;;
    *)
      code="${E_GENERAL}"
      rec="dousub retry ${id}"
      ;;
  esac
  _jobs_log "${ws}" "${id}" "FAILED at ${stage}: ${msg}"
  job_set_state "${ws}" "${id}" FAILED "${stage} failed" "${msg}" "${rec}" || return "$?"
  log_info "next: ${rec}"
  _jobs_result "${id}" FAILED failed "${msg}" "$(job_get "${ws}" "${id}" .input.name)"
  return "${code}"
}

# _jobs_on_signal WS ID: INT/TERM handler while the work lock is held. The
# state stays TRANSCRIBING; exiting closes the lock so the next run resumes.
_jobs_on_signal() {
  _jobs_log "$1" "$2" "interrupted; state left TRANSCRIBING for resume"
  log_warn "interrupted: job $2 will resume on the next 'dousub batch', 'dousub process' or 'dousub retry $2'"
  exit 130
}

# _jobs_run_locked WS ID PATH VIDEO_SHA MODEL_SHA ENGINE RETRY_FAILED: the
# pipeline body, run while holding the job work lock. Prints one result line.
_jobs_run_locked() {
  local ws="$1" id="$2" path="$3" vsha="$4" msha="$5" engine="$6" retry="$7"
  local dir state name action=resumed stage force=0 out rc cues keep
  dir="$(job_dir "${ws}" "${id}")"
  # shellcheck disable=SC2064  # expand WS and ID now: the trap may fire outside this scope
  trap "_jobs_on_signal $(printf '%q' "${ws}") $(printf '%q' "${id}")" INT TERM

  if ! job_exists "${ws}" "${id}"; then
    _jobs_wait_lock "$(ws_jobs_dir "${ws}")/.naming.lock" \
      _jobs_create_record "${ws}" "${id}" "${path}" "${vsha}" "${msha}" "${engine}" || return "$?"
    action=processed
  fi
  state="$(job_get "${ws}" "${id}" .state)" || return "$?"
  name="$(job_get "${ws}" "${id}" .input.name)" || return "$?"
  case "${state}" in
    "${S_QUEUED}" | "${S_TRANSCRIBING}") ;;
    "${S_FAILED}")
      if [[ "${retry}" != 1 ]]; then
        _jobs_result "${id}" "${state}" skipped "previously failed: $(job_get "${ws}" "${id}" .error); run: dousub retry ${id}" "${name}"
        return 0
      fi
      job_set_state "${ws}" "${id}" "${S_QUEUED}" "retry requested" || return "$?"
      state="${S_QUEUED}"
      ;;
    *)
      _jobs_result "${id}" "${state}" skipped "already processed (${state})" "${name}"
      return 0
      ;;
  esac

  export DOUSUB_TOOL_LOG="${dir}/processing.log"
  if [[ "${state}" == "${S_QUEUED}" ]]; then
    job_set_state "${ws}" "${id}" "${S_TRANSCRIBING}" "processing started" || return "$?"
  else
    log_info "job ${id}: resuming an interrupted run"
  fi
  job_update "${ws}" "${id}" '.attempts = ((.attempts // 0) + 1)' || return "$?"
  _jobs_log "${ws}" "${id}" "attempt $(job_get "${ws}" "${id}" .attempts): ${path}"

  for stage in ${JOBS_STAGES}; do
    if ((!force)) && _jobs_stage_done "${ws}" "${id}" "${stage}"; then
      _jobs_log "${ws}" "${id}" "stage ${stage}: reusing existing output"
      continue
    fi
    force=1
    log_info "job ${id}: ${stage} ${name}"
    _jobs_log "${ws}" "${id}" "stage ${stage}: running"
    job_update "${ws}" "${id}" '.stage = $s' --arg s "${stage}" || return "$?"
    rc=0
    _jobs_capture out "_jobs_stage_${stage}" "${ws}" "${id}" || rc=$?
    if ((rc)); then
      _jobs_stage_failed "${ws}" "${id}" "${stage}" "${rc}" "${JOBS_ERR}"
      return "$?"
    fi
  done

  keep="$(cfg keep_wav)"
  if [[ "${keep}" != true ]]; then
    rm -f -- "${dir}/audio.wav"
  fi
  cues="$(jq '.cues | length' "${dir}/draft.json")" || return "${E_GENERAL}"
  if ((cues == 0)); then
    log_warn "job ${id}: no speech was recognised in ${name}; the reviewer must confirm the clip has no dialogue"
    _jobs_log "${ws}" "${id}" "empty transcription (flags.empty_result)"
  fi
  job_set_state "${ws}" "${id}" "${S_PENDING_REVIEW}" "draft ready (${cues} cues)" || return "$?"
  _jobs_log "${ws}" "${id}" "draft ready: ${cues} cues"
  _jobs_result "${id}" "${S_PENDING_REVIEW}" "${action}" "draft ready: ${cues} cues" "${name}"
}

# _jobs_process_inner WS VIDEO RETRY_FAILED EXPECT_ID: see jobs_process_one.
_jobs_process_inner() {
  local ws="$1" video="$2" retry="$3" expect="$4"
  local abs name vsha="" msha="" engine="" id state lock out="" rc=0
  name="${video##*/}"
  if [[ ! -e "${video}" ]]; then
    log_error "video not found: ${video}"
    _jobs_result "" "" failed "video not found: ${video}" "${name}"
    return "${E_NOT_FOUND}"
  fi
  if [[ ! -f "${video}" ]] || ! media_is_supported "${name}"; then
    log_error "not a supported video file (${MEDIA_EXTENSIONS}): ${video}"
    _jobs_result "" "" failed "not a supported video file (${MEDIA_EXTENSIONS}): ${name}" "${name}"
    return "${E_INPUT}"
  fi
  abs="$(readlink -f -- "${video}")"
  name="${abs##*/}"
  if ! _jobs_capture vsha sha256_file "${abs}"; then
    _jobs_result "" "" failed "cannot read video: ${name}" "${name}"
    return "${E_INPUT}"
  fi
  if ! _jobs_capture msha jobs_model_sha256 "$(cfg model)"; then
    _jobs_result "" "" failed "${JOBS_ERR:-cannot read the whisper model}" "${name}"
    return "${E_DEPENDENCY}"
  fi
  id="$(job_id_compute "${vsha}" "$(cfg source)" "$(cfg target)" "${msha}")"
  if [[ -n "${expect}" && "${id}" != "${expect}" ]]; then
    log_error "job ${expect}: the model or language settings changed since the job was created (now job ${id})"
    _jobs_result "${expect}" "" failed "model or language settings changed since the job was created; run dousub process to start a new job" "${name}"
    return "${E_STATE}"
  fi

  # Cheap checks before taking the lock: finished jobs are skipped, and a job
  # another process is working on is reported as busy.
  lock="$(job_lock_path "${ws}" "${id}")"
  if job_exists "${ws}" "${id}"; then
    state="$(job_get "${ws}" "${id}" .state)" || return "$?"
    case "${state}" in
      "${S_PENDING_REVIEW}" | "${S_PREPARED}" | "${S_NEEDS_ATTENTION}" | "${S_COMPLETED}")
        _jobs_result "${id}" "${state}" skipped "already processed (${state})" "${name}"
        return 0
        ;;
    esac
  fi
  if ! jobs_lock_free "${lock}"; then
    _jobs_result "${id}" "${state:-}" busy "another dousub process is working on this job" "${name}"
    return 0
  fi

  if ! _jobs_capture engine transcribe_engine_version; then
    _jobs_result "" "" failed "${JOBS_ERR:-whisper-cli is not available}" "${name}"
    return "${E_DEPENDENCY}"
  fi
  out="$(with_lock "${lock}" _jobs_run_locked "${ws}" "${id}" "${abs}" "${vsha}" "${msha}" "${engine}" "${retry}")" || rc=$?
  if [[ -z "${out}" && "${rc}" -eq "${E_LOCKED}" ]]; then
    _jobs_result "${id}" "${state:-}" busy "another dousub process is working on this job" "${name}"
    return 0
  fi
  if [[ -z "${out}" ]]; then
    _jobs_result "${id}" "$(job_get "${ws}" "${id}" .state 2>/dev/null)" failed "internal error while processing (exit ${rc})" "${name}"
    return "${E_GENERAL}"
  fi
  printf '%s\n' "${out##*$'\n'}"
  return "${rc}"
}

# jobs_process_one WS VIDEO [RETRY_FAILED=0] [EXPECT_ID]: run the per-video
# pipeline for VIDEO (config must be loaded) and print one JSON line
#   {job_id, state, action, message, media_name}
# where action is processed, resumed, skipped, busy or failed. Returns 0
# unless the action is failed. With RETRY_FAILED=1 a FAILED job is rerun;
# EXPECT_ID makes the run fail unless VIDEO still maps to that job.
# Never exits the calling shell: every failure becomes a result line.
jobs_process_one() {
  local ws="$1" video="$2" retry="${3:-0}" expect="${4:-}" out="" rc=0
  out="$(_jobs_process_inner "${ws}" "${video}" "${retry}" "${expect}")" || rc=$?
  if [[ -z "${out}" ]]; then
    ((rc)) || rc="${E_GENERAL}"
    out="$(_jobs_result "" "" failed "internal error while processing (exit ${rc})" "${video##*/}")"
  fi
  printf '%s\n' "${out##*$'\n'}"
  return "${rc}"
}

# ---------------------------------------------------------------------------
# dousub process / batch
# ---------------------------------------------------------------------------

# Set by _jobs_parse_opts.
JOBS_RETRY_FAILED=0
declare -ga JOBS_ARGS=()

# _jobs_parse_opts CMD ARGS...: parse the options shared by process and batch
# into config flags, JOBS_RETRY_FAILED and positional JOBS_ARGS.
_jobs_parse_opts() {
  local cmd="$1"
  shift
  JOBS_RETRY_FAILED=0
  JOBS_ARGS=()
  while (($#)); do
    case "$1" in
      --source | --target)
        (($# >= 2)) || die "${E_USAGE}" "${cmd}: $1 needs a value"
        config_set_flag "${1#--}" "$2"
        shift
        ;;
      --threads)
        if (($# < 2)) || ! is_uint "$2"; then
          die "${E_USAGE}" "${cmd}: --threads needs a non-negative integer"
        fi
        config_set_flag_json threads "$2"
        shift
        ;;
      --keep-wav) config_set_flag_json keep_wav true ;;
      --retry-failed) JOBS_RETRY_FAILED=1 ;;
      --)
        shift
        JOBS_ARGS+=("$@")
        return 0
        ;;
      -*) die "${E_USAGE}" "${cmd}: unknown option $1 (see dousub ${cmd} --help)" ;;
      *) JOBS_ARGS+=("$1") ;;
    esac
    shift
  done
}

_jobs_usage_process() {
  cat <<'EOF_USAGE'
Usage: dousub process FILE [options]

Transcribe one video (mp4, mov, mkv, webm) into a draft awaiting review.
A video that was already processed with the same languages and model is
skipped; an interrupted job is resumed.

Options
  --source LANG     Spoken language (default from settings, zh)
  --target LANG     Translation language (default from settings, id)
  --threads N       whisper-cli threads (0 = whisper default)
  --keep-wav        Keep the extracted audio.wav in the job folder
  --retry-failed    Rerun the job if it previously FAILED
  -h, --help        Show this help

Prints the job ID, or with --json:
  {"job_id", "state", "action": "processed|resumed|skipped|busy|failed", "message"}
EOF_USAGE
}

# _jobs_print_result RESULT_JSON: print a process result on stdout.
_jobs_print_result() {
  local res="$1" id action msg
  if [[ "${DOUSUB_JSON:-0}" == 1 ]]; then
    jq '{job_id, state, action, message}' <<<"${res}"
    return 0
  fi
  id="$(jq -r '.job_id // ""' <<<"${res}")"
  action="$(jq -r '.action' <<<"${res}")"
  msg="$(jq -r '.message' <<<"${res}")"
  case "${action}" in
    processed | resumed | skipped) log_info "${id:+job ${id}: }${action}: ${msg}" ;;
    busy) log_warn "${id:+job ${id}: }busy: ${msg}" ;;
  esac
  if [[ -n "${id}" ]]; then
    printf '%s\n' "${id}"
  fi
}

# dousub process FILE [--source X] [--target Y] [--threads N] [--keep-wav] [--retry-failed]
cmd_process() {
  local a
  for a in "$@"; do
    [[ "${a}" == -- ]] && break
    case "${a}" in
      -h | --help)
        _jobs_usage_process
        return 0
        ;;
    esac
  done
  _jobs_parse_opts process "$@"
  ((${#JOBS_ARGS[@]} == 1)) || die "${E_USAGE}" "usage: dousub process FILE [options] (use dousub batch DIR for a folder)"
  local ws res rc=0
  ws="$(workspace_require)" || exit "$?"
  config_load
  res="$(jobs_process_one "${ws}" "${JOBS_ARGS[0]}" "${JOBS_RETRY_FAILED}")" || rc=$?
  _jobs_print_result "${res}"
  return "${rc}"
}

_jobs_usage_batch() {
  cat <<'EOF_USAGE'
Usage: dousub batch DIR [options]

Transcribe every video (mp4, mov, mkv, webm) under DIR, one at a time.
Hidden files and the Review/, Output/ and .dousub/ folders are skipped.
Finished jobs are skipped, interrupted jobs are resumed, and a failure does
not stop the batch. Progress goes to stderr; the summary goes to stdout.

Options
  --source LANG     Spoken language (default from settings, zh)
  --target LANG     Translation language (default from settings, id)
  --threads N       whisper-cli threads (0 = whisper default)
  --keep-wav        Keep the extracted audio.wav in each job folder
  --retry-failed    Rerun jobs that previously FAILED
  -h, --help        Show this help

Exit status is 1 when any video failed. With --json the summary is
  {"processed", "skipped", "resumed", "busy", "failed",
   "jobs": [{"job_id", "media_name", "state", "action", "message"}]}
EOF_USAGE
}

# _jobs_batch_summary RESULT_LINES: print the batch summary JSON.
_jobs_batch_summary() {
  jq -s '{
    processed: map(select(.action == "processed")) | length,
    skipped: map(select(.action == "skipped")) | length,
    resumed: map(select(.action == "resumed")) | length,
    busy: map(select(.action == "busy")) | length,
    failed: map(select(.action == "failed")) | length,
    jobs: map({job_id, media_name, state, action, message})
  }' <<<"$1"
}

# _jobs_batch_table SUMMARY_JSON: human-readable batch summary.
_jobs_batch_table() {
  jq -r '
    def clean: tostring | gsub("[[:cntrl:]]"; "?");
    def pad($n): clean | . + (" " * ($n - length));
    ("JOB       STATE            ACTION     NAME"),
    (.jobs[] | "\((.job_id // "-")[0:8] | pad(8))  \((.state // "-") | pad(15))  \(.action | pad(9))  \(.media_name // "-" | clean)"
      + (if .action == "failed" or .action == "busy" then "\n          \(.action): \(.message | clean)" else "" end)),
    "",
    "\(.jobs | length) videos: \(.processed) processed, \(.resumed) resumed, \(.skipped) skipped, \(.busy) busy, \(.failed) failed"
  ' <<<"$1"
}

# dousub batch DIR [--source X] [--target Y] [--threads N] [--keep-wav] [--retry-failed]
cmd_batch() {
  local a
  for a in "$@"; do
    [[ "${a}" == -- ]] && break
    case "${a}" in
      -h | --help)
        _jobs_usage_batch
        return 0
        ;;
    esac
  done
  _jobs_parse_opts batch "$@"
  ((${#JOBS_ARGS[@]} == 1)) || die "${E_USAGE}" "usage: dousub batch DIR [options]"
  local dir="${JOBS_ARGS[0]}" ws res summary i total
  [[ -d "${dir}" ]] || die "${E_NOT_FOUND}" "directory not found: ${dir}"
  ws="$(workspace_require)" || exit "$?"
  config_load
  local -a files=() results=()
  mapfile -d '' files < <(jobs_discover "${dir}")
  total="${#files[@]}"
  if ((total == 0)); then
    log_info "no videos (${MEDIA_EXTENSIONS}) found under ${dir}"
    if [[ "${DOUSUB_JSON:-0}" == 1 ]]; then
      _jobs_batch_summary ""
    else
      printf 'No videos (%s) found under %s\n' "${MEDIA_EXTENSIONS}" "${dir}"
    fi
    return 0
  fi
  for ((i = 0; i < total; i++)); do
    log_info "[$((i + 1))/${total}] ${files[i]##*/} ..."
    res="$(jobs_process_one "${ws}" "${files[i]}" "${JOBS_RETRY_FAILED}")" || true
    results+=("${res}")
    log_info "[$((i + 1))/${total}] $(jq -r '"\(.action): \(.message)"' <<<"${res}")"
  done
  summary="$(_jobs_batch_summary "$(printf '%s\n' "${results[@]}")")"
  if [[ "${DOUSUB_JSON:-0}" == 1 ]]; then
    printf '%s\n' "${summary}"
  else
    _jobs_batch_table "${summary}"
  fi
  if [[ "$(jq -r .failed <<<"${summary}")" != 0 ]]; then
    return "${E_GENERAL}"
  fi
}

# ---------------------------------------------------------------------------
# dousub status
# ---------------------------------------------------------------------------

_jobs_usage_status() {
  cat <<'EOF_USAGE'
Usage: dousub status [JOB_ID] [--state STATE]

Without JOB_ID: list every job (short ID, state, last update, name, and the
error or next step when one applies). With --json, print
  {"workspace", "counts": {STATE: N}, "jobs": [{"job_id", "state", "media_name",
   "output_name", "updated_at", "error", "recovery", "has_review", "interrupted"}]}
With JOB_ID (a unique prefix is enough): a readable summary, or the full
job.json with --json.

Options
  --state STATE   Only list jobs in STATE (QUEUED, TRANSCRIBING, PENDING_REVIEW,
                  PREPARED, COMPLETED, NEEDS_ATTENTION, FAILED)
  -h, --help      Show this help

A TRANSCRIBING job that no process is working on is marked interrupted;
'dousub retry JOB_ID' or the next batch resumes it.
EOF_USAGE
}

# _jobs_has_review WS ID: succeed when a reviewed.json exists for the job.
_jobs_has_review() {
  [[ -f "$(job_dir "$1" "$2")/reviewed.json" || -f "$(ws_review_dir "$1")/$2/reviewed.json" ]]
}

# jobs_status_json WS [STATE]: print the status document (docs/json-contract.md).
# Counts cover every job; STATE only filters the job list.
jobs_status_json() {
  local ws="$1" want="${2:-}" f d id reviewed interrupted
  local -a files=() rev_ids=() int_ids=() transcribing=()
  mapfile -d '' files < <(find "$(ws_jobs_dir "${ws}")" -mindepth 2 -maxdepth 2 -name job.json -type f -print0 2>/dev/null)
  for f in "$(ws_jobs_dir "${ws}")"/*/reviewed.json "$(ws_review_dir "${ws}")"/*/reviewed.json; do
    [[ -f "${f}" ]] || continue
    d="${f%/reviewed.json}"
    rev_ids+=("${d##*/}")
  done
  if ((${#files[@]})); then
    mapfile -t transcribing < <(jq -r 'select(.state == "TRANSCRIBING") | .job_id' "${files[@]}" 2>/dev/null)
  else
    files=(/dev/null) # jq -n reads stdin when given no files
  fi
  for id in "${transcribing[@]}"; do
    job_id_valid "${id}" || continue
    if jobs_lock_free "$(job_lock_path "${ws}" "${id}")"; then
      int_ids+=("${id}")
    fi
  done
  reviewed="$(jq -cn '$ARGS.positional' --args "${rev_ids[@]}")"
  interrupted="$(jq -cn '$ARGS.positional' --args "${int_ids[@]}")"
  jq -n --arg ws "${ws}" --arg want "${want}" --argjson reviewed "${reviewed}" \
    --argjson interrupted "${interrupted}" --arg states "${JOB_STATES}" '
    [inputs] | sort_by(.created_at, .job_id) as $all
    | {
        workspace: $ws,
        counts: (reduce $all[] as $j
                   (($states | split(" ") | map({key: ., value: 0}) | from_entries);
                    .[$j.state] += 1)),
        jobs: [ $all[]
                | select($want == "" or .state == $want)
                | {job_id, state,
                   media_name: (.input.name // null),
                   output_name: (.output_name // null),
                   updated_at: (.updated_at // null),
                   error: (.error // null),
                   recovery: (.recovery // null),
                   has_review: (.job_id as $id | $reviewed | index($id) != null),
                   interrupted: (.job_id as $id | $interrupted | index($id) != null)} ]
      }
  ' "${files[@]}" || die "${E_STATE}" "a job record under $(ws_jobs_dir "${ws}") is corrupt"
}

# _jobs_status_table STATUS_JSON: compact human-readable job list.
_jobs_status_table() {
  jq -r '
    def clean: tostring | gsub("[[:cntrl:]]"; "?");
    def pad($n): clean | . + (" " * ($n - length));
    if (.jobs | length) == 0 then
      "No jobs in \(.workspace | clean)."
    else
      "ID        STATE            UPDATED               NAME",
      (.jobs[]
        | "\(.job_id[0:8])  \(.state | pad(15))  \(.updated_at // "-" | pad(20))  \(.media_name // "-" | clean)"
          + (if .interrupted then "\n          interrupted: run dousub retry \(.job_id[0:8]) or rerun the batch to resume"
             elif .error != null then "\n          error: \(.error | clean)"
               + (if .recovery != null then "\n          next: \(.recovery | clean)" else "" end)
             else "" end)),
      "",
      ((.counts | to_entries | map(select(.value > 0)) | map("\(.value) \(.key)") | join(", ")) as $c
       | "\(.counts | add) jobs: \($c)")
    end
  ' <<<"$1"
}

# _jobs_status_one WS ID: readable summary of one job.
_jobs_status_one() {
  local ws="$1" id="$2" has_review=false interrupted=false state
  _jobs_has_review "${ws}" "${id}" && has_review=true
  state="$(job_get "${ws}" "${id}" .state)"
  if [[ "${state}" == "${S_TRANSCRIBING}" ]] && jobs_lock_free "$(job_lock_path "${ws}" "${id}")"; then
    interrupted=true
  fi
  job_read "${ws}" "${id}" | jq -r --argjson rev "${has_review}" --argjson int "${interrupted}" '
    def clean: tostring | gsub("[[:cntrl:]]"; "?");
    def row($k; $v): if $v == null or $v == "" then empty else "\($k | . + (" " * (11 - length)))\($v | clean)" end;
    row("Job:"; .job_id),
    row("State:"; .state + (if $int then " (interrupted)" else "" end)),
    row("Media:"; .input.name),
    row("Input:"; .input.path),
    row("Languages:"; if .settings then "\(.settings.source) -> \(.settings.target)" else null end),
    row("Duration:"; if .media.duration_ms then "\(.media.duration_ms) ms" else null end),
    row("Output:"; .output_name),
    row("Stage:"; .stage),
    row("Attempts:"; .attempts),
    row("Reviewed:"; if $rev then "yes" else "no" end),
    row("Created:"; .created_at),
    row("Updated:"; .updated_at),
    row("Error:"; .error),
    row("Next:"; if $int then "dousub retry \(.job_id)" else .recovery end)
  '
}

# dousub status [JOB_ID] [--state STATE]
cmd_status() {
  local want="" state=""
  while (($#)); do
    case "$1" in
      -h | --help)
        _jobs_usage_status
        return 0
        ;;
      --state)
        (($# >= 2)) || die "${E_USAGE}" "status: --state needs a value"
        state="${2^^}"
        job_state_valid "${state}" || die "${E_USAGE}" "status: unknown state $2 (one of: ${JOB_STATES})"
        shift
        ;;
      -*) die "${E_USAGE}" "status: unknown option $1 (see dousub status --help)" ;;
      *)
        [[ -z "${want}" ]] || die "${E_USAGE}" "status: only one JOB_ID"
        want="$1"
        ;;
    esac
    shift
  done
  local ws id doc
  ws="$(workspace_require)" || exit "$?"
  if [[ -n "${want}" ]]; then
    id="$(job_resolve "${ws}" "${want}")" || exit "$?"
    if [[ "${DOUSUB_JSON:-0}" == 1 ]]; then
      job_read "${ws}" "${id}"
    else
      _jobs_status_one "${ws}" "${id}"
    fi
    return 0
  fi
  doc="$(jobs_status_json "${ws}" "${state}")" || exit "$?"
  if [[ "${DOUSUB_JSON:-0}" == 1 ]]; then
    printf '%s\n' "${doc}"
  else
    _jobs_status_table "${doc}"
  fi
}

# ---------------------------------------------------------------------------
# dousub retry
# ---------------------------------------------------------------------------

_jobs_usage_retry() {
  cat <<'EOF_USAGE'
Usage: dousub retry JOB_ID [--force]

Rerun a FAILED job, or resume an interrupted one (TRANSCRIBING with no
process working on it). Stages whose output is still valid are reused, so
only the failed stage onwards runs again. The input video must still exist
and match the checksum recorded when the job was created.

Options
  --force      Discard the intermediate files (audio.wav, raw.json, raw.srt,
               draft.json) and rerun every stage
  -h, --help   Show this help

Prints the job ID, or with --json {"job_id", "state", "action", "message"}.
EOF_USAGE
}

# _jobs_reset_stages WS ID: remove intermediate output so every stage reruns.
# Never touches reviewed.json or anything under Output/.
_jobs_reset_stages() {
  local dir
  dir="$(job_dir "$1" "$2")"
  rm -f -- "${dir}/audio.wav" "${dir}/raw.json" "${dir}/raw.srt" "${dir}/draft.json"
  job_update "$1" "$2" '.media = null | .draft_sha256 = null | .stage = null'
  _jobs_log "$1" "$2" "retry --force: intermediate output removed"
}

# _jobs_retry_input_check WS ID: verify the recorded input still exists and
# matches its checksum; otherwise record FAILED and die E_INPUT.
_jobs_retry_input_check() {
  local ws="$1" id="$2" path want got="" err rec
  path="$(job_get "${ws}" "${id}" .input.path)"
  want="$(job_get "${ws}" "${id}" .input.sha256)"
  if [[ ! -f "${path}" ]]; then
    err="input video is missing: ${path}"
    rec="restore the video at ${path}, then run: dousub retry ${id}"
  else
    got="$(sha256_file "${path}")" || exit "$?"
    [[ "${got}" == "${want}" ]] && return 0
    err="input video changed since the job was created (sha256 mismatch): ${path}"
    rec="a changed video is a new job: run dousub process on it (or restore the original, then dousub retry ${id})"
  fi
  job_set_state "${ws}" "${id}" "${S_FAILED}" "retry refused" "${err}" "${rec}"
  log_info "next: ${rec}"
  die "${E_INPUT}" "job ${id}: ${err}"
}

# dousub retry JOB_ID [--force]
cmd_retry() {
  local want="" force=0
  while (($#)); do
    case "$1" in
      -h | --help)
        _jobs_usage_retry
        return 0
        ;;
      --force) force=1 ;;
      -*) die "${E_USAGE}" "retry: unknown option $1 (see dousub retry --help)" ;;
      *)
        [[ -z "${want}" ]] || die "${E_USAGE}" "retry: only one JOB_ID"
        want="$1"
        ;;
    esac
    shift
  done
  [[ -n "${want}" ]] || die "${E_USAGE}" "usage: dousub retry JOB_ID [--force]"
  local ws id state lock res rc=0
  ws="$(workspace_require)" || exit "$?"
  id="$(job_resolve "${ws}" "${want}")" || exit "$?"
  state="$(job_get "${ws}" "${id}" .state)" || exit "$?"
  lock="$(job_lock_path "${ws}" "${id}")"
  case "${state}" in
    "${S_FAILED}" | "${S_QUEUED}" | "${S_TRANSCRIBING}")
      jobs_lock_free "${lock}" ||
        die "${E_LOCKED}" "job ${id} is being processed by another dousub process; check again with dousub status"
      ;;
    "${S_PENDING_REVIEW}" | "${S_PREPARED}")
      die "${E_STATE}" "job ${id} is ${state}: transcription already succeeded, so there is nothing to retry (next: dousub review prepare ${id})"
      ;;
    "${S_NEEDS_ATTENTION}")
      die "${E_STATE}" "job ${id} is NEEDS_ATTENTION: the review needs fixing, not the transcription ($(job_get "${ws}" "${id}" .error))"
      ;;
    "${S_COMPLETED}")
      die "${E_STATE}" "job ${id} is COMPLETED and published; it cannot be retried"
      ;;
    *) die "${E_STATE}" "job ${id} has an unknown state: ${state}" ;;
  esac

  # Retry with the languages the job was created with.
  config_set_flag source "$(job_get "${ws}" "${id}" .settings.source)"
  config_set_flag target "$(job_get "${ws}" "${id}" .settings.target)"
  config_load
  _jobs_retry_input_check "${ws}" "${id}"
  if ((force)); then
    with_lock "${lock}" _jobs_reset_stages "${ws}" "${id}" || exit "$?"
  fi
  res="$(jobs_process_one "${ws}" "$(job_get "${ws}" "${id}" .input.path)" 1 "${id}")" || rc=$?
  _jobs_print_result "${res}"
  return "${rc}"
}
