# Portable review (Codex desktop or a person)

Hermes reviews in place on the server (see [Operating with Hermes Agent](hermes.md)). The portable
flow is for a reviewer on another machine: Codex desktop, or a person with a video player and a
text editor. dousub builds a self-contained `Review/` folder, you review it anywhere, and you bring
back one `reviewed.json` per job. Job state, locks and publication always stay on the server.

## 1. Prepare the folders on the server

```bash
cd ~/subs
dousub batch Input/
dousub review prepare --pending        # every PENDING_REVIEW job
dousub review prepare 9aa4322a         # or one job by ID (also works for PREPARED jobs)
```

```text
prepared 9aa4322a021f9f9a  /home/you/subs/Review/9aa4322a021f9f9a
prepared cc18d55b34ecdeca  /home/you/subs/Review/cc18d55b34ecdeca
prepare: 2 prepared, 0 failed
```

Each job gets a folder that works on any operating system (relative names, no symlinks):

```text
Review/
├── REVIEW.md                  the reviewer guide: read this first
└── 9aa4322a021f9f9a/
    ├── video.mp4              real copy of the input, verified against the job's SHA-256
    ├── request.json           identifiers the review must copy
    └── draft.json             Whisper's draft to correct and translate
```

The video keeps its original extension (`video.mov`, `video.mkv`, …). Preparing moves
PENDING_REVIEW jobs to PREPARED. Rerunning is safe: a verified copy is not copied again, and an
existing `reviewed.json` is never touched.

`--pending` only picks up PENDING_REVIEW jobs. A job that is already PREPARED (for example because
someone ran `review evidence` on it) must be prepared by ID.

Each folder holds a full copy of the video, so make sure the workspace disk has room for them.

## 2. Move `Review/` to the reviewer

Use whatever fits your setup:

- **Shared folder.** If the workspace's `Review/` is on a share the desktop can open, review it
  directly. Nothing has to be copied back.
- **Copy.** Copy the whole `Review/` folder (including `REVIEW.md`) to the desktop, for example:

  ```bash
  rsync -av ~/subs/Review/ desktop:dousub-review/
  ```

Do not copy `.dousub/`. The server keeps the job records and locks.

## 3. Review

Open the copied folder in Codex desktop and give one instruction, for example:

> Follow REVIEW.md for every job folder here. Watch and listen to each video, correct the source
> text and timing, translate naturally into the target language in request.json, and save
> reviewed.json next to request.json in the same folder. Review every clip independently. Put
> anything you cannot verify in unresolved instead of guessing.

A person follows the same guide. The essentials from [`REVIEW.md`](../assets/REVIEW.md):

- Copy `job_id`, `video_sha256`, `draft_sha256`, `source`, `target` and `duration_ms` exactly
  from `request.json`.
- Correct `source_text` and the timing against the audio and the burned-in captions; split or merge
  cues as needed. Each cue has one interval shared by both languages.
- Write `target_text` for every cue, aiming at 17 characters per second or fewer.
- Set `audio_checked`, `frames_checked` and `timing_checked` to `true` only for checks actually
  done. Put unverifiable lines in `review.unresolved`.
- Save `reviewed.json` in the job's folder. Never edit `draft.json` or `request.json`.

The exact format is in [Validation and output](validation.md) and the
[JSON contract](json-contract.md#reviewedjson-the-reviewers-result).

**Privacy.** dousub uploads nothing, but Codex (or any model-based reviewer) may upload the video
to its provider for analysis. Only review media you are allowed to share with it.

## 4. Bring the reviews back

Copy each `reviewed.json` back to the **same** `Review/<job_id>/` folder on the server. Only these
files need to travel back:

```bash
rsync -av --include='*/' --include='reviewed.json' --exclude='*' \
  desktop:dousub-review/ ~/subs/Review/
```

A review placed in the wrong job's folder is detected: its `job_id` and hashes will not match that
job and it is rejected.

## 5. Validate and publish on the server

Optionally check a review first. `validate` reads `Review/<job_id>/reviewed.json` when no review was
accepted yet, and changes nothing:

```bash
dousub validate 9aa4322a
```

Then publish everything that is ready:

```bash
dousub finalize --ready
```

`--ready` picks up every PREPARED or PENDING_REVIEW job with a `Review/<job_id>/reviewed.json`, imports it through the
same validation as `review submit`, and publishes `Output/<name>/`. A rejected review moves its job
to NEEDS_ATTENTION with the reasons; the other jobs still publish.

```text
completed  cc18d55b34ecdeca  /home/you/subs/Output/pet shop
failed     9aa4322a021f9f9a  NEEDS_ATTENTION: review rejected: cue 3 start_ms: overlaps cue 2: starts at 7100 ms, cue 2 ends at 7300 ms
           next: fix the review and run: dousub review submit 9aa4322a021f9f9a /home/you/subs/Review/9aa4322a021f9f9a/reviewed.json
finalize: 1 completed, 1 failed
```

## 6. Fixing rejected reviews

Fix `Review/<job_id>/reviewed.json` (on the server or on the desktop and copy it back again), then
either:

```bash
dousub review submit 9aa4322a     # back to PREPARED; then: dousub finalize --ready
dousub finalize 9aa4322a          # or validate and publish this job directly
```

If a review was already accepted and you want to replace it with a different file, add
`--replace` to `review submit`. A COMPLETED job never accepts a new review.

## After publication

dousub does not delete the `Review/<job_id>/` folders. Once a job is COMPLETED its folder is no
longer read (the accepted review is stored in the job directory and provenance is in
`Output/<name>/review.json`), so you can delete the video copy to free space.
