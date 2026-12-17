#!/usr/bin/env bats
# Tests for lib/subtitles.sh: timestamps, SRT rendering and parsing, review
# validation and atomic publication.

setup() {
  load '../helpers'
  setup_env
  load_libs
}

# ---------------------------------------------------------------------------
# Timestamps
# ---------------------------------------------------------------------------

@test "subs_ms_to_ts formats HH:MM:SS,mmm" {
  [ "$(subs_ms_to_ts 0)" = "00:00:00,000" ]
  [ "$(subs_ms_to_ts 5080)" = "00:00:05,080" ]
  [ "$(subs_ms_to_ts 59999)" = "00:00:59,999" ]
  [ "$(subs_ms_to_ts 3723004)" = "01:02:03,004" ]
}

@test "subs_ms_to_ts handles more than one hour and more than 99 hours" {
  [ "$(subs_ms_to_ts 5400000)" = "01:30:00,000" ]
  [ "$(subs_ms_to_ts 86399999)" = "23:59:59,999" ]
  [ "$(subs_ms_to_ts 360000001)" = "100:00:00,001" ]
}

@test "subs_ts_to_ms accepts comma and dot separators" {
  [ "$(subs_ts_to_ms 00:00:05,080)" = 5080 ]
  [ "$(subs_ts_to_ms 00:00:05.080)" = 5080 ]
  [ "$(subs_ts_to_ms 01:02:03,004)" = 3723004 ]
  [ "$(subs_ts_to_ms 100:00:00,001)" = 360000001 ]
  [ "$(subs_ts_to_ms 09:08:07,009)" = 32887009 ]
}

@test "timestamps round-trip for many values" {
  local ms values=(0 1 9 10 99 100 999 1000 1001 59999 60000 60001 3599999 3600000 3600001 7262626 86400000 359999999 360000000)
  local i
  for i in $(seq 1 200); do
    values+=($((RANDOM * RANDOM + i)))
  done
  for ms in "${values[@]}"; do
    [ "$(subs_ts_to_ms "$(subs_ms_to_ts "${ms}")")" = "${ms}" ]
  done
}

@test "subs_ms_to_ts rejects invalid input with E_INPUT" {
  local bad
  for bad in "" -1 1.5 abc "12 3"; do
    run subs_ms_to_ts "${bad}"
    [ "$status" -eq "${E_INPUT}" ]
  done
}

@test "subs_ts_to_ms rejects invalid input with E_INPUT" {
  local bad
  for bad in "" 00:00:05 0:00:05,080 00:60:00,000 00:00:60,000 00:00:05,08 "00:00:05,080 " 00-00-05,080; do
    run subs_ts_to_ms "${bad}"
    [ "$status" -eq "${E_INPUT}" ]
  done
}
