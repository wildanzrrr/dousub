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
