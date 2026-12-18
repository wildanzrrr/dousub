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

# Downloads go through curl with file:// URLs.
require_curl() {
  command -v curl >/dev/null 2>&1 || skip "curl is not installed"
}

# fake_release: a tiny whisper.cpp tarball and a 64 KiB "model", plus a
# manifest (DOUSUB_VERSIONS_FILE) that points at them with file:// URLs.
fake_release() {
  local d="${BATS_TEST_TMPDIR}/release"
  mkdir -p "${d}/whisper.cpp-1.9.6"
  printf 'project(stub)\n' >"${d}/whisper.cpp-1.9.6/CMakeLists.txt"
  printf '1.9.6\n' >"${d}/whisper.cpp-1.9.6/stub-version"
  tar -C "${d}" -czf "${d}/whisper.tar.gz" whisper.cpp-1.9.6
  head -c 65536 /dev/urandom >"${d}/model.bin"
  export FAKE_MODEL="${d}/model.bin"
  export FAKE_MODEL_SHA
  FAKE_MODEL_SHA="$(sha256_file "${FAKE_MODEL}")"
  export DOUSUB_VERSIONS_FILE="${d}/versions.json"
  jq --arg wurl "file://${d}/whisper.tar.gz" --arg wsha "$(sha256_file "${d}/whisper.tar.gz")" \
    --arg murl "file://${FAKE_MODEL}" --arg msha "${FAKE_MODEL_SHA}" \
    '.whisper_cpp.url = $wurl | .whisper_cpp.sha256 = $wsha
     | .model.url = $murl | .model.sha256 = $msha | .model.size_bytes = 65536
     | .min_free_mb = {data: 1, tmp: 1}' \
    "${DOUSUB_ROOT}/assets/versions.json" >"${DOUSUB_VERSIONS_FILE}"
}

# set_manifest JQ_FILTER: edit the fake manifest in place.
set_manifest() {
  local tmp="${DOUSUB_VERSIONS_FILE}.tmp"
  jq "$1" "${DOUSUB_VERSIONS_FILE}" >"${tmp}"
  mv "${tmp}" "${DOUSUB_VERSIONS_FILE}"
}

engine_dir() {
  printf '%s/dousub/engine/whisper.cpp-v1.9.6\n' "${XDG_DATA_HOME}"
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

# --- whisper.cpp build -----------------------------------------------------

@test "download refuses plain http URLs" {
  run install_download "http://example.invalid/x" "${BATS_TEST_TMPDIR}/x"
  [ "$status" -eq "${E_INPUT}" ]
}

@test "the pinned source is verified, built with cmake and installed" {
  require_curl
  fake_release
  install_parse_args --yes --jobs 2
  run install_engine_step
  [ "$status" -eq 0 ]
  local dir
  dir="$(engine_dir)"
  [ -x "${dir}/whisper-cli" ]
  [ "$(readlink "${XDG_DATA_HOME}/dousub/bin/whisper-cli")" = "${dir}/whisper-cli" ]
  [ "$(install_whisper_version "${XDG_DATA_HOME}/dousub/bin/whisper-cli")" = 1.9.6 ]
  grep -q -- '-DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DWHISPER_BUILD_TESTS=OFF' "${DOUSUB_STUB_LOG}"
  grep -q -- "-DWHISPER_BUILD_IS_DEV=OFF -DGGML_NATIVE=ON" "${DOUSUB_STUB_LOG}"
  grep -q -- '--build .* -j 2 --target whisper-cli' "${DOUSUB_STUB_LOG}"
  # The build directory is gone.
  [ -z "$(find "${TMPDIR}" -mindepth 1 -maxdepth 1)" ]
}

@test "a source tarball with a wrong checksum is never extracted or built" {
  require_curl
  fake_release
  set_manifest ".whisper_cpp.sha256 = \"$(printf '0%.0s' {1..64})\""
  install_parse_args --yes
  run install_engine_step
  [ "$status" -eq "${E_VALIDATION}" ]
  [[ "$output" == *"checksum"* ]]
  run ! grep -q '^cmake' "${DOUSUB_STUB_LOG}"
  [ ! -e "$(engine_dir)" ]
  [ ! -e "${XDG_DATA_HOME}/dousub/bin/whisper-cli" ]
}

@test "a binary that needs its build directory is rejected" {
  require_curl
  fake_release
  export DOUSUB_STUB_CMAKE=needs-build-dir
  install_parse_args --yes
  run install_engine_step
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [[ "$output" == *"build directory"* ]]
  [ ! -e "$(engine_dir)" ]
  [ -z "$(find "${XDG_DATA_HOME}/dousub" -name 'whisper.cpp-*')" ]
}

@test "a failing build leaves no engine behind" {
  require_curl
  fake_release
  export DOUSUB_STUB_CMAKE=fail-build
  install_parse_args --yes
  run install_engine_step
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [ ! -e "$(engine_dir)" ]
}

@test "an installed engine that runs is reused without rebuilding" {
  require_curl
  fake_release
  install_parse_args --yes
  install_engine_step 2>/dev/null
  : >"${DOUSUB_STUB_LOG}"
  run install_engine_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"skipping the build"* ]]
  run ! grep -q '^cmake' "${DOUSUB_STUB_LOG}"
}

@test "--whisper-bin links an existing whisper-cli after checking it runs" {
  install_parse_args --yes --whisper-bin "${DOUSUB_ROOT}/tests/mocks/whisper-cli"
  install_engine_step 2>/dev/null
  [ "$(readlink "${XDG_DATA_HOME}/dousub/bin/whisper-cli")" = "${DOUSUB_ROOT}/tests/mocks/whisper-cli" ]
  printf '#!/bin/sh\nexit 1\n' >"${BATS_TEST_TMPDIR}/broken"
  chmod +x "${BATS_TEST_TMPDIR}/broken"
  install_parse_args --yes --whisper-bin "${BATS_TEST_TMPDIR}/broken"
  run install_engine_step
  [ "$status" -eq "${E_DEPENDENCY}" ]
}

# --- model -----------------------------------------------------------------

models_dir() {
  printf '%s/dousub/models\n' "${XDG_DATA_HOME}"
}

@test "the model is downloaded, verified, renamed and marked" {
  require_curl
  fake_release
  install_parse_args --yes
  run install_model_step
  [ "$status" -eq 0 ]
  local m
  m="$(models_dir)/ggml-large-v3-turbo.bin"
  cmp "${m}" "${FAKE_MODEL}"
  [ "$(cat "$(models_dir)/.ggml-large-v3-turbo.bin.sha256-verified")" = "${FAKE_MODEL_SHA}" ]
  [ ! -e "${m}.part" ]
}

@test "an interrupted download resumes from the .part file" {
  require_curl
  fake_release
  install_parse_args --yes
  mkdir -p "$(models_dir)"
  head -c 30000 "${FAKE_MODEL}" >"$(models_dir)/ggml-large-v3-turbo.bin.part"
  run install_model_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"resuming the model download at 30000"* ]]
  cmp "$(models_dir)/ggml-large-v3-turbo.bin" "${FAKE_MODEL}"
}

@test "a bad checksum deletes the .part and keeps the previous model" {
  require_curl
  fake_release
  set_manifest ".model.sha256 = \"$(printf 'a%.0s' {1..64})\""
  install_parse_args --yes
  mkdir -p "$(models_dir)"
  printf 'previous model\n' >"$(models_dir)/ggml-large-v3-turbo.bin"
  run install_model_step
  [ "$status" -eq "${E_VALIDATION}" ]
  [[ "$output" == *"failed verification"* ]]
  [ ! -e "$(models_dir)/ggml-large-v3-turbo.bin.part" ]
  [ "$(cat "$(models_dir)/ggml-large-v3-turbo.bin")" = "previous model" ]
  [ ! -e "$(models_dir)/.ggml-large-v3-turbo.bin.sha256-verified" ]
}

@test "a failed download keeps the .part for resuming" {
  require_curl
  fake_release
  set_manifest ".model.url = \"file://${BATS_TEST_TMPDIR}/missing.bin\""
  install_parse_args --yes
  run install_model_step
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [[ "$output" == *"rerun the installer to resume"* ]]
  [ ! -e "$(models_dir)/ggml-large-v3-turbo.bin" ]
}

@test "a verified model is reused through its marker without downloading" {
  require_curl
  fake_release
  install_parse_args --yes
  install_model_step 2>/dev/null
  set_manifest ".model.url = \"file://${BATS_TEST_TMPDIR}/missing.bin\""
  run install_model_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"reusing the verified model"* ]]
}

@test "a model newer than its marker is re-hashed, not downloaded" {
  require_curl
  fake_release
  install_parse_args --yes
  install_model_step 2>/dev/null
  local m="$(models_dir)/ggml-large-v3-turbo.bin"
  touch -d '+1 hour' "${m}"
  run install_model_is_verified "${m}" 65536 "${FAKE_MODEL_SHA}"
  [ "$status" -ne 0 ]
  set_manifest ".model.url = \"file://${BATS_TEST_TMPDIR}/missing.bin\""
  run install_model_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"verifying the existing model"* ]]
  [ "$(cat "$(models_dir)/.ggml-large-v3-turbo.bin.sha256-verified")" = "${FAKE_MODEL_SHA}" ]
}

@test "--model-file imports a good file without downloading" {
  fake_release
  set_manifest ".model.url = \"file://${BATS_TEST_TMPDIR}/missing.bin\""
  install_parse_args --yes --model-file "${FAKE_MODEL}"
  run install_model_step
  [ "$status" -eq 0 ]
  cmp "$(models_dir)/ggml-large-v3-turbo.bin" "${FAKE_MODEL}"
  [ "$(cat "$(models_dir)/.ggml-large-v3-turbo.bin.sha256-verified")" = "${FAKE_MODEL_SHA}" ]
  [ -z "$(find "$(models_dir)" -name '*.import.*')" ]
}

@test "--model-file rejects a wrong file and changes nothing" {
  fake_release
  local bad="${BATS_TEST_TMPDIR}/bad model.bin"
  head -c 65536 /dev/zero >"${bad}"
  install_parse_args --yes --model-file "${bad}"
  run install_model_step
  [ "$status" -eq "${E_VALIDATION}" ]
  [ ! -e "$(models_dir)/ggml-large-v3-turbo.bin" ]
  printf 'short' >"${bad}"
  run install_model_step
  [ "$status" -eq "${E_VALIDATION}" ]
  [[ "$output" == *"size mismatch"* ]]
  install_parse_args --yes --model-file "${BATS_TEST_TMPDIR}/nope.bin"
  run install_model_step
  [ "$status" -eq "${E_NOT_FOUND}" ]
}

@test "--skip-model installs no model" {
  install_parse_args --yes --skip-model
  run install_model_step
  [ "$status" -eq 0 ]
  [ -z "$(find "$(models_dir)" -name 'ggml-large*')" ]
}

# --- per-user install ------------------------------------------------------

# run_install [ROOT] ARGS...: full unattended install with the mock whisper,
# all APT packages reported as installed and no model.
run_install() {
  local root="${DOUSUB_ROOT}"
  if [[ "${1:-}" == --root ]]; then
    root="$2"
    shift 2
  fi
  export DOUSUB_STUB_INSTALLED="${INSTALL_APT_PACKAGES[*]}"
  run "${root}/install.sh" --yes --skip-model --whisper-bin "${DOUSUB_ROOT}/tests/mocks/whisper-cli" "$@"
}

# make_release DIR VERSION: copy the shipped paths of this repo as a release.
make_release() {
  local dir="$1" version="$2" item
  mkdir -p "${dir}"
  for item in VERSION LICENSE README.md install.sh bin lib assets hermes docs; do
    [[ -e "${DOUSUB_ROOT}/${item}" ]] && cp -R "${DOUSUB_ROOT}/${item}" "${dir}/"
  done
  printf '%s\n' "${version}" >"${dir}/VERSION"
  local tmp="${dir}/assets/versions.json.tmp"
  jq --arg v "${version}" '.dousub = $v' "${dir}/assets/versions.json" >"${tmp}"
  mv "${tmp}" "${dir}/assets/versions.json"
}

data_dir() {
  printf '%s/dousub\n' "${XDG_DATA_HOME}"
}

@test "a full install creates the app, current, launcher and settings" {
  require_curl
  run_install
  [ "$status" -eq 0 ]
  local v
  v="$(cat "${DOUSUB_ROOT}/VERSION")"
  [ "$(readlink "$(data_dir)/current")" = "app/${v}" ]
  [ -x "$(data_dir)/app/${v}/bin/dousub" ]
  [ -f "$(data_dir)/app/${v}/assets/versions.json" ]
  [ ! -e "$(data_dir)/app/${v}/tests" ]
  [ ! -e "$(data_dir)/app/${v}.new" ]
  [ "$(readlink "${HOME}/.local/bin/dousub")" = "$(data_dir)/current/bin/dousub" ]
  run "${HOME}/.local/bin/dousub" --version
  [ "$output" = "dousub ${v}" ]
  [ "$(cat "${XDG_CONFIG_HOME}/dousub/settings.json")" = "{}" ]
}

@test "the PATH line is printed when ~/.local/bin is not on PATH" {
  require_curl
  run_install
  [ "$status" -eq 0 ]
  [[ "$output" == *'export PATH="$HOME/.local/bin:$PATH"'* ]]
  PATH="${HOME}/.local/bin:${PATH}" run install_path_hint
  [ -z "$output" ]
}

@test "reinstalling keeps settings and replaces the same version" {
  require_curl
  printf '{"target":"en"}\n' >"${XDG_CONFIG_HOME}/dousub/settings.json"
  run_install
  [ "$status" -eq 0 ]
  local v
  v="$(cat "${DOUSUB_ROOT}/VERSION")"
  printf 'stale\n' >"$(data_dir)/app/${v}/stale-file"
  run_install
  [ "$status" -eq 0 ]
  [ ! -e "$(data_dir)/app/${v}/stale-file" ]
  [ "$(jq -r .target "${XDG_CONFIG_HOME}/dousub/settings.json")" = en ]
  [ -z "$(find "$(data_dir)/app" -maxdepth 1 -name '*.old.*')" ]
}

@test "an update switches current to the new version" {
  require_curl
  run_install
  local rel="${BATS_TEST_TMPDIR}/rel 2"
  make_release "${rel}" 9.9.9
  run_install --root "${rel}"
  [ "$status" -eq 0 ]
  [ "$(readlink "$(data_dir)/current")" = app/9.9.9 ]
  run "${HOME}/.local/bin/dousub" --version
  [ "$output" = "dousub 9.9.9" ]
}

@test "a failed update leaves the previous version working" {
  require_curl
  run_install
  local v rel="${BATS_TEST_TMPDIR}/broken"
  v="$(cat "${DOUSUB_ROOT}/VERSION")"
  make_release "${rel}" 9.9.9
  printf '#!/usr/bin/env bash\nexit 1\n' >"${rel}/bin/dousub"
  run_install --root "${rel}"
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [[ "$output" == *"current installation is unchanged"* ]]
  [ "$(readlink "$(data_dir)/current")" = "app/${v}" ]
  [ ! -e "$(data_dir)/app/9.9.9" ]
  [ ! -e "$(data_dir)/app/9.9.9.new" ]
  run "${HOME}/.local/bin/dousub" --version
  [ "$output" = "dousub ${v}" ]
}

@test "an existing non-symlink launcher is not overwritten" {
  require_curl
  mkdir -p "${HOME}/.local/bin"
  printf 'mine\n' >"${HOME}/.local/bin/dousub"
  run_install
  [ "$status" -eq "${E_STATE}" ]
  [ "$(cat "${HOME}/.local/bin/dousub")" = mine ]
}

@test "--hermes-skill copies the skill into HERMES_HOME/skills/media/dousub" {
  require_curl
  local rel="${BATS_TEST_TMPDIR}/rel"
  make_release "${rel}" "$(cat "${DOUSUB_ROOT}/VERSION")"
  mkdir -p "${rel}/hermes/skills/dousub/references"
  printf -- '---\nname: dousub\n---\nnew skill\n' >"${rel}/hermes/skills/dousub/SKILL.md"
  printf 'ref\n' >"${rel}/hermes/skills/dousub/references/cli.md"
  export HERMES_HOME="${BATS_TEST_TMPDIR}/hermes home"
  mkdir -p "${HERMES_HOME}/skills/media/dousub"
  printf 'old\n' >"${HERMES_HOME}/skills/media/dousub/obsolete.md"
  run_install --root "${rel}" --hermes-skill
  [ "$status" -eq 0 ]
  [[ "$output" == *"Hermes skill installed: ${HERMES_HOME}/skills/media/dousub"* ]]
  grep -q 'new skill' "${HERMES_HOME}/skills/media/dousub/SKILL.md"
  [ -f "${HERMES_HOME}/skills/media/dousub/references/cli.md" ]
  [ ! -e "${HERMES_HOME}/skills/media/dousub/obsolete.md" ]
}

@test "--hermes-skill without a skill in the release only warns" {
  install_parse_args --yes --hermes-skill
  DOUSUB_ROOT="${BATS_TEST_TMPDIR}/empty" run install_hermes_skill
  [ "$status" -eq 0 ]
  [[ "$output" == *"no Hermes skill"* ]]
}

@test "a held install lock makes a second installer fail fast" {
  require_curl
  mkdir -p "$(data_dir)"
  exec {fd}>>"$(data_dir)/.install.lock"
  flock -n "${fd}"
  run_install
  exec {fd}>&-
  [ "$status" -eq "${E_LOCKED}" ]
}

# --- uninstall -------------------------------------------------------------

@test "uninstall removes the program but keeps settings, models and workspaces" {
  require_curl
  run_install
  [ "$status" -eq 0 ]
  printf '{"target":"en"}\n' >"${XDG_CONFIG_HOME}/dousub/settings.json"
  printf 'model\n' >"$(data_dir)/models/ggml-large-v3-turbo.bin"
  make_workspace "${BATS_TEST_TMPDIR}/ws"
  run "${DOUSUB_ROOT}/install.sh" --uninstall --yes
  [ "$status" -eq 0 ]
  [ ! -e "${HOME}/.local/bin/dousub" ]
  [ ! -L "$(data_dir)/current" ]
  [ ! -e "$(data_dir)/app" ]
  [ ! -e "$(data_dir)/engine" ]
  [ ! -e "$(data_dir)/bin" ]
  [ -f "$(data_dir)/models/ggml-large-v3-turbo.bin" ]
  [ "$(jq -r .target "${XDG_CONFIG_HOME}/dousub/settings.json")" = en ]
  [ -d "${BATS_TEST_TMPDIR}/ws/.dousub" ]
  [[ "$output" == *"Models kept"* ]]
  run ! grep -q '^apt-get' "${DOUSUB_STUB_LOG}"
}

@test "uninstall --purge-models also deletes models" {
  require_curl
  run_install
  printf 'model\n' >"$(data_dir)/models/ggml-large-v3-turbo.bin"
  run "${DOUSUB_ROOT}/install.sh" --uninstall --purge-models --yes
  [ "$status" -eq 0 ]
  [ ! -e "$(data_dir)/models" ]
  [ -f "${XDG_CONFIG_HOME}/dousub/settings.json" ]
}

@test "uninstall works from the installed copy and needs --yes without a TTY" {
  require_curl
  run_install
  run "$(data_dir)/current/install.sh" --uninstall </dev/null
  [ "$status" -eq "${E_USAGE}" ]
  [ -L "${HOME}/.local/bin/dousub" ]
  run "$(data_dir)/current/install.sh" --uninstall --yes
  [ "$status" -eq 0 ]
  [ ! -e "$(data_dir)/app" ]
}

@test "uninstall leaves a launcher that is not ours" {
  mkdir -p "${HOME}/.local/bin"
  printf 'mine\n' >"${HOME}/.local/bin/dousub"
  run "${DOUSUB_ROOT}/install.sh" --uninstall --yes
  [ "$status" -eq 0 ]
  [ "$(cat "${HOME}/.local/bin/dousub")" = mine ]
}

# --- doctor at the end of the install --------------------------------------

@test "an install with a model ends with a passing doctor --smoke" {
  require_curl
  fake_release
  unset DOUSUB_MODEL
  export DOUSUB_STUB_INSTALLED="${INSTALL_APT_PACKAGES[*]}"
  run "${DOUSUB_ROOT}/install.sh" --yes --model-file "${FAKE_MODEL}" \
    --whisper-bin "${DOUSUB_ROOT}/tests/mocks/whisper-cli"
  [ "$status" -eq 0 ]
  [[ "$output" == *"dousub doctor --smoke"* ]]
  [[ "$output" == *"ok    smoke"* ]]
  [[ "$output" == *"ok    model-sha256     verified (marker)"* ]]
  [ -L "$(data_dir)/current" ]
}

@test "a failing doctor --smoke keeps the previous installation" {
  require_curl
  run_install
  [ "$status" -eq 0 ]
  local v
  v="$(cat "${DOUSUB_ROOT}/VERSION")"
  touch "$(data_dir)/app/${v}/previous-copy"
  fake_release
  unset DOUSUB_MODEL
  export DOUSUB_MOCK_WHISPER_FAIL=1
  run "${DOUSUB_ROOT}/install.sh" --yes --model-file "${FAKE_MODEL}" \
    --whisper-bin "${DOUSUB_ROOT}/tests/mocks/whisper-cli"
  [ "$status" -eq "${E_DEPENDENCY}" ]
  [[ "$output" == *"current installation is unchanged"* ]]
  [ -e "$(data_dir)/app/${v}/previous-copy" ]
  [ ! -e "$(data_dir)/app/${v}.new" ]
  run "${HOME}/.local/bin/dousub" --version
  [ "$output" = "dousub ${v}" ]
}

@test "install.sh started with sh (dash) re-executes itself under bash" {
  command -v dash >/dev/null || skip "dash not installed"
  run dash "${DOUSUB_ROOT}/install.sh" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--deps-only"* ]]
}

@test "install.sh refuses macOS with a pointer to the Docker workflow" {
  DOUSUB_UNAME_S=Darwin run bash "${DOUSUB_ROOT}/install.sh" --yes
  [ "$status" -eq 3 ]
  [[ "$output" == *"not on macOS"* ]]
  [[ "$output" == *"docker/run-e2e.sh"* ]]
}

@test "install.sh refuses other non-Linux systems" {
  DOUSUB_UNAME_S=FreeBSD run bash "${DOUSUB_ROOT}/install.sh" --yes
  [ "$status" -eq 3 ]
  [[ "$output" == *"runs on Linux"* ]]
}
