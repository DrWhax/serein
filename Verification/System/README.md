# System verification

The first System contract connects [Media](../Media/README.md#7-view-once-and-disappearing-messages)
with [Queue](../Queue/README.md#6-account-lifecycle) for one incoming view-once message.
The durable state is an account and a message. The volatile state is a viewer operation,
identified by a fresh token. Only the model has an observation counter. It counts entries
into the visible state, not rendered frames or video loops.

**The presentation policy is a specification.** The current Swift tests cover the storage
projection and dismissal of a seeded viewer. They do not prove that the production
open path implements the grant and token checks. See `System.viewer-grant` and
`System.session-retirement` in [the assumptions inventory](../assumptions.json).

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
`replay` returns the storage projection alone.

## Evidence and limits

`SystemStoreConformanceTests` compares eight schedules to committed Swift data and
reopens a temporary SQLCipher database to inspect the results. A separate Swift Testing
child exits inside the erasure transaction or just after commit without closing the pool.
The parent reopens twice and compares the message body, erased and viewed flags,
attachment reference, account and permission. These are process exits, not power-loss
simulations. `SystemViewerTests` checks that closing a seeded image viewer twice leaves
the session without a viewer.

The contract assumes transaction isolation, an accurate binding between the decoded file
and the stored message, a nondecreasing logical clock and fresh tokens. The test driver
does not send network messages or exercise the production async opening sequence.
It does not establish OS pixel erasure, physical file disposal, receipt delivery or
simultaneous presentation limits across independent devices.
