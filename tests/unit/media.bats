#!/usr/bin/env bats
# Tests for lib/media.sh: probing and audio extraction with real ffmpeg.

setup() {
  load '../helpers'
  setup_env
  load_libs
  V="${BATS_TEST_TMPDIR}/media"
  mkdir -p "${V}"
}

# onset_s FILE: seconds at which the first audio becomes non-silent, on the
# file's own timeline (ffmpeg rebases to the container start like players do).
onset_s() {
  ffmpeg -nostdin -i "$1" -map 0:a:0 -af silencedetect=n=-30dB:d=0.1 -f null - 2>&1 |
    sed -n 's/.*silence_end: \([0-9.]*\).*/\1/p' | head -n 1
}

@test "media_ffprobe_bin and media_ffmpeg_bin honour overrides" {
  [ "$(media_ffprobe_bin)" = ffprobe ]
  [ "$(media_ffmpeg_bin)" = ffmpeg ]
  DOUSUB_FFPROBE=/opt/ffprobe DOUSUB_FFMPEG=/opt/ffmpeg
  [ "$(media_ffprobe_bin)" = /opt/ffprobe ]
  [ "$(media_ffmpeg_bin)" = /opt/ffmpeg ]
}

@test "media_is_supported accepts the four containers in any case" {
  media_is_supported a.mp4
  media_is_supported "dir/My Clip 抽奖.MOV"
  media_is_supported x.MkV
  media_is_supported /srv/in/clip.webm
  run media_is_supported clip.avi
  [ "$status" -ne 0 ]
  run media_is_supported mp4
  [ "$status" -ne 0 ]
  run media_is_supported .mp4
  [ "$status" -ne 0 ]
  run media_is_supported "clip.mp4.txt"
  [ "$status" -ne 0 ]
}

@test "media_probe reports duration, audio stream and zero offset" {
  local f="${V}/chouju karma 抽奖.mp4"
  make_video "${f}" 2
  run media_probe "${f}"
  [ "$status" -eq 0 ]
  local p="$output"
  [ "$(jq -r .has_audio <<<"$p")" = true ]
  [ "$(jq -r .audio_stream_index <<<"$p")" = 1 ]
  [ "$(jq -r .audio_ordinal <<<"$p")" = 0 ]
  [ "$(jq -r .offset_ms <<<"$p")" = 0 ]
  [ "$(jq -r .format_start_ms <<<"$p")" = 0 ]
  [ "$(jq -r .video_start_ms <<<"$p")" = 0 ]
  local d
  d="$(jq -r .duration_ms <<<"$p")"
  ((d >= 1900 && d <= 2200))
  [ "$(jq -r .size_bytes <<<"$p")" = "$(stat -c %s "${f}")" ]
  [[ "$(jq -r .format_name <<<"$p")" == *mp4* ]]
  # every time field is an integer
  jq -e '[.duration_ms, .audio_start_ms, .video_start_ms, .format_start_ms, .offset_ms]
         | all(type == "number" and . == floor)' <<<"$p"
}

@test "media_probe works for mkv, mov and webm" {
  local ext
  for ext in mkv MOV webm; do
    make_video "${V}/clip.${ext}" 1
    run media_probe "${V}/clip.${ext}"
    [ "$status" -eq 0 ]
    [ "$(jq -r .has_audio <<<"$output")" = true ]
    (($(jq -r .duration_ms <<<"$output") > 500))
  done
}

@test "media_probe reports a file without audio" {
  make_video "${V}/silent.mp4" 1 0 noaudio
  run media_probe "${V}/silent.mp4"
  [ "$status" -eq 0 ]
  [ "$(jq -r .has_audio <<<"$output")" = false ]
  [ "$(jq -r .audio_stream_index <<<"$output")" = null ]
  [ "$(jq -r .offset_ms <<<"$output")" = 0 ]
}

@test "media_probe: delayed audio stream gives offset = audio_start - format_start" {
  local f="${V}/late audio 延迟.mp4"
  make_video "${f}" 3 1500 shift
  run media_probe "${f}"
  [ "$status" -eq 0 ]
  local p="$output" off as fs
  off="$(jq -r .offset_ms <<<"$p")"
  as="$(jq -r .audio_start_ms <<<"$p")"
  fs="$(jq -r .format_start_ms <<<"$p")"
  [ "${off}" -eq $((as - fs)) ]
  # AAC priming (1024 samples at 16 kHz = 64 ms) is part of the stream start.
  ((off >= 1400 && off <= 1520))
  [ "$(jq -r .video_start_ms <<<"$p")" = 0 ]
}

@test "offset maps WAV time to the video timeline (mp4, mkv, webm)" {
  local ext f p off wav_on tl_on diff
  for ext in mp4 mkv webm; do
    f="${V}/shift.${ext}"
    make_video "${f}" 3 1500 shift
    p="$(media_probe "${f}")"
    off="$(jq -r .offset_ms <<<"$p")"
    media_extract_audio "${f}" "${V}/shift.${ext}.wav"
    wav_on="$(onset_s "${V}/shift.${ext}.wav")"
    tl_on="$(onset_s "${f}")"
    [ -n "${wav_on}" ] && [ -n "${tl_on}" ]
    # the tone starts 300 ms into an audio stream shifted by 1.5 s
    diff="$(jq -n --argjson o "${off}" --argjson w "${wav_on}" --argjson t "${tl_on}" \
      '(($w * 1000) + $o - ($t * 1000)) | fabs | round')"
    echo "${ext}: offset=${off} wav_onset=${wav_on} timeline_onset=${tl_on} diff=${diff}"
    ((diff <= 25))
    (($(jq -n --argjson t "${tl_on}" '$t * 1000 | round') >= 1780))
  done
}

@test "media_probe: missing file is E_NOT_FOUND" {
  run media_probe "${V}/nope.mp4"
  [ "$status" -eq "${E_NOT_FOUND}" ]
  [[ "$output" == *"not found"* ]]
}

@test "media_probe: corrupt file is E_INPUT with a clear message" {
  printf 'not a video at all\n' >"${V}/broken 坏.mp4"
  run media_probe "${V}/broken 坏.mp4"
  [ "$status" -eq "${E_INPUT}" ]
  [[ "$output" == *"cannot read media"*"broken 坏.mp4"* ]]
}

@test "media_probe: truncated video is E_INPUT" {
  make_video "${V}/full.mp4" 2
  head -c 300 "${V}/full.mp4" >"${V}/cut.mp4"
  run media_probe "${V}/cut.mp4"
  [ "$status" -eq "${E_INPUT}" ]
}

@test "media_probe: directory is E_INPUT" {
  mkdir -p "${V}/dir.mp4"
  run media_probe "${V}/dir.mp4"
  [ "$status" -eq "${E_INPUT}" ]
}

@test "media_probe: missing ffprobe is E_DEPENDENCY" {
  make_video "${V}/a.mp4" 1
  DOUSUB_FFPROBE=/nonexistent/ffprobe
  run media_probe "${V}/a.mp4"
  [ "$status" -eq "${E_DEPENDENCY}" ]
}

@test "media_probe logs tool stderr to DOUSUB_TOOL_LOG" {
  printf 'garbage' >"${V}/bad.mkv"
  export DOUSUB_TOOL_LOG="${BATS_TEST_TMPDIR}/tool.log"
  run media_probe "${V}/bad.mkv"
  [ "$status" -eq "${E_INPUT}" ]
  [ -s "${DOUSUB_TOOL_LOG}" ]
}

@test "media_require_audio passes with audio and fails without" {
  media_require_audio '{"has_audio":true}' clip.mp4
  run media_require_audio '{"has_audio":false}' "无声 clip.mp4"
  [ "$status" -eq "${E_INPUT}" ]
  [[ "$output" == *"no audio stream in 无声 clip.mp4"* ]]
}

@test "media_extract_audio writes mono 16 kHz s16 PCM and leaves no temp files" {
  local f="${V}/my clip 抽奖.mkv" out="${V}/out dir/audio 音频.wav"
  make_video "${f}" 2
  media_extract_audio "${f}" "${out}"
  [ -s "${out}" ]
  run ffprobe -v error -show_streams -of json "${out}"
  [ "$(jq -r '.streams[0].codec_name' <<<"$output")" = pcm_s16le ]
  [ "$(jq -r '.streams[0].sample_rate' <<<"$output")" = 16000 ]
  [ "$(jq -r '.streams[0].channels' <<<"$output")" = 1 ]
  [ -z "$(find "${V}/out dir" -name '*.tmp')" ]
}

@test "media_extract_audio replaces an existing WAV" {
  make_video "${V}/a.webm" 1
  printf 'stale' >"${V}/a.wav"
  media_extract_audio "${V}/a.webm" "${V}/a.wav"
  [ "$(head -c 4 "${V}/a.wav")" = RIFF ]
}

@test "media_extract_audio: no audio stream is E_INPUT and writes nothing" {
  make_video "${V}/silent.mp4" 1 0 noaudio
  export DOUSUB_TOOL_LOG="${BATS_TEST_TMPDIR}/tool.log"
  run media_extract_audio "${V}/silent.mp4" "${V}/silent.wav"
  [ "$status" -eq "${E_INPUT}" ]
  [[ "$output" == *"audio extraction failed: silent.mp4"* ]]
  [ ! -e "${V}/silent.wav" ]
  [ -z "$(find "${V}" -name '*.tmp')" ]
  [ -s "${DOUSUB_TOOL_LOG}" ]
}

@test "media_extract_audio: bad ordinal is E_USAGE, missing video is E_NOT_FOUND" {
  make_video "${V}/a.mp4" 1
  run media_extract_audio "${V}/a.mp4" "${V}/a.wav" x
  [ "$status" -eq "${E_USAGE}" ]
  run media_extract_audio "${V}/missing.mp4" "${V}/a.wav"
  [ "$status" -eq "${E_NOT_FOUND}" ]
}

@test "media_extract_audio: out-of-range ordinal is E_INPUT" {
  make_video "${V}/a.mp4" 1
  run media_extract_audio "${V}/a.mp4" "${V}/a.wav" 3
  [ "$status" -eq "${E_INPUT}" ]
  [ ! -e "${V}/a.wav" ]
}
