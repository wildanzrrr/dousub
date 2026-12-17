# shellcheck shell=bash
# lib/doctor.sh: `dousub doctor [--smoke] [--full]` health checks.
#
# Each check records a name, a status (ok|warn|fail) and a detail. Human
# output is one line per check on stdout; --json prints
# {ok, checks: [{name, status, detail}]}. Exit 0 without failures, else
# E_DEPENDENCY. Uses install_versions_file and install_model_marker from
# lib/install.sh.

# Commands dousub needs at runtime (ffmpeg/ffprobe may be overridden).
readonly -a DOCTOR_COMMANDS=(jq ffmpeg ffprobe flock sha256sum curl)
# whisper-cli flags dousub relies on.
readonly -a DOCTOR_WHISPER_FLAGS=(-ojf -osrt -of)

declare -ga DOCTOR_NAMES=() DOCTOR_STATUS=() DOCTOR_DETAIL=()

# _doctor_add NAME STATUS DETAIL
_doctor_add() {
  DOCTOR_NAMES+=("$1")
  DOCTOR_STATUS+=("$2")
  DOCTOR_DETAIL+=("$3")
}

# _doctor_manifest FILTER: manifest value or nothing (never dies).
_doctor_manifest() {
  local file
  file="$(install_versions_file)"
  [[ -r "${file}" ]] || return 0
  jq -r "($1) // empty" "${file}" 2>/dev/null || true
}

# doctor_resolve_whisper: print the whisper-cli to use. Order:
# $DOUSUB_WHISPER_BIN, $DATA/bin/whisper-cli, then PATH. Returns 1 if none.
doctor_resolve_whisper() {
  local link
  if [[ -n "${DOUSUB_WHISPER_BIN:-}" ]]; then
    printf '%s\n' "${DOUSUB_WHISPER_BIN}"
    return 0
  fi
  link="$(config_data_dir)/bin/whisper-cli"
  if [[ -e "${link}" ]]; then
    printf '%s\n' "${link}"
    return 0
  fi
  command -v whisper-cli 2>/dev/null
}

doctor_check_bash() {
  if ((BASH_VERSINFO[0] >= 5)); then
    _doctor_add bash ok "${BASH_VERSION}"
  else
    _doctor_add bash fail "Bash 5 or newer is required (found ${BASH_VERSION})"
  fi
}

doctor_check_commands() {
  local cmd path
  for cmd in "${DOCTOR_COMMANDS[@]}"; do
    case "${cmd}" in
      ffmpeg) path="${DOUSUB_FFMPEG:-ffmpeg}" ;;
      ffprobe) path="${DOUSUB_FFPROBE:-ffprobe}" ;;
      *) path="${cmd}" ;;
    esac
    if path="$(command -v "${path}" 2>/dev/null)"; then
      _doctor_add "${cmd}" ok "${path}"
    else
      _doctor_add "${cmd}" fail "not found (install it with: sudo apt-get install $(_doctor_package "${cmd}"))"
    fi
  done
}

# _doctor_package CMD: Debian package that provides CMD.
_doctor_package() {
  case "$1" in
    ffprobe) echo ffmpeg ;;
    flock) echo util-linux ;;
    sha256sum) echo coreutils ;;
    *) echo "$1" ;;
  esac
}

# doctor_check_settings: settings files parse and languages validate.
# Returns 1 when config_load cannot be used.
doctor_check_settings() {
  if ! command -v jq >/dev/null 2>&1; then
    _doctor_add settings fail "jq is missing, settings cannot be read"
    return 1
  fi
  local err
  if ! err="$( (config_load) 2>&1)"; then
    _doctor_add settings fail "${err##*error: }"
    return 1
  fi
  config_load
  _doctor_add settings ok "$(config_user_settings_file)"
}

# doctor_check_whisper: resolution, it runs, flags and pinned version.
doctor_check_whisper() {
  local bin help version expected flag missing=()
  if ! bin="$(doctor_resolve_whisper)"; then
    _doctor_add whisper-cli fail "not found (run install.sh, or set DOUSUB_WHISPER_BIN)"
    return 0
  fi
  if [[ ! -x "${bin}" ]] || ! help="$("${bin}" --help 2>&1)"; then
    _doctor_add whisper-cli fail "${bin} does not run"
    return 0
  fi
  for flag in "${DOCTOR_WHISPER_FLAGS[@]}"; do
    [[ "${help}" =~ (^|[[:space:]])${flag}([,[:space:]]|$) ]] || missing+=("${flag}")
  done
  if ((${#missing[@]})); then
    _doctor_add whisper-cli fail "${bin} lacks required flags: ${missing[*]}"
    return 0
  fi
  _doctor_add whisper-cli ok "${bin}"
  version="$("${bin}" --version 2>&1)" || version=""
  version="${version##*version: }"
  version="${version%%$'\n'*}"
  expected="$(_doctor_manifest .whisper_cpp.version)"
  if [[ -z "${version}" ]]; then
    _doctor_add whisper-version warn "--version reported nothing"
  elif [[ -n "${expected}" && "${version}" != "${expected}" ]]; then
    _doctor_add whisper-version warn "${version} (dousub is tested with ${expected})"
  else
    _doctor_add whisper-version ok "${version}"
  fi
}

# doctor_check_model FULL: configured model present, size and checksum.
# FULL=1 re-hashes the model and refreshes the verified marker.
doctor_check_model() {
  local full="$1" model name size sha actual marker
  model="$(cfg model)"
  if [[ ! -f "${model}" || ! -r "${model}" ]]; then
    _doctor_add model fail "${model} not found (run install.sh or install.sh --model-file PATH)"
    return 0
  fi
  name="$(_doctor_manifest .model.name)"
  size="$(_doctor_manifest .model.size_bytes)"
  sha="$(_doctor_manifest .model.sha256)"
  actual="$(stat -c %s -- "${model}")"
  if [[ "$(basename -- "${model}")" != "${name}" || -z "${size}" || -z "${sha}" ]]; then
    _doctor_add model warn "${model} (${actual} bytes) is not the pinned ${name:-model}"
    if ((full)); then
      _doctor_add model-sha256 ok "$(sha256_file "${model}") (not pinned)"
    fi
    return 0
  fi
  if [[ "${actual}" != "${size}" ]]; then
    _doctor_add model fail "${model} has ${actual} bytes, expected ${size}"
    return 0
  fi
  _doctor_add model ok "${model}"
  marker="$(install_model_marker "${model}")"
  if ((full)); then
    actual="$(sha256_file "${model}")"
    if [[ "${actual}" == "${sha}" ]]; then
      if printf '%s\n' "${sha}" | (atomic_write "${marker}") 2>/dev/null; then
        _doctor_add model-sha256 ok "verified now, marker refreshed"
      else
        _doctor_add model-sha256 ok "verified now (marker not writable: ${marker})"
      fi
    else
      _doctor_add model-sha256 fail "checksum mismatch: expected ${sha}, got ${actual} (reinstall the model)"
    fi
  elif [[ ! -f "${marker}" ]]; then
    _doctor_add model-sha256 warn "not verified yet (run dousub doctor --full)"
  elif [[ "$(<"${marker}")" != "${sha}" ]]; then
    _doctor_add model-sha256 warn "marker is for another checksum (run dousub doctor --full)"
  elif [[ "${model}" -nt "${marker}" ]]; then
    _doctor_add model-sha256 warn "model changed after verification (run dousub doctor --full)"
  else
    _doctor_add model-sha256 ok "verified (marker)"
  fi
}

# _doctor_check_dir NAME DIR
_doctor_check_dir() {
  local name="$1" dir="$2"
  if [[ ! -e "${dir}" ]]; then
    _doctor_add "${name}" warn "${dir} does not exist yet"
  elif [[ -d "${dir}" && -w "${dir}" ]]; then
    _doctor_add "${name}" ok "${dir}"
  else
    _doctor_add "${name}" fail "${dir} is not a writable directory"
  fi
}

doctor_check_dirs() {
  _doctor_check_dir data-dir "$(config_data_dir)"
  _doctor_check_dir config-dir "$(config_config_dir)"
  local ws
  if ws="$(workspace_find)"; then
    _doctor_check_dir workspace "$(ws_state_dir "${ws}")"
  fi
}

# doctor_check_smoke: transcribe 3 s of generated tone with the configured
# model and check that JSON output appears.
doctor_check_smoke() {
  local bin model tmp threads ffmpeg="${DOUSUB_FFMPEG:-ffmpeg}"
  local -a args=()
  if ! bin="$(doctor_resolve_whisper)" || ! command -v "${ffmpeg}" >/dev/null 2>&1; then
    _doctor_add smoke fail "skipped: whisper-cli or ffmpeg is missing"
    return 0
  fi
  model="$(cfg model)"
  if [[ ! -f "${model}" ]]; then
    _doctor_add smoke fail "skipped: no model at ${model}"
    return 0
  fi
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/dousub-smoke.XXXXXX")"
  if ! "${ffmpeg}" -nostdin -v error -f lavfi -i "sine=frequency=440:sample_rate=16000:duration=3" \
    -ac 1 -ar 16000 -c:a pcm_s16le "${tmp}/tone.wav" 2>"${tmp}/ffmpeg.log"; then
    _doctor_add smoke fail "ffmpeg could not generate test audio: $(head -c 300 "${tmp}/ffmpeg.log")"
    rm -rf -- "${tmp}"
    return 0
  fi
  args=(-m "${model}" -l en -f "${tmp}/tone.wav" -ojf -of "${tmp}/out" -np)
  threads="$(cfg threads)"
  if is_uint "${threads}" && ((threads > 0)); then
    args+=(-t "${threads}")
  fi
  local start=${SECONDS}
  if ! timeout "${DOUSUB_SMOKE_TIMEOUT:-600}" "${bin}" "${args[@]}" >"${tmp}/whisper.log" 2>&1; then
    _doctor_add smoke fail "whisper-cli failed: $(tail -c 300 "${tmp}/whisper.log")"
  elif ! jq -e '.transcription | type == "array"' "${tmp}/out.json" >/dev/null 2>&1; then
    _doctor_add smoke fail "whisper-cli wrote no valid JSON (${tmp}/out.json)"
  else
    _doctor_add smoke ok "transcribed 3 s of test audio in $((SECONDS - start)) s"
  fi
  rm -rf -- "${tmp}"
}

# doctor_report: print the results; return E_DEPENDENCY on any failure.
doctor_report() {
  local i failed=0 label
  for i in "${!DOCTOR_NAMES[@]}"; do
    [[ "${DOCTOR_STATUS[i]}" == fail ]] && failed=1
  done
  if [[ "${DOUSUB_JSON:-0}" == 1 ]] && command -v jq >/dev/null 2>&1; then
    for i in "${!DOCTOR_NAMES[@]}"; do
      jq -cn --arg n "${DOCTOR_NAMES[i]}" --arg s "${DOCTOR_STATUS[i]}" --arg d "${DOCTOR_DETAIL[i]}" \
        '{name: $n, status: $s, detail: $d}'
    done | jq -s '{ok: all(.[]; .status != "fail"), checks: .}'
  else
    for i in "${!DOCTOR_NAMES[@]}"; do
      label="${DOCTOR_STATUS[i]}"
      [[ "${label}" == fail ]] && label=FAIL
      printf '%-4s  %-16s %s\n' "${label}" "${DOCTOR_NAMES[i]}" "${DOCTOR_DETAIL[i]}"
    done
  fi
  if ((failed)); then
    log_error "doctor found problems (see FAIL lines)"
    return "${E_DEPENDENCY}"
  fi
  return 0
}

cmd_doctor() {
  local smoke=0 full=0
  while (($#)); do
    case "$1" in
      --smoke) smoke=1 ;;
      --full) full=1 ;;
      -h | --help)
        cat <<'EOF'
Usage: dousub doctor [--smoke] [--full] [--json]

Check Bash, required commands, settings, whisper-cli, the model and writable
directories. One line per check: ok, warn or FAIL.

  --smoke   Also transcribe 3 s of generated audio with the configured model
  --full    Re-hash the model (slow for 1.6 GB) and refresh its verified marker

Exit status: 0 when nothing failed, 3 otherwise.
EOF
        return 0
        ;;
      *) die "${E_USAGE}" "doctor: unknown option $1" ;;
    esac
    shift
  done
  DOCTOR_NAMES=() DOCTOR_STATUS=() DOCTOR_DETAIL=()
  doctor_check_bash
  doctor_check_commands
  if doctor_check_settings; then
    doctor_check_whisper
    doctor_check_model "${full}"
    doctor_check_dirs
    if ((smoke)); then
      doctor_check_smoke
    fi
  else
    doctor_check_whisper
    doctor_check_dirs
  fi
  doctor_report
}
