# shellcheck shell=bash
# lib/review.sh: the agent review hand-off and publication commands.
#
#   review next      the next job awaiting review, for an agent reviewing in place
#   review evidence  keyframes, a contact sheet and audio snippets per draft cue
#   review prepare   portable Review/<job_id>/ folders (verified video copy)
#   review submit    validate and store a reviewed.json in the job directory
#   validate         check a job's review without changing anything
#   finalize         validate and publish SRT files to Output/
#
# Layout per job:
#   <ws>/.dousub/jobs/<id>/reviewed.json   accepted review (written only here)
#   <ws>/.dousub/jobs/<id>/evidence/       review evidence (index.json, *.jpg, *.wav)
#   <ws>/Review/<id>/                      request.json, draft.json, [video.<ext>], reviewed.json
#   <ws>/Review/REVIEW.md                  reviewer guide (copy of assets/REVIEW.md)
#
# A review file never chooses a path: every path comes from the job record.

# Half-window around each cue for audio evidence, and the contact sheet layout.
readonly REVIEW_AUDIO_PAD_MS=300
readonly REVIEW_FRAME_MAX_PX=720
readonly REVIEW_CONTACT_MAX_TILES=60
readonly REVIEW_CONTACT_COLS=6
readonly REVIEW_CONTACT_TILE_PX=240

# ---------------------------------------------------------------------------
# Paths and small helpers
# ---------------------------------------------------------------------------

# review_dir WS ID: the portable review folder of a job.
review_dir() { printf '%s/%s\n' "$(ws_review_dir "$1")" "$2"; }

# review_accepted_path WS ID: the accepted review in the job directory.
review_accepted_path() { printf '%s/reviewed.json\n' "$(job_dir "$1" "$2")"; }

# review_pending_path WS ID: where a reviewer saves its result.
review_pending_path() { printf '%s/reviewed.json\n' "$(review_dir "$1" "$2")"; }

# review_draft_path WS ID: the job's draft.json.
review_draft_path() { printf '%s/draft.json\n' "$(job_dir "$1" "$2")"; }

# review_evidence_dir WS ID
review_evidence_dir() { printf '%s/evidence\n' "$(job_dir "$1" "$2")"; }

# _review_json_mode: succeed when machine-readable output was requested.
_review_json_mode() { [[ "${DOUSUB_JSON:-0}" == 1 ]]; }

# review_video_ext WS ID: the lowercased extension of the job's input file.
review_video_ext() {
  local name ext
  name="$(job_get "$1" "$2" .input.name)" || return
  name="${name##*/}"
  [[ "${name}" == ?*.* ]] || die "${E_STATE}" "job $2: input name has no extension: ${name}"
  ext="${name##*.}"
  ext="${ext,,}"
  [[ "${ext}" =~ ^[a-z0-9]{1,8}$ ]] || die "${E_STATE}" "job $2: unsupported input extension: ${ext}"
  printf '%s\n' "${ext}"
}

# review_request_json WS ID: print the request.json a reviewer echoes back
# (see docs/json-contract.md).
review_request_json() {
  local ws="$1" id="$2" ext
  ext="$(review_video_ext "${ws}" "${id}")" || return
  jq -e --arg video_file "video.${ext}" --argjson v "${DOUSUB_SCHEMA_VERSION}" '
    {
      schema_version: $v,
      job_id: .job_id,
      media_name: .input.name,
      video_file: $video_file,
      video_sha256: .input.sha256,
      draft_file: "draft.json",
      draft_sha256: .draft_sha256,
      source: .settings.source,
      target: .settings.target,
      duration_ms: .media.duration_ms,
      instructions: "REVIEW.md"
    }' "$(job_file "${ws}" "${id}")" || die "${E_STATE}" "job ${id}: cannot build request.json from the job record"
}

# _review_require_draft WS ID: die with E_STATE unless the job has a draft.
_review_require_draft() {
  [[ -f "$(review_draft_path "$1" "$2")" ]] ||
    die "${E_STATE}" "job $2 has no draft.json yet (state $(job_get "$1" "$2" .state))"
}

# _review_copy_file SRC DEST: copy bytes (overridable in tests).
_review_copy_file() {
  cp -- "$1" "$2"
}

# _review_write_if_changed DEST: atomically replace DEST with stdin unless the
# bytes are already identical.
_review_write_if_changed() {
  local dest="$1" tmp
  tmp="$(mktemp -- "$(dirname -- "${dest}")/.$(basename -- "${dest}").XXXXXX.tmp")"
  cat >"${tmp}" || { rm -f -- "${tmp}"; die "${E_GENERAL}" "failed to write ${dest}"; }
  if [[ -f "${dest}" ]] && cmp -s -- "${tmp}" "${dest}"; then
    rm -f -- "${tmp}"
    return 0
  fi
  chmod 0644 -- "${tmp}"
  mv -f -- "${tmp}" "${dest}"
}

# review_instructions_path WS: Review/REVIEW.md when present, else the asset.
review_instructions_path() {
  local in_ws
  in_ws="$(ws_review_dir "$1")/REVIEW.md"
  if [[ -f "${in_ws}" ]]; then
    printf '%s\n' "${in_ws}"
  else
    printf '%s/assets/REVIEW.md\n' "${DOUSUB_ROOT}"
  fi
}

# _review_ensure_instructions WS: keep Review/REVIEW.md in step with the asset.
_review_ensure_instructions() {
  local asset="${DOUSUB_ROOT}/assets/REVIEW.md"
  [[ -f "${asset}" ]] || return 0
  mkdir -p -- "$(ws_review_dir "$1")"
  _review_write_if_changed "$(ws_review_dir "$1")/REVIEW.md" <"${asset}"
}

# _review_write_request_files WS ID: write Review/<id>/request.json and a copy
# of draft.json. Never touches Review/<id>/reviewed.json.
_review_write_request_files() {
  local ws="$1" id="$2" dir request
  dir="$(review_dir "${ws}" "${id}")"
  mkdir -p -- "${dir}"
  request="$(review_request_json "${ws}" "${id}")" || return
  printf '%s\n' "${request}" | _review_write_if_changed "${dir}/request.json"
  _review_write_if_changed "${dir}/draft.json" <"$(review_draft_path "${ws}" "${id}")"
}

# ---------------------------------------------------------------------------
# dousub review
# ---------------------------------------------------------------------------

cmd_review() {
  case "${1:-}" in
    "" | -h | --help | help) ;;
    *) die "${E_USAGE}" "review: unknown subcommand '$1' (see dousub review --help)" ;;
  esac
  cat <<'EOF'
Usage: dousub review <subcommand> [options]

Hand drafts to a reviewing agent (Hermes on the server, or Codex/a human with
a portable folder) and accept the result.

Subcommands
  next [--json]                     The oldest job awaiting review, with every
                                    path an in-place reviewer needs
  evidence JOB_ID [--force]         Extract a frame and an audio snippet per cue
                                    plus a contact sheet into the job directory
  prepare JOB_ID | --pending        Build portable Review/<job_id>/ folders with
                                    a verified copy of the video
  submit JOB_ID [FILE] [--replace]  Validate and store a reviewed.json
                                    (FILE defaults to Review/<job_id>/reviewed.json)

Then publish with: dousub finalize JOB_ID | --ready
Reviewer guide: Review/REVIEW.md
EOF
}

# ---------------------------------------------------------------------------
# dousub review next
# ---------------------------------------------------------------------------

# review_queue WS: print the IDs awaiting review, oldest first: PENDING_REVIEW
# jobs, and PREPARED jobs that have no accepted reviewed.json yet.
review_queue() {
  local ws="$1" id state
  while IFS= read -r id; do
    [[ -n "${id}" ]] || continue
    state="$(job_get "${ws}" "${id}" .state)" || continue
    if [[ "${state}" == "${S_PENDING_REVIEW}" ]] ||
      [[ "${state}" == "${S_PREPARED}" && ! -f "$(review_accepted_path "${ws}" "${id}")" ]]; then
      printf '%s\n' "${id}"
    fi
  done < <(job_list "${ws}" "${S_PENDING_REVIEW}" "${S_PREPARED}")
}

# review_next_json WS ID REMAINING: the hand-off for one job (see cmd_review_next).
review_next_json() {
  local ws="$1" id="$2" remaining="$3" rdir evidence=""
  rdir="$(review_dir "${ws}" "${id}")"
  if [[ -f "$(review_evidence_dir "${ws}" "${id}")/index.json" ]]; then
    evidence="$(review_evidence_dir "${ws}" "${id}")"
  fi
  jq -e \
    --slurpfile request "${rdir}/request.json" \
    --arg draft_path "${rdir}/draft.json" \
    --arg request_path "${rdir}/request.json" \
    --arg evidence "${evidence}" \
    --arg instructions "$(review_instructions_path "${ws}")" \
    --arg output "${rdir}/reviewed.json" \
    --argjson remaining "${remaining}" '
    {
      job_id: .job_id,
      state: .state,
      media_name: .input.name,
      video_path: .input.path,
      draft_path: $draft_path,
      request_path: $request_path,
      request: $request[0],
      evidence_dir: (if $evidence == "" then null else $evidence end),
      instructions_path: $instructions,
      review_output_path: $output,
      submit_command: "dousub review submit \(.job_id)",
      remaining: $remaining
    }' "$(job_file "${ws}" "${id}")" || die "${E_STATE}" "job ${id}: corrupt job record"
}

# dousub review next [--json]: show the oldest job awaiting review. An agent
# reviews it in place: it reads the original video at video_path (no copy is
# made), writes review_output_path and runs submit_command.
cmd_review_next() {
  while (($#)); do
    case "$1" in
      -h | --help)
        cat <<'EOF'
Usage: dousub review next [--json]

Show the oldest job awaiting review (PENDING_REVIEW, or PREPARED without an
accepted review) and make sure Review/<job_id>/ holds its request.json and a
copy of draft.json. The original video is reviewed in place; it is not copied.

JSON fields: job_id, state, media_name, video_path, draft_path, request_path,
request, evidence_dir (null until `dousub review evidence`), instructions_path,
review_output_path, submit_command, remaining (jobs awaiting review, including
this one). With nothing to review: {"job_id": null, "remaining": 0}.
EOF
        return 0
        ;;
      --json) DOUSUB_JSON=1 ;;
      *) die "${E_USAGE}" "review next: unexpected argument '$1'" ;;
    esac
    shift
  done
  local ws id
  ws="$(workspace_require)" || exit "$?"
  local -a queue=()
  mapfile -t queue < <(review_queue "${ws}")
  if ((${#queue[@]} == 0)); then
    if _review_json_mode; then
      jq -n '{job_id: null, remaining: 0}'
    else
      printf 'nothing to review\n'
    fi
    return 0
  fi
  id="${queue[0]}"
  _review_require_draft "${ws}" "${id}"
  _review_ensure_instructions "${ws}"
  _review_write_request_files "${ws}" "${id}"
  local out
  out="$(review_next_json "${ws}" "${id}" "${#queue[@]}")" || exit "$?"
  if _review_json_mode; then
    printf '%s\n' "${out}"
    return 0
  fi
  jq -r '
    "Next job:     \(.job_id) (\(.state)) \(.media_name)",
    "Video:        \(.video_path)",
    "Draft:        \(.draft_path)",
    "Request:      \(.request_path)",
    "Evidence:     \(.evidence_dir // "not extracted (run: dousub review evidence \(.job_id))")",
    "Instructions: \(.instructions_path)",
    "Write review: \(.review_output_path)",
    "Then run:     \(.submit_command)",
    "Remaining:    \(.remaining)"
  ' <<<"${out}"
}

# ---------------------------------------------------------------------------
# dousub review evidence
# ---------------------------------------------------------------------------

# _review_ms_to_s MS: print seconds with millisecond precision (ffmpeg -ss).
_review_ms_to_s() {
  printf '%d.%03d\n' $(($1 / 1000)) $(($1 % 1000))
}

# review_contact_plan DURATION_MS FPS: print {rate, tiles, cols, rows} for a
# contact sheet of FPS frames per second, capped at REVIEW_CONTACT_MAX_TILES
# (long videos get a lower rate instead of more tiles). A non-positive or
# non-numeric FPS means 1.
review_contact_plan() {
  jq -cn --argjson dur "$1" --arg fps "$2" \
    --argjson max "${REVIEW_CONTACT_MAX_TILES}" --argjson cols "${REVIEW_CONTACT_COLS}" '
    (($fps | tonumber? // 1) | if . > 0 then . else 1 end) as $f
    | ([$dur / 1000, 0.001] | max) as $secs
    | ([($secs * $f | ceil), 1] | max) as $n
    | (if $n > $max then {rate: "\($max)/\($secs | ceil)", tiles: $max}
       else {rate: ($f | tostring), tiles: $n} end)
    | .cols = ([.tiles, $cols] | min)
    | .rows = ((.tiles / .cols) | ceil)'
}

# _review_ffmpeg ARGS...: run ffmpeg quietly with its stderr in the tool log.
_review_ffmpeg() {
  "$(media_ffmpeg_bin)" -nostdin -v error -y "$@" </dev/null 2>>"$(_media_tool_log)"
}

# review_extract_frame VIDEO AT_MS DEST_JPG: one frame at AT_MS on the video
# timeline, at most REVIEW_FRAME_MAX_PX on the long side (never upscaled).
review_extract_frame() {
  local max="${REVIEW_FRAME_MAX_PX}"
  _review_ffmpeg -ss "$(_review_ms_to_s "$2")" -i "file:$1" -map 0:v:0 -an -frames:v 1 \
    -vf "scale='min(${max},iw)':'min(${max},ih)':force_original_aspect_ratio=decrease" \
    -q:v 3 -update 1 "file:$3" && [[ -s "$3" ]]
}

# review_extract_audio VIDEO FROM_MS TO_MS DEST_WAV: mono 16 kHz PCM of the
# first audio stream between FROM_MS and TO_MS on the video timeline.
review_extract_audio() {
  _review_ffmpeg -ss "$(_review_ms_to_s "$2")" -to "$(_review_ms_to_s "$3")" -i "file:$1" \
    -map 0:a:0 -vn -ac 1 -ar 16000 -c:a pcm_s16le -f wav "file:$4" && [[ -s "$4" ]]
}

# review_extract_contact VIDEO DURATION_MS FPS DEST_JPG: contact sheet of the
# whole video using the fps, scale and tile filters.
review_extract_contact() {
  local plan rate cols rows px="${REVIEW_CONTACT_TILE_PX}"
  plan="$(review_contact_plan "$2" "$3")" || return
  rate="$(jq -r .rate <<<"${plan}")"
  cols="$(jq -r .cols <<<"${plan}")"
  rows="$(jq -r .rows <<<"${plan}")"
  _review_ffmpeg -i "file:$1" -map 0:v:0 -an \
    -vf "fps=${rate},scale=${px}:${px}:force_original_aspect_ratio=decrease,tile=${cols}x${rows}" \
    -frames:v 1 -q:v 4 -update 1 "file:$4" && [[ -s "$4" ]]
}

# review_asr_snippet WAV PREFIX SOURCE: re-transcribe one cue's audio snippet
# independently (no prompt, no surrounding context) and print the text, or
# nothing when whisper fails. Lets reviewers that cannot listen to audio
# cross-check the draft against a second recognition pass.
review_asr_snippet() {
  local wav="$1" prefix="$2" src="$3" text
  (transcribe_run "${wav}" "${prefix}" "${src}" "$(cfg model)" "$(cfg threads)" "") >/dev/null 2>&1 || return 0
  text="$(jq -r '[.transcription[]?.text // empty | gsub("^\\s+|\\s+$"; "")] | map(select(. != "")) | join(" ")' \
    "${prefix}.json" 2>/dev/null)" || text=""
  rm -f -- "${prefix}.json" "${prefix}.srt"
  printf '%s\n' "${text}"
}

# _review_evidence_build WS ID STAGING FPS: write every evidence file and
# index.json into STAGING. Runs in a subshell; the caller cleans up on failure.
_review_evidence_build() {
  local ws="$1" id="$2" staging="$3" fps="$4"
  local job draft video dur has_audio
  job="$(job_file "${ws}" "${id}")"
  draft="$(review_draft_path "${ws}" "${id}")"
  video="$(jq -r '.input.path // ""' "${job}")" || return
  dur="$(jq -r '.media.duration_ms // 0' "${job}")" || return
  has_audio="$(jq -r 'if .media.audio_stream_index == null then 0 else 1 end' "${job}")" || return
  is_uint "${dur}" || dur=0

  local -a frames=() audios=() asrs=()
  local n=0 start end mid from to name contact="" asr src
  asr="$(cfg evidence_asr)"
  src="$(jq -r '.settings.source // "zh"' "${job}")" || return
  while read -r start end; do
    n=$((n + 1))
    name="$(printf 'cue-%03d' "${n}")"
    mid=$(((start + end) / 2))
    if review_extract_frame "${video}" "${mid}" "${staging}/${name}.jpg"; then
      frames+=("${name}.jpg")
    else
      log_warn "job ${id}: no frame for cue ${n} at ${mid} ms"
      rm -f -- "${staging}/${name}.jpg"
      frames+=("")
    fi
    from=$((start > REVIEW_AUDIO_PAD_MS ? start - REVIEW_AUDIO_PAD_MS : 0))
    to=$((end + REVIEW_AUDIO_PAD_MS))
    ((dur > 0 && to > dur)) && to="${dur}"
    if ((has_audio)) && ((to > from)) && review_extract_audio "${video}" "${from}" "${to}" "${staging}/${name}.wav"; then
      audios+=("${name}.wav")
      if [[ "${asr}" == true ]]; then
        asrs+=("$(review_asr_snippet "${staging}/${name}.wav" "${staging}/.${name}.asr" "${src}")")
      else
        asrs+=("")
      fi
    else
      asrs+=("")
      ((has_audio)) && log_warn "job ${id}: no audio snippet for cue ${n}"
      rm -f -- "${staging}/${name}.wav"
      audios+=("")
    fi
  done < <(jq -r '.cues[] | "\(.start_ms | floor) \(.end_ms | floor)"' "${draft}")

  if review_extract_contact "${video}" "${dur}" "${fps}" "${staging}/contact.jpg"; then
    contact=contact.jpg
  else
    log_warn "job ${id}: could not build the contact sheet"
    rm -f -- "${staging}/contact.jpg"
  fi

  local frames_json audios_json asrs_json
  frames_json="$(jq -cn '$ARGS.positional' --args "${frames[@]}")" || return
  asrs_json="$(jq -cn '$ARGS.positional' --args "${asrs[@]}")" || return
  audios_json="$(jq -cn '$ARGS.positional' --args "${audios[@]}")" || return
  jq --slurpfile job "${job}" --argjson frames "${frames_json}" --argjson audios "${audios_json}" \
    --argjson asrs "${asrs_json}" --arg asr_enabled "${asr}" \
    --arg contact "${contact}" --argjson v "${DOUSUB_SCHEMA_VERSION}" '
    def opt: if . == null or . == "" then null else . end;
    {
      schema_version: $v,
      job_id: $job[0].job_id,
      video_sha256: $job[0].input.sha256,
      draft_sha256: $job[0].draft_sha256,
      contact_sheet: ($contact | opt),
      cues: [.cues | to_entries[]
             | {n: (.key + 1), start_ms: .value.start_ms, end_ms: .value.end_ms,
                source_text: .value.source_text,
                frame: ($frames[.key] | opt), audio: ($audios[.key] | opt),
                asr_text: (if $asr_enabled == "true" and ($audios[.key] | opt) != null
                           then ($asrs[.key] // "") else null end)}]
    }' "${draft}" >"${staging}/index.json" || return
  chmod 0755 -- "${staging}" && chmod 0644 -- "${staging}"/*
}

# _review_evidence_locked WS ID FORCE FPS: build evidence (unless it is current
# and FORCE is 0) and move PENDING_REVIEW to PREPARED. Runs under the work lock.
_review_evidence_locked() {
  local ws="$1" id="$2" force="$3" fps="$4" state jdir evdir video
  state="$(job_get "${ws}" "${id}" .state)" || return
  case "${state}" in
    "${S_PENDING_REVIEW}" | "${S_PREPARED}" | "${S_NEEDS_ATTENTION}") ;;
    *) die "${E_STATE}" "job ${id} is ${state}; evidence needs a job with a draft awaiting review" ;;
  esac
  _review_require_draft "${ws}" "${id}"
  jdir="$(job_dir "${ws}" "${id}")"
  evdir="$(review_evidence_dir "${ws}" "${id}")"

  local current=0
  if [[ -f "${evdir}/index.json" ]] && jq -e --slurpfile j "$(job_file "${ws}" "${id}")" \
    '.job_id == $j[0].job_id and .draft_sha256 == $j[0].draft_sha256' "${evdir}/index.json" >/dev/null 2>&1; then
    current=1
  fi
  if ((current && !force)); then
    log_info "job ${id}: evidence already extracted (use --force to rebuild)"
  else
    video="$(job_get "${ws}" "${id}" .input.path)" || return
    [[ -f "${video}" ]] || die "${E_NOT_FOUND}" "job ${id}: input video missing: ${video}"
    [[ "$(sha256_file "${video}")" == "$(job_get "${ws}" "${id}" .input.sha256)" ]] ||
      die "${E_INPUT}" "job ${id}: input video changed since transcription: ${video}"
    _media_require_tool "$(media_ffmpeg_bin)"
    log_info "job ${id}: extracting review evidence"
    local staging old rc=0
    staging="$(mktemp -d "${jdir}/.evidence.XXXXXX")" || die "${E_GENERAL}" "cannot create a staging directory in ${jdir}"
    (_review_evidence_build "${ws}" "${id}" "${staging}" "${fps}") || rc=$?
    if ((rc != 0)); then
      rm -rf -- "${staging}"
      die "${E_GENERAL}" "job ${id}: evidence extraction failed"
    fi
    if [[ -e "${evdir}" ]]; then
      old="$(mktemp -d "${jdir}/.evidence-old.XXXXXX")" || die "${E_GENERAL}" "cannot replace ${evdir}"
      mv -- "${evdir}" "${old}/evidence"
      mv -T -- "${staging}" "${evdir}"
      rm -rf -- "${old}"
    else
      mv -T -- "${staging}" "${evdir}"
    fi
  fi
  if [[ "${state}" == "${S_PENDING_REVIEW}" ]]; then
    job_set_state "${ws}" "${id}" "${S_PREPARED}" "evidence extracted"
  fi
}

# dousub review evidence JOB_ID [--force]
cmd_review_evidence() {
  local want="" force=0
  while (($#)); do
    case "$1" in
      -h | --help)
        cat <<'EOF'
Usage: dousub review evidence JOB_ID [--force] [--json]

Extract review evidence into the job directory (.dousub/jobs/<job_id>/evidence/):
  cue-NNN.jpg   one frame at the middle of each draft cue (max 720 px)
  cue-NNN.wav   the audio of each cue +/- 300 ms, mono 16 kHz
  contact.jpg   a contact sheet of the whole video (evidence_fps frames/second)
  index.json    {job_id, cues: [{n, start_ms, end_ms, source_text, frame, audio, asr_text}],
                 contact_sheet}; file names are relative to the evidence dir

Existing evidence for the same draft is reused unless --force is given.
A PENDING_REVIEW job moves to PREPARED. Prints the evidence directory.
EOF
        return 0
        ;;
      --force) force=1 ;;
      --json) DOUSUB_JSON=1 ;;
      -*) die "${E_USAGE}" "review evidence: unknown option $1" ;;
      *)
        [[ -z "${want}" ]] || die "${E_USAGE}" "review evidence: only one JOB_ID is accepted"
        want="$1"
        ;;
    esac
    shift
  done
  [[ -n "${want}" ]] || die "${E_USAGE}" "usage: dousub review evidence JOB_ID [--force]"
  local ws id fps rc=0
  ws="$(workspace_require)" || exit "$?"
  config_load
  fps="$(cfg evidence_fps)"
  id="$(job_resolve "${ws}" "${want}")" || exit "$?"
  with_lock "$(job_lock_path "${ws}" "${id}")" _review_evidence_locked "${ws}" "${id}" "${force}" "${fps}" || rc=$?
  ((rc == 0)) || return "${rc}"
  local evdir
  evdir="$(review_evidence_dir "${ws}" "${id}")"
  if _review_json_mode; then
    jq -n --slurpfile index "${evdir}/index.json" --arg dir "${evdir}" \
      --arg state "$(job_get "${ws}" "${id}" .state)" \
      '{job_id: $index[0].job_id, state: $state, evidence_dir: $dir,
        index_path: "\($dir)/index.json", index: $index[0]}'
  else
    printf '%s\n' "${evdir}"
  fi
}

# ---------------------------------------------------------------------------
# dousub review prepare
# ---------------------------------------------------------------------------

# _review_run_job CMD...: run CMD in a subshell (so a failing job cannot stop
# a batch), keep its stdout in _REVIEW_OUT and its error messages in
# _REVIEW_ERR, and replay its stderr. Returns CMD's status.
_review_run_job() {
  local outf errf rc=0
  outf="$(mktemp)" || die "${E_GENERAL}" "cannot create a temporary file"
  errf="$(mktemp)" || die "${E_GENERAL}" "cannot create a temporary file"
  ("$@") >"${outf}" 2>"${errf}" || rc=$?
  cat -- "${errf}" >&2
  declare -g _REVIEW_OUT _REVIEW_ERR
  _REVIEW_OUT="$(cat -- "${outf}")"
  # Every error line except the generic "publication failed" trailer, joined.
  _REVIEW_ERR="$(sed -n 's/^error: //p' "${errf}" | grep -v '^publication failed; ' |
    awk 'NR > 1 { printf "; " } { printf "%s", $0 }')" || true
  if ((rc != 0)) && [[ -z "${_REVIEW_ERR}" ]]; then
    _REVIEW_ERR="failed with exit status ${rc}"
  fi
  rm -f -- "${outf}" "${errf}"
  return "${rc}"
}

# _review_copy_video WS ID: put a verified real copy of the input video at
# Review/<id>/video.<ext>. A copy that already matches the job is kept. A copy
# whose sha256 differs from the job record is deleted and the call fails.
_review_copy_video() {
  local ws="$1" id="$2" ext src want dest tmp got
  ext="$(review_video_ext "${ws}" "${id}")" || return
  src="$(job_get "${ws}" "${id}" .input.path)" || return
  want="$(job_get "${ws}" "${id}" .input.sha256)" || return
  dest="$(review_dir "${ws}" "${id}")/video.${ext}"
  if [[ -L "${dest}" ]]; then
    rm -f -- "${dest}"
  elif [[ -f "${dest}" ]] && [[ "$(sha256_file "${dest}")" == "${want}" ]]; then
    log_debug "job ${id}: video copy already verified"
    return 0
  fi
  [[ -f "${src}" ]] || die "${E_NOT_FOUND}" "job ${id}: input video missing: ${src}"
  log_info "job ${id}: copying video to $(dirname -- "${dest}")"
  tmp="$(mktemp -- "$(dirname -- "${dest}")/.video.${ext}.XXXXXX.tmp")"
  if ! _review_copy_file "${src}" "${tmp}"; then
    rm -f -- "${tmp}"
    die "${E_GENERAL}" "job ${id}: could not copy ${src}"
  fi
  got="$(sha256_file "${tmp}")" || { rm -f -- "${tmp}"; return "${E_GENERAL}"; }
  if [[ "${got}" != "${want}" ]]; then
    rm -f -- "${tmp}" "${dest}"
    die "${E_INPUT}" "job ${id}: copied video does not match the job record (input changed since transcription, or the copy is corrupt)"
  fi
  chmod 0644 -- "${tmp}"
  mv -f -- "${tmp}" "${dest}"
}

# _review_prepare_locked WS ID: build the portable Review/<id>/ folder and
# move PENDING_REVIEW to PREPARED. Never touches Review/<id>/reviewed.json.
_review_prepare_locked() {
  local ws="$1" id="$2" state
  state="$(job_get "${ws}" "${id}" .state)" || return
  case "${state}" in
    "${S_PENDING_REVIEW}" | "${S_PREPARED}" | "${S_NEEDS_ATTENTION}") ;;
    *) die "${E_STATE}" "job ${id} is ${state}; only jobs awaiting review can be prepared" ;;
  esac
  _review_require_draft "${ws}" "${id}"
  _review_ensure_instructions "${ws}"
  _review_write_request_files "${ws}" "${id}"
  _review_copy_video "${ws}" "${id}"
  if [[ "${state}" == "${S_PENDING_REVIEW}" ]]; then
    job_set_state "${ws}" "${id}" "${S_PREPARED}" "review folder prepared"
  fi
}

# review_prepare_result_json WS ID: describe a prepared folder.
review_prepare_result_json() {
  local ws="$1" id="$2" rdir ext
  rdir="$(review_dir "${ws}" "${id}")"
  ext="$(review_video_ext "${ws}" "${id}")" || return
  jq -c --arg dir "${rdir}" --arg video "video.${ext}" '
    {job_id: .job_id, state: .state, ok: true, review_dir: $dir, video_file: $video,
     request_path: "\($dir)/request.json", draft_path: "\($dir)/draft.json",
     review_output_path: "\($dir)/reviewed.json"}' "$(job_file "${ws}" "${id}")"
}

# dousub review prepare JOB_ID | --pending
cmd_review_prepare() {
  local want="" pending=0
  while (($#)); do
    case "$1" in
      -h | --help)
        cat <<'EOF'
Usage: dousub review prepare JOB_ID | --pending [--json]

Build a self-contained Review/<job_id>/ folder for a reviewer on another
machine (Codex desktop or a person):
  video.<ext>    a real copy of the input, verified against the job's sha256
  request.json   identifiers the review must echo back
  draft.json     the draft to correct and translate
and Review/REVIEW.md, the reviewer guide. No symlinks are used.

Re-running is safe: a verified video is not copied again and an existing
Review/<job_id>/reviewed.json is never touched. PENDING_REVIEW jobs move to
PREPARED. --pending prepares every PENDING_REVIEW job and prints a summary.
EOF
        return 0
        ;;
      --pending) pending=1 ;;
      --json) DOUSUB_JSON=1 ;;
      -*) die "${E_USAGE}" "review prepare: unknown option $1" ;;
      *)
        [[ -z "${want}" ]] || die "${E_USAGE}" "review prepare: only one JOB_ID is accepted"
        want="$1"
        ;;
    esac
    shift
  done
  if [[ -n "${want}" && "${pending}" == 1 ]] || [[ -z "${want}" && "${pending}" == 0 ]]; then
    die "${E_USAGE}" "usage: dousub review prepare JOB_ID | --pending"
  fi
  local ws id rc=0
  ws="$(workspace_require)" || exit "$?"

  if [[ -n "${want}" ]]; then
    id="$(job_resolve "${ws}" "${want}")" || exit "$?"
    with_lock "$(job_lock_path "${ws}" "${id}")" _review_prepare_locked "${ws}" "${id}" || rc=$?
    ((rc == 0)) || return "${rc}"
    if _review_json_mode; then
      review_prepare_result_json "${ws}" "${id}" | jq .
    else
      review_dir "${ws}" "${id}"
    fi
    return 0
  fi

  local -a ids=() results=()
  local ok=0 failed=0
  mapfile -t ids < <(job_list "${ws}" "${S_PENDING_REVIEW}")
  for id in "${ids[@]}"; do
    if _review_run_job with_lock "$(job_lock_path "${ws}" "${id}")" _review_prepare_locked "${ws}" "${id}"; then
      ok=$((ok + 1))
      results+=("$(review_prepare_result_json "${ws}" "${id}")")
    else
      failed=$((failed + 1))
      results+=("$(jq -cn --arg id "${id}" --arg err "${_REVIEW_ERR}" '{job_id: $id, ok: false, error: $err}')")
    fi
  done
  local summary
  summary="$(printf '%s\n' "${results[@]}" | jq -s --argjson ok "${ok}" --argjson failed "${failed}" \
    '{prepared: $ok, failed: $failed, jobs: map(select(. != null))}')"
  if _review_json_mode; then
    printf '%s\n' "${summary}"
  else
    jq -r '.jobs[] | if .ok then "prepared \(.job_id)  \(.review_dir)" else "failed   \(.job_id)  \(.error)" end' <<<"${summary}"
    printf 'prepare: %d prepared, %d failed\n' "${ok}" "${failed}"
  fi
  ((failed == 0)) || return "${E_GENERAL}"
}

# ---------------------------------------------------------------------------
# Validation results
# ---------------------------------------------------------------------------

# review_error_summary RESULT_JSON: one line naming the first three errors.
# Unresolved entries read "unresolved: at <ms> ms: <reason>".
review_error_summary() {
  jq -r '
    def fmt:
      if .field == "review.unresolved" and (.reason | startswith("unresolved issue")) then
        "unresolved: " + (.reason | sub("^unresolved issue:? ?"; ""))
      else
        (if .cue == null then "" else "cue \(.cue) " end) + "\(.field // "review"): \(.reason)"
      end;
    (.errors // [] | map(fmt)) as $e
    | ($e[0:3] | join("; "))
      + (if ($e | length) > 3 then " (and \(($e | length) - 3) more)" else "" end)
  ' <<<"$1"
}

# _review_print_result RESULT_JSON: human-readable {ok, errors, warnings} list.
_review_print_result() {
  jq -r '
    def where: if .cue == null then "" else "cue \(.cue) " end;
    (if .ok then "review OK: \(.job_id) (\(.state))" else "review REJECTED: \(.job_id) (\(.state))" end),
    (.errors[] | "  error:   \(where)\(.field // "review"): \(.reason)"),
    (.warnings[] | "  warning: \(where)\(.message // .kind)")
  ' <<<"$1"
}

# ---------------------------------------------------------------------------
# dousub review submit
# ---------------------------------------------------------------------------

# _review_submit_locked WS ID FILE REPLACE: validate FILE against the job and,
# when valid, store it as the accepted reviewed.json (state PREPARED). An
# invalid review moves the job to NEEDS_ATTENTION. Prints the validation
# result plus job_id and state as compact JSON and returns 0 or E_VALIDATION.
# Runs under the work lock. Nothing inside FILE is ever used as a path.
_review_submit_locked() {
  local ws="$1" id="$2" file="$3" replace="$4" state jdir accepted snap
  state="$(job_get "${ws}" "${id}" .state)" || return
  case "${state}" in
    "${S_PENDING_REVIEW}" | "${S_PREPARED}" | "${S_NEEDS_ATTENTION}") ;;
    "${S_COMPLETED}") die "${E_STATE}" "job ${id} is COMPLETED; its published review cannot change" ;;
    *) die "${E_STATE}" "job ${id} is ${state}; only a job awaiting review accepts a review" ;;
  esac
  [[ -f "${file}" ]] || die "${E_NOT_FOUND}" "review file not found: ${file}"
  jdir="$(job_dir "${ws}" "${id}")"
  accepted="$(review_accepted_path "${ws}" "${id}")"

  # Validate and store the same bytes, even if FILE changes meanwhile.
  snap="$(mktemp -- "${jdir}/.reviewed.json.XXXXXX.tmp")" || die "${E_GENERAL}" "cannot write to ${jdir}"
  if ! cp -- "${file}" "${snap}"; then
    rm -f -- "${snap}"
    die "${E_INPUT}" "cannot read review file: ${file}"
  fi
  if [[ -f "${accepted}" ]] && ! cmp -s -- "${snap}" "${accepted}" && [[ "${replace}" != 1 ]]; then
    rm -f -- "${snap}"
    die "${E_STATE}" "job ${id} already has a different accepted review; use --replace to replace it"
  fi

  local result vrc=0
  result="$(subs_validate_review "${snap}" "$(job_file "${ws}" "${id}")" "$(review_draft_path "${ws}" "${id}")")" || vrc=$?
  if ((vrc != 0 && vrc != E_VALIDATION)); then
    rm -f -- "${snap}"
    return "${vrc}"
  fi
  local warnings
  warnings="$(jq -c '.warnings' <<<"${result}")"
  if ((vrc == 0)); then
    chmod 0644 -- "${snap}"
    mv -f -- "${snap}" "${accepted}"
    job_update "${ws}" "${id}" '.review_sha256 = $s | .warnings = $w | .stage = "review"' \
      --arg s "$(sha256_file "${accepted}")" --argjson w "${warnings}"
    job_set_state "${ws}" "${id}" "${S_PREPARED}" "review accepted"
    log_info "job ${id}: review accepted"
  else
    rm -f -- "${snap}"
    local summary
    summary="$(review_error_summary "${result}")"
    job_update "${ws}" "${id}" '.warnings = $w' --argjson w "${warnings}"
    job_set_state "${ws}" "${id}" "${S_NEEDS_ATTENTION}" "review rejected" "review rejected: ${summary}" \
      "fix the review and run: dousub review submit ${id} $(printf '%q' "${file}")"
    log_error "job ${id}: review rejected: ${summary}"
  fi
  jq -c --arg id "${id}" --arg state "$(job_get "${ws}" "${id}" .state)" \
    '{job_id: $id, state: $state} + .' <<<"${result}"
  return "${vrc}"
}

# dousub review submit JOB_ID [FILE] [--replace]
cmd_review_submit() {
  local want="" file="" replace=0
  local -a pos=()
  while (($#)); do
    case "$1" in
      -h | --help)
        cat <<'EOF'
Usage: dousub review submit JOB_ID [FILE] [--replace] [--json]

Validate a reviewed.json against the job (identifiers, hashes, checks,
unresolved issues, text and timing; see Review/REVIEW.md) and store it as the
job's accepted review. FILE defaults to Review/<job_id>/reviewed.json.

  valid    the review is stored and the job becomes PREPARED (ready to finalize)
  invalid  the job becomes NEEDS_ATTENTION with the reasons; exit status 5

An accepted review with different bytes is only replaced with --replace.
COMPLETED jobs never accept a new review. Prints {ok, errors, warnings,
job_id, state} with --json.
EOF
        return 0
        ;;
      --replace) replace=1 ;;
      --json) DOUSUB_JSON=1 ;;
      --) shift; pos+=("$@"); break ;;
      -*) die "${E_USAGE}" "review submit: unknown option $1" ;;
      *) pos+=("$1") ;;
    esac
    shift
  done
  ((${#pos[@]} >= 1 && ${#pos[@]} <= 2)) || die "${E_USAGE}" "usage: dousub review submit JOB_ID [FILE] [--replace]"
  want="${pos[0]}"
  local ws id rc=0 out
  ws="$(workspace_require)" || exit "$?"
  config_load
  id="$(job_resolve "${ws}" "${want}")" || exit "$?"
  if ((${#pos[@]} == 2)); then
    file="${pos[1]}"
    [[ -f "${file}" ]] || die "${E_NOT_FOUND}" "review file not found: ${file}"
    file="$(cd -- "$(dirname -- "${file}")" && pwd -P)/$(basename -- "${file}")"
  else
    file="$(review_pending_path "${ws}" "${id}")"
    [[ -f "${file}" ]] || die "${E_NOT_FOUND}" "no review at ${file} (write it there or pass FILE)"
  fi
  out="$(with_lock "$(job_lock_path "${ws}" "${id}")" _review_submit_locked "${ws}" "${id}" "${file}" "${replace}")" || rc=$?
  [[ -n "${out}" ]] || return "${rc}"
  if _review_json_mode; then
    jq . <<<"${out}"
  else
    _review_print_result "${out}"
    if ((rc == E_VALIDATION)); then
      printf 'fix the review and run: dousub review submit %s %q\n' "${id}" "${file}"
    fi
  fi
  return "${rc}"
}

# ---------------------------------------------------------------------------
# dousub validate
# ---------------------------------------------------------------------------

# dousub validate JOB_ID: validate the job's review without changing anything.
cmd_validate() {
  local want=""
  while (($#)); do
    case "$1" in
      -h | --help)
        cat <<'EOF'
Usage: dousub validate JOB_ID [--json]

Validate the job's accepted review (.dousub/jobs/<job_id>/reviewed.json) or,
when none was submitted yet, Review/<job_id>/reviewed.json. Nothing is
changed. Prints {ok, errors, warnings, job_id, state, file} with --json.
Exit status: 0 valid, 5 invalid, 7 no review found.
EOF
        return 0
        ;;
      --json) DOUSUB_JSON=1 ;;
      -*) die "${E_USAGE}" "validate: unknown option $1" ;;
      *)
        [[ -z "${want}" ]] || die "${E_USAGE}" "validate: only one JOB_ID is accepted"
        want="$1"
        ;;
    esac
    shift
  done
  [[ -n "${want}" ]] || die "${E_USAGE}" "usage: dousub validate JOB_ID"
  local ws id file result rc=0
  ws="$(workspace_require)" || exit "$?"
  config_load
  id="$(job_resolve "${ws}" "${want}")" || exit "$?"
  file="$(review_accepted_path "${ws}" "${id}")"
  [[ -f "${file}" ]] || file="$(review_pending_path "${ws}" "${id}")"
  [[ -f "${file}" ]] || die "${E_NOT_FOUND}" "job ${id} has no review (expected ${file})"
  result="$(subs_validate_review "${file}" "$(job_file "${ws}" "${id}")" "$(review_draft_path "${ws}" "${id}")")" || rc=$?
  ((rc == 0 || rc == E_VALIDATION)) || return "${rc}"
  result="$(jq -c --arg id "${id}" --arg state "$(job_get "${ws}" "${id}" .state)" --arg file "${file}" \
    '{job_id: $id, state: $state, file: $file} + .' <<<"${result}")"
  if _review_json_mode; then
    jq . <<<"${result}"
  else
    _review_print_result "${result}"
  fi
  return "${rc}"
}

# ---------------------------------------------------------------------------
# dousub finalize
# ---------------------------------------------------------------------------

# finalize_ready_jobs WS: PREPARED jobs with an accepted review, or with a
# Review/<id>/reviewed.json that has not been submitted yet. Oldest first.
finalize_ready_jobs() {
  local ws="$1" id
  while IFS= read -r id; do
    [[ -n "${id}" ]] || continue
    if [[ -f "$(review_accepted_path "${ws}" "${id}")" || -f "$(review_pending_path "${ws}" "${id}")" ]]; then
      printf '%s\n' "${id}"
    fi
  done < <(job_list "${ws}" "${S_PREPARED}" "${S_PENDING_REVIEW}")
}

# _finalize_attention WS ID ERROR RECOVERY: record a failed finalize.
_finalize_attention() {
  job_set_state "$1" "$2" "${S_NEEDS_ATTENTION}" "finalize failed" "$3" "$4"
  log_error "job $2: $3"
}

# _finalize_locked WS ID: import a pending review if needed, validate, publish
# to Output/<output_name>/ and mark the job COMPLETED. Validation and publish
# failures move the job to NEEDS_ATTENTION and return E_VALIDATION. Prints
# {job_id, ok, state, dir, files, warnings} as compact JSON on success.
# Runs under the work lock.
_finalize_locked() {
  local ws="$1" id="$2" state accepted pending
  state="$(job_get "${ws}" "${id}" .state)" || return
  case "${state}" in
    "${S_PREPARED}" | "${S_NEEDS_ATTENTION}" | "${S_PENDING_REVIEW}") ;;
    "${S_COMPLETED}")
      die "${E_STATE}" "job ${id} is already COMPLETED (published to $(job_get "${ws}" "${id}" '.published.dir // "?"'))"
      ;;
    *) die "${E_STATE}" "job ${id} is ${state}; only a reviewed job can be finalized" ;;
  esac
  accepted="$(review_accepted_path "${ws}" "${id}")"
  pending="$(review_pending_path "${ws}" "${id}")"

  if [[ ! -f "${accepted}" ]]; then
    [[ -f "${pending}" ]] ||
      die "${E_NOT_FOUND}" "job ${id} has no review yet (write ${pending} or run: dousub review submit ${id} FILE)"
    log_info "job ${id}: importing ${pending}"
    local irc=0
    _review_submit_locked "${ws}" "${id}" "${pending}" 0 >/dev/null || irc=$?
    ((irc == 0)) || return "${irc}"
  fi

  local recorded
  recorded="$(job_get "${ws}" "${id}" .review_sha256)" || return
  if [[ -n "${recorded}" && "$(sha256_file "${accepted}")" != "${recorded}" ]]; then
    _finalize_attention "${ws}" "${id}" "accepted review changed since it was submitted" \
      "resubmit the review: dousub review submit ${id} FILE --replace"
    return "${E_VALIDATION}"
  fi

  local result vrc=0
  result="$(subs_validate_review "${accepted}" "$(job_file "${ws}" "${id}")" "$(review_draft_path "${ws}" "${id}")")" || vrc=$?
  if ((vrc == E_VALIDATION)); then
    _finalize_attention "${ws}" "${id}" "review rejected: $(review_error_summary "${result}")" \
      "fix the review and run: dousub review submit ${id} FILE --replace"
    return "${E_VALIDATION}"
  fi
  ((vrc == 0)) || return "${vrc}"

  local name warnings prc=0
  name="$(job_get "${ws}" "${id}" '.output_name // .input.stem')" || return
  warnings="$(jq -c '.warnings' <<<"${result}")"
  if ! subs_output_name_valid "${name}"; then
    _finalize_attention "${ws}" "${id}" "job has no safe output name: '${name}'" "fix output_name in the job record"
    return "${E_VALIDATION}"
  fi
  _review_run_job subs_publish "$(job_file "${ws}" "${id}")" "${accepted}" "$(ws_output_dir "${ws}")" \
    "${name}" "${warnings}" || prc=$?
  if ((prc != 0)); then
    local recovery="dousub finalize ${id}"
    if ((prc == E_STATE)); then
      recovery="move Output/${name} aside, then run: dousub finalize ${id}"
    fi
    _finalize_attention "${ws}" "${id}" "publication failed: ${_REVIEW_ERR}" "${recovery}"
    return "${E_VALIDATION}"
  fi

  local published="${_REVIEW_OUT}"
  job_update "${ws}" "${id}" '.published = ($p + {at: $__now}) | .warnings = $w | .stage = "finalize"' \
    --argjson p "${published}" --argjson w "${warnings}"
  job_set_state "${ws}" "${id}" "${S_COMPLETED}" "published"
  jq -c --arg id "${id}" --argjson w "${warnings}" \
    '{job_id: $id, ok: true, state: "COMPLETED", dir: .dir, files: .files, warnings: ($w | length)}' <<<"${published}"
}

# dousub finalize JOB_ID | --ready
cmd_finalize() {
  local want="" ready=0
  while (($#)); do
    case "$1" in
      -h | --help)
        cat <<'EOF'
Usage: dousub finalize JOB_ID | --ready [--json]

Validate each job's review and publish Output/<name>/ with
  <name>.<source>.srt  <name>.<target>.srt  <name>.bilingual.srt  review.json
The bilingual file shows the target language above the source.

--ready finalizes every PREPARED job that has an accepted review or a
Review/<job_id>/reviewed.json (imported through `review submit` first).
A failing job becomes NEEDS_ATTENTION with the reasons and the next jobs still
run. Existing output is never overwritten.

Prints per-job results and a summary, or {completed, failed, jobs} with --json.
Exit status: 0 when every job was published, 5 when any failed.
EOF
        return 0
        ;;
      --ready) ready=1 ;;
      --json) DOUSUB_JSON=1 ;;
      -*) die "${E_USAGE}" "finalize: unknown option $1" ;;
      *)
        [[ -z "${want}" ]] || die "${E_USAGE}" "finalize: only one JOB_ID is accepted"
        want="$1"
        ;;
    esac
    shift
  done
  if [[ -n "${want}" && "${ready}" == 1 ]] || [[ -z "${want}" && "${ready}" == 0 ]]; then
    die "${E_USAGE}" "usage: dousub finalize JOB_ID | --ready"
  fi
  local ws id
  ws="$(workspace_require)" || exit "$?"
  config_load
  local -a ids=()
  if [[ -n "${want}" ]]; then
    id="$(job_resolve "${ws}" "${want}")" || exit "$?"
    ids=("${id}")
  else
    mapfile -t ids < <(finalize_ready_jobs "${ws}")
    if ((${#ids[@]} == 0)); then
      if _review_json_mode; then
        jq -n '{completed: 0, failed: 0, jobs: []}'
      else
        printf 'nothing ready to finalize\n'
      fi
      return 0
    fi
  fi

  local -a results=()
  local completed=0 failed=0 rc=0 last_rc=0 err
  for id in "${ids[@]}"; do
    rc=0
    _review_run_job with_lock "$(job_lock_path "${ws}" "${id}")" _finalize_locked "${ws}" "${id}" || rc=$?
    if ((rc == 0)); then
      completed=$((completed + 1))
      results+=("${_REVIEW_OUT}")
    else
      failed=$((failed + 1))
      last_rc="${rc}"
      err="$(job_get "${ws}" "${id}" .error)" || err=""
      if [[ "$(job_get "${ws}" "${id}" .state)" != "${S_NEEDS_ATTENTION}" || -z "${err}" ]]; then
        err="${_REVIEW_ERR}"
      fi
      results+=("$(jq -c --arg err "${err}" '{job_id: .job_id, ok: false, state: .state, error: $err,
        recovery: (if .state == "NEEDS_ATTENTION" then .recovery else null end)}' "$(job_file "${ws}" "${id}")")")
    fi
  done

  local summary
  summary="$(printf '%s\n' "${results[@]}" | jq -s --argjson c "${completed}" --argjson f "${failed}" \
    '{completed: $c, failed: $f, jobs: .}')"
  if _review_json_mode; then
    printf '%s\n' "${summary}"
  else
    jq -r '.jobs[]
      | if .ok then "completed  \(.job_id)  \(.dir)"
        else "failed     \(.job_id)  \(.state): \(.error)\(if .recovery then "\n           next: \(.recovery)" else "" end)"
        end' <<<"${summary}"
    printf 'finalize: %d completed, %d failed\n' "${completed}" "${failed}"
  fi
  ((failed == 0)) && return 0
  # A single job keeps its own exit status (for example E_STATE or E_LOCKED).
  if [[ -n "${want}" ]]; then
    return "${last_rc}"
  fi
  return "${E_VALIDATION}"
}
