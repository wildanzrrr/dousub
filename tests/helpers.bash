# shellcheck shell=bash
# Shared bats helpers. Load with: load '../helpers'
#
# Provides:
#   DOUSUB_ROOT, DOUSUB_BIN     repository root and CLI path
#   setup_env                   isolated HOME/XDG dirs, mocks on PATH, fake model
#   load_libs                   source all lib modules into the test shell
#   make_workspace [DIR]        run `dousub init` and export DOUSUB_WORKSPACE
#   make_video PATH [SECS] [AUDIO_DELAY_MS] [noaudio|shift]   generate a tiny test video
#   fixture NAME                print path to tests/fixtures/NAME

bats_require_minimum_version 1.5.0

DOUSUB_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
DOUSUB_BIN="${DOUSUB_ROOT}/bin/dousub"
export DOUSUB_ROOT DOUSUB_BIN

setup_env() {
  export HOME="${BATS_TEST_TMPDIR}/home"
  export XDG_DATA_HOME="${HOME}/.local/share"
  export XDG_CONFIG_HOME="${HOME}/.config"
  unset DOUSUB_DATA_DIR DOUSUB_CONFIG_DIR DOUSUB_WORKSPACE DOUSUB_JSON DOUSUB_QUIET DOUSUB_LOG_LEVEL
  mkdir -p "${HOME}" "${XDG_DATA_HOME}/dousub/models" "${XDG_CONFIG_HOME}/dousub"
  export PATH="${DOUSUB_ROOT}/tests/mocks:${PATH}"
  export DOUSUB_WHISPER_BIN="${DOUSUB_ROOT}/tests/mocks/whisper-cli"
  export DOUSUB_MODEL="${XDG_DATA_HOME}/dousub/models/ggml-mock.bin"
  printf 'mock model\n' >"${DOUSUB_MODEL}"
  export LC_ALL=C.UTF-8
}

load_libs() {
  # shellcheck source=../lib/common.sh
  source "${DOUSUB_ROOT}/lib/common.sh"
  local m
  for m in config media transcribe jobs subtitles review install doctor; do
    # shellcheck source=/dev/null
    source "${DOUSUB_ROOT}/lib/${m}.sh"
  done
}

dousub() {
  "${DOUSUB_BIN}" "$@"
}

make_workspace() {
  local dir="${1:-${BATS_TEST_TMPDIR}/ws}"
  "${DOUSUB_BIN}" -q init "${dir}" >/dev/null
  DOUSUB_WORKSPACE="$(cd -- "${dir}" && pwd -P)"
  export DOUSUB_WORKSPACE
}

# make_video PATH [SECS=3] [AUDIO_DELAY_MS=0] [noaudio|shift]
#   default  audio and video streams both start at 0; AUDIO_DELAY_MS pads the
#            audio with leading silence (adelay)
#   noaudio  video stream only
#   shift    the audio *stream* starts AUDIO_DELAY_MS after the video
#            (-itsoffset), so its ffprobe start_time differs. The audio is
#            silent for its first 300 ms, then a 440 Hz tone, so the onset can
#            be located both in an extracted WAV and on the video timeline.
make_video() {
  local path="$1" secs="${2:-3}" delay="${3:-0}" mode="${4:-}"
  mkdir -p -- "$(dirname -- "${path}")"
  local ext="${path##*.}"
  local vcodec=(-c:v libx264 -preset ultrafast -pix_fmt yuv420p)
  local acodec=(-c:a aac)
  case "${ext,,}" in
    webm) vcodec=(-c:v libvpx -deadline realtime) acodec=(-c:a libopus) ;;
  esac
  if [[ "${mode}" == noaudio ]]; then
    ffmpeg -nostdin -v error -y -f lavfi -i "testsrc=size=160x120:rate=10:duration=${secs}" \
      "${vcodec[@]}" "${path}"
  elif [[ "${mode}" == shift ]]; then
    local shift_s
    shift_s="$(printf '%d.%03d' $((delay / 1000)) $((delay % 1000)))"
    ffmpeg -nostdin -v error -y -f lavfi -i "testsrc=size=160x120:rate=10:duration=${secs}" \
      -itsoffset "${shift_s}" -f lavfi \
      -i "sine=frequency=440:sample_rate=16000:duration=${secs},volume=volume='if(lt(t,0.3),0,1)':eval=frame" \
      -map 0:v -map 1:a "${vcodec[@]}" "${acodec[@]}" "${path}"
  else
    ffmpeg -nostdin -v error -y -f lavfi -i "testsrc=size=160x120:rate=10:duration=${secs}" \
      -f lavfi -i "sine=frequency=440:sample_rate=16000:duration=${secs}" \
      -filter_complex "[1:a]adelay=${delay}:all=1[a]" -map 0:v -map '[a]' \
      "${vcodec[@]}" "${acodec[@]}" -shortest "${path}"
  fi
}

fixture() {
  printf '%s/tests/fixtures/%s\n' "${DOUSUB_ROOT}" "$1"
}
