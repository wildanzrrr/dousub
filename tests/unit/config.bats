#!/usr/bin/env bats
# Tests for lib/config.sh and `dousub init` / `dousub config`

setup() {
  load '../helpers'
  setup_env
  load_libs
}

@test "defaults are zh -> id with the turbo model under XDG data dir" {
  config_load
  [ "$(cfg source)" = zh ]
  [ "$(cfg target)" = id ]
  [ "$(cfg keep_wav)" = false ]
}

@test "model defaults to XDG data dir when DOUSUB_MODEL is unset" {
  unset DOUSUB_MODEL
  config_load
  [ "$(cfg model)" = "${XDG_DATA_HOME}/dousub/models/ggml-large-v3-turbo.bin" ]
}

@test "precedence: flags > workspace > user > defaults" {
  make_workspace
  echo '{"threads": 2, "cps_warn": 15}' >"${XDG_CONFIG_HOME}/dousub/settings.json"
  echo '{"threads": 6}' >"${DOUSUB_WORKSPACE}/.dousub/settings.json"
  config_set_flag_json cps_warn 18
  config_load
  [ "$(cfg threads)" = 6 ]
  [ "$(cfg cps_warn)" = 18 ]
  [ "$(cfg cps_high)" = 20 ]
}

@test "invalid settings file fails with E_INPUT" {
  echo '[1,2]' >"${XDG_CONFIG_HOME}/dousub/settings.json"
  run config_load
  [ "$status" -eq "${E_INPUT}" ]
}

@test "language pair validation" {
  lang_validate_pair zh id
  run lang_validate_pair zh fr
  [ "$status" -eq "${E_USAGE}" ]
  run lang_validate_pair zh zh
  [ "$status" -eq "${E_USAGE}" ]
  run lang_validate_pair id zh
  [ "$status" -eq "${E_USAGE}" ]
  run lang_validate_pair 'zh;rm' id
  [ "$status" -eq "${E_USAGE}" ]
}

@test "lang_label maps zh to zh-CN" {
  [ "$(lang_label zh)" = zh-CN ]
  [ "$(lang_label id)" = id ]
}

@test "workspace_find walks up from a subdirectory" {
  make_workspace
  local ws="${DOUSUB_WORKSPACE}"
  unset DOUSUB_WORKSPACE
  mkdir -p "${ws}/Input/deep"
  cd "${ws}/Input/deep"
  [ "$(workspace_find)" = "${ws}" ]
}

@test "workspace_require fails outside a workspace" {
  cd "${BATS_TEST_TMPDIR}"
  run workspace_require
  [ "$status" -eq "${E_NOT_FOUND}" ]
}

@test "dousub init creates the layout and is idempotent" {
  local ws="${BATS_TEST_TMPDIR}/my ws"
  run dousub -q init "${ws}"
  [ "$status" -eq 0 ]
  [ -d "${ws}/Input" ] && [ -d "${ws}/Review" ] && [ -d "${ws}/Output" ] && [ -d "${ws}/.dousub/jobs" ]
  echo '{"threads":3}' >"${ws}/.dousub/settings.json"
  run dousub -q init "${ws}"
  [ "$status" -eq 0 ]
  [ "$(jq .threads "${ws}/.dousub/settings.json")" = 3 ]
}

@test "dousub config prints effective settings and honours flags" {
  make_workspace
  run --separate-stderr dousub config --target en
  [ "$status" -eq 0 ]
  [ "$(jq -r .target <<<"$output")" = en ]
}

@test "dousub config rejects an unsupported pair with exit 2" {
  make_workspace
  run dousub config --target fr
  [ "$status" -eq 2 ]
}
