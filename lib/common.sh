# shellcheck shell=bash
# shellcheck disable=SC2034  # constants are consumed by other modules
# lib/common.sh: shared helpers. Sourced by bin/dousub and tests.
# Libraries define functions and constants only; no top-level side effects.

# ---------------------------------------------------------------------------
# Exit codes (documented in docs/usage.md)
# ---------------------------------------------------------------------------
readonly E_OK=0
readonly E_GENERAL=1
readonly E_USAGE=2
readonly E_DEPENDENCY=3
readonly E_INPUT=4
readonly E_VALIDATION=5
readonly E_LOCKED=6
readonly E_NOT_FOUND=7
readonly E_STATE=8

# ---------------------------------------------------------------------------
# Job states
# ---------------------------------------------------------------------------
readonly S_QUEUED=QUEUED
readonly S_TRANSCRIBING=TRANSCRIBING
readonly S_PENDING_REVIEW=PENDING_REVIEW
readonly S_PREPARED=PREPARED
readonly S_COMPLETED=COMPLETED
readonly S_NEEDS_ATTENTION=NEEDS_ATTENTION
readonly S_FAILED=FAILED

readonly DOUSUB_SCHEMA_VERSION=1

# ---------------------------------------------------------------------------
# Logging: always stderr. DOUSUB_LOG_LEVEL: debug|info|warn|error (default info)
# DOUSUB_QUIET=1 suppresses info.
# ---------------------------------------------------------------------------
_log_level_num() {
  case "${1:-info}" in
    debug) echo 10 ;;
    info) echo 20 ;;
    warn) echo 30 ;;
    error) echo 40 ;;
    *) echo 20 ;;
  esac
}

_log() {
  local level="$1"
  shift
  local want
  want="$(_log_level_num "${DOUSUB_LOG_LEVEL:-info}")"
  if [[ "${DOUSUB_QUIET:-0}" == 1 && "${level}" == info ]]; then
    return 0
  fi
  if (( $(_log_level_num "${level}") >= want )); then
    local prefix
    case "${level}" in
      debug) prefix="debug" ;;
      info) prefix="dousub" ;;
      warn) prefix="warning" ;;
      error) prefix="error" ;;
    esac
    printf '%s: %s\n' "${prefix}" "$*" >&2
  fi
}

log_debug() { _log debug "$@"; }
log_info() { _log info "$@"; }
log_warn() { _log warn "$@"; }
log_error() { _log error "$@"; }

# die CODE MESSAGE...: log an error and exit with CODE.
die() {
  local code="$1"
  shift
  log_error "$*"
  exit "${code}"
}

# ---------------------------------------------------------------------------
# Dependencies
# ---------------------------------------------------------------------------

# require_cmd NAME...: fail with E_DEPENDENCY if any command is missing.
require_cmd() {
  local cmd missing=()
  for cmd in "$@"; do
    command -v "${cmd}" >/dev/null 2>&1 || missing+=("${cmd}")
  done
  if ((${#missing[@]})); then
    die "${E_DEPENDENCY}" "missing required command(s): ${missing[*]} (run 'dousub doctor')"
  fi
}

# require_bash5: fail unless running under Bash >= 5.
require_bash5() {
  if ((BASH_VERSINFO[0] < 5)); then
    die "${E_DEPENDENCY}" "Bash 5 or newer is required (found ${BASH_VERSION})"
  fi
}

# ---------------------------------------------------------------------------
# Files
# ---------------------------------------------------------------------------

# sha256_file PATH: print the hex SHA-256 of a file.
sha256_file() {
  local path="$1"
  [[ -f "${path}" ]] || die "${E_NOT_FOUND}" "file not found: ${path}"
  local out
  out="$(sha256sum -- "${path}")" || die "${E_GENERAL}" "sha256sum failed: ${path}"
  printf '%s\n' "${out%% *}"
}

# sha256_string STRING: print the hex SHA-256 of a string (no trailing newline added).
sha256_string() {
  local out
  out="$(printf '%s' "$1" | sha256sum)"
  printf '%s\n' "${out%% *}"
}

# atomic_write DEST: read stdin into a temp file in DEST's directory, fsync-free
# rename into place. Never leaves a partial DEST behind.
atomic_write() {
  local dest="$1" dir tmp
  dir="$(dirname -- "${dest}")"
  mkdir -p -- "${dir}"
  tmp="$(mktemp -- "${dir}/.$(basename -- "${dest}").XXXXXX.tmp")"
  if ! cat >"${tmp}"; then
    rm -f -- "${tmp}"
    die "${E_GENERAL}" "failed to write ${dest}"
  fi
  chmod 0644 -- "${tmp}"
  mv -f -- "${tmp}" "${dest}"
}

# atomic_copy SRC DEST: copy a file atomically.
atomic_copy() {
  local src="$1" dest="$2"
  atomic_write "${dest}" <"${src}"
}

# with_lock LOCKFILE CMD...: run CMD while holding an exclusive non-blocking
# flock on LOCKFILE. Returns E_LOCKED if another process holds it.
with_lock() {
  local lockfile="$1"
  shift
  mkdir -p -- "$(dirname -- "${lockfile}")"
  local fd rc=0
  exec {fd}>>"${lockfile}"
  if ! flock -n "${fd}"; then
    exec {fd}>&-
    log_error "busy: ${lockfile} is locked by another dousub process"
    return "${E_LOCKED}"
  fi
  "$@" || rc=$?
  flock -u "${fd}"
  exec {fd}>&-
  return "${rc}"
}

# ---------------------------------------------------------------------------
# JSON helpers (all JSON via jq)
# ---------------------------------------------------------------------------

# json_valid PATH: succeed if PATH holds valid JSON.
json_valid() {
  jq -e . "$1" >/dev/null 2>&1
}

# json_get PATH FILTER: print a raw jq value (empty string for null).
json_get() {
  jq -r "($2) | if . == null then empty else . end" "$1"
}

# now_iso: current UTC time in ISO-8601.
now_iso() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

# ---------------------------------------------------------------------------
# Misc
# ---------------------------------------------------------------------------

# is_uint VALUE: succeed for a non-negative integer.
is_uint() {
  [[ "$1" =~ ^[0-9]+$ ]]
}

# safe_stem NAME: filesystem-safe stem; keeps Unicode letters, replaces
# path separators, control characters and leading dots.
safe_stem() {
  local name="$1"
  name="${name##*/}"
  if [[ "${name}" == ?*.* ]]; then
    name="${name%.*}"
  fi
  name="$(printf '%s' "${name}" | tr -d '\000-\037' | tr '/\\:*?"<>|' '_________')"
  name="${name#.}"
  [[ -n "${name}" ]] || name="video"
  printf '%s\n' "${name}"
}

# lower STRING
lower() {
  printf '%s\n' "${1,,}"
}
