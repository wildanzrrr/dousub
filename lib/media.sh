# shellcheck shell=bash
# lib/media.sh: ffprobe parsing and audio extraction.
#
# Timeline model. Players show a video's timeline starting at the container's
# start_time (ffprobe format.start_time). The WAV that media_extract_audio
# writes starts at the first decoded sample of the selected audio stream
# (ffprobe stream.start_time, which already includes encoder priming). Whisper
# timestamps are relative to that first sample, so
#
#   offset_ms = max(0, audio_start_ms - format_start_ms)
#
# is added to every Whisper timestamp to land on the player's timeline.
# Verified with ffmpeg 7.1 for MP4, MOV, MKV and WebM (see tests/unit/media.bats).

readonly MEDIA_EXTENSIONS="mp4 mov mkv webm"

# media_ffprobe_bin / media_ffmpeg_bin: overridable tool names.
media_ffprobe_bin() { printf '%s\n' "${DOUSUB_FFPROBE:-ffprobe}"; }
media_ffmpeg_bin() { printf '%s\n' "${DOUSUB_FFMPEG:-ffmpeg}"; }

# media_is_supported PATH: succeed for .mp4 .mov .mkv .webm (any case).
media_is_supported() {
  local name="${1##*/}" ext
  [[ "${name}" == ?*.* ]] || return 1
  ext="${name##*.}"
  [[ " ${MEDIA_EXTENSIONS} " == *" ${ext,,} "* ]]
}

# _media_tool_log: where external tool stderr goes.
_media_tool_log() {
  printf '%s\n' "${DOUSUB_TOOL_LOG:-/dev/null}"
}

# _media_require_tool NAME: die with E_DEPENDENCY when NAME is not runnable.
_media_require_tool() {
  command -v "$1" >/dev/null 2>&1 || die "${E_DEPENDENCY}" "missing required command: $1 (run 'dousub doctor')"
}

# media_probe VIDEO: print compact JSON
#   {duration_ms, has_audio, audio_stream_index, audio_ordinal, audio_start_ms,
#    video_start_ms, format_start_ms, offset_ms, format_name, size_bytes}
# audio_stream_index is ffprobe's absolute stream index of the first audio
# stream; audio_ordinal is its position among audio streams (for -map 0:a:N).
# Fields that do not apply are null. Dies E_NOT_FOUND or E_INPUT.
media_probe() {
  local video="$1" ffprobe raw
  [[ -e "${video}" ]] || die "${E_NOT_FOUND}" "video not found: ${video}"
  [[ -f "${video}" && -r "${video}" ]] || die "${E_INPUT}" "not a readable file: ${video}"
  ffprobe="$(media_ffprobe_bin)"
  _media_require_tool "${ffprobe}"
  raw="$("${ffprobe}" -v error -show_format -show_streams -of json "file:${video}" 2>>"$(_media_tool_log)")" ||
    die "${E_INPUT}" "cannot read media (corrupt or unsupported): ${video##*/}"
  jq -ce '
    def ms: if . == null or . == "N/A" then null else (tonumber * 1000 | round) end;
    (.streams // []) as $s
    | ([$s[] | select(.codec_type == "audio")]) as $audio
    | ([$s[] | select(.codec_type == "video" and ((.disposition.attached_pic // 0) == 0))]) as $video
    | ($audio[0] // null) as $a
    | (.format.start_time | ms) as $fs
    | (.format.duration | ms) as $dur
    | (if $a == null then null else ($a.start_time | ms) // $fs // 0 end) as $as
    | if ($s | length) == 0 then error("no media streams")
      elif $dur == null or $dur <= 0 then error("unknown duration")
      else {
        duration_ms: $dur,
        has_audio: ($a != null),
        audio_stream_index: ($a.index // null),
        audio_ordinal: (if $a == null then null else 0 end),
        audio_start_ms: $as,
        video_start_ms: (($video[0].start_time // null) | ms),
        format_start_ms: ($fs // 0),
        offset_ms: (if $as == null then 0 else ([$as - ($fs // 0), 0] | max) end),
        format_name: (.format.format_name // null),
        size_bytes: ((.format.size // null) | if . == null then null else tonumber end)
      } end
  ' <<<"${raw}" 2>/dev/null || die "${E_INPUT}" "cannot read media (no streams or unknown duration): ${video##*/}"
}

# media_require_audio PROBE_JSON NAME: die E_INPUT when the probe has no audio.
media_require_audio() {
  local probe="$1" name="$2"
  jq -e '.has_audio == true' <<<"${probe}" >/dev/null 2>&1 ||
    die "${E_INPUT}" "no audio stream in ${name}"
}

# media_extract_audio VIDEO WAV [AUDIO_ORDINAL=0]: write a mono 16 kHz signed
# 16-bit PCM WAV of the given audio stream. WAV appears atomically. Dies E_INPUT.
media_extract_audio() {
  local video="$1" wav="$2" ordinal="${3:-0}" ffmpeg dir tmp
  [[ -f "${video}" ]] || die "${E_NOT_FOUND}" "video not found: ${video}"
  is_uint "${ordinal}" || die "${E_USAGE}" "invalid audio stream ordinal: ${ordinal}"
  ffmpeg="$(media_ffmpeg_bin)"
  _media_require_tool "${ffmpeg}"
  dir="$(dirname -- "${wav}")"
  mkdir -p -- "${dir}"
  tmp="$(mktemp -- "${dir}/.$(basename -- "${wav}").XXXXXX.tmp")"
  if ! "${ffmpeg}" -nostdin -v error -y -i "file:${video}" -map "0:a:${ordinal}" -vn \
    -ac 1 -ar 16000 -c:a pcm_s16le -f wav "file:${tmp}" </dev/null 2>>"$(_media_tool_log)" ||
    [[ ! -s "${tmp}" ]]; then
    rm -f -- "${tmp}"
    die "${E_INPUT}" "audio extraction failed: ${video##*/}"
  fi
  mv -f -- "${tmp}" "${wav}"
}
