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

  local -a frames=() audios=()
  local n=0 start end mid from to name contact=""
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
    else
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

  local frames_json audios_json
  frames_json="$(jq -cn '$ARGS.positional' --args "${frames[@]}")" || return
  audios_json="$(jq -cn '$ARGS.positional' --args "${audios[@]}")" || return
  jq --slurpfile job "${job}" --argjson frames "${frames_json}" --argjson audios "${audios_json}" \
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
                frame: ($frames[.key] | opt), audio: ($audios[.key] | opt)}]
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
  index.json    {job_id, cues: [{n, start_ms, end_ms, source_text, frame, audio}],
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
# a batch), keep its stdout in _REVIEW_OUT and its last error message in
# _REVIEW_ERR, and replay its stderr. Returns CMD's status.
_review_run_job() {
  local outf errf rc=0
  outf="$(mktemp)" || die "${E_GENERAL}" "cannot create a temporary file"
  errf="$(mktemp)" || die "${E_GENERAL}" "cannot create a temporary file"
  ("$@") >"${outf}" 2>"${errf}" || rc=$?
  cat -- "${errf}" >&2
  declare -g _REVIEW_OUT _REVIEW_ERR
  _REVIEW_OUT="$(cat -- "${outf}")"
  _REVIEW_ERR="$(grep '^error: ' "${errf}" | tail -n 1)" || true
  _REVIEW_ERR="${_REVIEW_ERR#error: }"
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
