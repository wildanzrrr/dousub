#!/usr/bin/env bats
# Tests for lib/media.sh: probing and audio extraction with real ffmpeg.

setup() {
  load '../helpers'
  setup_env
  load_libs
  V="${BATS_TEST_TMPDIR}/media"
  mkdir -p "${V}"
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
