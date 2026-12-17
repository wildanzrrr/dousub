# shellcheck shell=bash
# lib/subtitles.sh: review validation, SRT rendering and parsing, atomic publication.
#
# Times are integer milliseconds everywhere; only this module formats
# HH:MM:SS,mmm. JSON is always handled by jq, and large documents are passed
# on stdin or with --slurpfile (never as a single command-line argument).

# ---------------------------------------------------------------------------
# Timestamps
# ---------------------------------------------------------------------------

# subs_ms_to_ts MS: print HH:MM:SS,mmm. Hours are zero-padded to at least two
# digits and may exceed 99.
subs_ms_to_ts() {
  local ms="${1:-}"
  [[ "${ms}" =~ ^[0-9]{1,15}$ ]] || die "${E_INPUT}" "invalid millisecond value: '${ms}'"
  ms=$((10#${ms}))
  printf '%02d:%02d:%02d,%03d\n' \
    $((ms / 3600000)) $((ms / 60000 % 60)) $((ms / 1000 % 60)) $((ms % 1000))
}

# subs_ts_to_ms TS: inverse of subs_ms_to_ts. Accepts ',' or '.' before the
# milliseconds.
subs_ts_to_ms() {
  local ts="${1:-}"
  [[ "${ts}" =~ ^([0-9]{2,10}):([0-5][0-9]):([0-5][0-9])[,.]([0-9]{3})$ ]] ||
    die "${E_INPUT}" "invalid SRT timestamp: '${ts}'"
  printf '%d\n' $((10#${BASH_REMATCH[1]} * 3600000 + 10#${BASH_REMATCH[2]} * 60000 + 10#${BASH_REMATCH[3]} * 1000 + 10#${BASH_REMATCH[4]}))
}

# ---------------------------------------------------------------------------
# Shared jq definitions
# ---------------------------------------------------------------------------

# subs_pad(n): left-pad with zeros. subs_ts: ms -> HH:MM:SS,mmm.
# subs_clean: normalize cue text for SRT (LF only, lines trimmed, blank lines
# dropped, since a blank line would end the SRT block).
# subs_text(mode): the text of one cue for source, target or bilingual output
# (bilingual is target first, then source).
readonly _SUBS_JQ_DEFS='
def subs_pad($n): tostring | if length >= $n then . else ([range($n - length)] | map("0") | add) + . end;
def subs_ms_ok: type == "number" and . == floor and . >= 0;
def subs_ts:
  if subs_ms_ok then . else error("invalid time: \(tojson)") end
  | "\(. / 3600000 | floor | subs_pad(2)):\(. / 60000 | floor % 60 | subs_pad(2)):\(. / 1000 | floor % 60 | subs_pad(2)),\(. % 1000 | subs_pad(3))";
def subs_clean:
  (. // "") | tostring | gsub("\r\n?"; "\n") | split("\n")
  | map(sub("^\\s+"; "") | sub("\\s+$"; "")) | map(select(length > 0)) | join("\n");
def subs_text($mode):
  if $mode == "source" then (.source_text | subs_clean)
  elif $mode == "target" then (.target_text | subs_clean)
  else ([(.target_text | subs_clean), (.source_text | subs_clean)] | join("\n") | subs_clean)
  end;
'

# ---------------------------------------------------------------------------
# SRT rendering and parsing
# ---------------------------------------------------------------------------

# subs_render_srt CUES_JSON MODE: print SRT for a JSON array of
# {start_ms,end_ms,source_text,target_text}. MODE is source, target or
# bilingual. Output is UTF-8 with LF endings, numbered from 1, blocks separated
# by one blank line, and a trailing newline (empty output for no cues).
subs_render_srt() {
  local cues="${1:-}" mode="${2:-}"
  case "${mode}" in
    source | target | bilingual) ;;
    *) die "${E_USAGE}" "subs_render_srt: mode must be source, target or bilingual (got '${mode}')" ;;
  esac
  jq -nj --arg mode "${mode}" "${_SUBS_JQ_DEFS}"'
    input | if type != "array" then error("cues must be a JSON array") else . end
    | . as $cues
    | [range(0; length) as $i | $cues[$i]
       | "\($i + 1)\n\(.start_ms | subs_ts) --> \(.end_ms | subs_ts)\n\(subs_text($mode))\n"]
    | join("\n")
  ' <<<"${cues}" 2>/dev/null || die "${E_INPUT}" "subs_render_srt: cues must be a JSON array of cues with valid times"
}

# subs_parse_srt FILE: print a compact JSON array [{index,start_ms,end_ms,text}].
# Tolerates a UTF-8 BOM, CRLF line endings, extra blank lines, trailing
# whitespace and '.' millisecond separators. Malformed input fails with E_INPUT.
subs_parse_srt() {
  local file="${1:-}" out msg
  [[ -f "${file}" ]] || die "${E_NOT_FOUND}" "SRT file not found: ${file}"
  out="$(jq -Rsc '
    def ts_ms:
      capture("^(?<h>[0-9]{2,}):(?<m>[0-5][0-9]):(?<s>[0-5][0-9])[,.](?<f>[0-9]{3})$")
      | (.h | tonumber) * 3600000 + (.m | tonumber) * 60000 + (.s | tonumber) * 1000 + (.f | tonumber);
    def block($n):
      if length < 3 then error("block \($n): expected an index line, a timing line and text")
      elif (.[0] | test("^[0-9]+$") | not) then error("block \($n): invalid index line \(.[0] | tojson)")
      else
        (.[1] | [capture("^(?<a>[0-9]{2,}:[0-9]{2}:[0-9]{2}[,.][0-9]{3})[ \t]+-->[ \t]+(?<b>[0-9]{2,}:[0-9]{2}:[0-9]{2}[,.][0-9]{3})([ \t].*)?$")]) as $t
        | if ($t | length) == 0 then error("block \($n): invalid timing line \(.[1] | tojson)") else . end
        | ($t[0].a | [ts_ms] | .[0]) as $start
        | ($t[0].b | [ts_ms] | .[0]) as $end
        | if $start == null or $end == null then error("block \($n): invalid timestamp in \(.[1] | tojson)") else . end
        | {index: (.[0] | tonumber), start_ms: $start, end_ms: $end, text: (.[2:] | join("\n"))}
      end;
    try (
      ltrimstr("﻿") | gsub("\r\n?"; "\n") | split("\n") | map(sub("[ \t]+$"; ""))
      | reduce (.[], "") as $line ({blocks: [], cur: []};
          if $line == "" then
            (if (.cur | length) > 0 then .blocks += [.cur] | .cur = [] else . end)
          else .cur += [$line] end)
      | .blocks | to_entries | map(.key as $k | .value | block($k + 1))
    ) catch {error: .}
  ' <"${file}")" || die "${E_INPUT}" "cannot read SRT file: ${file}"
  if [[ "${out}" == '{'* ]]; then
    msg="$(jq -r '.error | tostring' <<<"${out}")"
    die "${E_INPUT}" "malformed SRT ${file}: ${msg}"
  fi
  printf '%s\n' "${out}"
}

# ---------------------------------------------------------------------------
# Review validation
# ---------------------------------------------------------------------------

# Validation program. Inputs: $rev[0] (review), $job[0] (job record), $cfg
# (thresholds), $video_state (ok|missing|nopath), $video_sha, $video_path and
# $draft_state ("" when no draft was given, "missing", or its sha256).
readonly _SUBS_JQ_VALIDATE='
def err($cue; $field; $reason): {cue: $cue, field: $field, reason: $reason};
def is_ms: type == "number" and . == floor and . >= 0;
def norm: sub("^\\s+"; "") | sub("\\s+$"; "");
def blank: (gsub("\\s"; "") | length) == 0;
def placeholders: ["todo", "tbd", "...", "…", "???", "[translate]", "<target>", "translation", "xxx", ""];
def is_placeholder: (norm | ascii_downcase) as $t | any(placeholders[]; . == $t);
def num: if type == "string" then tonumber else . end;

$job[0] as $j
| $rev[0] as $r
| ($cfg.cps_warn | num) as $cps_warn
| ($cfg.cps_high | num) as $cps_high
| ($cfg.min_cue_ms | num) as $min_cue
| ($cfg.max_cue_ms | num) as $max_cue
| $j.media.duration_ms as $dur
| ["schema_version", "job_id", "video_sha256", "draft_sha256", "source", "target", "duration_ms", "review", "cues"] as $top
| ["audio_checked", "frames_checked", "timing_checked", "unresolved"] as $review_required
| ($review_required + ["no_dialogue", "reviewer", "notes"]) as $review_keys
| ["start_ms", "end_ms", "source_text", "target_text"] as $cue_keys
| if ($r | type) != "object" then
    {ok: false, errors: [err(null; null; "review must be a JSON object")], warnings: []}
  else
    $r.review as $rr
    | (($rr | type) == "object" and $rr.no_dialogue == true) as $no_dialogue
    | $r.cues as $cues
    | (($cues | type) == "array") as $cues_ok
    | [
        # 1. Structure: unknown and missing top-level fields, schema version.
        ($r | keys_unsorted[] | select(IN($top[]) | not) | err(null; .; "unknown field")),
        ($top[] | select(. as $k | $r | has($k) | not) | err(null; .; "missing field")),
        (if ($r | has("schema_version")) and $r.schema_version != 1 then
           err(null; "schema_version"; "must be 1 (got \($r.schema_version | tojson))") else empty end),

        # 2. Identifiers must match the job record.
        ([["job_id", $j.job_id], ["video_sha256", $j.input.sha256], ["draft_sha256", $j.draft_sha256],
          ["source", $j.settings.source], ["target", $j.settings.target], ["duration_ms", $dur]][]
         | .[0] as $f | .[1] as $want
         | select($r | has($f)) | select($r[$f] != $want)
         | err(null; $f; "does not match the job record (expected \($want | tojson), got \($r[$f] | tojson))")),

        # 3. The input video and draft must be unchanged since transcription.
        (if $video_state == "nopath" then err(null; "video_sha256"; "job record has no input video path")
         elif $video_state == "missing" then err(null; "video_sha256"; "input video missing: \($video_path)")
         elif $video_sha != $j.input.sha256 then
           err(null; "video_sha256"; "input video changed since transcription: \($video_path)")
         else empty end),
        (if $draft_state == "" then empty
         elif $draft_state == "missing" then err(null; "draft_sha256"; "draft file missing")
         elif $draft_state != $j.draft_sha256 then err(null; "draft_sha256"; "draft changed since transcription")
         else empty end),

        # 4-5. Review block: known keys, required checks, unresolved issues.
        (if ($r | has("review")) and ($rr | type) != "object" then err(null; "review"; "must be an object")
         elif ($rr | type) == "object" then
           ($rr | keys_unsorted[] | select(IN($review_keys[]) | not) | err(null; "review.\(.)"; "unknown field")),
           ("audio_checked", "frames_checked", "timing_checked"
            | select($rr[.] != true) | err(null; "review.\(.)"; "must be true")),
           (if ($rr | has("unresolved") | not) then err(null; "review.unresolved"; "missing field")
            elif ($rr.unresolved | type) != "array" then err(null; "review.unresolved"; "must be an array")
            else $rr.unresolved[]
              | err(null; "review.unresolved";
                  if type == "object" then "unresolved issue at \(.at_ms // "?") ms: \(.reason // "no reason given")"
                  else "unresolved issue: \(tojson)" end)
            end),
           (if ($rr | has("no_dialogue")) and ($rr.no_dialogue | type) != "boolean" then
              err(null; "review.no_dialogue"; "must be true or false") else empty end),
           ("reviewer", "notes"
            | select(. as $k | $rr | has($k)) | select(($rr[.] | type) != "string")
            | err(null; "review.\(.)"; "must be a string"))
         else empty end),

        # 6-8. Cues.
        (if ($r | has("cues")) and ($cues_ok | not) then err(null; "cues"; "must be an array")
         elif $cues_ok then
           (if ($cues | length) == 0 and ($no_dialogue | not) then
              err(null; "cues"; "no cues; a clip without dialogue needs review.no_dialogue set to true")
            elif ($cues | length) > 0 and $no_dialogue then
              err(null; "review.no_dialogue"; "no_dialogue is true but cues is not empty")
            else empty end),
           (range(0; $cues | length) as $i
            | $cues[$i] as $q
            | ($i + 1) as $n
            | if ($q | type) != "object" then err($n; null; "cue must be an object")
              else
                ($q | keys_unsorted[] | select(IN($cue_keys[]) | not) | err($n; .; "unknown field")),
                ($cue_keys[] | select(. as $k | $q | has($k) | not) | err($n; .; "missing field")),
                ("start_ms", "end_ms"
                 | select(. as $k | $q | has($k)) | select($q[.] | is_ms | not)
                 | err($n; .; "must be a non-negative integer (got \($q[.] | tojson))")),
                (if ($q.start_ms | is_ms) and ($q.end_ms | is_ms) then
                   (if $q.end_ms <= $q.start_ms then
                      err($n; "end_ms"; "end_ms (\($q.end_ms)) must be greater than start_ms (\($q.start_ms))")
                    else empty end),
                   (if ($dur | type) == "number" and $q.end_ms > $dur then
                      err($n; "end_ms"; "ends at \($q.end_ms) ms, after the media duration of \($dur) ms")
                    else empty end),
                   (if $i > 0 then
                      $cues[$i - 1] as $p
                      | if ($p | type) == "object" and ($p.start_ms | is_ms) and ($p.end_ms | is_ms) then
                          if $q.start_ms < $p.start_ms then
                            err($n; "start_ms"; "out of order: starts at \($q.start_ms) ms, before cue \($i) (\($p.start_ms) ms)")
                          elif $q.start_ms < $p.end_ms then
                            err($n; "start_ms"; "overlaps cue \($i): starts at \($q.start_ms) ms, cue \($i) ends at \($p.end_ms) ms")
                          else empty end
                        else empty end
                    else empty end)
                 else empty end),
                ("source_text", "target_text"
                 | select(. as $k | $q | has($k))
                 | if ($q[.] | type) != "string" then err($n; .; "must be a string")
                   elif ($q[.] | blank) then err($n; .; "is blank")
                   else empty end),
                (if ($q.target_text | type) == "string" and ($q.target_text | blank | not) then
                   if ($q.target_text | is_placeholder) then
                     err($n; "target_text"; "placeholder translation \($q.target_text | norm | tojson)")
                   elif ($q.source_text | type) == "string" and ($q.target_text | norm) == ($q.source_text | norm) then
                     err($n; "target_text"; "identical to source_text (not translated)")
                   else empty end
                 else empty end)
              end)
         else empty end)
      ] as $errors
    | [
        if $cues_ok then
          range(0; $cues | length) as $i
          | $cues[$i] as $q
          | ($i + 1) as $n
          | select(($q | type) == "object" and ($q.start_ms | is_ms) and ($q.end_ms | is_ms) and $q.end_ms > $q.start_ms)
          | ($q.end_ms - $q.start_ms) as $d
          | (if ($q.target_text | type) == "string" then
               (($q.target_text | gsub("\\s"; "") | length) / ($d / 1000)) as $cps
               | ($cps * 10 | round / 10) as $v
               | if $cps > $cps_high then
                   {cue: $n, kind: "cps", level: "high", value: $v,
                    message: "\($v) characters per second (above \($cps_high))"}
                 elif $cps > $cps_warn then
                   {cue: $n, kind: "cps", level: "warn", value: $v,
                    message: "\($v) characters per second (above \($cps_warn))"}
                 else empty end
             else empty end),
            (if $d < $min_cue then
               {cue: $n, kind: "short", level: "warn", value: $d,
                message: "lasts \($d) ms (shorter than \($min_cue) ms)"}
             elif $d > $max_cue then
               {cue: $n, kind: "long", level: "warn", value: $d,
                message: "lasts \($d) ms (longer than \($max_cue) ms)"}
             else empty end)
        else empty end
      ] as $warnings
    | {ok: ($errors | length == 0), errors: $errors, warnings: $warnings}
  end
'

# _subs_invalid_json REASON: print a validation result with a single error.
_subs_invalid_json() {
  jq -cn --arg reason "$1" '{ok: false, errors: [{cue: null, field: null, reason: $reason}], warnings: []}'
}

# subs_validate_review REVIEW_FILE JOB_FILE [DRAFT_FILE]: check a reviewed.json
# against its job record and every rule in docs/json-contract.md. Prints
# {ok, errors: [{cue, field, reason}], warnings: [{cue, kind, level, value, message}]}
# and returns 0 when ok, E_VALIDATION otherwise. Cue numbers are 1-based.
# DRAFT_FILE, when given, must still hash to the job's draft_sha256.
subs_validate_review() {
  local review="${1:-}" job="${2:-}" draft="${3:-}"
  [[ -n "${review}" && -n "${job}" ]] ||
    die "${E_USAGE}" "usage: subs_validate_review REVIEW_FILE JOB_FILE [DRAFT_FILE]"
  [[ -f "${job}" ]] || die "${E_NOT_FOUND}" "job record not found: ${job}"
  jq -e 'type == "object"' <"${job}" >/dev/null 2>&1 || die "${E_INPUT}" "invalid job record: ${job}"
  [[ -f "${review}" ]] || die "${E_NOT_FOUND}" "review file not found: ${review}"

  local count
  if ! count="$(jq -s length <"${review}" 2>/dev/null)" || [[ "${count}" != 1 ]]; then
    _subs_invalid_json "invalid JSON: the review must be a single JSON document"
    return "${E_VALIDATION}"
  fi

  local video_path video_state=ok video_sha=""
  video_path="$(jq -r '.input.path // "" | tostring' <"${job}")"
  if [[ -z "${video_path}" ]]; then
    video_state=nopath
  elif [[ -f "${video_path}" ]]; then
    video_sha="$(sha256_file "${video_path}")" || exit "$?"
  else
    video_state=missing
  fi

  local draft_state=""
  if [[ -n "${draft}" ]]; then
    if [[ -f "${draft}" ]]; then
      draft_state="$(sha256_file "${draft}")" || exit "$?"
    else
      draft_state=missing
    fi
  fi

  local cfg_json="${DOUSUB_CFG_JSON:-}" result
  [[ -n "${cfg_json}" ]] || cfg_json="${DOUSUB_DEFAULTS_JSON}"
  result="$(jq -cn \
    --slurpfile rev "${review}" \
    --slurpfile job "${job}" \
    --argjson cfg "$(jq -c --argjson d "${DOUSUB_DEFAULTS_JSON}" '$d * .' <<<"${cfg_json}")" \
    --arg video_state "${video_state}" \
    --arg video_sha "${video_sha}" \
    --arg video_path "${video_path}" \
    --arg draft_state "${draft_state}" \
    "${_SUBS_JQ_VALIDATE}")" || die "${E_GENERAL}" "internal: review validation failed to run"
  printf '%s\n' "${result}"
  jq -e '.ok' <<<"${result}" >/dev/null || return "${E_VALIDATION}"
}

# ---------------------------------------------------------------------------
# Output naming
# ---------------------------------------------------------------------------

# subs_output_name_valid NAME: succeed if NAME is a safe single path
# component (not empty, no '/', not '.' or '..', no leading dot, no control
# characters, at most 200 bytes so the longest file name still fits).
subs_output_name_valid() {
  local name="${1:-}"
  [[ -n "${name}" && "${name}" != */* && "${name}" != .* ]] || return 1
  [[ ! "${name}" =~ [[:cntrl:]] ]] || return 1
  local LC_ALL=C
  ((${#name} <= 200))
}

# subs_output_files OUTPUT_NAME SOURCE TARGET: print the file names published
# for a job as {source, target, bilingual}.
subs_output_files() {
  local name="${1:-}" src="${2:-}" tgt="${3:-}"
  subs_output_name_valid "${name}" || die "${E_INPUT}" "unsafe output name: '${name}'"
  [[ -n "${src}" && -n "${tgt}" ]] || die "${E_USAGE}" "usage: subs_output_files OUTPUT_NAME SOURCE TARGET"
  jq -cn --arg n "${name}" --arg s "$(lang_label "${src}")" --arg t "$(lang_label "${tgt}")" \
    '{source: "\($n).\($s).srt", target: "\($n).\($t).srt", bilingual: "\($n).bilingual.srt"}'
}

# ---------------------------------------------------------------------------
# Publication
# ---------------------------------------------------------------------------

# _subs_stage STAGING JOB_FILE REVIEW_FILE OUTPUT_NAME WARNINGS_JSON: validate a
# snapshot of the review, write the three SRT files and review.json into
# STAGING, then reparse every SRT and compare it with the review. Meant to run
# in a subshell; returns non-zero on any failure and leaves cleanup to the
# caller.
_subs_stage() {
  local staging="$1" job="$2" review="$3" name="$4" warnings="$5"
  local snap="${staging}/.review.snapshot.json" warn_file="${staging}/.warnings.json"

  # Work from a private copy so the review cannot change between validation,
  # rendering and hashing.
  cp -- "${review}" "${snap}" || return "${E_GENERAL}"

  local result rc=0 line
  result="$(subs_validate_review "${snap}" "${job}")" || rc=$?
  if ((rc != 0)); then
    if ((rc == E_VALIDATION)); then
      while IFS= read -r line; do
        log_error "review rejected: ${line}"
      done < <(jq -r '.errors[] | "\(if .cue == null then "" else "cue \(.cue) " end)\(.field // "review"): \(.reason)"' <<<"${result}")
    fi
    return "${rc}"
  fi
  if [[ -n "${warnings}" ]]; then
    printf '%s\n' "${warnings}" >"${warn_file}" || return "${E_GENERAL}"
  else
    jq -c '.warnings' <<<"${result}" >"${warn_file}" || return "${E_GENERAL}"
  fi

  local src tgt files review_sha version="unknown" cues mode fname
  src="$(jq -r '.settings.source' <"${job}")" || return "${E_GENERAL}"
  tgt="$(jq -r '.settings.target' <"${job}")" || return "${E_GENERAL}"
  files="$(subs_output_files "${name}" "${src}" "${tgt}")" || return
  review_sha="$(sha256_file "${snap}")" || return
  if [[ -f "${DOUSUB_ROOT:-}/VERSION" ]]; then
    version="$(tr -d '[:space:]' <"${DOUSUB_ROOT}/VERSION")" || return "${E_GENERAL}"
  fi
  cues="$(jq -c '.cues' <"${snap}")" || return "${E_GENERAL}"

  for mode in source target bilingual; do
    fname="$(jq -r --arg m "${mode}" '.[$m]' <<<"${files}")" || return "${E_GENERAL}"
    subs_render_srt "${cues}" "${mode}" >"${staging}/${fname}" || return "${E_GENERAL}"
  done

  jq -n \
    --slurpfile job "${job}" \
    --slurpfile rev "${snap}" \
    --slurpfile warnings "${warn_file}" \
    --argjson files "${files}" \
    --arg review_sha "${review_sha}" \
    --arg at "$(now_iso)" \
    --arg version "${version}" '
    $job[0] as $j
    | $rev[0] as $r
    | {
        schema_version: 1,
        job_id: $j.job_id,
        video_sha256: $j.input.sha256,
        draft_sha256: $j.draft_sha256,
        review_sha256: $review_sha,
        media_name: $j.input.name,
        source: $j.settings.source,
        target: $j.settings.target,
        duration_ms: $j.media.duration_ms,
        engine: {name: "whisper.cpp", version: $j.settings.engine_version, model_sha256: $j.settings.model_sha256},
        reviewer: ($r.review.reviewer // null),
        files: $files,
        cue_count: ($r.cues | length),
        warnings: ($warnings[0] | map({cue, kind, level, value})),
        published_at: $at,
        dousub_version: $version
      }' >"${staging}/review.json" || return "${E_GENERAL}"

  # Reparse every staged SRT and compare cue count, times and text.
  local parsed
  for mode in source target bilingual; do
    fname="$(jq -r --arg m "${mode}" '.[$m]' <<<"${files}")" || return "${E_GENERAL}"
    parsed="$(subs_parse_srt "${staging}/${fname}")" || return "${E_GENERAL}"
    if ! jq -e --slurpfile rev "${snap}" --arg mode "${mode}" "${_SUBS_JQ_DEFS}"'
        ($rev[0].cues | map({start_ms, end_ms, text: subs_text($mode)})) as $want
        | type == "array"
          and (map(.index) == [range(1; ($want | length) + 1)])
          and (map({start_ms, end_ms, text}) == $want)
      ' <<<"${parsed}" >/dev/null 2>&1; then
      log_error "staged ${fname} does not match the review after reparsing"
      return "${E_GENERAL}"
    fi
  done

  rm -f -- "${snap}" "${warn_file}" || return "${E_GENERAL}"
  chmod 0644 -- "${staging}"/* || return "${E_GENERAL}"
  chmod 0755 -- "${staging}" || return "${E_GENERAL}"
}

# subs_publish JOB_FILE REVIEW_FILE OUTPUT_ROOT OUTPUT_NAME [WARNINGS_JSON]:
# validate the review again, stage source, target and bilingual SRT files plus
# a provenance review.json in OUTPUT_ROOT/.staging-*, reparse and compare them,
# then rename the staging directory to OUTPUT_ROOT/OUTPUT_NAME. Existing output
# is never overwritten (E_STATE). On any failure the staging directory is
# removed and OUTPUT_ROOT is left as it was. Paths come only from the
# arguments, never from the review. WARNINGS_JSON, when given, replaces the
# warnings recorded in review.json. Prints {dir, files: [...]}.
subs_publish() {
  (($# >= 4)) || die "${E_USAGE}" "usage: subs_publish JOB_FILE REVIEW_FILE OUTPUT_ROOT OUTPUT_NAME [WARNINGS_JSON]"
  local job="$1" review="$2" root="$3" name="$4" warnings="${5:-}"
  subs_output_name_valid "${name}" || die "${E_INPUT}" "unsafe output name: '${name}'"
  [[ -n "${root}" ]] || die "${E_USAGE}" "subs_publish: OUTPUT_ROOT is empty"
  [[ -f "${job}" ]] || die "${E_NOT_FOUND}" "job record not found: ${job}"
  [[ -f "${review}" ]] || die "${E_NOT_FOUND}" "review file not found: ${review}"
  if [[ -n "${warnings}" ]]; then
    jq -e 'type == "array"' <<<"${warnings}" >/dev/null 2>&1 ||
      die "${E_USAGE}" "subs_publish: WARNINGS_JSON must be a JSON array"
  fi

  mkdir -p -- "${root}" 2>/dev/null || die "${E_GENERAL}" "cannot create output directory: ${root}"
  root="$(cd -- "${root}" && pwd -P)" || die "${E_GENERAL}" "cannot access output directory: ${root}"
  local final="${root}/${name}"
  if [[ -e "${final}" || -L "${final}" ]]; then
    die "${E_STATE}" "output already exists, refusing to overwrite: ${final}"
  fi

  local staging rc=0
  staging="$(mktemp -d "${root}/.staging-XXXXXX" 2>/dev/null)" ||
    die "${E_GENERAL}" "cannot create a staging directory in ${root}"
  (_subs_stage "${staging}" "${job}" "${review}" "${name}" "${warnings}") || rc=$?
  if ((rc == 0)) && [[ -e "${final}" || -L "${final}" ]]; then
    log_error "output appeared while staging, refusing to overwrite: ${final}"
    rc="${E_STATE}"
  fi
  if ((rc == 0)) && ! mv -T -- "${staging}" "${final}"; then
    log_error "could not move staged output into place: ${final}"
    rc="${E_GENERAL}"
  fi
  if ((rc != 0)); then
    rm -rf -- "${staging}"
    die "${rc}" "publication failed; nothing was published to ${root}"
  fi
  log_info "published ${final}"
  jq -c --arg dir "${final}" \
    '{dir: $dir, files: [.files.source, .files.target, .files.bilingual, "review.json"]}' <"${final}/review.json"
}
