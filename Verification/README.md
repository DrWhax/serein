# Verification

Lean 4 models of security-relevant parts of Serein, machine-checked proofs about them, and Swift
tests that compare production with each model. **The app is not formally verified**: proofs are about the models, and that
production behaves like them is tested, not proved. Each slice's README says exactly what is
proved, what is only tested, and what is assumed.

| Slice | What it covers | Run |
|---|---|---|
| [CallCapture](CallCapture/README.md) | Call and capture lifecycle: call events, camera, screen sharing, under any main-actor schedule | `Tools/verify-calls.sh` |
| [Identity](Identity/README.md) | Identity-key approval, verification and syncs, including [reviews held across account changes](Identity/README.md#7-retained-safety-number-reviews) | `Tools/verify-identity.sh` |
| [Send](Send/README.md) | Send authorization, including [held encrypted sends and retries](Send/README.md#8-held-encrypted-sends-and-retries) across identity, membership, block, message and log changes | `Tools/verify-send.sh` |
| [Media](Media/README.md) | Media revocation: message–attachment authorization, viewers closing, re-checks after decoding and the save panel | `Tools/verify-media.sh` |
| [Queue](Queue/README.md) | Worker ownership, shutdown, [unlink and relink](Queue/README.md#6-account-lifecycle), and where jobs in the next session came from | `Tools/verify-queue.sh` |
| [Group](Group/README.md) | Group authorization and sender-key rotation: when a membership change takes effect, who gets content and our key, rotation after removals | `Tools/verify-group.sh` |
| [Receive](Receive/README.md) | Incoming messages while permissions change: who gets in, judged when processed and not when received; blocks, membership, administrators, stories and message requests changing while a message is cached, waits for its group or survives a restart; each ends once | `Tools/verify-receive.sh` |
| [Modifiers](Modifiers/README.md) | Edits, deletes and replay: the right author, message and conversation, newest revision shown, no resurrection, modifiers before their target, a fair waiting list | `Tools/verify-modifiers.sh` |
| [Resend](Resend/README.md) | Retry and resend: the send log as a boundary, only what that device was delivered goes back, a day, story lists, the retry limit | `Tools/verify-resend.sh` |
| [Attachments](Attachments/README.md) | Attachment authentication: only the named upload's verified plaintext reaches decoding or export, nothing partially validated is published, bounded transfers | `Tools/verify-attachments.sh` |
| [Codecs](Codecs/README.md) | Codec components: byte cursor reads stay in their region, regions consumed exactly, allocation within static budgets, box boundaries and the box budget, the bit reader; the TIFF decoder's layout: values and strips in the input, exactly width × height pixels, the limits | `Tools/verify-codecs.sh` |
| [Broker](Broker/README.md) | The app and its sandboxed helpers: a reply completes only its own outstanding request, once; cancellation, crashes, late and duplicate replies; no helper session left behind (a video, a recording, a microphone recording); quarantine strikes; what one helper's answer may ask of another | `Tools/verify-broker.sh` |
| [CallBoundary](CallBoundary/README.md) | The calling service (ringrtc, in its own sandbox) as the adversary: what it can make the app send (signalling, incoming calls, call and group messages, rings), and the endpoint's generations: commands of lost calls refused, losses reported once, everything made before a loss ended | `Tools/verify-callboundary.sh` |
| [Crypto](Crypto/README.md) | Crypto formats: transport padding; separation of every key SignalCore derives; profile padding; what an accepted storage manifest or record, profile field, sticker, provisioning envelope or device name can have been; no padding oracles | `Tools/verify-crypto.sh` |

Every script: rejects escape hatches (`sorry`, `axiom`, …); builds (the kernel checks every proof);
diffs an audit of the property definitions, every definition the theorems depend on (hashed), the
statements and their axioms (only `propext`, `Classical.choice`, `Quot.sound`) against
`audit-expected.txt`; diffs the random explorer's verdicts; runs the Swift tests.
`SKIP_SWIFT=1` skips those;
`UPDATE_EXPECTED=1` rewrites the expected files (review the diff). Lean 4.35.0, core only.

`python3 Tools/test-verification-runners.py` tests the runner failure paths with stub oracles:
malformed regression input and explorer failures before or after valid-looking output must fail
the verification command. Oracle exit status is checked before output is filtered.

## Verification roadmap

Receive and Modifiers both allow permissions to change between steps. Send now composes
the authorization checks for one encrypted peer with Identity, Group and Resend. The
[outgoing identity-store contract](Send/Send/LibsignalContract.lean) is the first
interface checked here on a libsignal upgrade. Queue and Identity now cover successful
unlink and relink for persisted jobs and retained safety-number reviews. The vendor
binary is outside these proofs.

Next steps, in suggested order:

1. Extend the account lifecycle model to other work outside the queue, starting with
   active downloads. Specify which completed artifacts can still be published when
   the owning session changes.
2. Connect group fan-out and key rotation to the combined submission check. Keep group
   updates separate from ordinary content, since their permitted audiences differ.
3. Relate receive decisions to their observable effects in the database, notifications
   and media work. Specify which bookkeeping may remain after a refusal.
4. Prove that changing private message text leaves a hidden-preview notification unchanged.
   Exercise the same policy with the app's notification-content tests.

## Missing and stale models

[coverage.txt](coverage.txt) lists every source file of SignalCore, the message parser, the media
services and the calling boundary with the models that cover it, the tests that use it if none does,
or the reason there is neither. `Tools/release-qa.py models` checks the list and the slices. It
fails for a new file nobody has placed, a listed file that is gone, a slice without its
script, audit, explorer verdicts or Swift suite, and a Lean file that nothing
imports. It is the first step of `Tools/qa.sh`, and part of the release gate (QA.md §7).

That a file is "covered" means a model describes some of what it does; the slice's README says
what. The list keeps the gaps visible. It does not close them.

## Models that do nothing

A safety property alone may accept a system that never produces output. The `Nonvacuity.lean` files of
Media, Attachments, Identity, Send, Group, Queue, Receive and Resend assert that things happen in
finite runs, independently of the preservation proofs. `lake build` checks them with the rest. They are
examples, not liveness proofs.

## Message-parser boundary audit — 2026-11-14

The keyless child is a containment boundary, not a reason to trust its output. This audit added:

- Canonical reply enforcement: each singular field occurs once and conflicting oneof nodes
  are rejected. Repeated message merges could otherwise repeatedly copy growing values in the
  main app, outside the child process's time budget. Duplicate fields in original protobuf bytes
  still use normal protobuf semantics in the child, which emits a canonical tree.
- Per-tree and aggregate reply node/byte limits, including enforcement during wire decoding.
  Splitting an oversized response across many small trees cannot multiply the budget.
- Archive record-size/count bounds and slice-aware framing without copying the whole archive.
  The concurrent streaming-backup implementation carries these bounds into its record reader;
  empty frames are skipped but still counted. Streaming work is tested separately by its owner.
- Generation ownership for spare-child creation, so a refill racing `ParserChildPool.drain()`
  cannot install a child after shutdown. The race reproduced in the existing pool test and now
  has a deterministic held-spawn regression.
- Host-side timestamp validation before envelope caching and content dispatch, including nested
  modifiers, quotes, receipts and sync messages. A receipt containing `UInt64.max` reproduced a
  main-process integer-conversion trap before the fix. Timestamps are bounded at half of
  `Int64.max` to leave arithmetic headroom; random call/CDN IDs and monetary quantities retain
  their unsigned wire range. Native decryption-error timestamps are checked as well.

`ParserSecurityTests` and `ParserSemanticSecurityTests` exercise these boundaries. The source
policy gate `python3 Tools/check-parser-numbers.py` classifies all 42 unsigned 64-bit fields of
SignalService: 30 bounded timestamp fields and 12 unsigned identifiers/quantities. It runs from
`Tools/lint-codecs.sh` so a schema update cannot silently add an unreviewed field.

These are parser and implementation regressions, not new Lean refinement proofs. The codec
findings and remaining fuzzing priorities are documented in `Packages/SignalCodecs/README.md`.
