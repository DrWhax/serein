# Verification

Lean 4 models of security-relevant parts of Serein, machine-checked proofs about them, and Swift
tests that compare production with each model. **The app is not formally verified**: proofs are about the models, and that
production behaves like them is tested, not proved. Each slice's README says exactly what is
proved, what is only tested, and what is assumed.

| Slice | What it covers | Run |
|---|---|---|
| [System](System/README.md) | [Generated Swift and interleavings](System/README.md#interleavings-and-generated-swift), timer order, restore, storage conflicts, authorization, erasure, export recovery, persistent limits and viewer lifecycle | `Tools/verify-system.sh` |
| [CallCapture](CallCapture/README.md) | Call and capture lifecycle: call events, camera, screen sharing, under any main-actor schedule | `Tools/verify-calls.sh` |
| [Identity](Identity/README.md) | Identity-key approval, verification and syncs, including [reviews held across account changes](Identity/README.md#7-retained-safety-number-reviews) | `Tools/verify-identity.sh` |
| [Send](Send/README.md) | [Held sends and retries](Send/README.md#8-held-encrypted-sends-and-retries), [group fan-out and rotation](Send/README.md#9-group-fan-out-and-rotation), and authorization at the final transport read | `Tools/verify-send.sh` |
| [Media](Media/README.md) | Media authorization and revocation, viewer updates, export checks, [view-once and disappearing messages](Media/README.md#7-view-once-and-disappearing-messages) | `Tools/verify-media.sh` |
| [Queue](Queue/README.md) | Worker ownership, shutdown, [unlink and relink](Queue/README.md#6-account-lifecycle), and where jobs in the next session came from | `Tools/verify-queue.sh` |
| [Group](Group/README.md) | Group authorization and sender-key rotation: when a membership change takes effect, who gets content and our key, rotation after removals | `Tools/verify-group.sh` |
| [Receive](Receive/README.md) | Permissions across refresh and restart, [committed message effects](Receive/README.md#7-committed-message-effects) and [notification preview privacy](Receive/README.md#8-notification-preview-privacy) | `Tools/verify-receive.sh` |
| [Modifiers](Modifiers/README.md) | Edits, deletes and replay: the right author, message and conversation, newest revision shown, no resurrection, modifiers before their target, a fair waiting list | `Tools/verify-modifiers.sh` |
| [Resend](Resend/README.md) | Retry and resend: the send log as a boundary, only what that device was delivered goes back, a day, story lists, the retry limit | `Tools/verify-resend.sh` |
| [Attachments](Attachments/README.md) | Attachment authentication, bounded transfers and [download publication across unlink and relink](Attachments/README.md#7-downloads-across-unlink-and-relink) | `Tools/verify-attachments.sh` |
| [Codecs](Codecs/README.md) | Codec components: byte cursor reads stay in their region, regions consumed exactly, allocation within static budgets, box boundaries and the box budget, the bit reader; the TIFF decoder's layout: values and strips in the input, exactly width × height pixels, the limits | `Tools/verify-codecs.sh` |
| [Broker](Broker/README.md) | The app and its sandboxed helpers: a reply completes only its own outstanding request, once; cancellation, crashes, late and duplicate replies; no helper session left behind (a video, a recording, a microphone recording); quarantine strikes; what one helper's answer may ask of another | `Tools/verify-broker.sh` |
| [CallBoundary](CallBoundary/README.md) | Calling-service events, endpoint generations, [SFU admission](CallBoundary/README.md#6-sfu-admission-and-call-link-endorsements), [roster checks](CallBoundary/README.md#7-independent-roster-confirmation), [peer evidence, key rotation and privacy](CallBoundary/README.md#8-peer-corroboration-media-keys-and-consent) | `Tools/verify-callboundary.sh` |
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

Receive and Modifiers both allow permissions to change between steps. Send combines
individual and group authorization with the Identity, Group and Resend models. The
[outgoing identity-store contract](Send/Send/LibsignalContract.lean) is the first
interface checked here on a libsignal upgrade. Queue, Identity and Attachments cover
successful unlink and relink for persisted jobs, retained safety-number reviews and leased
downloads. [The upgrade workflow](../.github/workflows/libsignal-contracts.yml)
rebuilds the pinned FFI on trusted pushes to main that change the gitlink, patches
or contract inputs. Run `sh Tools/check-libsignal-upgrade.sh` locally after preparing
the FFI, Desktop checkout and mock server. The vendor binary is outside these proofs.

Receive now connects notification eligibility to visible title and body selection.
The privacy proofs cover hidden previews and the abstract queue. The app tests compare
the formatter with Lean across all bundled locales. Swift revalidates the policy
before posting and routing a click. System models the single live token. Actual
OS delivery and the timing of withdrawal are outside these checks.

Media connects view-once storage and disappearing-message timers to permission
checks. [System](System/README.md) composes those rules with session replacement,
transaction recovery and the viewer contract for one stored message. Swift uses a
single-use presentation grant and a separate token for the current opening task.
The tests cover the database commit, public API, presentation coordinator and dismissal.

## Assumptions and release evidence

[assumptions.json](assumptions.json) is a starting inventory of cross-component
obligations across all models. It is intentionally selective. The individual READMEs
remain the detailed list of limitations. Each entry has a stable ID, model, component
owner, claim, enforcement description and the stem of a supporting Swift test file,
or `null` when none is linked. A test reference is not proof of the assumption.
Each entry also records a disposition and references to audited statements.
For an assumption, the residual text explains what the checks still rely on.
Proof entries are statements about the specified model. Comparison entries
hold for the enumerated cases only. The inventory checker rejects unknown
proof names, a comparison without a test, and a missing residual condition.

`Tools/release-qa.py report` separates checked obligations from assumptions in
schema 2 and lists assumptions without a linked test separately,
alongside the checked-in audit statements and any current clean-tree records.
Read the [release notes in QA.md](../QA.md#reading-the-evidence) before using the report
to assess a build. The [arm64 comparisons](Codecs/README.md#animation-capacity)
check two optimized object functions. The report lists them under `object_checks`.
No record establishes verification of the full executable.

## Tests at external boundaries

Each assumption has a supporting Swift suite. The six comparisons below
exercise the point where the application hands off data or relies on an
external result. Their proofs are conditional on the stated model inputs.
The slice scripts and QA evidence checks require these named tests to pass.

| Model | Swift tests | Scope and limit |
| --- | --- | --- |
| [Queue](Queue/Queue/Drain.lean) | `cooperativeDrain` | Two shutdown callers wait for one handler. Outcomes determine whether the job stays. No fairness or eventual handler response is assumed by the safety proof. |
| [Receive](Receive/Receive/Submission.lean) | `notificationRequestRoundTrip` | The actual macOS request preserves the redacted text, routing token, thread and sound through secure coding. It is never delivered to a real screen in this test. |
| [Resend](Resend/Resend/Acceptance.lean) | `acceptedDeviceLedger`, `mockDeliveryLog` | Check committed, rolled-back, excluded, acknowledged and expired entries. One local peer confirms receipt. A service response alone cannot prove remote delivery. |
| [CallBoundary](CallBoundary/CallBoundary/Confirmation.lean) | `joinedDeviceConfirmation` | Compare joined and pending device sets including departures, partial device sets and era changes. Two matching reports can still be stale. |
| [Crypto](Crypto/Crypto/Envelope.lean) | `primitiveEnvelopeContract` | Check framing, successful opening and error classification for the AES-GCM adapter. The underlying primitive remains an external contract. |
| [System](System/System/ResultABI.lean) | `linkedResultEncoding` | Compare the six Swift request tags and packed responses and 32 identity outcomes with the typed ARM64 evaluator. Compiler, extraction and ABI assumptions remain in the signed-image checks. |

## Production boundaries

[System.Production](System/System/Production.lean) covers profile transport,
group modification retries, nested response transactions, backup finalization,
post-upload file cleanup and Keychain generations. Run `Tools/verify-system.sh`
on macOS with the pinned Desktop checkout for the full comparison. The
ad-hoc signed QA app uses a new service UUID on each run. It checks
isolation, deletion, replacement and reopening an encrypted test database.
Its output contains only Boolean observations.

The Desktop fixture executes the pinned `modifyGroupV2` retry loop with
synthetic PATCH outcomes. Swift and Lean replay 3,125 schedules. The
comparison stops before a successful change is applied. The tests also
check revision selection, credential cache scope and the inclusive 60-second
deadline. Successful delivery remains a separate integration test.

[CallBoundary.Poll](CallBoundary/CallBoundary/Poll.lean) covers the waiting
requests on one endpoint. The Swift test exercises the real timeout,
overlapping rooms, cancellation and the outstanding request limit.
[Origin](CallBoundary/CallBoundary/Origin.lean) binds one-shot HTTP replies to
an endpoint pump, generation and request number. High-bit room IDs are never
recycled within a single endpoint. At exhaustion, new polls fail until the
endpoint is replaced. Room result delivery also checks the current room
version and poll number. This assumes distinct actor versions and correct
generation checks at the XPC command boundary.

The signed-image check follows the message-request adapter into the compiled
policy and back for all six request tags. SQLCipher tests separately compare
384 durable projections across outer transactions and inner savepoints.
The machine-code proof ends before database calls.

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
