# shellcheck shell=bash
# lib/install.sh: one-command installer (docs/plan.md §3).
#
# Entry point: install_main "$@" (called by ./install.sh). Steps:
#   preflight -> confirm -> apt packages -> whisper.cpp build -> model ->
#   per-user app install -> doctor -> atomic switch of `current` and launcher.
#
# Test and container hooks (environment):
#   DOUSUB_VERSIONS_FILE  manifest to use instead of assets/versions.json
#   DOUSUB_OS_RELEASE     os-release file to read (default /etc/os-release)
#   DOUSUB_BIN_DIR        launcher directory (default ~/.local/bin)
#   DOUSUB_ALLOW_ROOT=1   allow the per-user install as root (containers, CI)
#   DOUSUB_TEST_EUID      pretend to run with this effective UID (tests only)
#   DOUSUB_GGML_NATIVE    ON (default) or OFF, see install_build_whisper

# APT packages needed at runtime and for the whisper.cpp build. Kept in sync
# with assets/versions.json (a unit test enforces it) because this list is
# needed before jq is installed.
readonly -a INSTALL_APT_PACKAGES=(
  bash coreutils findutils grep sed gawk util-linux ca-certificates curl
  tar gzip ffmpeg jq build-essential cmake
)

# Paths copied from the release into $DATA/app/<version>/.
readonly -a INSTALL_APP_PATHS=(VERSION LICENSE README.md install.sh bin lib assets hermes docs)

# ---------------------------------------------------------------------------
# Options
# ---------------------------------------------------------------------------

install_usage() {
  cat <<'EOF'
Usage: bash install.sh [options]

Install dousub for the current user: APT packages (with sudo when needed),
a pinned whisper.cpp build, the ggml-large-v3-turbo model, the app under
$XDG_DATA_HOME/dousub and the launcher ~/.local/bin/dousub.

Options
  -y, --yes           Unattended: do not ask for confirmation
  --deps-only         Install the APT packages and exit (run as root on
                      systems without sudo, then rerun as your user)
  --model-file PATH   Import an existing ggml-large-v3-turbo.bin after
                      verifying its size and SHA-256 (no model download)
  --skip-model        Do not install the model (CI and testing)
  --whisper-bin PATH  Use an existing whisper-cli instead of building it
  --hermes-skill      Also install the Hermes agent skill into
                      ${HERMES_HOME:-~/.hermes}/skills/media/dousub/
  --jobs N            Build parallelism (default: min(nproc, 4))
  --uninstall         Remove the launcher, app versions and engine. Keeps
                      settings, models, workspaces and APT packages
  --purge-models      With --uninstall, also delete downloaded models
  -h, --help          Show this help

Never run the per-user install as root. Exit codes: 0 ok, 1 declined or
general error, 2 usage, 3 dependency, 4 bad manifest or URL, 5 checksum or
verification failure, 6 another install is running, 7 --model-file not found,
8 an existing launcher is not a symlink.
EOF
}

# install_default_jobs: min(nproc, 4).
install_default_jobs() {
  local n
  n="$(nproc 2>/dev/null || echo 1)"
  is_uint "${n}" || n=1
  ((n > 4)) && n=4
  ((n < 1)) && n=1
  printf '%s\n' "${n}"
}

# install_parse_args ARGS...: set the INSTALL_OPT_* globals.
install_parse_args() {
  declare -g INSTALL_OPT_YES=0 INSTALL_OPT_DEPS_ONLY=0 INSTALL_OPT_SKIP_MODEL=0
  declare -g INSTALL_OPT_HERMES=0 INSTALL_OPT_UNINSTALL=0 INSTALL_OPT_PURGE_MODELS=0
  declare -g INSTALL_OPT_HELP=0 INSTALL_OPT_MODEL_FILE="" INSTALL_OPT_WHISPER_BIN=""
  declare -g INSTALL_OPT_JOBS=""
  while (($#)); do
    case "$1" in
      -y | --yes) INSTALL_OPT_YES=1 ;;
      --deps-only) INSTALL_OPT_DEPS_ONLY=1 ;;
      --skip-model) INSTALL_OPT_SKIP_MODEL=1 ;;
      --hermes-skill) INSTALL_OPT_HERMES=1 ;;
      --uninstall) INSTALL_OPT_UNINSTALL=1 ;;
      --purge-models) INSTALL_OPT_PURGE_MODELS=1 ;;
      -h | --help) INSTALL_OPT_HELP=1 ;;
      --model-file | --whisper-bin | --jobs)
        if (($# < 2)) || [[ -z "$2" ]]; then
          die "${E_USAGE}" "$1 needs a value"
        fi
        case "$1" in
          --model-file) INSTALL_OPT_MODEL_FILE="$2" ;;
          --whisper-bin) INSTALL_OPT_WHISPER_BIN="$2" ;;
          --jobs) INSTALL_OPT_JOBS="$2" ;;
        esac
        shift
        ;;
      --model-file=*) INSTALL_OPT_MODEL_FILE="${1#*=}" ;;
      --whisper-bin=*) INSTALL_OPT_WHISPER_BIN="${1#*=}" ;;
      --jobs=*) INSTALL_OPT_JOBS="${1#*=}" ;;
      *) die "${E_USAGE}" "unknown option: $1 (see bash install.sh --help)" ;;
    esac
    shift
  done
  if [[ -n "${INSTALL_OPT_JOBS}" ]]; then
    [[ "${INSTALL_OPT_JOBS}" =~ ^[1-9][0-9]*$ ]] || die "${E_USAGE}" "--jobs needs a positive integer"
  else
    INSTALL_OPT_JOBS="$(install_default_jobs)"
  fi
  if [[ -n "${INSTALL_OPT_MODEL_FILE}" ]] && ((INSTALL_OPT_SKIP_MODEL)); then
    die "${E_USAGE}" "--model-file and --skip-model cannot be combined"
  fi
  if ((INSTALL_OPT_PURGE_MODELS && !INSTALL_OPT_UNINSTALL)); then
    die "${E_USAGE}" "--purge-models only works with --uninstall"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Manifest (assets/versions.json)
# ---------------------------------------------------------------------------

install_versions_file() {
  printf '%s\n' "${DOUSUB_VERSIONS_FILE:-${DOUSUB_ROOT}/assets/versions.json}"
}

# install_manifest FILTER: print a raw value from the manifest; die if absent.
install_manifest() {
  local file value
  file="$(install_versions_file)"
  [[ -r "${file}" ]] || die "${E_NOT_FOUND}" "version manifest not found: ${file}"
  value="$(jq -r "($1) // empty" "${file}")" || die "${E_INPUT}" "invalid version manifest: ${file}"
  [[ -n "${value}" ]] || die "${E_INPUT}" "version manifest ${file} has no value for $1"
  printf '%s\n' "${value}"
}

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------

install_bin_dir() { printf '%s\n' "${DOUSUB_BIN_DIR:-${HOME}/.local/bin}"; }
install_hermes_skill_dir() { printf '%s/skills/media/dousub\n' "${HERMES_HOME:-${HOME}/.hermes}"; }

# install_euid: effective UID (DOUSUB_TEST_EUID overrides it in tests).
install_euid() { printf '%s\n' "${DOUSUB_TEST_EUID:-${EUID}}"; }

# ---------------------------------------------------------------------------
# Temporary files: removed by install_cleanup (EXIT trap in install.sh)
# ---------------------------------------------------------------------------

declare -ga INSTALL_TMP_PATHS=()

# install_mktemp_dir PREFIX: create and register a temp dir under $TMPDIR.
install_mktemp_dir() {
  local dir
  dir="$(mktemp -d "${TMPDIR:-/tmp}/dousub-$1.XXXXXX")" || die "${E_GENERAL}" "cannot create a temporary directory in ${TMPDIR:-/tmp}"
  INSTALL_TMP_PATHS+=("${dir}")
  printf '%s\n' "${dir}"
}

install_cleanup() {
  local p
  for p in "${INSTALL_TMP_PATHS[@]}"; do
    [[ -n "${p}" ]] && rm -rf -- "${p}"
  done
  INSTALL_TMP_PATHS=()
}

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------

# _install_os_field KEY FILE: read KEY from an os-release file without sourcing it.
_install_os_field() {
  local key="$1" file="$2" line value=""
  while IFS= read -r line; do
    if [[ "${line}" == "${key}="* ]]; then
      value="${line#*=}"
      value="${value#\"}"
      value="${value%\"}"
      value="${value#\'}"
      value="${value%\'}"
    fi
  done <"${file}"
  printf '%s\n' "${value}"
}

# install_check_platform: die on non-Linux, warn on non-Debian or not Debian 13.
install_check_platform() {
  local kernel file id="" version_id=""
  kernel="$(uname -s)"
  [[ "${kernel}" == Linux ]] || die "${E_DEPENDENCY}" "dousub supports Linux only (found ${kernel})"
  file="${DOUSUB_OS_RELEASE:-/etc/os-release}"
  if [[ -r "${file}" ]]; then
    id="$(_install_os_field ID "${file}")"
    version_id="$(_install_os_field VERSION_ID "${file}")"
  fi
  if [[ "${id}" != debian ]]; then
    log_warn "this is not Debian (ID=${id:-unknown}); dousub is tested on Debian 13 only"
  elif [[ "${version_id}" != 13 ]]; then
    log_warn "this is Debian ${version_id:-unknown}; dousub is tested on Debian 13 (trixie)"
  fi
  return 0
}

# install_detect_arch: print amd64 or arm64; die on anything else.
install_detect_arch() {
  local arch
  if command -v dpkg >/dev/null 2>&1; then
    arch="$(dpkg --print-architecture)"
  else
    case "$(uname -m)" in
      x86_64) arch=amd64 ;;
      aarch64 | arm64) arch=arm64 ;;
      *) arch="$(uname -m)" ;;
    esac
  fi
  case "${arch}" in
    amd64 | arm64) printf '%s\n' "${arch}" ;;
    *) die "${E_DEPENDENCY}" "unsupported architecture ${arch} (dousub needs amd64 or arm64)" ;;
  esac
}

# _install_existing_ancestor DIR: print DIR or its nearest existing parent.
_install_existing_ancestor() {
  local dir="$1"
  while [[ ! -e "${dir}" && "${dir}" != / && -n "${dir}" ]]; do
    dir="$(dirname -- "${dir}")"
  done
  printf '%s\n' "${dir:-/}"
}

# install_check_writable DIR...: die unless each DIR (or the parent that
# would hold it) is a writable directory. Creates nothing.
install_check_writable() {
  local dir base
  for dir in "$@"; do
    base="$(_install_existing_ancestor "${dir}")"
    [[ -d "${base}" && -w "${base}" ]] || die "${E_DEPENDENCY}" "not writable: ${dir} (checked ${base})"
  done
}

# install_free_mb DIR: free megabytes on the filesystem that holds DIR.
install_free_mb() {
  local base
  base="$(_install_existing_ancestor "$1")"
  df -Pm -- "${base}" | awk 'NR == 2 { print $4 }'
}

# install_check_space DIR NEED_MB LABEL: die if DIR has less than NEED_MB free.
install_check_space() {
  local dir="$1" need="$2" label="$3" free
  free="$(install_free_mb "${dir}")"
  is_uint "${free}" || die "${E_DEPENDENCY}" "cannot read free disk space for ${dir}"
  if ((free < need)); then
    die "${E_DEPENDENCY}" "not enough disk space for ${label} in ${dir}: ${free} MB free, ${need} MB needed"
  fi
  log_debug "disk ${label}: ${free} MB free in ${dir} (need ${need} MB)"
}

# install_check_user: refuse the per-user install as root.
install_check_user() {
  if [[ "$(install_euid)" == 0 ]] && ((!INSTALL_OPT_DEPS_ONLY)) && [[ "${DOUSUB_ALLOW_ROOT:-0}" != 1 ]]; then
    die "${E_USAGE}" "do not run the dousub install as root. Run 'bash install.sh --deps-only' as root for packages, then 'bash install.sh' as your normal user (DOUSUB_ALLOW_ROOT=1 overrides this in containers)"
  fi
}

# _install_human_mb BYTES
_install_human_mb() {
  printf '%s MB\n' "$((($1 + 999999) / 1000000))"
}

# install_print_plan MISSING_PKGS...: summary of what will happen (stderr).
install_print_plan() {
  local data config bin
  data="$(config_data_dir)"
  config="$(config_config_dir)"
  bin="$(install_bin_dir)"
  {
    printf 'dousub %s will be installed for user %s\n' "$(<"${DOUSUB_ROOT}/VERSION")" "$(id -un 2>/dev/null || echo "?")"
    if (($#)); then
      printf '  APT packages to install: %s\n' "$*"
    else
      printf '  APT packages: all present\n'
    fi
    if ((INSTALL_OPT_DEPS_ONLY)); then
      return 0
    fi
    if command -v jq >/dev/null 2>&1; then
      if [[ -n "${INSTALL_OPT_WHISPER_BIN}" ]]; then
        printf '  whisper-cli: use %s\n' "${INSTALL_OPT_WHISPER_BIN}"
      else
        printf '  whisper.cpp %s: build from source (download %s)\n' \
          "$(install_manifest .whisper_cpp.tag)" "$(_install_human_mb "$(install_manifest .whisper_cpp.size_bytes)")"
      fi
      if ((INSTALL_OPT_SKIP_MODEL)); then
        printf '  model: skipped (--skip-model)\n'
      elif [[ -n "${INSTALL_OPT_MODEL_FILE}" ]]; then
        printf '  model: import %s\n' "${INSTALL_OPT_MODEL_FILE}"
      else
        printf '  model %s: download %s unless already verified\n' \
          "$(install_manifest .model.name)" "$(_install_human_mb "$(install_manifest .model.size_bytes)")"
      fi
    else
      printf '  whisper.cpp source and the Whisper model (about 1.6 GB) are downloaded after jq is installed\n'
    fi
    printf '  program files and models: %s\n' "${data}"
    printf '  settings: %s\n' "${config}"
    printf '  launcher: %s/dousub\n' "${bin}"
    if ((INSTALL_OPT_HERMES)); then
      printf '  Hermes skill: %s\n' "$(install_hermes_skill_dir)"
    fi
  } >&2
}

# install_confirm: ask unless --yes. A non-interactive run needs --yes.
install_confirm() {
  ((INSTALL_OPT_YES)) && return 0
  [[ -t 0 ]] || die "${E_USAGE}" "no terminal to confirm on; rerun with --yes for an unattended install"
  local answer
  read -r -p "Continue? [y/N] " answer
  [[ "${answer,,}" == y || "${answer,,}" == yes ]] || die "${E_GENERAL}" "installation cancelled"
}

# install_preflight: platform, architecture and writable paths.
install_preflight() {
  require_bash5
  install_check_platform
  local arch
  arch="$(install_detect_arch)"
  log_debug "architecture: ${arch}"
  ((INSTALL_OPT_DEPS_ONLY)) && return 0
  install_check_writable "$(config_data_dir)" "$(config_config_dir)" "$(install_bin_dir)" "${TMPDIR:-/tmp}"
}

# ---------------------------------------------------------------------------
# APT packages
# ---------------------------------------------------------------------------

# install_pkg_installed PKG: succeed when dpkg reports PKG as installed.
install_pkg_installed() {
  local status
  # shellcheck disable=SC2016  # ${Status} is a dpkg-query format field, not a shell expansion
  status="$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null)" || return 1
  [[ "${status}" == "install ok installed" ]]
}

# install_missing_packages: print missing APT packages, one per line.
install_missing_packages() {
  local pkg
  if ! command -v dpkg-query >/dev/null 2>&1; then
    log_warn "dpkg-query not found: cannot check APT packages; make sure these are installed: ${INSTALL_APT_PACKAGES[*]}"
    return 0
  fi
  for pkg in "${INSTALL_APT_PACKAGES[@]}"; do
    install_pkg_installed "${pkg}" || printf '%s\n' "${pkg}"
  done
}

# install_apt_mode: how APT can run here: root, sudo (passwordless) or manual.
install_apt_mode() {
  if [[ "$(install_euid)" == 0 ]]; then
    printf 'root\n'
  elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    printf 'sudo\n'
  else
    printf 'manual\n'
  fi
}

# install_apt_install PKG...: install packages as root or with `sudo -n`.
# Without either, print the exact administrator command and fail.
install_apt_install() {
  (($#)) || return 0
  local -a prefix=()
  local script
  script="$(printf '%q' "${DOUSUB_ROOT}/install.sh")"
  case "$(install_apt_mode)" in
    root) ;;
    sudo) prefix=(sudo -n) ;;
    *)
      die "${E_DEPENDENCY}" "missing APT packages: $*
  Ask an administrator to run one of these, then rerun 'bash ${script}':
    sudo bash ${script} --deps-only
    su -c 'bash ${script} --deps-only'    (as root, on systems without sudo)"
      ;;
  esac
  log_info "installing APT packages: $*"
  "${prefix[@]}" env DEBIAN_FRONTEND=noninteractive apt-get update >&2 ||
    die "${E_DEPENDENCY}" "apt-get update failed"
  "${prefix[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@" >&2 ||
    die "${E_DEPENDENCY}" "apt-get install failed for: $*"
}

# ---------------------------------------------------------------------------
# Downloads and verification
# ---------------------------------------------------------------------------

# install_file_size PATH: size in bytes.
install_file_size() {
  stat -c %s -- "$1"
}

# install_verify_sha256 PATH EXPECTED: succeed when PATH hashes to EXPECTED.
install_verify_sha256() {
  local path="$1" expected="$2" actual
  actual="$(sha256_file "${path}")"
  if [[ "${actual}" != "${expected}" ]]; then
    log_error "checksum mismatch for ${path}: expected ${expected}, got ${actual}"
    return 1
  fi
}

# install_download URL DEST [--resume]: fetch URL into DEST with curl
# (retries, redirects only to HTTPS). URL must be https:// or file:// (local
# mirrors and tests). --resume continues a partial DEST with `curl -C -`.
install_download() {
  local url="$1" dest="$2" resume="${3:-}"
  case "${url}" in
    https://* | file://*) ;;
    *) die "${E_INPUT}" "refusing to download from a non-HTTPS URL: ${url}" ;;
  esac
  local -a args=(--fail --location --retry 3 --retry-delay 2 --connect-timeout 30
    --proto '=https,file' --proto-redir '=https' --output "${dest}")
  if [[ "${resume}" == --resume ]]; then
    args+=(--continue-at -)
  fi
  if [[ -t 2 ]]; then
    args+=(--progress-bar)
  else
    args+=(--silent --show-error)
  fi
  curl "${args[@]}" --url "${url}" || {
    log_error "download failed: ${url}"
    return 1
  }
}

# install_symlink_atomic TARGET LINK: point LINK at TARGET with a rename, so
# LINK never disappears or points at a half-written target.
install_symlink_atomic() {
  local target="$1" link="$2" tmp
  mkdir -p -- "$(dirname -- "${link}")"
  tmp="${link}.tmp.$$"
  ln -sfn -- "${target}" "${tmp}"
  mv -Tf -- "${tmp}" "${link}"
}

# install_replace_dir STAGE DEST: move the complete directory STAGE to DEST.
# An existing DEST is moved aside first and restored if the rename fails.
install_replace_dir() {
  local stage="$1" dest="$2" old
  mkdir -p -- "$(dirname -- "${dest}")"
  if [[ -e "${dest}" || -L "${dest}" ]]; then
    old="${dest}.old.$$"
    rm -rf -- "${old}"
    mv -T -- "${dest}" "${old}" || die "${E_GENERAL}" "cannot move ${dest} aside"
    if ! mv -T -- "${stage}" "${dest}"; then
      mv -T -- "${old}" "${dest}"
      die "${E_GENERAL}" "cannot move ${stage} to ${dest}"
    fi
    rm -rf -- "${old}"
  else
    mv -T -- "${stage}" "${dest}" || die "${E_GENERAL}" "cannot move ${stage} to ${dest}"
  fi
}

# ---------------------------------------------------------------------------
# whisper.cpp engine
# ---------------------------------------------------------------------------

install_engine_dir() { printf '%s/engine/whisper.cpp-%s\n' "$(config_data_dir)" "$1"; }
install_whisper_link() { printf '%s/bin/whisper-cli\n' "$(config_data_dir)"; }

# install_whisper_version BIN: print the version reported by `BIN --version`.
install_whisper_version() {
  local out
  out="$("$1" --version 2>&1)" || return 1
  out="${out##*version: }"
  printf '%s\n' "${out%%$'\n'*}"
}

# install_whisper_runs BIN: BIN is executable, `--help` exits 0 and
# `--version` reports a version.
install_whisper_runs() {
  local bin="$1" version
  [[ -f "${bin}" && -x "${bin}" ]] || return 1
  "${bin}" --help >/dev/null 2>&1 || return 1
  version="$(install_whisper_version "${bin}")" || return 1
  [[ -n "${version}" ]]
}

# install_build_whisper TAG URL SHA256 DEST_DIR: download the pinned source,
# verify it BEFORE extracting, build only whisper-cli and install it into
# DEST_DIR. The build directory is removed before the binary is verified, so
# a binary that depends on build artefacts is rejected.
#
# WHISPER_BUILD_IS_DEV=OFF makes `whisper-cli --version` report the release
# version (for example 1.9.6) instead of 1.9.6-dev.
#
# GGML_NATIVE=ON (default) compiles for the CPU of this machine (AVX2/AVX-512
# on amd64, dotprod/i8mm on arm64), which is markedly faster for CPU-only
# inference. The engine is always built on the host that runs it. Set
# DOUSUB_GGML_NATIVE=OFF when the data directory is copied to other hardware
# or the VM may migrate to an older CPU.
install_build_whisper() {
  local tag="$1" url="$2" sha="$3" dest="$4"
  local native="${DOUSUB_GGML_NATIVE:-ON}"
  [[ "${native}" == ON || "${native}" == OFF ]] || die "${E_USAGE}" "DOUSUB_GGML_NATIVE must be ON or OFF"
  require_cmd cmake make c++ tar gzip curl
  local need_mb work tarball
  need_mb="$(install_manifest .min_free_mb.tmp)"
  install_check_space "${TMPDIR:-/tmp}" "${need_mb}" "the whisper.cpp build"

  work="$(install_mktemp_dir build)"
  tarball="${work}/whisper.cpp-${tag}.tar.gz"
  log_info "downloading whisper.cpp ${tag}"
  install_download "${url}" "${tarball}" || die "${E_DEPENDENCY}" "could not download whisper.cpp ${tag}"
  install_verify_sha256 "${tarball}" "${sha}" ||
    die "${E_VALIDATION}" "whisper.cpp ${tag} source failed checksum verification; nothing was built"

  mkdir -p -- "${work}/src"
  tar -xzf "${tarball}" -C "${work}/src" --strip-components=1 --no-same-owner ||
    die "${E_DEPENDENCY}" "could not extract ${tarball}"
  log_info "building whisper-cli ${tag} with ${INSTALL_OPT_JOBS} jobs (GGML_NATIVE=${native}); this takes several minutes"
  cmake -S "${work}/src" -B "${work}/build" \
    -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
    -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF -DWHISPER_BUILD_EXAMPLES=ON \
    -DWHISPER_BUILD_IS_DEV=OFF -DGGML_NATIVE="${native}" >&2 || die "${E_DEPENDENCY}" "cmake configure failed for whisper.cpp ${tag}"
  cmake --build "${work}/build" --config Release -j "${INSTALL_OPT_JOBS}" --target whisper-cli >&2 ||
    die "${E_DEPENDENCY}" "whisper.cpp ${tag} build failed"
  local built="${work}/build/bin/whisper-cli"
  [[ -f "${built}" && -x "${built}" ]] || die "${E_DEPENDENCY}" "build finished but ${built} is missing"

  local stage="${dest}.new.$$"
  rm -rf -- "${stage}"
  mkdir -p -- "${stage}"
  cp -- "${built}" "${stage}/whisper-cli"
  chmod 0755 -- "${stage}/whisper-cli"
  rm -rf -- "${work}"
  if ! install_whisper_runs "${stage}/whisper-cli"; then
    rm -rf -- "${stage}"
    die "${E_DEPENDENCY}" "the built whisper-cli does not run once its build directory is removed"
  fi
  install_replace_dir "${stage}" "${dest}"
  log_info "installed whisper-cli $(install_whisper_version "${dest}/whisper-cli") in ${dest}"
}

# install_engine_step: provide $DATA/bin/whisper-cli. Uses --whisper-bin when
# given, reuses an installed engine of the pinned tag that runs, else builds.
install_engine_step() {
  local link tag url sha dir bin
  link="$(install_whisper_link)"
  if [[ -n "${INSTALL_OPT_WHISPER_BIN}" ]]; then
    bin="$(readlink -f -- "${INSTALL_OPT_WHISPER_BIN}")" || die "${E_NOT_FOUND}" "not found: ${INSTALL_OPT_WHISPER_BIN}"
    install_whisper_runs "${bin}" || die "${E_DEPENDENCY}" "--whisper-bin ${bin} does not run (--help and --version must work)"
    install_symlink_atomic "${bin}" "${link}"
    log_info "using whisper-cli ${bin}"
    return 0
  fi
  tag="$(install_manifest .whisper_cpp.tag)"
  url="$(install_manifest .whisper_cpp.url)"
  sha="$(install_manifest .whisper_cpp.sha256)"
  dir="$(install_engine_dir "${tag}")"
  if install_whisper_runs "${dir}/whisper-cli"; then
    log_info "whisper.cpp ${tag} is already installed; skipping the build"
  else
    install_build_whisper "${tag}" "${url}" "${sha}" "${dir}"
  fi
  install_symlink_atomic "${dir}/whisper-cli" "${link}"
}

# ---------------------------------------------------------------------------
# Model
# ---------------------------------------------------------------------------

install_models_dir() { printf '%s/models\n' "$(config_data_dir)"; }

# install_model_marker MODEL: marker written after a full verification.
install_model_marker() {
  printf '%s/.%s.sha256-verified\n' "$(dirname -- "$1")" "$(basename -- "$1")"
}

# install_model_is_verified MODEL SIZE SHA256: cheap check. MODEL has SIZE
# bytes and a marker holding SHA256 that is not older than MODEL.
install_model_is_verified() {
  local model="$1" size="$2" sha="$3" marker
  marker="$(install_model_marker "${model}")"
  [[ -f "${model}" && -f "${marker}" ]] || return 1
  [[ "$(install_file_size "${model}")" == "${size}" ]] || return 1
  [[ "$(<"${marker}")" == "${sha}" ]] || return 1
  [[ ! "${model}" -nt "${marker}" ]]
}

# install_model_verify FILE SIZE SHA256: full check, size first.
install_model_verify() {
  local file="$1" size="$2" sha="$3" actual
  actual="$(install_file_size "${file}")"
  if [[ "${actual}" != "${size}" ]]; then
    log_error "size mismatch for ${file}: expected ${size} bytes, got ${actual}"
    return 1
  fi
  install_verify_sha256 "${file}" "${sha}"
}

# install_model_write_marker MODEL SHA256
install_model_write_marker() {
  printf '%s\n' "$2" | atomic_write "$(install_model_marker "$1")"
}

# install_model_space MODEL SIZE: enough room next to MODEL for SIZE bytes.
install_model_space() {
  local dir need
  dir="$(dirname -- "$1")"
  need="$((($2 + 1048575) / 1048576 + 64))"
  install_check_space "${dir}" "${need}" "the model"
}

# install_model_import SRC MODEL SIZE SHA256: verify SRC, then copy it to
# MODEL atomically. A file that fails verification changes nothing.
install_model_import() {
  local src="$1" model="$2" size="$3" sha="$4"
  [[ -f "${src}" && -r "${src}" ]] || die "${E_NOT_FOUND}" "model file not found or unreadable: ${src}"
  log_info "verifying ${src} (size and SHA-256)"
  install_model_verify "${src}" "${size}" "${sha}" ||
    die "${E_VALIDATION}" "${src} is not the pinned $(basename -- "${model}"); nothing was changed"
  if install_model_is_verified "${model}" "${size}" "${sha}"; then
    log_info "the installed model is already this verified file"
    return 0
  fi
  install_model_space "${model}" "${size}"
  local tmp="${model}.import.$$"
  cp -- "${src}" "${tmp}" || {
    rm -f -- "${tmp}"
    die "${E_GENERAL}" "could not copy ${src}"
  }
  if ! install_model_verify "${tmp}" "${size}" "${sha}"; then
    rm -f -- "${tmp}"
    die "${E_VALIDATION}" "the copy of ${src} is corrupt; nothing was changed"
  fi
  mv -f -- "${tmp}" "${model}"
  install_model_write_marker "${model}" "${sha}"
  log_info "imported model to ${model}"
}

# install_model_download URL MODEL SIZE SHA256: download to MODEL.part
# (resumable), verify, then rename. A bad download deletes the .part and
# leaves any previous MODEL untouched.
install_model_download() {
  local url="$1" model="$2" size="$3" sha="$4"
  local part="${model}.part" have=0
  [[ -f "${part}" ]] && have="$(install_file_size "${part}")"
  if ((have > size)); then
    rm -f -- "${part}"
    have=0
  fi
  if ((have < size)); then
    ((have > 0)) && log_info "resuming the model download at ${have} of ${size} bytes"
    log_info "downloading $(basename -- "${model}") ($(_install_human_mb "${size}"))"
    install_download "${url}" "${part}" --resume ||
      die "${E_DEPENDENCY}" "model download failed; rerun the installer to resume (${part} is kept)"
  fi
  log_info "verifying the downloaded model"
  if ! install_model_verify "${part}" "${size}" "${sha}"; then
    rm -f -- "${part}"
    die "${E_VALIDATION}" "the downloaded model failed verification and was deleted; any previous model is unchanged"
  fi
  mv -f -- "${part}" "${model}"
  install_model_write_marker "${model}" "${sha}"
  log_info "model ready: ${model}"
}

# install_model_step: provide $DATA/models/<name>, the exact pinned model.
# Never substitutes another model.
install_model_step() {
  if ((INSTALL_OPT_SKIP_MODEL)); then
    log_info "skipping the model (--skip-model)"
    return 0
  fi
  local name url size sha model
  name="$(install_manifest .model.name)"
  url="$(install_manifest .model.url)"
  size="$(install_manifest .model.size_bytes)"
  sha="$(install_manifest .model.sha256)"
  model="$(install_models_dir)/${name}"
  mkdir -p -- "$(install_models_dir)"

  if [[ -n "${INSTALL_OPT_MODEL_FILE}" ]]; then
    install_model_import "${INSTALL_OPT_MODEL_FILE}" "${model}" "${size}" "${sha}"
    return 0
  fi
  if install_model_is_verified "${model}" "${size}" "${sha}"; then
    log_info "reusing the verified model ${model}"
    return 0
  fi
  if [[ -f "${model}" && "$(install_file_size "${model}")" == "${size}" ]]; then
    log_info "verifying the existing model ${model}"
    if install_model_verify "${model}" "${size}" "${sha}"; then
      install_model_write_marker "${model}" "${sha}"
      return 0
    fi
    log_warn "the existing model failed verification; downloading a fresh copy"
  fi
  install_model_space "${model}" "${size}"
  install_model_download "${url}" "${model}" "${size}" "${sha}"
}

# ---------------------------------------------------------------------------
# Per-user application install
# ---------------------------------------------------------------------------

install_app_root() { printf '%s/app\n' "$(config_data_dir)"; }
install_current_link() { printf '%s/current\n' "$(config_data_dir)"; }
install_stage_dir() { printf '%s/%s.new\n' "$(install_app_root)" "$1"; }

# install_app_stage VERSION: copy the release into $DATA/app/<v>.new and
# check that its bin/dousub reports VERSION. A failure removes the stage.
install_app_stage() {
  local version="$1" stage item out
  stage="$(install_stage_dir "${version}")"
  rm -rf -- "${stage}"
  mkdir -p -- "${stage}"
  for item in "${INSTALL_APP_PATHS[@]}"; do
    [[ -e "${DOUSUB_ROOT}/${item}" ]] || continue
    cp -R -- "${DOUSUB_ROOT}/${item}" "${stage}/" || {
      rm -rf -- "${stage}"
      die "${E_GENERAL}" "could not copy ${item} into ${stage}"
    }
  done
  if ! out="$("${stage}/bin/dousub" --version 2>&1)" || [[ "${out}" != "dousub ${version}" ]]; then
    rm -rf -- "${stage}"
    die "${E_DEPENDENCY}" "the new dousub ${version} does not run (got: ${out:-nothing}); the current installation is unchanged"
  fi
}

# install_launcher: ~/.local/bin/dousub -> $DATA/current/bin/dousub.
install_launcher() {
  local launcher
  launcher="$(install_bin_dir)/dousub"
  if [[ -e "${launcher}" && ! -L "${launcher}" ]]; then
    die "${E_STATE}" "${launcher} exists and is not a symlink; move it away and rerun the installer"
  fi
  install_symlink_atomic "$(install_current_link)/bin/dousub" "${launcher}"
}

# install_settings: create an empty user settings file only when missing.
install_settings() {
  local file
  file="$(config_user_settings_file)"
  [[ -e "${file}" ]] && return 0
  printf '{}\n' | atomic_write "${file}"
}

# install_path_hint: print the PATH line when the launcher dir is not on PATH.
# Shell startup files are never edited.
install_path_hint() {
  local bin_dir line
  bin_dir="$(install_bin_dir)"
  case ":${PATH}:" in
    *":${bin_dir}:"*) return 0 ;;
  esac
  if [[ "${bin_dir}" == "${HOME}/.local/bin" ]]; then
    # shellcheck disable=SC2016  # the literal line is meant for the user's shell rc file
    line='export PATH="$HOME/.local/bin:$PATH"'
  else
    line="export PATH=$(printf '%q' "${bin_dir}"):\"\$PATH\""
  fi
  printf '%s is not on your PATH. Add this line to ~/.profile or ~/.bashrc:\n  %s\n' "${bin_dir}" "${line}"
}

# install_hermes_skill: copy hermes/skills/dousub/ into the Hermes skills
# tree (category "media"), replacing an older copy atomically.
install_hermes_skill() {
  local src="${DOUSUB_ROOT}/hermes/skills/dousub" dest stage
  if [[ ! -d "${src}" ]]; then
    log_warn "this release has no Hermes skill (${src}); skipping --hermes-skill"
    return 0
  fi
  dest="$(install_hermes_skill_dir)"
  stage="${dest}.new.$$"
  mkdir -p -- "$(dirname -- "${dest}")"
  rm -rf -- "${stage}"
  cp -R -- "${src}" "${stage}" || die "${E_GENERAL}" "could not copy the Hermes skill to ${stage}"
  install_replace_dir "${stage}" "${dest}"
  printf 'Hermes skill installed: %s\n' "${dest}"
}

# install_app_doctor STAGE: run the staged version's `dousub doctor`
# (with --smoke unless --skip-model) before anything is switched.
install_app_doctor() {
  local stage="$1"
  local -a args=(doctor)
  ((INSTALL_OPT_SKIP_MODEL)) || args+=(--smoke)
  log_info "checking the new installation: dousub ${args[*]}"
  if "${stage}/bin/dousub" "${args[@]}" >&2; then
    return 0
  fi
  if ((INSTALL_OPT_SKIP_MODEL)); then
    log_warn "dousub doctor reported problems; expected without a model (--skip-model)"
    return 0
  fi
  rm -rf -- "${stage}"
  die "${E_DEPENDENCY}" "dousub ${args[*]} failed for the new installation; the current installation is unchanged"
}

# install_app_step: stage, verify (version, doctor) and promote the app,
# then switch `current` and the launcher. Until the switch the previous
# version stays in use, so a failed update leaves it working.
install_app_step() {
  local version stage
  version="$(<"${DOUSUB_ROOT}/VERSION")"
  install_settings
  install_app_stage "${version}"
  stage="$(install_stage_dir "${version}")"
  install_app_doctor "${stage}"
  install_replace_dir "${stage}" "$(install_app_root)/${version}"
  install_symlink_atomic "app/${version}" "$(install_current_link)"
  install_launcher
  log_info "dousub ${version} is installed"
}

# install_space_preflight: fail early, before the build, when the data dir
# cannot hold the model download.
install_space_preflight() {
  local need=64 name model
  if ((!INSTALL_OPT_SKIP_MODEL)) && [[ -z "${INSTALL_OPT_MODEL_FILE}" ]]; then
    name="$(install_manifest .model.name)"
    model="$(install_models_dir)/${name}"
    if [[ ! -f "${model}" ]]; then
      need="$(install_manifest .min_free_mb.data)"
    fi
  fi
  install_check_space "$(config_data_dir)" "${need}" "program files and the model"
}

# install_user_steps: everything after the APT step, run under a lock.
install_user_steps() {
  install_space_preflight
  install_engine_step
  install_model_step
  install_app_step
  if ((INSTALL_OPT_HERMES)); then
    install_hermes_skill
  fi
  printf 'dousub %s installed for %s\n' "$(<"${DOUSUB_ROOT}/VERSION")" "$(id -un 2>/dev/null || echo "this user")"
  printf '  launcher: %s/dousub\n  data: %s\n  settings: %s\n' \
    "$(install_bin_dir)" "$(config_data_dir)" "$(config_user_settings_file)"
  install_path_hint
}

# ---------------------------------------------------------------------------
# Uninstall
# ---------------------------------------------------------------------------

# install_uninstall_files: remove the launcher, app versions, engine and
# links. Keeps settings, workspaces, APT packages and (unless
# --purge-models) models. --hermes-skill also removes the Hermes skill.
install_uninstall_files() {
  local data launcher
  data="$(config_data_dir)"
  [[ "${data}" == /*/* ]] || die "${E_USAGE}" "refusing to uninstall from suspicious data dir '${data}'"
  launcher="$(install_bin_dir)/dousub"
  if [[ -L "${launcher}" ]]; then
    rm -f -- "${launcher}"
  elif [[ -e "${launcher}" ]]; then
    log_warn "${launcher} is not a symlink made by the installer; left in place"
  fi
  rm -f -- "${data}/current"
  rm -rf -- "${data:?}/app" "${data:?}/engine" "${data:?}/bin"
  if ((INSTALL_OPT_PURGE_MODELS)); then
    rm -rf -- "${data:?}/models"
  fi
  if ((INSTALL_OPT_HERMES)); then
    rm -rf -- "$(install_hermes_skill_dir)"
  fi
  rm -f -- "${data}/.install.lock"
  rmdir -- "${data}" 2>/dev/null || true
}

install_uninstall() {
  local data
  data="$(config_data_dir)"
  {
    printf 'dousub will be uninstalled for this user:\n'
    printf '  remove: %s/dousub, %s/{current,app,engine,bin}\n' "$(install_bin_dir)" "${data}"
    if ((INSTALL_OPT_PURGE_MODELS)); then
      printf '  remove models: %s/models\n' "${data}"
    else
      printf '  keep models: %s/models (add --purge-models to delete them)\n' "${data}"
    fi
    printf '  keep: settings in %s, your workspaces and APT packages\n' "$(config_config_dir)"
  } >&2
  install_confirm
  if [[ -d "${data}" ]]; then
    with_lock "${data}/.install.lock" install_uninstall_files
  else
    install_uninstall_files
  fi
  printf 'dousub uninstalled. Settings kept in %s\n' "$(config_config_dir)"
  if ((!INSTALL_OPT_PURGE_MODELS)) && [[ -d "${data}/models" ]]; then
    printf 'Models kept in %s/models\n' "${data}"
  fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

install_main() {
  install_parse_args "$@"
  if ((INSTALL_OPT_HELP)); then
    install_usage
    return 0
  fi
  install_check_user
  if ((INSTALL_OPT_UNINSTALL)); then
    install_uninstall
    return 0
  fi
  install_preflight
  local -a missing=()
  mapfile -t missing < <(install_missing_packages)
  install_print_plan "${missing[@]}"
  install_confirm
  install_apt_install "${missing[@]}"
  if ((INSTALL_OPT_DEPS_ONLY)); then
    log_info "dependencies are installed. Now run 'bash $(printf '%q' "${DOUSUB_ROOT}/install.sh")' as your normal user"
    return 0
  fi
  require_cmd jq curl sha256sum tar gzip flock
  mkdir -p -- "$(config_data_dir)"
  with_lock "$(config_data_dir)/.install.lock" install_user_steps
}
