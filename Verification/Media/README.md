# Media revocation: a Lean model, proofs, and conformance with production Swift

The fourth verification slice: what lets the app display, play or export an attachment's
decrypted data. It contains:

- a Lean 4 model of `MediaAvailability.permits(path:messageId:)` and `fetch` (SignalCore), of the
  session's `applyMediaAvailability` (the lightbox, the inline video, the playing voice note, the
  decoded-pixel cache), and of a session in which messages are deleted, erased and expire while
  viewers are open, decodes are in flight, and the save panel is up;
- machine-checked proofs of the properties below;
- Swift tests that compare production's decisions (on a real database) and its viewers (on a
  real `SignalSession`) with the model, and a test of the export's re-check.

**The app is not formally verified.** The proofs are about the model.

```
Tools/verify-media.sh                 # everything
SKIP_SWIFT=1 Tools/verify-media.sh    # the Lean side only
```

## 1. What authorizes media

A **message–attachment relation** (`message_attachments`: message, file / thumbnail / screenshot
path) whose message exists, is not erased (deleted for everyone), and has not expired. A file path
alone authorizes nothing: two messages may reference one file (a forward), and deleting one of them
must not let its viewer go on because the other still references the file.

## 2. What is proved

| Theorem | Statement |
|---|---|
| `permits_other_ref` | **Authorization belongs to the relation, not the file**: another message referencing the same file changes nothing about whether this message may show it. |
| `deleted_permits_nothing`, `erased_permits_nothing`, `expired_permits_nothing` | A deleted, erased or expired message permits nothing, whatever else references the file. |
| `handedOutPermitted_holds` | Everything handed out in a step (an export after the save panel returns, a video or voice note started) is permitted by its own message at that step: **expiry or deletion while the save panel is open refuses the export.** |
| `decodePermitted_holds` | **Expiry during decoding**: a finished decode enters the cache only if its message still permits the file when it finishes. |
| `Playback.completion_authorized` | A delayed playback completion must still belong to the current session generation and its own live message/file relation. |
| `updateRevokes_holds` | After an availability update, the open lightbox's message is live and references every file it shows; the inline video and the voice note are their messages' own live references; every cached file is still referenced by some live message. |

**What the proofs are worth.** `permits_other_ref` and the three `_permits_nothing` theorems are
about the decision production's `permits` and `fetch` are compared with; `updateRevokes_holds` is
about `apply`, which production's `applyMediaAvailability` is compared with. The other two follow
from the model's actions re-checking at their moment. `Media/Playback.lean` separately models
pending requests, stops, session replacement and delayed completions. Engine regressions hold
rewinds and audio loads across cancellation; full XPC/UI playback is still not a refinement proof.

**Latency, stated precisely.** An open viewer is closed at the next availability update: the
database observation (deletions, erasures) or the expiry timer (scheduled for the next
`expiresAt`). Between a revocation and that update, a viewer already open stays open; actions re-check before accepting new results. A synchronous database authorization read is a
snapshot: rendering and a concurrent database commit are not one transaction. Expiry is judged
at the check's timestamp. Export uses the writer transaction, so revocation cannot commit between
its authorization and synchronous file write.

## 3. Production changes made for this slice

**M1: the lightbox's large decode is checked against its own message when it finishes.** It was
checked by file only (`mediaIsAvailable(path:)`): a lightbox whose message expired during the
decode, with another message referencing the same file, would have shown the result until the
expiry update closed it. Timeline decodes stay checked by file: their cache is shared by file, and
a bubble is only drawn for a live message.

**M2: the export after the save panel is one SignalCore function** (`MediaAvailability.export`):
the message's own reference is checked and the plaintext written in one database writer transaction. A WAL read alone would
not prevent a revocation from committing while the file is written. It was the
same check inline in the app; now the test can call exactly what the app calls.
Every save goes through it (2026-11-15): the Lightbox's, the timeline's (one attachment or all of
a message's, `saveAttachments`) and a story's. The timeline and story saves had written the file
straight from the attachment store after the panel, without the re-check. A story's save
(`MediaAvailability.exportStory`) also requires the story to be within its 24 hours and not deleted
for everyone, as the story feed shows it (expired stories are only deleted by a periodic sweep).

**M3: cancelled playback cannot resume after its await.** Video play rechecks both source and
playback generations after rewind/audio awaits; stopping invalidates pending playback even if
`isPlaying` has not become true. Audio pause invalidates pending loads. Voice-note requests retain
engine ownership, session generation and the message relation through loading and seeking;
queued resume actions recheck their reference when they actually run.

## 4. What is only tested against Swift

- `MediaAvailabilityConformanceTests.randomStates` (SignalCore): 3,000 random states of a real
  database — four messages (live, erased, expiring at a random time, deleted), attachment rows
  sharing three files freely, a random `now` — comparing `permits` for every message × file,
  `permits` without a message, and `fetch` (whose message ids and paths must equal those of its
  references) with the oracle.
- `exportRechecksTheMessage`: the export succeeds while the message is live, is refused once it is
  erased, and once the other message referencing the same file expires.
- `StoryExportTests.exportRechecksTheStory`: a story's export succeeds within its 24 hours and is
  refused at the 24th hour (before the sweep) and once it is deleted for everyone. Not compared with
  the model: the story window is a check on top of `permits`.
- `MediaApplyConformanceTests.randomViewers` (app): 3,000 random viewer states (a lightbox with one
  or two attachments, or none downloaded; an inline video; a voice note; cached files) and random
  availabilities through `applyMediaAvailability`, against the oracle.

- `PlaybackCancellationTests` (SignalUI): pause, unload and replacement during an awaited video
  rewind cannot restart playback; pausing a suspended audio load cannot install its late source.

## 5. Assumptions and limitations

- The session model's actions (open, play, decode, save) are modelled from the code; the rigs test
  the decision functions and `applyMediaAvailability`, not the asynchronous UI flows (decodes,
  `NSSavePanel`).
- The lightbox's open check covers the shown item (as production); its other attachments belong to
  the same message.
- The database computes expiry in milliseconds as `expirationStartTimestamp + 1000 * expireTimer`.
  The original availability comparison sets those columns. Section 7 also tests starting timers.

## 6. Files

`Media/Playback.lean` (await boundaries), `Media/Nonvacuity.lean` (positive behavior),
`Media/Model.lean` (the model), `Media/Props.lean`, `Media/Proofs.lean`, `Media/Trace.lean`,
`Main.lean` (the `oracle` modes include `db`, `apply`, `lifetime`, `outgoing` and `explore`), `Audit.lean`, `audit-expected.txt`,
`explore-expected.txt`.

## 7. View-once and disappearing messages

[Lifetime.lean](Media/Lifetime.lean) follows one incoming message from insertion through
timer starts, local and linked-device opens, cleanup, deletion and restart. A second live
message can share the same file. The model projects both references into `Media.Db` to
reuse the permission and viewer rules.

### Storage guarantees

| Theorem | Guarantee |
|---|---|
| `first_read`, `disabled`, `timer_fixed`, `no_extension` | A positive timer starts at the first read. Later reads cannot extend it. A disabled timer creates no deadline. |
| `available_iff`, `deadline_revokes` | The message can authorize its attachment while it has a reference and the deadline has not arrived. At the exact deadline permission ends even before cleanup. |
| `sweep_iff`, `sweep_idempotent` | Cleanup removes a present row exactly when due. Repeating the sweep has the same result. |
| `wins_iff`, `open_erases`, `first_open_wins`, `at_most_once` | The first open transaction on an unopened view-once row erases it. Across any schedule of local and sync opens at most one transaction reports a new erasure. |
| `revoked_forever`, `delayed_export_refused` | Further lifecycle events cannot restore a revoked reference. An ordinary export returning from its save panel cannot use that reference. |
| `sharing` | Another live message can retain its own access to the shared file without restoring the first message's permission. |

[LifetimeCases.lean](Media/LifetimeCases.lean) checks exact deadline examples in the
kernel. `MediaLifetimeConformanceTests` compares the real database after every event in
192 schedules. Twelve event sequences run with timers of 0, 1, 2 and 60 seconds,
ordinary and view-once rows, and private or shared references. A restart closes and
reopens the encrypted database. Each observation includes row state, start and expiry,
erasure success, attachment presence and the three permission queries. The test also
compares fetched availability and checks the viewed and seen flags on erased rows.
In 16 additional trials, four local and four sync writers compete for one row.

The local comparison calls `MessageModifiers.eraseViewOnce` after looking up the current
target inside the writer. The sync path uses `MessageModifiers.apply`. The timer event
invokes `ConversationState.startTimers` directly. A successful erasure means that a
transaction removed the stored content. It does not count how many times decoded pixels
were displayed. The view-once lightbox holds an in-memory copy, and its presentation and
closing are outside the storage proof. An expired row may remain until the next sweep.

### Sender copy and transcript

[ViewOnceSend.lean](Media/ViewOnceSend.lean) models the outgoing draft fields, the
attachment list in the sent transcript, and cleanup of a stored sender copy.

- `eligible_iff` and `draft_private` require one image or video, no quote, and removal
  of the caption, body ranges and link preview. `ordinary_unchanged` preserves normal drafts.
- `sent_projection` specifies that the view-once transcript carries no attachment pointers.
  The existing mock-server test checks a direct send and the linked-device transcript.
- `erase_iff` and `retry_keeps_copy` preserve an unerased sender copy while any recorded
  recipient is pending or failed. `no_restore` proves that subsequent cleanup decisions
  cannot restore erased contents. The recipient list is the set of recorded statuses.
  The model assumes the caller supplied that set correctly.

`ViewOnceSenderConformanceTests` compares 52 draft combinations and 1,036 sender states.
The latter cover all lists of zero through three recorded statuses from the six supported
values, with both view-once settings and both initial erasure states.

### Running the checks

Run `Tools/verify-media.sh` for Lean, the database comparisons, the mock-server tests,
file cleanup, composer and viewer checks. After building, examples from `Verification/Media` are

```sh
printf '%s\n' 'once 2 1 | read +1999 read +1 sweep' 'once 0 0 | sync restart local' | .lake/build/bin/oracle lifetime
printf '%s\n' 'draft 1 0 image' 'erase 1 0 Sent Failed' | .lake/build/bin/oracle outgoing
```

The proofs assume serialized database writes with fresh target lookup, a fixed timer
duration, nondecreasing modeled time and representable dates below the database's
no-expiry sentinel. They do not model message reinsertion, syncs arriving before a
target, operating-system file disposal, or delivery of the queued receipts. On-disk
deletion and preservation of files with other references are checked separately by
`DisappearingMessageDeletionTests`.
