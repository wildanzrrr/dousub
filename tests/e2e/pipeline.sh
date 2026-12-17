#!/usr/bin/env bash
# End-to-end pipeline with the mock whisper-cli (no network, no model).
#   init -> batch -> status -> review next -> evidence -> submit -> finalize
# plus negative paths: stale review, rerun skip, published output preserved.
# Runs in CI (`make e2e-mock`) and locally via `make docker-e2e-mock`.
set -Eeuo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "${tmp}"' EXIT

export HOME="${tmp}/home" XDG_DATA_HOME="${tmp}/home/.local/share" XDG_CONFIG_HOME="${tmp}/home/.config"
export LC_ALL=C.UTF-8
export PATH="${root}/tests/mocks:${PATH}"
export DOUSUB_WHISPER_BIN="${root}/tests/mocks/whisper-cli"
export DOUSUB_MODEL="${tmp}/ggml-mock.bin"
export DOUSUB_MOCK_WHISPER_LOG="${tmp}/whisper-calls.log"
printf 'mock model\n' >"${DOUSUB_MODEL}"
mkdir -p "${HOME}"

dousub() { "${root}/bin/dousub" "$@"; }
step() { printf '\n==> %s\n' "$*" >&2; }
fail() { printf 'E2E FAIL: %s\n' "$*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "$3: expected '$2', got '$1'"; }

make_video() {
  ffmpeg -nostdin -v error -y -f lavfi -i "testsrc=size=160x120:rate=10:duration=6" \
    -f lavfi -i "sine=frequency=440:sample_rate=16000:duration=6" \
    -map 0:v -map 1:a -c:v libx264 -preset ultrafast -pix_fmt yuv420p -c:a aac -shortest "$1"
}

step "init workspace"
ws="${tmp}/subs ws"
dousub -q init "${ws}" >/dev/null
cd "${ws}"
make_video "Input/karma 报应 01.mp4"
make_video "Input/second clip.mov"

step "batch"
dousub --json batch Input/ >"${tmp}/batch.json"
assert_eq "$(jq -r .processed "${tmp}/batch.json")" 2 "processed count"
assert_eq "$(jq -r .failed "${tmp}/batch.json")" 0 "failed count"
calls_before="$(grep -c -- '-ojf' "${DOUSUB_MOCK_WHISPER_LOG}")"

step "rerun skips identical jobs"
dousub --json batch Input/ >"${tmp}/batch2.json"
assert_eq "$(jq -r .skipped "${tmp}/batch2.json")" 2 "skipped on rerun"
assert_eq "$(grep -c -- '-ojf' "${DOUSUB_MOCK_WHISPER_LOG}")" "${calls_before}" "whisper not called again"

step "status"
dousub --json status >"${tmp}/status.json"
assert_eq "$(jq -r .counts.PENDING_REVIEW "${tmp}/status.json")" 2 "pending review"

review_one() {
  local next id draft out
  next="$(dousub --json review next)"
  id="$(jq -r .job_id <<<"${next}")"
  [[ "${id}" != null ]] || fail "review next returned no job"
  dousub -q review evidence "${id}" >/dev/null
  draft="$(jq -r .draft_path <<<"${next}")"
  out="$(jq -r .review_output_path <<<"${next}")"
  # Act as the reviewer: echo the request identifiers and translate every cue.
  jq --slurpfile req <(jq .request <<<"${next}") '{
      schema_version: 1,
      job_id: $req[0].job_id,
      video_sha256: $req[0].video_sha256,
      draft_sha256: $req[0].draft_sha256,
      source: $req[0].source,
      target: $req[0].target,
      duration_ms: $req[0].duration_ms,
      review: {audio_checked: true, frames_checked: true, timing_checked: true, reviewer: "e2e", unresolved: []},
      cues: [.cues[] | {start_ms, end_ms, source_text, target_text: ("ID " + (.source_text | length | tostring) + " kata")}]
    }' "${draft}" >"${out}"
  printf '%s\n' "${id}"
}

step "stale review is rejected"
id1="$(review_one)"
out1="${ws}/Review/${id1}/reviewed.json"
cp "${out1}" "${tmp}/good.json"
jq '.video_sha256 = ("0" * 64)' "${tmp}/good.json" >"${tmp}/stale.json"
set +e
dousub -q review submit "${id1}" "${tmp}/stale.json" >/dev/null 2>&1
rc=$?
set -e
assert_eq "${rc}" 5 "stale review exit code"
assert_eq "$(dousub --json status "${id1}" | jq -r .state)" NEEDS_ATTENTION "state after stale review"

step "valid review accepted"
dousub -q review submit "${id1}" "${tmp}/good.json" >/dev/null
assert_eq "$(dousub --json status "${id1}" | jq -r .state)" PREPARED "state after submit"

step "second job reviewed via Review/<id>/reviewed.json (picked up by finalize)"
id2="$(review_one)"
[[ "${id2}" != "${id1}" ]] || fail "review next returned the same job twice"

step "finalize --ready"
dousub --json finalize --ready >"${tmp}/final.json"
assert_eq "$(jq -r .completed "${tmp}/final.json")" 2 "completed"
for stem in "karma 报应 01" "second clip"; do
  d="Output/${stem}"
  for f in "${stem}.zh-CN.srt" "${stem}.id.srt" "${stem}.bilingual.srt" review.json; do
    [[ -s "${d}/${f}" ]] || fail "missing ${d}/${f}"
  done
  # Bilingual: Indonesian line first, then Chinese.
  first_text="$(sed -n '3p' "${d}/${stem}.bilingual.srt")"
  [[ "${first_text}" == "ID "* ]] || fail "bilingual order wrong in ${stem}: ${first_text}"
done

step "completed jobs are terminal and output is preserved"
before="$(sha256sum "Output/second clip/second clip.id.srt")"
set +e
dousub -q finalize "${id2}" >/dev/null 2>&1
rc=$?
set -e
[[ "${rc}" -ne 0 ]] || fail "finalize of a completed job should fail"
assert_eq "$(sha256sum "Output/second clip/second clip.id.srt")" "${before}" "output untouched"

printf '\nE2E OK: mock pipeline passed\n' >&2
