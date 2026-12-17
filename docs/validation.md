# Validation and output

dousub is the only program that writes subtitle files. A reviewer only writes `reviewed.json`;
dousub validates it (`review submit`, `validate`, and again at `finalize`), renders the SRT files
from it and publishes them atomically.

## The review file

```json
{
  "schema_version": 1,
  "job_id": "5ede2663e175694c",
  "video_sha256": "<64 hex, copied from request.json>",
  "draft_sha256": "<64 hex, copied from request.json>",
  "source": "zh",
  "target": "id",
  "duration_ms": 24660,
  "review": {
    "audio_checked": true,
    "frames_checked": true,
    "timing_checked": true,
    "reviewer": "hermes-agent",
    "notes": "audio: asr-crosscheck; name fixed from the caption",
    "unresolved": []
  },
  "cues": [
    {"start_ms": 5080, "end_ms": 7050, "source_text": "大师，还记得我吗？", "target_text": "Suhu, masih inget gue?"}
  ]
}
```

Times are integer milliseconds on the video timeline (the time a player shows). The full field
reference is in the [JSON contract](json-contract.md#reviewedjson-the-reviewers-result).

## Blocking rules

Any of these rejects the review. On `review submit` the job moves to NEEDS_ATTENTION (exit 5); on
`validate` nothing changes (exit 5); on `finalize` the job moves to NEEDS_ATTENTION and nothing is
published. Every error is reported as `{cue, field, reason}`, where `cue` is 1-based or `null`.

**1. Structure**

- The file must be exactly one JSON document, and that document must be an object
  (`invalid JSON: the review must be a single JSON document`).
- Top-level fields are exactly `schema_version`, `job_id`, `video_sha256`, `draft_sha256`,
  `source`, `target`, `duration_ms`, `review` and `cues`. A missing one is `missing field`, any
  other is `unknown field`.
- `schema_version` must be `1`.

**2. Identifiers.** `job_id`, `video_sha256`, `draft_sha256`, `source`, `target` and
`duration_ms` must equal the job record, including their JSON type (`"24660"` is not `24660`):
`does not match the job record (expected …, got …)`.

**3. Unchanged inputs.** The input video must still exist at the path recorded in the job and hash
to the recorded SHA-256 (`input video missing`, `input video changed since transcription`). The
job's `draft.json` must still hash to `draft_sha256` (`draft changed since transcription`).

**4. Review block.** `review` must be an object with:

- `audio_checked`, `frames_checked` and `timing_checked` all exactly `true` (`must be true`);
- `unresolved`, an array (`missing field` or `must be an array`);
- optionally `no_dialogue` (boolean), `reviewer` and `notes` (strings);
- no other keys (`unknown field`).

**5. Unresolved issues.** Every entry in `unresolved` is an error:
`unresolved issue at 7300 ms: <reason>`. Entries are `{"at_ms": N, "reason": "..."}`. This is how a
reviewer holds a job for a person on purpose.

**6. Text**

- Each cue is an object with exactly `start_ms`, `end_ms`, `source_text` and `target_text`.
- `source_text` and `target_text` must be strings that are not blank (whitespace only counts as
  blank).
- `target_text` must not be a placeholder. After trimming and lowercasing, these are rejected:
  `todo`, `tbd`, `...`, `…`, `???`, `[translate]`, `<target>`, `translation`, `xxx`.
- `target_text` must not be identical to `source_text` after trimming (`not translated`).

**7. Timing**

- `start_ms` and `end_ms` are non-negative integers.
- `end_ms` is greater than `start_ms`.
- `end_ms` is not after the media's `duration_ms`.
- Cues are in order: a cue may not start before the previous one starts (`out of order`) or before
  it ends (`overlaps cue N`). A cue may start exactly when the previous one ends.

**8. Empty clips.** `cues: []` is only accepted with `"no_dialogue": true` in `review`, and
`no_dialogue: true` is only accepted with an empty `cues` array.

Example of a rejection:

```text
review REJECTED: 9aa4322a021f9f9a (NEEDS_ATTENTION)
  error:   review.frames_checked: must be true
  error:   review.unresolved: unresolved issue at 100 ms: name unclear
  error:   cue 1 target_text: placeholder translation "TODO"
  error:   cue 2 target_text: placeholder translation "TODO"
```

## Readability warnings

Warnings never block. They are printed by `review submit` and `validate`, stored in the job record
(`warnings`) and recorded in the published `review.json`.

| Kind | Level | Condition (defaults) | Setting |
|---|---|---|---|
| `cps` | `warn` | Target text above 17 characters per second | `cps_warn` |
| `cps` | `high` | Target text above 20 characters per second | `cps_high` |
| `short` | `warn` | Cue shorter than 700 ms | `min_cue_ms` |
| `long` | `warn` | Cue longer than 7000 ms | `max_cue_ms` |

Characters per second counts Unicode code points of `target_text` with all whitespace removed,
divided by the cue duration, rounded to one decimal. Each warning is
`{cue, kind, level, value, message}`, for example
`{"cue": 1, "kind": "cps", "level": "warn", "value": 18.8, "message": "18.8 characters per second (above 17)"}`.

The fix for a reading-speed warning is a shorter translation. Do not stretch a cue across other
dialogue or reveal a punchline early to lower the rate; a warning is acceptable, bad timing is not.

## The output folder

`finalize` publishes each job to `Output/<name>/`:

```text
Output/chouju karma/
├── chouju karma.zh-CN.srt        source language
├── chouju karma.id.srt           target language
├── chouju karma.bilingual.srt    target above source
└── review.json                   provenance
```

File labels come from the language codes (`zh` → `zh-CN`, others unchanged; see
[Configuration](configuration.md#language-pairs)).

`<name>` is the job's `output_name`, fixed when the job is created. It is the input file name
without its extension, with `/ \ : * ? " < > |` replaced by `_`, control characters removed and a
leading dot dropped. If another job already uses that name, or `Output/<name>` already exists when
the job is created, the name gets the first six characters of the job ID: `chouju karma-9aa432`.
That is how two different videos with the same file name publish side by side.

## SRT format

All three files are rendered from the same reviewed cue array, so they always have the same number
of cues and identical timings.

- UTF-8 without a byte order mark, LF line endings, a final newline.
- Cues numbered from 1, one blank line between cues.
- Timestamps `HH:MM:SS,mmm --> HH:MM:SS,mmm` (hours have at least two digits).
- Text: Windows line endings become LF, every line is trimmed and blank lines are dropped (a blank
  line would end the SRT block). Line breaks a reviewer put inside a text are kept.
- A no-dialogue job publishes empty SRT files.

Bilingual files put the target text first and the source text below it in each cue:

```text
1
00:00:05,080 --> 00:00:07,050
Suhu, masih inget gue?
大师，还记得我吗？

2
00:00:07,300 --> 00:00:09,800
Lo ngeracunin gue!
你给我下毒了！
```

## review.json provenance

```json
{
  "schema_version": 1,
  "job_id": "f0d205fca724750d",
  "video_sha256": "f02d9c9c…",
  "draft_sha256": "160d3f19…",
  "review_sha256": "20af11b0…",
  "media_name": "chouju karma.mp4",
  "source": "zh",
  "target": "id",
  "duration_ms": 7000,
  "engine": {"name": "whisper.cpp", "version": "1.9.6", "model_sha256": "1fc70f77…"},
  "reviewer": "hermes-agent",
  "files": {
    "source": "chouju karma.zh-CN.srt",
    "target": "chouju karma.id.srt",
    "bilingual": "chouju karma.bilingual.srt"
  },
  "cue_count": 2,
  "warnings": [],
  "published_at": "2026-12-17T15:35:36Z",
  "dousub_version": "0.1.0"
}
```

It ties the published files to the exact input video, draft, review and model. `reviewer` comes
from `review.reviewer` (or `null`). `warnings` holds `{cue, kind, level, value}` per warning.

## Publication guarantees

1. The review is copied to a private snapshot and validated again, so it cannot change between
   validation, rendering and hashing.
2. The three SRT files and `review.json` are written into a hidden staging directory
   `Output/.staging-XXXXXX`.
3. Every staged SRT is parsed back and compared with the review: cue count, numbering, start and
   end times and text must match exactly.
4. Only then is the staging directory renamed to `Output/<name>` in one step.

**Published output is never overwritten.** If `Output/<name>` already exists, before staging or by
the time of the rename, publication stops with `output already exists, refusing to overwrite`, the
staging directory is removed, and the job becomes NEEDS_ATTENTION with the recovery
`move Output/<name> aside, then run: dousub finalize <job_id>`. On any other failure the staging
directory is removed as well and `Output/` is left exactly as it was.

A COMPLETED job is final: `finalize` refuses it (exit 8) and `review submit` refuses a new review
for it (exit 8). Existing files under `Output/` are never deleted or modified by dousub.
