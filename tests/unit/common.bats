#!/usr/bin/env bats
# Tests for lib/common.sh

setup() {
  load '../helpers'
  setup_env
  load_libs
}

@test "sha256_file prints the digest of a file" {
  printf 'abc' >"${BATS_TEST_TMPDIR}/f"
  run sha256_file "${BATS_TEST_TMPDIR}/f"
  [ "$status" -eq 0 ]
  [ "$output" = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" ]
}

@test "sha256_file fails with E_NOT_FOUND for a missing file" {
  run sha256_file "${BATS_TEST_TMPDIR}/missing"
  [ "$status" -eq "${E_NOT_FOUND}" ]
}

@test "sha256_string hashes without a trailing newline" {
  run sha256_string abc
  [ "$output" = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" ]
}

@test "atomic_write creates parent dirs and leaves no temp files" {
  local dest="${BATS_TEST_TMPDIR}/a b/文件.json"
  printf '{"x":1}\n' | atomic_write "${dest}"
  [ "$(cat "${dest}")" = '{"x":1}' ]
  run find "${BATS_TEST_TMPDIR}/a b" -name '*.tmp'
  [ -z "$output" ]
}

@test "atomic_write replaces existing content" {
  local dest="${BATS_TEST_TMPDIR}/f"
  echo old >"${dest}"
  echo new | atomic_write "${dest}"
  [ "$(cat "${dest}")" = new ]
}

@test "with_lock runs the command and returns its status" {
  run with_lock "${BATS_TEST_TMPDIR}/l.lock" bash -c 'exit 3'
  [ "$status" -eq 3 ]
  run with_lock "${BATS_TEST_TMPDIR}/l.lock" echo hi
  [ "$status" -eq 0 ]
  [ "$output" = hi ]
}

@test "with_lock returns E_LOCKED while another process holds the lock" {
  local lock="${BATS_TEST_TMPDIR}/busy.lock"
  flock "${lock}" sleep 2 &
  sleep 0.3
  run with_lock "${lock}" echo never
  [ "$status" -eq "${E_LOCKED}" ]
  [[ "$output" == *busy* ]]
  wait
}

@test "require_cmd fails with E_DEPENDENCY listing missing commands" {
  run require_cmd jq definitely-not-a-command-xyz
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [[ "$output" == *definitely-not-a-command-xyz* ]]
}

@test "die logs to stderr and exits with the code" {
  run --separate-stderr die 5 "boom"
  [ "$status" -eq 5 ]
  [ -z "$output" ]
  [[ "$stderr" == *"error: boom"* ]]
}

@test "log_info is silenced by DOUSUB_QUIET, log_debug needs debug level" {
  DOUSUB_QUIET=1 run --separate-stderr log_info hello
  [ -z "$stderr" ]
  run --separate-stderr log_debug dbg
  [ -z "$stderr" ]
  DOUSUB_LOG_LEVEL=debug run --separate-stderr log_debug dbg
  [[ "$stderr" == *dbg* ]]
}

@test "json_valid accepts JSON and rejects garbage" {
  echo '{"a":1}' >"${BATS_TEST_TMPDIR}/ok.json"
  echo '{bad' >"${BATS_TEST_TMPDIR}/bad.json"
  json_valid "${BATS_TEST_TMPDIR}/ok.json"
  run json_valid "${BATS_TEST_TMPDIR}/bad.json"
  [ "$status" -ne 0 ]
}

@test "is_uint" {
  is_uint 0
  is_uint 12345
  run is_uint -1
  [ "$status" -ne 0 ]
  run is_uint 1.5
  [ "$status" -ne 0 ]
}

@test "safe_stem keeps Unicode and spaces, strips extension and unsafe chars" {
  run safe_stem "dir/chouju karma 抽奖.MP4"
  [ "$output" = "chouju karma 抽奖" ]
  run safe_stem 'a:b*c?.mov'
  [ "$output" = "a_b_c_" ]
  run safe_stem '.hidden'
  [ "$output" = "hidden" ]
}
