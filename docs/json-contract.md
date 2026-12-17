# JSON contract (schema_version 1)

Every file dousub reads or writes is JSON with `"schema_version": 1`, except SRT outputs and logs.
Times are **integer milliseconds** on the video timeline. Hashes are lowercase hex SHA-256.
Job IDs are 16 lowercase hex characters (`^[a-f0-9]{16}$`).

Reference fixtures live in [`tests/fixtures/contracts/`](../tests/fixtures/contracts/). The machine-readable
schemas are [`assets/schema/draft.schema.json`](../assets/schema/draft.schema.json) and
[`assets/schema/review.schema.json`](../assets/schema/review.schema.json).

## Job ID

```
job_id = first 16 hex of sha256("dousub-job-v1:<video_sha256>:<source>:<target>:<model_sha256>")
```

The same video with the same languages and model always maps to the same job, so a rerun is skipped.
The same file name with different content gets a different job. If two jobs would publish to the same
`Output/<stem>/` folder, the later one gets `output_name = "<stem>-<first 6 of job_id>"`.

## job.json: authoritative job record (server only)

`<workspace>/.dousub/jobs/<job_id>/job.json`. Written only through `job_create`, `job_update` and `job_set_state` in `lib/jobs.sh`.

| Field | Meaning |
|---|---|
| `job_id`, `schema_version` | Identity |
| `state` | `QUEUED`, `TRANSCRIBING`, `PENDING_REVIEW`, `PREPARED`, `COMPLETED`, `NEEDS_ATTENTION` or `FAILED` |
| `created_at`, `updated_at` | ISO-8601 UTC |
| `input` | `{path, name, stem, sha256, size_bytes}`. `path` is absolute. |
| `media` | `{duration_ms, audio_stream_index, audio_ordinal, audio_start_ms, video_start_ms, format_start_ms, offset_ms}`. `null` until the probe stage succeeds. |
| `settings` | `{source, target, model, model_sha256, engine_version}` |
| `draft_sha256` | Byte digest of `draft.json` as written |
| `review_sha256` | Byte digest of the accepted `reviewed.json` (set by `review submit`) |
| `output_name` | Folder and file stem under `Output/` |
| `stage` | Last stage run: `probe`, `extract`, `transcribe`, `normalize`, `review`, `finalize` |
| `attempts` | Number of processing attempts |
| `error`, `recovery` | Set for `FAILED` and `NEEDS_ATTENTION`. Holds a human-readable reason and the command to run next. |
| `warnings` | Readability warnings from the last validation |
| `published` | `{dir, files[], at}` after `COMPLETED` |
| `history[]` | `{at, state, note}` per transition |

### State machine

```
QUEUED ──► TRANSCRIBING ──► PENDING_REVIEW ──► PREPARED ──► COMPLETED
               │                  │               │   ▲
               └──► FAILED        └───────┬───────┘   │
                      │                   ▼           │
                      │            NEEDS_ATTENTION ───┘ (review accepted, or finalize JOB_ID)
                      ▼
                    QUEUED (retry) ──► TRANSCRIBING
```

These are the transitions the commands perform. `lib/jobs.sh` (`JOB_TRANSITIONS`) also allows a few
that no command uses in v0.1 (`TRANSCRIBING → NEEDS_ATTENTION`, `PREPARED → PENDING_REVIEW`,
`NEEDS_ATTENTION → PENDING_REVIEW / QUEUED`, `FAILED → TRANSCRIBING`).

- `PENDING_REVIEW`: the draft exists and no review has been accepted yet.
- `PREPARED`: review material is ready. That means `review evidence` or `review prepare` ran, or `review submit` stored a `reviewed.json`. A `PREPARED` (or `PENDING_REVIEW`) job **with** a `reviewed.json` (accepted, or waiting in `Review/<id>/`) is what `finalize --ready` picks up.
- `NEEDS_ATTENTION`: a review was rejected (stale, unresolved or invalid) or publication failed. `error` says why and `recovery` gives the next command. An empty draft is not an error: the job goes to `PENDING_REVIEW` with `flags.empty_result: true`, and the reviewer confirms it with `no_dialogue`.
- `FAILED`: probing, extraction or transcription failed. `dousub retry` resumes from the failed stage.
- `COMPLETED`: validated and published. This is terminal.

## draft.json: transcription draft

Produced on the server from whisper.cpp output. It does **not** contain its own digest. Translations are empty strings.

```json
{
  "schema_version": 1,
  "job_id": "5ede2663e175694c",
  "video_sha256": "<64 hex>",
  "media_name": "chouju karma 抽奖.mp4",
  "source": "zh",
  "target": "id",
  "duration_ms": 24660,
  "engine": {"name": "whisper.cpp", "version": "1.8.2", "model": "ggml-large-v3-turbo.bin", "model_sha256": "<64 hex>"},
  "flags": {"empty_result": false},
  "cues": [
    {"start_ms": 5080, "end_ms": 7050, "source_text": "大师，还记得我吗？", "target_text": ""}
  ]
}
```

## request.json: what the reviewer must echo back

Written by `review prepare` (in `Review/<job_id>/`) and by `review next --json`.

```json
{
  "schema_version": 1,
  "job_id": "5ede2663e175694c",
  "media_name": "chouju karma 抽奖.mp4",
  "video_file": "video.mp4",
  "video_sha256": "<64 hex>",
  "draft_file": "draft.json",
  "draft_sha256": "<64 hex>",
  "source": "zh",
  "target": "id",
  "duration_ms": 24660,
  "instructions": "REVIEW.md"
}
```

## reviewed.json: the reviewer's result

Written by the reviewing agent (Hermes or Codex). Accepted only through `dousub review submit JOB_ID FILE`,
or by finalize picking up `Review/<job_id>/reviewed.json`. **dousub never takes a path from this file.**

```json
{
  "schema_version": 1,
  "job_id": "5ede2663e175694c",
  "video_sha256": "<copied from request>",
  "draft_sha256": "<copied from request>",
  "source": "zh",
  "target": "id",
  "duration_ms": 24660,
  "review": {
    "audio_checked": true,
    "frames_checked": true,
    "timing_checked": true,
    "reviewer": "hermes-agent",
    "notes": "optional free text",
    "unresolved": []
  },
  "cues": [
    {"start_ms": 5080, "end_ms": 7050, "source_text": "大师，还记得我吗？", "target_text": "Suhu, masih inget gue?"}
  ]
}
```

- `unresolved` entries are `{"at_ms": 7300, "reason": "..."}`. Any entry blocks publication and moves the job to `NEEDS_ATTENTION`.
- A clip with no dialogue: `"cues": []` plus `"review": {..., "no_dialogue": true}`.

## Validation rules (finalize / validate)

**Blocking.** Any of these rejects the review, and existing output is untouched:

1. Invalid JSON (or more than one JSON document), wrong `schema_version`, or missing or unknown top-level, `review` or cue fields.
2. `job_id`, `video_sha256`, `draft_sha256`, `source`, `target` or `duration_ms` differ from `job.json`.
3. The input video changed since transcription (hash mismatch).
4. `audio_checked`, `frames_checked` or `timing_checked` is not `true`.
5. `unresolved` is non-empty.
6. Blank `source_text` or `target_text`, a placeholder translation (compared trimmed and case-insensitively: `TODO`, `TBD`, `...`, `…`, `???`, `[translate]`, `<target>`, `translation`, `xxx`), or a `target_text` identical to `source_text`.
7. A time that is not a non-negative integer, `end_ms <= start_ms`, cues out of order, overlapping cues, or `end_ms > duration_ms`.
8. Empty `cues` without `no_dialogue: true`.

**Warnings.** These are recorded in `review.json` and `job.json` and don't block:

- Target characters per second (Unicode code points, whitespace excluded) above `cps_warn` (17). Above `cps_high` (20) is flagged `high`.
- A cue shorter than `min_cue_ms` (700) or longer than `max_cue_ms` (7000).

## Output/<output_name>/review.json: provenance

```json
{
  "schema_version": 1,
  "job_id": "…", "video_sha256": "…", "draft_sha256": "…", "review_sha256": "…",
  "media_name": "…", "source": "zh", "target": "id", "duration_ms": 24660,
  "engine": {"name": "whisper.cpp", "version": "…", "model_sha256": "…"},
  "reviewer": "hermes-agent",
  "files": {"source": "<stem>.zh-CN.srt", "target": "<stem>.id.srt", "bilingual": "<stem>.bilingual.srt"},
  "cue_count": 8,
  "warnings": [{"cue": 3, "kind": "cps", "level": "warn", "value": 18.2}],
  "published_at": "2026-12-17T00:00:00Z",
  "dousub_version": "0.1.0"
}
```

## Status output (`dousub status --json`)

```json
{
  "workspace": "/srv/subs",
  "counts": {"QUEUED": 0, "TRANSCRIBING": 0, "PENDING_REVIEW": 2, "PREPARED": 1, "COMPLETED": 4, "NEEDS_ATTENTION": 0, "FAILED": 0},
  "jobs": [
    {"job_id": "…", "state": "PENDING_REVIEW", "media_name": "…", "output_name": "…", "updated_at": "…", "error": null, "recovery": null, "has_review": false, "interrupted": false}
  ]
}
```

- `counts` covers every job, even when `--state` filters `jobs`.
- `has_review` is true when `reviewed.json` exists in the job folder or in `Review/<job_id>/`.
- `interrupted` is true for a `TRANSCRIBING` job that no process holds the work lock for. `dousub retry JOB_ID` or the next `batch` resumes it.
