# System verification

## Recovery, authority and cumulative limits

Run `Tools/verify-system.sh` from the repository root. The `continuity`
oracle reads one scenario per line. Swift supplies the input and observes
production decisions. Lean computes the expected result. The existing random
viewer explorer has a separate event alphabet.

| Area | Property and Swift check |
| --- | --- |
| Backup | [Recovery](System/Recovery.lean) proves an atomic change from staged frames to history. A failed MAC, absent account, rollback or observed cancellation retains the checkpoint. The SQLCipher fixture cancels at final progress and reopens the database. Individual malformed non-account frames can still be skipped under the importer policy. |
| Link and sync | The model binds a transfer to one owner and checkpoint, appends accepted history once and orders subsequent durable deliveries after it. Swift varies the device, ephemeral key and archive location, then retries and replays. The tests count acknowledgments from HoldingListener and check message order after session startup with a mock primary. Server redelivery and durable receiver enqueue are assumptions. |
| Storage service | Completions compare the linked device, storage key and manifest base. The contact model projects explicit sharing, block and verification values. Swift tests pending versus clean merges and edits during upload. A pending trust decision survives until the corresponding contact bytes have been uploaded. See [Identity](../Identity/README.md) for key changes. |
| Group transitions | [Disclosure](System/Disclosure.lean) projects one ACI across an invitation, acceptance, promotion, demotion and removal. Swift applies consecutive authenticated deltas and checks the saved state again before writing. A full authenticated snapshot can skip revisions. The service supplies authorization for issuing actions. |
| Endorsements | The model requires the sent audience to match the sealed audience and be a nonempty roster subset. The cache holds the local group revision. Old entries without a revision fall back to normal sends until refreshed. Swift checks a real libsignal token against recipient sets and enforces the open interval from two hours to two days. The revision is a local condition on using the token. |
| Profile | The profile key unlocks encrypted metadata and avatars. Standalone direct key updates require a current device and key, explicit sharing, visibility and no block. The existing call-link witness remains necessary. Incoming profile and avatar results independently check current storage before applying. Regular messages carrying a profile key have separate send rules. |
| Story distribution | The planned list must still authorize the recipient at submission. My Story exclusions use current Signal connections. A reply grant requires a surviving list that permits replies. Story deletion and the exact 24-hour boundary revoke access. Existing group story and retry rules have separate checks. |
| Plaintext export | Publication compares eligible frames and media again under the database writer. A private staging directory moves to an unused sibling destination. Tests change the account, erase data, cancel from media progress and collide with an existing export. Snapshot comparison costs a second build. An unrelated change to exported data can require a retry. |
| Resource limits | [Continuity](System/Continuity.lean) proves preservation for arbitrary sequences starting within bounds. New automatic incoming attachments, stickers and previews count all outstanding jobs, including active jobs. Admission stops at 4,096 jobs or 2 GiB of estimated ciphertext. The pointer stays available for manual download. The importer counts the header and every frame against the parser's existing 2²⁶-record limit. |

The limits bound automatic backlog and work per import. Manually requested
downloads, already stored media, other queues and total lifetime traffic are
outside those bounds. Completion assumes the correct job cost is released.
The Swift tests check persisted occupancy after reopening the database.

The proofs concern model transitions. They rely on database transaction
semantics, authenticated protocol inputs, libsignal and the final transport
authorization callback. Cancellation is observed at explicit checkpoints.
Revocation cannot recall data already sent or exported. Export assumes a
trusted target directory and same-volume rename. The staging files are
plaintext and a process crash can leave the private directory behind.
The tests exercise ordinary error cleanup and cancellation.

## Receive through deletion

[Lifecycle.lean](System/Lifecycle.lean) starts at the receive verdict for one
ordinary incoming message and a document pointer. `Receive.Effects.project`
determines persistence, notification eligibility and automatic download.
The attachment lease then uses `Attachments.Handoff.complete` and the stored
reference uses `Media.permits`. Rejection and deletion are closed under every
later schedule in this model. Expiry withdraws access at equality, before sweep.

The `lifecycle` oracle produces 64 schedules and 640 intermediate observations
for the Swift harness. Each step reports the message, notification eligibility,
download job, local path and display permission. The fixture invokes dispatch
on a parsed input, starts the timer in that transaction and uses a stand-in
validated path. It closes and reopens SQLCipher twice and replays a retained
download completion. OS delivery, network transfer and decoding have their
own boundaries. The fixture uses a logical time for policy and sweep reads.

`interruptedLeaseMigration` exits a Swift child after the second row in the
lease backfill or just after commit. The parent checks the migration record,
column, history and job attempts before completing startup. It checks lease
stability after another reopen. This is a process-exit check of a real migration.
It does not simulate power loss or cover every schema version.

The first System contract connects [Media](../Media/README.md#7-view-once-and-disappearing-messages)
with [Queue](../Queue/README.md#6-account-lifecycle) for one incoming view-once message.
The durable state is an account and a message. The volatile state is a viewer operation,
identified by a fresh token. Only the model has an observation counter. It counts entries
into the visible state, not rendered frames or video loops.

**The Swift app enforces the presentation contract with two checks.** The storage
writer issues a single-use grant. The main actor accepts it only for the current
opening task. Lean proves the specification. The [Swift comparisons](#evidence-and-limits)
test how the implementation follows it.

## Contract

- A request may start when the linked account owns a live, unopened message with a
  current attachment reference. Each request gets a fresh token.
- A successful decode only makes the request ready. The writer must still find
  the message eligible and atomically change it to consumed. A crash before commit
  leaves the original state. A crash after commit leaves the consumed state and no grant.
- Presentation requires the matching unspent grant, a linked account and an unexpired
  deadline at handoff. Closing, restarting or replacing the session retires earlier work.
  Clearing an already visible viewer drops the in-memory reference. The model does not
  set a time limit on an already visible item.
- The model chooses privacy over retrying an already committed open. A crash after
  erasure can result in zero presentations.

## Swift handoff

[`Messenger.openViewOnce`](../../Packages/SignalCore/Sources/SignalCore/Messaging/Messenger+Modifiers.swift)
accepts a timeline snapshot and returns an optional grant. In one database write it
checks the active account, incoming row, deadline, attachment location, local path,
key and download source, then erases the content. The ID-only API reports whether
it consumed the row. Only a successful writer proceeds to the linked-device sync and
optional viewed receipt. Failure after commit can leave a consumed message undisplayed.

[`SignalSession`](../../App/SignalSafe/Sources/SignalSafe/ViewOnce.swift) holds a
unique operation ID across decode and the asynchronous open. It unloads a prepared
player on rejection. Closing the viewer, replacing the session, shutting down or
deleting account data cancels the pending task and retires its ID. A late task
cannot clear a replacement's handle. The final synchronous read redeems the grant
once, with the original Messenger, account and consumed row still current and
unexpired. There is no await between redemption and installation on the main actor.

The viewer observes the surviving message row rather than the erased attachment.
Deleting the message dismisses the viewer when the database observation arrives.
The old viewer's callbacks check the viewer ID before closing anything.

## Results to review

[Model.lean](System/Model.lean) describes the transitions. [Proofs.lean](System/Proofs.lean)
proves `at_most_one` by induction on arbitrary schedules, `grant_origin` and
`presentation_origin` for the two distinct authorization boundaries, and
`retired_run` with `retired_ignored` for late callbacks. `write_atomic`,
`crash_boundaries` and `crash_after_no_retry` specify the allowable recovery outcomes.
`no_access_after_commit` reuses Media's proof that the stored file permission stays revoked.
`progress` proves that a valid sequence of successful steps presents the message.
It assumes these steps run. There is no universal scheduler fairness claim.

[Examples.lean](System/Examples.lean) includes positive, rollback, sync, expiry,
session change and crash examples evaluated by the kernel. The fixed-seed explorer
checks 40,000 schedules of 50 events and requires a successful presentation to occur.

## Running and reviewing a trace

Run `Tools/verify-system.sh` from the repository root. From this directory after building:

```sh
printf '%s\n' 'begin decode.1 commit.1 show.1 close' 'begin decode.1 after.1 restart' | .lake/build/bin/oracle inspect
```

The sample starts linked at 1,000 ms and expires at 3,000 ms. Events include `begin`,
`decode.N`, `fail.N`, `rollback.N`, `before.N`, `after.N`, `commit.N`, `show.N`, `close`,
`restart`, `unlink`, `relink.ACI`, `sync`, `delete` and `advance.MS`. N is an operation
number. The `inspect` output gives the row phase, three bits for credentials, reference
and permission, then the viewer stage, token and cumulative presentation count.
`replay` returns the storage projection alone. `viewer` gives the final visibility
bit and cumulative presentation count used by the app test.

## Evidence and limits

`SystemStoreConformanceTests` compares eight schedules to committed Swift data and
reopens a temporary SQLCipher database to inspect the results. A separate Swift Testing
child exits inside the erasure transaction or just after commit without closing the pool.
The parent reopens twice and compares the message body, erased and viewed flags,
attachment reference, account and permission. These are process exits, not power-loss
simulations. Both recovery paths now use the production claim operation.

The grant tests exercise eight concurrent public calls through a local mock server,
one-time redemption, expiry, changed file and key, loss of the view-once flag,
deletion and account changes.
`SystemViewerTests.viewerHandoff` compares eleven schedules with controlled decode
and writer completions. It covers duplicate taps, stale callbacks, unsuccessful
transactions, expiry, linked-device opens, unlink, shutdown and replacement work.
`committedGrantToViewer` passes a real database grant through the presentation
coordinator using a synthetic decoded image and then deletes the message.
`refusedVideoIsUnloaded` checks that rejection and cancellation each close a
prepared video source exactly once without starting playback.

The contract assumes transaction isolation, an accurate binding between the decoded file
and the stored message, a nondecreasing logical clock and fresh tokens. Swift uses
UUIDs for these tokens. A database read is the authorization point. Delivery of the
removal observation can lag the commit. The tests do not automate the whole lightbox
on a real device or establish OS pixel erasure, physical file disposal, receipt
delivery or simultaneous presentation limits across independent devices.

## Clock and other handoffs

[Boundaries.lean](System/Boundaries.lean) adds separate statements alongside the
viewer transition system. `time_advance` and `time_no_revival` bound a saturating
clock sample. `reboot_expired` shows that Media's deadline stays due after a
checkpoint even when the new wall time is earlier. The Swift clock advances by
continuous elapsed milliseconds including sleep. A later wall reading can move
it forward. The encrypted store retains the greatest observed expired message
deadline across unlink and restart. A denied export commits this checkpoint.
The observation and the checkpoint are separate operations. A crash before
the checkpoint can lose the observation. The clock cannot infer time while
powered off if the wall clock rolls back, and a forward clock jump can make an
expiry permanent. The checkpoint concerns message deadlines. Story age and
other time-based policies use their own clocks.

`clockAgainstLean` compares 1,000 boundary triples with the `clock` oracle.
`sleepRollbackAndRestart` supplies continuous instants and wall samples, checks
expiry at equality, then reopens SQLCipher and tests unlink. No system time changes.

`notice_authority` and `stale_notice` model a live notification and an abstract
policy decision. Swift holds a destination in memory under a fresh request ID.
It recomputes the account, message and settings snapshot before submission,
after asynchronous submission, before foreground presentation and on click.
Replacement or cancellation removes pending and delivered requests by ID.
Clicks after a process restart have no live destination. The OS can still
show a notification between submission and withdrawal.

`drained_all` composes Queue's drain predicate across workers. `stalled_blocks`
requires the last return before handoff. The app can stop waiting on quit.
Unlink signals presentation retirement before waiting for concurrent drains.
The held-handler test checks that sibling workers stop and final cleanup waits.
There is no general termination guarantee for an external handler.

`cleanup_pending` gives the retry decision for an unreferenced file.
The Swift attachment tests check actual file names, including temporary,
thumbnail and screenshot paths, cancellation before publication, shared
references and a simulated removal failure followed by a database reopen.
