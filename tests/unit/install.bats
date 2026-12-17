#!/usr/bin/env bats
# Tests for install.sh and lib/install.sh. No network, apt or real build:
# apt-get, dpkg-query, sudo and cmake are stubs from tests/stubs, and
# downloads use file:// URLs.

setup() {
  load '../helpers'
  setup_env
  load_libs
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  mkdir -p "${TMPDIR}"
  export DOUSUB_TEST_EUID=1000
  export DOUSUB_STUB_LOG="${BATS_TEST_TMPDIR}/stub.log"
  export PATH="${DOUSUB_ROOT}/tests/stubs:${PATH}"
  unset DOUSUB_ALLOW_ROOT DOUSUB_VERSIONS_FILE DOUSUB_BIN_DIR HERMES_HOME
}

# --- options ---------------------------------------------------------------

@test "install.sh --help prints usage" {
  run "${DOUSUB_ROOT}/install.sh" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--deps-only"* ]]
  [[ "$output" == *"--model-file PATH"* ]]
}

@test "unknown option exits 2" {
  run "${DOUSUB_ROOT}/install.sh" --frobnicate
  [ "$status" -eq 2 ]
  [[ "$output" == *"unknown option"* ]]
}

@test "parse_args sets options and defaults --jobs to at most 4" {
  install_parse_args --yes --skip-model --whisper-bin /x/whisper-cli --hermes-skill
  [ "${INSTALL_OPT_YES}" -eq 1 ]
  [ "${INSTALL_OPT_SKIP_MODEL}" -eq 1 ]
  [ "${INSTALL_OPT_HERMES}" -eq 1 ]
  [ "${INSTALL_OPT_WHISPER_BIN}" = /x/whisper-cli ]
  ((INSTALL_OPT_JOBS >= 1 && INSTALL_OPT_JOBS <= 4))
}

@test "parse_args validates --jobs and conflicting options" {
  run install_parse_args --jobs 0
  [ "$status" -eq 2 ]
  run install_parse_args --jobs
  [ "$status" -eq 2 ]
  run install_parse_args --model-file /m.bin --skip-model
  [ "$status" -eq 2 ]
  run install_parse_args --purge-models
  [ "$status" -eq 2 ]
  install_parse_args --jobs=7 --model-file=/m.bin
  [ "${INSTALL_OPT_JOBS}" -eq 7 ]
  [ "${INSTALL_OPT_MODEL_FILE}" = /m.bin ]
}

# --- manifest --------------------------------------------------------------

@test "versions.json pins whisper.cpp, the turbo model and matches VERSION" {
  local f="${DOUSUB_ROOT}/assets/versions.json"
  [ "$(jq -r .dousub "$f")" = "$(cat "${DOUSUB_ROOT}/VERSION")" ]
  [[ "$(jq -r .whisper_cpp.sha256 "$f")" =~ ^[0-9a-f]{64}$ ]]
  [[ "$(jq -r .whisper_cpp.url "$f")" == https://* ]]
  [ "$(jq -r .model.name "$f")" = ggml-large-v3-turbo.bin ]
  [ "$(jq -r .model.size_bytes "$f")" = 1624555275 ]
  [ "$(jq -r .model.sha256 "$f")" = 1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69 ]
  [[ "$(jq -r .model.url "$f")" == *"/resolve/$(jq -r .model.revision "$f")/"* ]]
}

@test "versions.json apt_packages matches INSTALL_APT_PACKAGES" {
  [ "$(jq -r '.apt_packages | join(" ")' "${DOUSUB_ROOT}/assets/versions.json")" = "${INSTALL_APT_PACKAGES[*]}" ]
}

@test "install_manifest honours DOUSUB_VERSIONS_FILE and fails on missing keys" {
  export DOUSUB_VERSIONS_FILE="${BATS_TEST_TMPDIR}/v.json"
  printf '{"model":{"name":"x.bin"}}\n' >"${DOUSUB_VERSIONS_FILE}"
  run install_manifest .model.name
  [ "$output" = x.bin ]
  run install_manifest .model.sha256
  [ "$status" -ne 0 ]
}

# --- preflight -------------------------------------------------------------

@test "platform check warns on non-Debian and on other Debian versions" {
  export DOUSUB_OS_RELEASE="${BATS_TEST_TMPDIR}/os-release"
  printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"${DOUSUB_OS_RELEASE}"
  run install_check_platform
  [ "$status" -eq 0 ]
  [[ "$output" == *"not Debian"* ]]
  printf 'ID=debian\nVERSION_ID="12"\n' >"${DOUSUB_OS_RELEASE}"
  run install_check_platform
  [ "$status" -eq 0 ]
  [[ "$output" == *"Debian 12"* ]]
  printf 'PRETTY_NAME="Debian GNU/Linux 13 (trixie)"\nID=debian\nVERSION_ID="13"\n' >"${DOUSUB_OS_RELEASE}"
  run install_check_platform
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "platform check fails on non-Linux kernels" {
  local bin="${BATS_TEST_TMPDIR}/fakebin"
  mkdir -p "${bin}"
  printf '#!/bin/sh\necho Darwin\n' >"${bin}/uname"
  chmod +x "${bin}/uname"
  PATH="${bin}:${PATH}" run install_check_platform
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [[ "$output" == *"Linux only"* ]]
}

@test "architecture is amd64 or arm64" {
  run install_detect_arch
  [ "$status" -eq 0 ]
  [[ "$output" == amd64 || "$output" == arm64 ]]
  local bin="${BATS_TEST_TMPDIR}/fakebin"
  mkdir -p "${bin}"
  printf '#!/bin/sh\necho riscv64\n' >"${bin}/dpkg"
  chmod +x "${bin}/dpkg"
  PATH="${bin}:${PATH}" run install_detect_arch
  [ "$status" -eq "${E_DEPENDENCY}" ]
}

@test "writable check accepts missing dirs under a writable parent" {
  install_check_writable "${BATS_TEST_TMPDIR}/new/deeper"
  local ro="${BATS_TEST_TMPDIR}/ro"
  mkdir -p "${ro}"
  chmod 0555 "${ro}"
  if [[ -w "${ro}" ]]; then
    skip "running as root: permissions are not enforced"
  fi
  run install_check_writable "${ro}/sub"
  [ "$status" -eq "${E_DEPENDENCY}" ]
}

@test "disk space check fails when the requirement is too large" {
  install_check_space "${BATS_TEST_TMPDIR}" 1 test
  run install_check_space "${BATS_TEST_TMPDIR}" 999999999 test
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [[ "$output" == *"not enough disk space"* ]]
}

@test "the per-user install refuses root" {
  export DOUSUB_TEST_EUID=0
  run "${DOUSUB_ROOT}/install.sh" --yes --skip-model
  [ "$status" -eq "${E_USAGE}" ]
  [[ "$output" == *"as root"* ]]
  [[ "$output" == *"--deps-only"* ]]
}

@test "root is allowed with --deps-only or DOUSUB_ALLOW_ROOT=1" {
  export DOUSUB_TEST_EUID=0
  install_parse_args --deps-only
  install_check_user
  install_parse_args --yes
  DOUSUB_ALLOW_ROOT=1 install_check_user
}

@test "a non-interactive run without --yes is refused" {
  install_parse_args
  run install_confirm </dev/null
  [ "$status" -eq "${E_USAGE}" ]
  [[ "$output" == *"--yes"* ]]
}

@test "the plan lists packages, model download size and paths" {
  install_parse_args --yes --hermes-skill
  run install_print_plan jq cmake
  [ "$status" -eq 0 ]
  [[ "$output" == *"APT packages to install: jq cmake"* ]]
  [[ "$output" == *"1625 MB"* ]]
  [[ "$output" == *"${HOME}/.local/bin/dousub"* ]]
  [[ "$output" == *"skills/media/dousub"* ]]
}

# --- apt -------------------------------------------------------------------

@test "missing packages are computed with dpkg-query" {
  export DOUSUB_STUB_INSTALLED="${INSTALL_APT_PACKAGES[*]}"
  DOUSUB_STUB_INSTALLED="${DOUSUB_STUB_INSTALLED/ jq / }"
  DOUSUB_STUB_INSTALLED="${DOUSUB_STUB_INSTALLED/ cmake/}"
  run install_missing_packages
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'jq\ncmake')" ]
  grep -q 'dpkg-query -W -f=${Status} jq' "${DOUSUB_STUB_LOG}"
}

@test "nothing is installed when all packages are present" {
  export DOUSUB_STUB_INSTALLED="${INSTALL_APT_PACKAGES[*]}"
  run install_missing_packages
  [ -z "$output" ]
  install_apt_install
  [ ! -e "${DOUSUB_STUB_LOG}" ] || ! grep -q apt-get "${DOUSUB_STUB_LOG}"
}

@test "as root apt-get runs directly" {
  export DOUSUB_TEST_EUID=0
  run install_apt_install jq cmake
  [ "$status" -eq 0 ]
  grep -qx 'apt-get update' "${DOUSUB_STUB_LOG}"
  grep -qx 'apt-get install -y --no-install-recommends jq cmake' "${DOUSUB_STUB_LOG}"
  run ! grep -q '^sudo' "${DOUSUB_STUB_LOG}"
}

@test "a normal user installs packages with sudo -n" {
  run install_apt_install jq
  [ "$status" -eq 0 ]
  grep -qx 'sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends jq' "${DOUSUB_STUB_LOG}"
}

@test "without passwordless sudo the exact deps-only command is printed" {
  export DOUSUB_STUB_SUDO=password
  run install_apt_install jq
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [[ "$output" == *"sudo bash ${DOUSUB_ROOT}/install.sh --deps-only"* ]]
  run ! grep -q '^apt-get' "${DOUSUB_STUB_LOG}"
}

@test "a failing apt-get is a dependency error" {
  export DOUSUB_TEST_EUID=0 DOUSUB_STUB_APT_RC=100
  run install_apt_install jq
  [ "$status" -eq "${E_DEPENDENCY}" ]
}

@test "install.sh --deps-only as root installs packages and stops" {
  export DOUSUB_TEST_EUID=0 DOUSUB_STUB_INSTALLED="bash coreutils"
  run "${DOUSUB_ROOT}/install.sh" --deps-only --yes
  [ "$status" -eq 0 ]
  grep -q '^apt-get install -y --no-install-recommends .*build-essential cmake$' "${DOUSUB_STUB_LOG}"
  [[ "$output" == *"as your normal user"* ]]
  [ ! -e "${XDG_DATA_HOME}/dousub/app" ]
}
