#!/usr/bin/env bats
# Tests for bin/dousub dispatch and global options

setup() {
  load '../helpers'
  setup_env
}

@test "--version prints the VERSION file" {
  run dousub --version
  [ "$status" -eq 0 ]
  [ "$output" = "dousub $(cat "${DOUSUB_ROOT}/VERSION")" ]
}

@test "--json --version is machine readable" {
  run dousub --json --version
  [ "$(jq -r .version <<<"$output")" = "$(cat "${DOUSUB_ROOT}/VERSION")" ]
}

@test "--help lists commands" {
  run dousub --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"review next"* ]]
  [[ "$output" == *"finalize"* ]]
}

@test "no arguments prints usage and exits 2" {
  run dousub
  [ "$status" -eq 2 ]
}

@test "unknown command exits 2" {
  run dousub frobnicate
  [ "$status" -eq 2 ]
  [[ "$output" == *"unknown command"* ]]
}

@test "command names are validated before dispatch" {
  run dousub 'init;id'
  [ "$status" -eq 2 ]
}

@test "--workspace is accepted anywhere before --" {
  local ws="${BATS_TEST_TMPDIR}/ws"
  dousub -q init "${ws}"
  cd "${BATS_TEST_TMPDIR}"
  run --separate-stderr dousub config --workspace "${ws}"
  [ "$status" -eq 0 ]
}

@test "works through a symlinked launcher" {
  mkdir -p "${HOME}/.local/bin"
  ln -s "${DOUSUB_BIN}" "${HOME}/.local/bin/dousub"
  run "${HOME}/.local/bin/dousub" --version
  [ "$status" -eq 0 ]
}
