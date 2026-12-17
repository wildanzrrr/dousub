# shellcheck shell=bash
# lib/config.sh: paths, settings resolution, language validation, `dousub init`.
#
# Settings precedence (highest first):
#   CLI flags  >  <workspace>/.dousub/settings.json  >  $DOUSUB_CONFIG_DIR/settings.json  >  defaults
#
# Usage from a command handler:
#   config_set_flag source zh        # string flag
#   config_set_flag_json threads 4   # JSON-typed flag
#   config_load                      # computes DOUSUB_CFG_JSON
#   cfg source                       # -> zh

# Built-in defaults. "model" empty means "$DOUSUB_DATA_DIR/models/<model_name>".
# "initial_prompt" is passed to whisper-cli --prompt when set. When it is empty
# and the source is zh, "zh_initial_prompt" is used instead: it nudges Whisper
# towards Simplified Chinese with full-width punctuation.
readonly DOUSUB_DEFAULTS_JSON='{
  "source": "zh",
  "target": "id",
  "model_name": "ggml-large-v3-turbo.bin",
  "model": "",
  "threads": 0,
  "keep_wav": false,
  "cps_warn": 17,
  "cps_high": 20,
  "min_cue_ms": 700,
  "max_cue_ms": 7000,
  "evidence_fps": 1,
  "evidence_asr": true,
  "dtw": "auto",
  "initial_prompt": "",
  "zh_initial_prompt": "以下是普通话的句子。"
}'

# Languages dousub knows how to label. Whisper code -> SRT file label.
declare -gA DOUSUB_LANG_LABELS=(
  [zh]=zh-CN [en]=en [id]=id [ja]=ja [ko]=ko [ms]=ms [th]=th [vi]=vi
)

# Pairs with a review profile. zh:id is the tested first-release profile.
readonly DOUSUB_SUPPORTED_PAIRS="zh:id zh:en en:id ja:id ko:id"
readonly DOUSUB_TESTED_PAIRS="zh:id"

DOUSUB_FLAGS_JSON='{}'
DOUSUB_CFG_JSON=''

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------

# config_data_dir: $DOUSUB_DATA_DIR or $XDG_DATA_HOME/dousub (~/.local/share/dousub)
config_data_dir() {
  printf '%s\n' "${DOUSUB_DATA_DIR:-${XDG_DATA_HOME:-${HOME}/.local/share}/dousub}"
}

# config_config_dir: $DOUSUB_CONFIG_DIR or $XDG_CONFIG_HOME/dousub (~/.config/dousub)
config_config_dir() {
  printf '%s\n' "${DOUSUB_CONFIG_DIR:-${XDG_CONFIG_HOME:-${HOME}/.config}/dousub}"
}

# config_user_settings_file
config_user_settings_file() {
  printf '%s/settings.json\n' "$(config_config_dir)"
}

# workspace_find: print the workspace root or return 1.
# Uses $DOUSUB_WORKSPACE when set, else walks up from $PWD looking for .dousub/.
workspace_find() {
  if [[ -n "${DOUSUB_WORKSPACE:-}" ]]; then
    if [[ -d "${DOUSUB_WORKSPACE}/.dousub" ]]; then
      (cd -- "${DOUSUB_WORKSPACE}" && pwd -P)
      return 0
    fi
    return 1
  fi
  local dir
  dir="$(pwd -P)"
  while :; do
    if [[ -d "${dir}/.dousub" ]]; then
      printf '%s\n' "${dir}"
      return 0
    fi
    [[ "${dir}" == / ]] && return 1
    dir="$(dirname -- "${dir}")"
  done
}

# workspace_require: print the workspace root or die.
workspace_require() {
  local ws
  ws="$(workspace_find)" || die "${E_NOT_FOUND}" "not inside a dousub workspace (run 'dousub init' or pass --workspace DIR)"
  printf '%s\n' "${ws}"
}

ws_state_dir() { printf '%s/.dousub\n' "$1"; }
ws_jobs_dir() { printf '%s/.dousub/jobs\n' "$1"; }
ws_input_dir() { printf '%s/Input\n' "$1"; }
ws_review_dir() { printf '%s/Review\n' "$1"; }
ws_output_dir() { printf '%s/Output\n' "$1"; }
ws_settings_file() { printf '%s/.dousub/settings.json\n' "$1"; }

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------

# config_set_flag KEY VALUE: record a string-valued CLI flag.
config_set_flag() {
  DOUSUB_FLAGS_JSON="$(jq -c --arg k "$1" --arg v "$2" '.[$k] = $v' <<<"${DOUSUB_FLAGS_JSON}")"
}

# config_set_flag_json KEY JSON: record a JSON-typed CLI flag (number, bool).
config_set_flag_json() {
  local val
  val="$(jq -c . <<<"$2" 2>/dev/null)" || die "${E_USAGE}" "invalid value for ${1}: $2"
  DOUSUB_FLAGS_JSON="$(jq -c --arg k "$1" --argjson v "${val}" '.[$k] = $v' <<<"${DOUSUB_FLAGS_JSON}")"
}

# _config_read_file PATH: print object JSON from PATH, '{}' when absent; die if invalid.
_config_read_file() {
  local path="$1"
  if [[ ! -e "${path}" ]]; then
    printf '{}\n'
    return 0
  fi
  jq -ce 'if type == "object" then . else error("settings must be a JSON object") end' "${path}" 2>/dev/null ||
    die "${E_INPUT}" "invalid settings file: ${path} (must be a JSON object)"
}

# config_load: compute DOUSUB_CFG_JSON from all layers and validate languages.
config_load() {
  local user ws_json='{}' ws
  # die() inside $(...) only exits the subshell, so propagate explicitly.
  user="$(_config_read_file "$(config_user_settings_file)")" || exit "$?"
  if ws="$(workspace_find)"; then
    ws_json="$(_config_read_file "$(ws_settings_file "${ws}")")" || exit "$?"
  fi
  local merged
  merged="$(jq -cn \
    --argjson d "${DOUSUB_DEFAULTS_JSON}" \
    --argjson u "${user}" \
    --argjson w "${ws_json}" \
    --argjson f "${DOUSUB_FLAGS_JSON}" \
    --arg default_model "$(config_data_dir)/models/" \
    --arg env_model "${DOUSUB_MODEL:-}" \
    '($d * $u * $w * $f) as $c
     | $c
     | if ($f.model // "") != "" then .
       elif $env_model != "" then .model = $env_model
       elif (.model // "") == "" then .model = ($default_model + .model_name)
       else . end')" || die "${E_GENERAL}" "failed to merge settings"
  DOUSUB_CFG_JSON="${merged}"
  lang_validate_pair "$(cfg source)" "$(cfg target)"
}

# cfg KEY: print an effective setting ('' if unset). Requires config_load.
cfg() {
  [[ -n "${DOUSUB_CFG_JSON}" ]] || die "${E_GENERAL}" "internal: cfg called before config_load"
  jq -r --arg k "$1" 'if .[$k] == null then empty else .[$k] | tostring end' <<<"${DOUSUB_CFG_JSON}"
}

# config_effective_json: print the effective settings object.
config_effective_json() {
  [[ -n "${DOUSUB_CFG_JSON}" ]] || die "${E_GENERAL}" "internal: config_effective_json called before config_load"
  jq . <<<"${DOUSUB_CFG_JSON}"
}

# ---------------------------------------------------------------------------
# Languages
# ---------------------------------------------------------------------------

# lang_validate_code CODE: succeed for a known language code.
lang_validate_code() {
  local code="$1"
  [[ "${code}" =~ ^[a-z]{2,3}$ ]] || return 1
  [[ -n "${DOUSUB_LANG_LABELS[${code}]:-}" ]]
}

# lang_validate_pair SOURCE TARGET: die with E_USAGE for unsupported pairs.
lang_validate_pair() {
  local src="$1" tgt="$2"
  lang_validate_code "${src}" || die "${E_USAGE}" "unsupported source language '${src}' (known: ${!DOUSUB_LANG_LABELS[*]})"
  lang_validate_code "${tgt}" || die "${E_USAGE}" "unsupported target language '${tgt}' (known: ${!DOUSUB_LANG_LABELS[*]})"
  [[ "${src}" != "${tgt}" ]] || die "${E_USAGE}" "source and target languages must differ"
  case " ${DOUSUB_SUPPORTED_PAIRS} " in
    *" ${src}:${tgt} "*) ;;
    *) die "${E_USAGE}" "unsupported language pair ${src} -> ${tgt} (supported: ${DOUSUB_SUPPORTED_PAIRS})" ;;
  esac
  case " ${DOUSUB_TESTED_PAIRS} " in
    *" ${src}:${tgt} "*) ;;
    *) log_debug "language pair ${src} -> ${tgt} is supported but not yet tested end to end" ;;
  esac
}

# lang_label CODE: SRT filename label (zh -> zh-CN).
lang_label() {
  printf '%s\n' "${DOUSUB_LANG_LABELS[$1]:-$1}"
}

# ---------------------------------------------------------------------------
# dousub init [DIR]
# ---------------------------------------------------------------------------

cmd_init() {
  local dir="."
  while (($#)); do
    case "$1" in
      -h | --help)
        printf 'Usage: dousub init [DIR]\n\nCreate a workspace (Input/, Review/, Output/, .dousub/) in DIR (default: .).\n'
        return 0
        ;;
      -*) die "${E_USAGE}" "init: unknown option $1" ;;
      *) dir="$1" ;;
    esac
    shift
  done
  mkdir -p -- "${dir}"
  dir="$(cd -- "${dir}" && pwd -P)"
  mkdir -p -- "${dir}/Input" "${dir}/Review" "${dir}/Output" "$(ws_jobs_dir "${dir}")"
  if [[ ! -e "$(ws_settings_file "${dir}")" ]]; then
    printf '{}\n' | atomic_write "$(ws_settings_file "${dir}")"
  fi
  if [[ -f "${DOUSUB_ROOT}/assets/REVIEW.md" ]]; then
    atomic_copy "${DOUSUB_ROOT}/assets/REVIEW.md" "${dir}/Review/REVIEW.md"
  fi
  log_info "workspace ready: ${dir}"
  if [[ "${DOUSUB_JSON:-0}" == 1 ]]; then
    jq -n --arg w "${dir}" '{workspace: $w}'
  else
    printf '%s\n' "${dir}"
  fi
}

# dousub config: print effective settings as JSON.
cmd_config() {
  case "${1:-}" in
    -h | --help)
      printf 'Usage: dousub config [--source X] [--target Y]\n\nPrint effective settings as JSON.\n'
      return 0
      ;;
  esac
  while (($#)); do
    case "$1" in
      --source) config_set_flag source "${2:?--source needs a value}"; shift 2 ;;
      --target) config_set_flag target "${2:?--target needs a value}"; shift 2 ;;
      *) die "${E_USAGE}" "config: unknown argument $1" ;;
    esac
  done
  config_load
  config_effective_json
}
