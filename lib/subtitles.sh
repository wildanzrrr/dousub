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
