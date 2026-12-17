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
