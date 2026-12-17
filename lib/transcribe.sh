# shellcheck shell=bash
# lib/transcribe.sh: whisper-cli invocation and draft normalization.
#
# Whisper is a transcription step only: dousub never passes --translate.
# Raw output (<prefix>.json from -ojf, <prefix>.srt from -osrt) is kept as
# evidence; transcribe_normalize turns it into millisecond cues on the video
# timeline and transcribe_build_draft wraps them into draft.json.

# transcribe_whisper_bin: print the whisper-cli to run. Order:
# $DOUSUB_WHISPER_BIN, $(config_data_dir)/bin/whisper-cli, whisper-cli on PATH.
transcribe_whisper_bin() {
  local bin
  if [[ -n "${DOUSUB_WHISPER_BIN:-}" ]]; then
    bin="${DOUSUB_WHISPER_BIN}"
    if [[ "${bin}" == */* ]]; then
      [[ -f "${bin}" && -x "${bin}" ]] || die "${E_DEPENDENCY}" "DOUSUB_WHISPER_BIN is not executable: ${bin}"
    else
      command -v "${bin}" >/dev/null 2>&1 || die "${E_DEPENDENCY}" "DOUSUB_WHISPER_BIN not found on PATH: ${bin}"
    fi
    printf '%s\n' "${bin}"
    return 0
  fi
  bin="$(config_data_dir)/bin/whisper-cli"
  if [[ -f "${bin}" && -x "${bin}" ]]; then
    printf '%s\n' "${bin}"
    return 0
  fi
  if bin="$(command -v whisper-cli 2>/dev/null)" && [[ -n "${bin}" ]]; then
    printf '%s\n' "${bin}"
    return 0
  fi
  die "${E_DEPENDENCY}" "whisper-cli not found (run 'dousub install' or set DOUSUB_WHISPER_BIN)"
}

# transcribe_engine_version: print the whisper.cpp version or 'unknown'.
transcribe_engine_version() {
  local bin out ver
  bin="$(transcribe_whisper_bin)" || exit "$?"
  out="$("${bin}" --version 2>&1 </dev/null)" || true
  ver="$(sed -n 's/.*whisper\.cpp version:[[:space:]]*\([^[:space:]]*\).*/\1/p' <<<"${out}" | head -n 1)"
  printf '%s\n' "${ver:-unknown}"
}

# transcribe_prompt_for SOURCE: print the initial prompt to pass to Whisper
# (possibly empty). Uses the effective settings when config_load ran, else
# the built-in defaults: initial_prompt when set, else zh_initial_prompt for zh.
transcribe_prompt_for() {
  local source="$1" settings="${DOUSUB_CFG_JSON:-}"
  [[ -n "${settings}" ]] || settings="${DOUSUB_DEFAULTS_JSON}"
  jq -r --arg src "${source}" '
    if (.initial_prompt // "") != "" then .initial_prompt
    elif $src == "zh" then (.zh_initial_prompt // "")
    else "" end
  ' <<<"${settings}"
}

# transcribe_run WAV OUT_PREFIX SOURCE MODEL [THREADS=0] [PROMPT]: run
# whisper-cli and leave OUT_PREFIX.json (-ojf) and OUT_PREFIX.srt (-osrt).
# Tool output goes to $DOUSUB_TOOL_LOG (or nowhere); stdout stays clean.
transcribe_run() {
  local wav="$1" prefix="$2" source="$3" model="$4" threads="${5:-0}" prompt="${6:-}"
  local bin dir tmplog rc=0 tail_lines
  [[ -f "${wav}" ]] || die "${E_NOT_FOUND}" "audio not found: ${wav}"
  [[ -f "${model}" && -r "${model}" ]] || die "${E_DEPENDENCY}" "whisper model not found: ${model} (run 'dousub install' or set DOUSUB_MODEL)"
  [[ "${source}" =~ ^([a-z]{2,3}|auto)$ ]] || die "${E_USAGE}" "invalid source language: ${source}"
  is_uint "${threads}" || die "${E_USAGE}" "invalid thread count: ${threads}"
  bin="$(transcribe_whisper_bin)" || exit "$?"

  local -a args=(-m "${model}" -l "${source}" -f "${wav}" -osrt -ojf -of "${prefix}")
  if ((threads > 0)); then
    args+=(-t "${threads}")
  fi
  if [[ -n "${prompt}" ]]; then
    args+=(--prompt "${prompt}")
  fi

  dir="$(dirname -- "${prefix}")"
  mkdir -p -- "${dir}"
  rm -f -- "${prefix}.json" "${prefix}.srt"
  tmplog="$(mktemp -- "${dir}/.whisper.XXXXXX.log")"
  log_debug "running ${bin} ${args[*]}"
  "${bin}" "${args[@]}" </dev/null >"${tmplog}" 2>&1 || rc=$?
  if [[ -n "${DOUSUB_TOOL_LOG:-}" ]]; then
    cat -- "${tmplog}" >>"${DOUSUB_TOOL_LOG}"
  fi
  tail_lines="$(tail -n 5 -- "${tmplog}" | tr '\n' ' ')"
  rm -f -- "${tmplog}"

  if ((rc != 0)); then
    die "${E_GENERAL}" "whisper-cli failed (exit ${rc}): ${tail_lines:-no output}"
  fi
  if ! jq -e '.transcription | type == "array"' "${prefix}.json" >/dev/null 2>&1; then
    die "${E_GENERAL}" "whisper-cli wrote no valid JSON transcript to ${prefix}.json: ${tail_lines:-no output}"
  fi
  [[ -f "${prefix}.srt" ]] || die "${E_GENERAL}" "whisper-cli wrote no SRT to ${prefix}.srt: ${tail_lines:-no output}"
}

# transcribe_normalize RAW_JSON OFFSET_MS DURATION_MS: print a JSON array of
# cues {start_ms, end_ms, source_text, target_text: ""} from a whisper.cpp
# -ojf file. Timestamps are shifted by OFFSET_MS onto the video timeline,
# sorted, clamped to DURATION_MS and made non-overlapping. Empty text and pure
# Whisper markers ([BLANK_AUDIO], [MUSIC], (音乐), ♪) are dropped.
transcribe_normalize() {
  local raw="$1" offset="$2" duration="$3"
  [[ -f "${raw}" ]] || die "${E_NOT_FOUND}" "raw transcript not found: ${raw}"
  is_uint "${offset}" || die "${E_USAGE}" "invalid offset_ms: ${offset}"
  is_uint "${duration}" || die "${E_USAGE}" "invalid duration_ms: ${duration}"
  jq -e '.transcription | type == "array"' "${raw}" >/dev/null 2>&1 ||
    die "${E_INPUT}" "invalid whisper transcript (no transcription array): ${raw}"
  jq -c --argjson off "${offset}" --argjson dur "${duration}" '
    def trim: gsub("^[\\s　 ]+|[\\s　 ]+$"; "");
    # special tokens such as [_BEG_] or [_TT_150] never belong in the text
    def clean: gsub("\\[_[A-Za-z0-9_]*\\]"; "") | trim;
    def is_marker:
      gsub("\\[[^\\]]*\\]|\\([^)]*\\)|（[^）]*）|【[^】]*】|[♪♫\\s　 ]"; "") == "";
    [ .transcription[]
      | select((.offsets.from | type) == "number" and (.offsets.to | type) == "number")
      | {start_ms: ((.offsets.from | round) + $off),
         end_ms: ((.offsets.to | round) + $off),
         source_text: ((.text // "") | tostring | clean)}
      | select(.source_text != "" and (.source_text | is_marker | not))
      | select(.start_ms < $dur)
      | .end_ms = ([.end_ms, $dur] | min)
      | select(.end_ms > .start_ms) ]
    | sort_by(.start_ms, .end_ms)
    | . as $c
    | [ range(0; $c | length) as $i
        | $c[$i]
        | if $i + 1 < ($c | length) and .end_ms > $c[$i + 1].start_ms
          then .end_ms = $c[$i + 1].start_ms else . end
        | select(.end_ms > .start_ms)
        | . + {target_text: ""} ]
  ' "${raw}"
}

# transcribe_build_draft JOB_FILE CUES_JSON: print draft.json (see
# docs/json-contract.md) for the job record in JOB_FILE and a cue array.
transcribe_build_draft() {
  local job_file="$1" cues="$2"
  [[ -f "${job_file}" ]] || die "${E_NOT_FOUND}" "job record not found: ${job_file}"
  json_valid "${job_file}" || die "${E_STATE}" "corrupt job record: ${job_file}"
  jq -e '
    (.job_id | type == "string") and (.input.sha256 | type == "string")
    and (.settings.source | type == "string") and (.settings.target | type == "string")
    and (.media.duration_ms | type == "number" and . >= 1)
  ' "${job_file}" >/dev/null 2>&1 ||
    die "${E_STATE}" "job record lacks input, settings or media fields: ${job_file}"
  # Cues travel on stdin: a long transcript can exceed the argv size limit.
  jq -e --slurpfile job "${job_file}" --argjson v "${DOUSUB_SCHEMA_VERSION}" '
    if type != "array" then error("cues must be an array") else . end
    | . as $cues
    | $job[0] as $j
    | {
        schema_version: $v,
        job_id: $j.job_id,
        video_sha256: $j.input.sha256,
        media_name: ($j.input.name // ""),
        source: $j.settings.source,
        target: $j.settings.target,
        duration_ms: $j.media.duration_ms,
        engine: {
          name: "whisper.cpp",
          version: ($j.settings.engine_version // "unknown"),
          model: (($j.settings.model // "") | sub(".*/"; "")),
          model_sha256: ($j.settings.model_sha256 // "")
        },
        flags: {empty_result: ($cues | length == 0)},
        cues: $cues
      }
  ' <<<"${cues}" 2>/dev/null || die "${E_INPUT}" "invalid cue list for draft"
}
