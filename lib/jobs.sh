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
