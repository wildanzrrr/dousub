# reviewed.json format (schema_version 1)

This is the only file you write for a job. Save it at `review_output_path` from
`dousub review next --json` (`<workspace>/Review/<job_id>/reviewed.json`) and run
`dousub review submit <job_id>`.

## Complete example

```json
{
  "schema_version": 1,
  "job_id": "5ede2663e175694c",
  "video_sha256": "cf5664a86426afa42799efd6c0e8b2e9df0ef34c9024dc89e132032872edf938",
  "draft_sha256": "a51ca50db8411a4ad5c3152245040f61374888fe9c2412fdbf91ae4a651c56c0",
  "source": "zh",
  "target": "id",
  "duration_ms": 24660,
  "review": {
    "audio_checked": true,
    "frames_checked": true,
    "timing_checked": true,
    "reviewer": "hermes-agent",
    "notes": "Names and cue 2 checked against the burned-in captions.",
    "unresolved": []
  },
  "cues": [
    {"start_ms": 5080, "end_ms": 7050, "source_text": "大师，还记得我吗？", "target_text": "Suhu, masih inget gue?"},
    {"start_ms": 7300, "end_ms": 9800, "source_text": "你给我下毒了！", "target_text": "Lo ngeracunin gue!"},
    {"start_ms": 21000, "end_ms": 23900, "source_text": "这就是报应。", "target_text": "Ini namanya karma."}
  ]
}
```

## Fields

| Field | Rule |
|---|---|
| `schema_version` | Always `1`. |
| `job_id`, `video_sha256`, `draft_sha256`, `source`, `target`, `duration_ms` | Copy exactly from `request` (`request.json`). |
| `review.audio_checked` | `true` only if you listened to every cue (`cue-NNN.wav`), or did the ASR cross-check in REVIEW.md for every cue. Say which in `notes`. |
| `review.frames_checked` | `true` only if you looked at the frames (`cue-NNN.jpg`, `contact.jpg` or the video). |
| `review.timing_checked` | `true` only if you checked every start and end against the audio. |
| `review.reviewer` | Optional string, for example `"hermes-agent"`. |
| `review.notes` | Optional string: what you corrected and what you relied on. |
| `review.unresolved` | Array of `{"at_ms": N, "reason": "..."}`. Empty when everything is verified. |
| `review.no_dialogue` | Optional. `true` only for a clip with no speech, together with `"cues": []`. |
| `cues[]` | `{start_ms, end_ms, source_text, target_text}`. No other keys. |

No other top-level, `review` or cue fields are accepted. dousub never reads a path from this
file. Output locations come from the job record.

## Blocking rules

`dousub review submit` rejects the review (exit status 5, job state NEEDS_ATTENTION) when:

1. The JSON is invalid, `schema_version` is not 1, or a field is unknown or missing.
2. An identifier or `duration_ms` differs from the job.
3. The input video or the draft changed since transcription.
4. A check (`audio_checked`, `frames_checked`, `timing_checked`) is not `true`.
5. `unresolved` is not empty.
6. A text is blank, a translation is a placeholder (`TODO`, `TBD`, `...`, `???`,
   `[translate]`, `<target>`, `translation`, `xxx`, `…`) or identical to the source text.
7. A time is not a non-negative integer, `end_ms <= start_ms`, cues are out of order or
   overlap, or a cue ends after `duration_ms`.
8. `cues` is empty without `review.no_dialogue: true`.

Each error is `{cue, field, reason}` with a 1-based `cue` number, or `null` for the whole file.

## Warnings (do not block)

- More than 17 characters per second of target text (Unicode code points, whitespace
  excluded). Above 20 is flagged `high`.
- A cue shorter than 700 ms or longer than 7000 ms.

Shorten the translation before you lengthen a cue. Never stretch a cue over other dialogue or
move a punchline earlier to reduce a warning.

## Unresolved example

```json
"review": {
  "audio_checked": true,
  "frames_checked": true,
  "timing_checked": true,
  "unresolved": [
    {"at_ms": 7300, "reason": "Off-screen speaker; caption hidden by a sticker; 王师傅 or 黄师傅?"}
  ]
}
```

If you could not inspect the media at all, say so in `unresolved` (for example
`{"at_ms": 0, "reason": "audio could not be inspected"}`), set the check you could not do to
`false`, submit, and move on. dousub holds the job for a person.
