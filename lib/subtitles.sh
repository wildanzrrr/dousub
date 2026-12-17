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
