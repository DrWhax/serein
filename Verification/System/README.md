# System verification

## Session ownership and asynchronous work

[SessionChecks.lean](System/SessionChecks.lean) and
[SessionChecksTests.swift](../../Packages/SignalCore/Tests/SignalCoreTests/SessionChecksTests.swift)
compare the following decisions with the System oracle's `sessions` mode.

* The caller generates an opaque source-session ID and a fresh request ID
  for each parser attempt. The bounded tree reply echoes both IDs and the
  parse kind. The caller checks them before accepting a result and discards
  mismatched sessions. These are correlation checks. A helper that knows the
  IDs could still produce incorrect content. Service authentication relies
  on the macOS signing and XPC requirements. Tests include cancellation,
  wrong IDs and kind, late channel loss, and the first terminal result.
* The device registration combines the ACI, device ID, registration ID and
  public identity. It remains stable during password rotation. The tests
  reopen the database between steps in 36 rotation histories, interrupt
  relinking on either side of commit, and try to finish the old job against
  an identical row under a replacement registration.
* A completed upload may publish only into its original, live message
  occurrence and attachment slot. Ordinary direct and group DataMessages
  retain an upload grant. The submission read compares ordered attachment
  pointers and embedded media, rejects recipients outside the planned set
  and applies the existing current-membership and identity checks. The
  tests compare 512 publication combinations, 256 direct submissions and
  a group preview before and after membership changes. Publishing the CDN
  pointer and delivering a message are distinct operations. The checks
  cannot recall bytes already uploaded. The next section covers queued
  retries, stories and edits.
* Group-link joins recheck membership after preview and on each action
  build. A pending administrator request avoids a duplicate submission.
  The 32 local cases model an obsolete password as rejected by the service.
  The mock service tests separately cover open and approval-required links.
  The server remains responsible for checking the current password.
* The [Desktop scheduler comparison](../../Tools/upstream-profiles.mjs)
  evaluates 960 observations in five time zones. It includes both sides
  of daylight-saving changes, exact endpoints, overnight schedules, clock
  rollback and jumps past scheduled transitions. Lean uses the supplied
  midnight and weekday anchors. Swift computes them independently and
  also compares the next event times with Desktop. Clock delivery while
  the OS sleeps and the time-zone database are external assumptions.
* [ExtractCollections.swift](../../Tools/ExtractCollections.swift) translates
  the stored Boolean and membership fields of a notification profile, the
  early returns in `shouldNotify` and the guarded loop in
  `ResourceAccounting.fits`. The kernel checks the result against a
  nonnegative sum for lists of arbitrary length. Swift compares 512 inputs.
  Conversation IDs are equality tokens and set membership is represented
  by list membership. The extractor rejects unsupported syntax and checks
  the exact method signatures.

## Outgoing attachments and delivery

[Delivery.lean](System/Delivery.lean) composes the session plan, membership
at the current revision, submitted identity, approval and block checks. The
proof treats each pointer as an equality token after incremental MAC limiting.
A revision change can leave permission intact. The current roster decides.
The retry induction keeps the original audience across any number of attempts
and excludes peers with saved success, even if others leave and rejoin.

[DeliveryTests.swift](../../Packages/SignalCore/Tests/SignalCoreTests/DeliveryTests.swift)
runs the oracle’s delivery mode. A SQLCipher restart test changes the recipient
states, account, message occurrence and group membership. Each new edit takes a
fresh audience and stores its own send states in edit history. A retry uses the
same edit timestamp, serialized content digest and stored files. The long body
of a one-shot edit lives in that serialized revision. Its temporary local file
is removed after upload. A story can share an upload across multiple rows.
Each copy must still own its pointer. At least one originally selected list
must still allow the peer and the requested reply permission together.

The Desktop comparison runs the pinned normal and story recipient selectors
on 896 inputs with a simulated conversation store. It uses Desktop’s timestamp
lookup, status ordering, duplicate-list flag and current membership. Swift
compares the corresponding policy inputs. The separate 128 overlapping-list
cases exercise Serein’s live database checks. They do not establish parity
for Desktop’s entire asynchronous story workflow.

Legacy jobs can reconstruct only the audience still represented by the store.
The proofs assume faithful SQL reads, distinct registration and occurrence
identifiers, pointer encoding and complete reference tracking. They stop at
the submission read. A network success followed by a crash before persistence
can lead to another attempt. There is no guarantee of exactly-once delivery.
The cleanup model covers local pending removals and assumes a functioning
filesystem. It cannot retract an already uploaded CDN object.

## Service acknowledgements and linked devices

[Acknowledgements.lean](System/Acknowledgements.lean) distinguishes the
service accepting a submission, receiving its response and committing it
locally. The lifecycle proof joins the previous submission theorem to an
acknowledgement for the same occurrence and peer. It proves the committed
rank survives later receipt events. The key’s revision identifies the
message edit. Group membership is checked at submission. Removing a member
later does not change a successful response into a failure.

The Swift writer records each successful direct recipient or sender-key
batch in the same transaction as the send log. The database test exits a
child process on each side of commit and reopens SQLCipher. An interrupted
write preserves neither the log nor the status. Service acceptance alone
does not give exactly-once delivery. A different recipient may fail after
a partial success. Only unsent recipients are eligible for another attempt.

Early receipts wait on the recipient row until the send succeeds. Desktop
uses a separate cache. Both select the original timestamp or the matching
edit, and only the latest revision updates the visible status. The pinned
fixture combines two recipients and two revisions across 128 histories
including duplicate events. Its 2,304 intermediate rank projections are
compared with the Lean oracle and Swift database writes. Three simulated source devices feed each history. The fixture runs
the Desktop receipt target filter, update functions, send-state reducer and
linked-device recipient projection. Swift compares the recipient set and body
of each accepted revision. Receipt ranks are shared per recipient.
Cache delivery, network order and the clock are simulated.

For queued data messages and edits, the local transcript uses the digest
of the last accepted content and the accumulated successful audience for
that revision. A redacted payload can be recovered from the existing send
log. View-once attachment pointers are omitted. A changed audience or
retired message invalidates a held transcript. A missing log entry and a
nonmatching reconstruction can prevent sync. Note to Self and empty groups
can sync locally without a remote acceptance. Story sync uses its own list
projection. The model treats payload equality and identifier projection as
inputs. It does not establish eventual network or linked-device delivery.

Before workers start, migration enriches resolvable older conversation jobs
with the saved recipient mapping and registration in one writer transaction.
It preserves unknown fields and leaves existing plans intact. Old jobs can
only recover the information still present in the database.

## Receiving linked-device transcripts

[LinkedSync.lean](System/LinkedSync.lean) and
[LinkedSyncTests.swift](../../Packages/SignalCore/Tests/SignalCoreTests/LinkedSyncTests.swift)
exercise ordinary sent transcripts after the existing same-account and
different-device checks. Story sync retains its separate distribution-list
path. The original initializes our own send state and each resolved recipient.
An empty status list supplies no remote recipients, even in a direct chat.
Sealed-sender metadata is retained. A recipient update can resolve new
recipients and advances their status to at least Sent. The update changes
the top-level projection without replacing message content or edit history.
An ordinary duplicate is ignored, as is an update with no original.
After a successful ordinary sync, subsequent syncs of that message carry
the update flag. Edit syncs never set that flag.

The three-replica theorem assumes a common original, equal starting recipient
states and the same multiset of later recipient updates and receipt advances
for one peer. Ranks combine by maximum and sealed delivery by Boolean union.
The theorem makes no convergence claim for an update dropped before the
original, missing deliveries, or concurrent edits. Each distinct edit is
applied in arrival order, including linked edits queued before the original.
The latest processed edit wins, even if its timestamp is lower. A duplicate
edit cannot overwrite a later revision.

The Desktop fixture runs the pinned initial send-state projection, duplicate
and update branches, pending edit matching, revision checks and receipt
reducer with simulated storage and scheduling. Each of 32 schedules delivers
15 events to each of three SQLCipher stores, reopening each store once.
At each step Swift dispatches decoded messages or applies a read receipt
and compares the body, recipient ranks, sealed set and revision count with
Desktop and Lean. The test requires agreement after the final recipient
updates and witnesses different displayed edits. A separate encrypted
mock-server test exercises a phone transcript and actual receipts.

The erasure proof covers retained deletion, expiration and view-once markers.
Swift checks an expired original before inserting it, omits view-once content,
and reads the final visible body after pending edits or deletions. A physically
removed row cannot be recreated by a recipient update. No permanent deletion
ledger is introduced. As in Desktop, a full unexpired original arriving after
physical removal cannot be distinguished by this lookup from a first delivery.
Transport deduplication, timestamp accuracy, entity resolution and actual
delivery remain external assumptions.

## Session policy and database upgrades

[SessionPolicy](System/SessionPolicy.lean) separates the permission read
before serialization from the authorization read that precedes transport.
A lost grant stops an encrypted send carrying a key. On a fresh attempt,
ordinary messages may be redacted. Exact resends and key updates must be
refused if the grant is absent. The 64 schedules include a rolled-back
permission change. A queued message fixture holds a real encrypted attempt
until after withdrawal, then checks the retry at a local peer and in the
durable send log. A change after submission cannot retract an in-flight send.

The signed proofs execute both identity adapters through their linked
decisions. The profile composition theorem passes the grant caller's X0
result to the disposition entry using separate ABI frames. Swift tests
check the enum tags and actual asynchronous handoff. The signed proof
does not cover Swift scheduling, database reads or the transport.

The historical job test seeds 16 group conversations at each of the eight
registered Serein schema boundaries. Each encrypted file upgrades directly
through the production opener and is reopened again. The checks cover
deletion markers, sharing, blocks, group membership, pending job identity,
unknown fields, recipient changes and one-time delivery plan migration.
These are synthetic historical Serein databases. Legacy rows cannot
recover previous mappings that were never persisted.

## From local writes to other devices

[Handoffs.lean](System/Handoffs.lean) uses eight projections from the production
Swift sources. [ExtractHandoffs.swift](../../Tools/ExtractHandoffs.swift) checks
the declaration shapes and the ordering of the group write, reread and
publication. It translates the supported set operations and expressions into
[HandoffSyntax.lean](System/HandoffSyntax.lean). The extractor recognizes a
small set of reviewed statements. The correspondence assumes Swift and GRDB
implement the stated operations, including equality of opaque identifiers.
Run `sh Tools/extract-decisions.sh --check` to compare generated code and
exercise eight negative controls. The normal System gate runs this check.

* **Groups.** The writer accepts a concurrent description edit if the
  incoming change left the description alone. A changed key, another changed
  field, or competing descriptions fail the comparison. Sixteen combinations
  exercise this in GRDB. The group fixture checks two mock devices, including
  a removed member, and both sides of the 2,048-byte embedding limit. A
  rejected notice insert rolls back the local group after the service has
  accepted the change. Two refreshes reconcile the state without duplicating
  notices. Publication models the revision read after commit. A later write
  can affect that read. The model covers send attempts and permits a failed
  linked-device send.
* **Delivery.** An interrupted acknowledgement can leave a recipient pending
  even after delivery. A mock peer observes the duplicate. A successful
  transaction excludes that peer on the next attempt. Two process exits and
  128 three-round histories exercise the persisted jobs, recipient rebinding,
  missing replies and rollback. The count in the model tracks service
  acceptances. Physical receipt is observed separately in the mock fixture.
* **Linked devices.** Three closed SQLCipher snapshots capture the original,
  edited and deleted states. Each replays all 24 orders of an original, an
  edit, a recipient update and a deletion, followed by restart and delayed
  events. A retained deletion marker survives these steps. Restoring an older
  snapshot requires replay of the deletion. This fixture restores whole test
  databases and assumes the correct account and database key. It does not
  model the backup archive importer. Expiry comparisons cover nonnegative
  millisecond clocks in the Int64 range and UInt32 durations.

## Group replies across asynchronous work

[Composition.lean](System/Composition.lean) connects Receive, Queue, Identity,
Group and Send for one fresh reply to a group sender. The outbound message
includes a profile key and goes to one non-self peer. Receive judges the
inbound message against its own permissions. A worker can then hold the reply
across database changes and cancellation. The `submitted` theorem gives both
the original posting authority and the identity, membership, live message
and account conditions at the final authorization read.

[Rows.lean](System/Rows.lean) relates the decoded SQL projection to the
independent authorization predicate in both directions. A missing message
row, a missing or null JSON field and an explicit true erasure flag have
different meanings. The model covers profile sharing, membership, identity
approval recency, link ownership and the held profile and identity keys.
It assumes correct parsing, identifier lookup, equality of opaque values and
transaction isolation. It does not formalize SQLite, SQLCipher or all schemas.

[ComposedSubmissionTests](../../Packages/SignalCore/Tests/SignalCoreTests/ComposedSubmissionTests.swift)
runs the real JobQueue, GRDB and MessageSender authorization closure. The
[oracle cases](System/CompositionCases.lean) vary 28 row configurations and
eight schedules. A test barrier permits a commit, rollback, cancellation before
or after the cancellation poll, a later write or a read during a staged write.
Two schedules write synchronously between the poll and snapshot acquisition.
[Submission.lean](System/Submission.lean) projects preparation suspensions,
cancellation, writes and authorization into the existing queue model. It proves
which committed snapshot controls submission after an arbitrary writer trace.
The authenticated, unauthenticated and multi-recipient paths use the same
`SocketManager.authorizeSubmission` guard. The test splits its two steps
when it needs to deliver a cancellation between them.
The worker stops before network I/O. The receive side of this fixture starts
at the stored group posting check. It does not decrypt a wire envelope.
Cancellation is cooperative. A committed change after the authorization read
cannot revoke a submission retroactively. Retries, retractions and multi-peer
sender-key submission have separate [Send](../Send/README.md) models.

[Membership.lean](System/Membership.lean) projects one ACI and its pending PNI
from a sequence of authenticated group changes. Approval, invitation, role
and ban are separate fields. The harness compares the order of compound
actions against GroupChangeApply, and persists selected histories through
GroupStore. Stale deltas are ignored, gaps require a snapshot, and an
equal-revision snapshot may replace state. MembershipLifecycleTests checks
12,301 transitions including a directed lifecycle and 256 seeded histories.
Service authentication and whether a given combination of actions will be
issued by the server remain external to the proof.

## Recipient histories and retained work

[Recipients.lean](System/Recipients.lean) joins the retained identity, group
membership and submission models. [RecipientTests.swift](../../Packages/SignalCore/Tests/SignalCoreTests/RecipientTests.swift)
compares the decisions with Swift and SQLCipher.

* The safety-number view retains an immutable review with its dialog and
  Messenger. The writer checks the local owner and both keys. A successful
  toggle queues the displayed peer key when the verification state changes.
* For batches covering every target, `reviewed_wire` relates the approved
  key to the opaque producer's input and the last database read. Swift
  collects identity lookups and accepted sending callbacks in the encryption
  transaction. The library must report the peer identity it actually uses.
  Empty device probes produce no recipient ciphertext.
* A group request retains its sender-key generation. Authorization checks
  potential holders as well as targets. The test exercises 64 combinations,
  then rotates and restores the original roster. Reusing a distribution ID
  does not revive a retired generation. Fresh UUIDs must be distinct.
* Every member projection shares one revision gate. The proof covers
  arbitrary aligned histories. Swift replays 96 histories of 32 updates for
  three members, including competing revisions and replacements. Authentication
  of the actions and snapshots remains external.
* A list story needs a live planned audience at submission. A retry also
  requires the send log's positive list check. The fixture compares fresh and
  retry decisions for 2,048 combinations across two overlapping lists and
  the expiration boundary.
* A delayed upload acknowledgement needs the same owner, optional version
  and storage key. Two acknowledgements of one base advance it once in the
  model. The fixture invokes the production check twice and simulates the
  version write. StorageWriteTests covers edits during a real upload to the
  mock service.

## Incoming messages and recovery

### Parser sessions, content and delivery

[BoundaryChecks.lean](System/BoundaryChecks.lean) models the decisions below.
[BoundaryChecksTests.swift](../../Packages/SignalCore/Tests/SignalCoreTests/BoundaryChecksTests.swift)
and [MessageParserTests.swift](../../Packages/SignalCore/Tests/SignalCoreTests/MessageParserTests.swift)
compare the System oracle's `boundaries` mode with production code.

| Area | Evidence and scope |
| --- | --- |
| Parser sessions | A different source advances the modeled session epoch. A 16-request sequence uses anonymous XPC sessions and in-process child fixtures. Returning to an earlier source starts another child. Source naming, OS process isolation and authentic helper execution are external assumptions. |
| Parser replies | Valid child edges lead to earlier message nodes. The split-budget theorem sums every partition. The tests compare 2,240 node shapes, 288 aggregate budgets and 24 single-content replies with the application. Structural validation alone cannot establish the origin of typed values. |
| Protobuf projection | In 32 nested cases, absent fields, explicitly present zero values, empty quotes and repeated range order survive the round trip. The message parser drops unknown fields. Storage records have a separate preservation policy. |
| Text | The accepted range must have a nonnegative start and positive length and fit within the UTF-16 body. The guarded subtraction has a signed-width proof. The independent [renderer probe](../../Tools/RichTextProbe.swift) compares 256 combinations against [Desktop](desktop-ranges.json) and Lean. |
| Previews | The model bounds requests, rejects repeated URLs and requires a nonempty public address set both before the request and on its response. Tests script 256 two-hop cases, the 20-request limit and eight received preview associations. The observed-address check happens after connection. It depends on accurate transport metrics. No live requests are used for these cases. |
| Group changes | The tests build, serialize, decrypt and apply 102 histories with approvals, invitations, bans, removals, role changes and stale or skipped revisions. The state projection reuses [Membership.lean](System/Membership.lean). Service authentication remains external. |
| Storage | For two independently changed records, 64 combinations compare local dirty flags and the shared follow-up upload. The check assumes the surrounding transaction already accepted the manifest base. Separate mock-service tests suspend the real upload during a local edit. |
| Jobs | 256 suspended handlers vary session and row identity, completion, failure, cancellation and retry limits. Restart reloads the serialized job and resets in-memory backoff. The two session queues check the current account, device, registration and public identity. Password rotation preserves the queue owner. Completion checks the row ID, queue type, timestamp and payload in a single writer transaction. |

The queue proof concerns selection and retirement. It assumes the worker
uses the selected row, an interrupted handler throws, and SQLite commits
atomically. It cannot retract an external operation a handler already
performed. Standalone queues without a session owner still check row
identity at completion.

The Desktop range comparison executes the pinned TypeScript collapse
and spoiler-grouping functions with style values read from the same
revision's protobuf schema. Swift checks the original text, node boundaries,
rebased mention positions and spoiler grouping. Lean independently computes
the styles and mention at each position. This comparison covers the selected
fixtures, including a supplementary character, combining mark and flag.
It does not prove general Unicode rendering equivalence.

### Target fields and recovery

[Incoming.lean](System/Incoming.lean) and [IncomingTests.swift](../../Packages/SignalCore/Tests/SignalCoreTests/IncomingTests.swift)
compare inbound decisions with Swift using the System oracle's `incoming`
mode. Run `Tools/qa.sh models lean:system test:core test:app` from the root.

| Boundary | What the tests check |
| --- | --- |
| Protobuf and timestamp validation | Lean emits 136 canonical target-only edit, reaction, deletion and quote messages. SwiftProtobuf and the structured parser agree on the decoded field and its presence, including zero. Swift re-encodes the same bytes and runs the signed storage check. |
| Message occurrence | Two senders have the same original and revision timestamps. In 96 cases, the writer selects by author and timestamp, applies each modifier in the right chat, and quotes by message ID. Erasure removes edit aliases and suppresses the quoted text. |
| Contacts | 256 phone and storage updates vary the arrival order, identity match, trust and sharing state. Phone sync updates the address-book name while preserving the existing timer. Storage records control blocking, sharing and verification. |
| Notifications | 128 histories compare the actual title and body, suppression, story destination and single-use click with Lean. A replaced request cannot consume the current destination. OS rendering and callback delivery remain external. |
| History transfer | 32 combinations vary the owner, key, archive, account frame and cancellation. A child exits after processing the archive inside the writer. Reopening rolls back the partial import. Retrying once retains sender and administrator deletion markers. Replaying the completed checkpoint is refused. |
| Call-link audience | 128 device maps and orderings compare the actual Signal addresses against the accounts with successful key distributions. The account scope is rechecked after distribution and before submission. Room demux IDs are distinct from Signal delivery device IDs. |
| Logical capacity | 32 writers compete for eight automatic downloads with inbox, job and temporary bytes already charged. Reopen and rollback preserve the cap. A separate comparison checks 49 cumulative backup record boundaries and two negative inputs. |

The protobuf proofs cover the canonical encoding of the four timestamp
fields, including varint and length boundaries. They leave general parsing,
unknown fields, framing outside this subset and the actual parser process
outside the proof. The row argument assumes an unambiguous occurrence. The
contact model projects independent fields and leaves authenticated record
selection to the application. The call-link theorem assumes live scopes
for the recipients and accurate per-device send results. Accounting bounds
the modeled commitments and record count. It does not measure physical
memory or the disk space in use.

## Transport, cleanup and reconnects

[Dispatch.lean](System/Dispatch.lean) models the decoded request and its
authorization point. [DispatchTests.swift](../../Packages/SignalCore/Tests/SignalCoreTests/DispatchTests.swift)
parses the JSON from the same request value used by the socket. The 128
cases check the path, authenticated or anonymous route, access header,
timestamp, flags, payload bytes, device order, types and registration IDs.
The group comparison checks 512 address lists and delivery-log projections.
The correspondence theorem assumes the request was built from the authorized
device and ciphertext sequence. It preserves that sequence through the
modeled encoding. JSON, base64, libsignal's group envelope and delivery by the
transport remain implementation assumptions.

One authorization closure is retained with each request. The model considers
the final read to be the handoff. A subsequent block can stop a new attempt,
including a retry, but cannot retract a request that already passed the read.
Sixteen permission histories and a suspended task exercise that boundary.

The typed Content inventory includes data, edit and story keys, plus their
three counterparts in a linked-device sent transcript. Transcript slots can
coexist. The tests round-trip all eight combinations on local, remote and
group routes. Only the local account can receive a key-bearing transcript.
This inventory covers named fields in the current generated message types.
Unknown fields and opaque blobs lie outside the projection.

The cleanup tests compare all 256 combinations of attachment, thumbnail,
screenshot, download, sticker, avatar, profile avatar and pending-job ownership.
Two SQLCipher writers race through 32 ownership transfers and queue sweeps.
Separate processes exit before and after the attachment deletion commit,
after unlink with an uncommitted queue update, and after the update commits.
Each case reopens the database three times and checks both rows and actual
file contents. The proof assumes atomic transactions, unique paths and a
functioning filesystem. It does not model power loss or physical erasure.

For calls, 32 schedules exercise reconnects, identical roster reports,
device and era changes, confirmation invalidation and the 15-second expiry
boundary. A retired membership epoch cannot be restored by a later identical
roster. The application must still bind the room and authenticate the witness.

## Interleavings and generated Swift

[Interleaving.lean](System/Interleaving.lean) models decisions that cross
subsystems. Run `Tools/qa.sh models lean:system test:core` from the project root.

* An ordinary direct message can change the disappearing timer when its
  version is nonzero and at least as recent as the local one. Desktop's
  [explicit timer handler](https://github.com/signalapp/Signal-Desktop/blob/v8.39.1/ts/messages/handleDataMessage.preload.ts#L682-L730)
  applies the duration before the version check. An explicit update can
  therefore disable the timer even at an older or zero version. It leaves
  the higher version in place and the update itself is a notice. Identical
  ordinary durations create no extra notice. At the UInt32 maximum the
  duration can change without wrapping. The convergence proof permits only
  strictly older ordinary messages in the suffix, along with non-overriding
  restores, group events and subsequent contact syncs. Conflicting equal
  versions and explicit changes depend on arrival order.
* A linked-device block snapshot supplies the current list, even when local
  changes are pending. Modern lists carry timestamps. A legacy snapshot
  without ACI fields preserves the previous ACI list. An empty snapshot clears
  all lists. A block timestamp records when the block started. It does not
  order conflicting snapshots.
* The send model composes the profile rule with identity, membership and message
  lifetime. Revocations stay effective through further losses of permission.
  The Swift harness holds a submission across multiple database changes. It also
  checks ordinary messages, reactions, edits, stories and group removals. A
  group notice sent outside the current membership omits the profile key.
* Logical erasure clears draft references, stored reply quotes and their
  thumbnails, retry payloads, searchable content and notification eligibility.
  File removal is deferred to the existing reference-aware sweep. An unrelated
  draft and the text of a reply remain. The claim covers identifiable stored
  references at erasure time. It excludes independent copies, later deliveries,
  OS-rendered notifications and physical overwrite of storage.
* The call-link check combines a Signal witness with the helper's roster and
  the independent HTTPS snapshot. The 64 cases include a missing witness
  with two agreeing SFU observations, a replaced roster and expiration at
  exactly 15 seconds. This does not establish physical presence at the SFU.

### Independent execution of the signed code

[Independent.lean](Independent.lean) imports the decoder and CPU evaluator from
[Google DeepMind code-verification](https://github.com/google-deepmind/code-verification/tree/af5086ea93b3b41e989462d01991333ff78d5553/arm64-semantics/Arm64/Trusted/ISA).
The upstream model is a trusted Lean specification. Its
[testing documentation](https://github.com/google-deepmind/code-verification/blob/af5086ea93b3b41e989462d01991333ff78d5553/arm64-semantics/Arm64/TESTING.md)
describes comparisons against Sail and other implementations. Serein does
not rerun that upstream validation suite or derive a proof of the ISA from ASL.

The [runner](../../Tools/check-independent-isa.py) checks the source hashes of
19 upstream Lean modules and the Apache 2.0 license against the
[manifest](arm64-reference.json). It builds fresh oleans with Serein's
Lean toolchain in a temporary Lake project. No reference code is linked into
Serein. The first invocation needs GitHub access unless the cache is populated.
Run `python3 Tools/check-independent-isa.py --prepare` to populate it in advance.

The runner generates a temporary `LinkedImage` module from actual addresses
and unmodified little-endian words in the signed executable. Each execution
starts at the selected entry and fetches by program counter. This includes
the original call displacements, the shared promotion and receipt body and
both optimized edit copies. The runner rejects unknown layouts. A bad fetch,
unrecognized word, fault or failure to return within 64 instructions cannot
satisfy the result checks.

| Scope | Evidence |
| --- | --- |
| 20 Boolean functions, identity and request response | 45 kernel-checked return-value theorems across public entries and optimized copies, by exhaustive argument cases |
| Local and remote timers | Symbolic core proofs over all UInt32 inputs, two complete-entry boundary theorems, 1,782 local and 32,076 remote executions |
| Compiled edit caller | The public MessageEditPolicy.allowed entry, including the call into the generated edit routine, for every Boolean combination just below, at and above the 24-hour cutoff |
| Compiled row adapters | Eight entry proofs cover message requests, deletion, reactions, profile sharing, profile disposition, identity review, identity submission and receipts, including each optional Bool tag and ranks zero through three |
| Handwritten storage, text and notification adapters | Five entry proofs check all 16 notification settings and flag combinations, the three ordinary optional Boolean values in both directions, seven unknown enum payloads, 343 signed range triples and 20 mute-date cases |
| Linked transcript and visibility | All four original/update cases and eight combinations of erasure, deletion and expiration against the SwiftSyntax translations |
| Acknowledgement and revision | All 16 combinations of ownership inputs and eight combinations of revision visibility against the SwiftSyntax translations |
| Retry and upload publication | Two entry proofs cover all eight canonical Boolean triples each against the SwiftSyntax translations |
| Register and stack effects | A conservative frame certificate over 70 entry ranges, arithmetic and conditional flag refinement, stack-store and reload lemmas and 4,480 reference executions with varied initial registers and memory |
| Compiler and extraction | Source digests, entry locations, raw words, theorem dependencies and timer counts are included in the linked report. The dashboard repeats extraction. |

The 68 entry and composition proofs, 20 symbolic timer statements, twelve frame results,
four simulation results, twelve execution results and five stack, field
and return results are audited separately
from the static System model. The runner accepts only the standard axioms
`propext`, `Classical.choice` and `Quot.sound`.

[TracePaths.lean](TracePaths.lean) generates candidate paths using the
reference decoder and evaluator. [TimerPaths.lean](TimerPaths.lean) checks
each fetched word and decoded instruction, every PC transition and the result
for every UInt32 input, valid optional tag and explicit-update flag. The
unused register file is arbitrary. In particular, nil may have any payload.
The local core runs through RET. The remote core starts after the
five frame setup instructions and stops before the four reloads and RET.
It includes the actual helper call. The register projection tactic builds
terms checked by Lean's kernel. The signed-image proof does not use a native
SAT result. The hand-written block model remains a separate comparison.

[EndToEnd.lean](EndToEnd.lean) joins those core paths to the wrapper and
remote frame instructions. For either timer, `complete` reaches the original
return address and restores SP, X19–X30 and the vector registers. Memory
outside the 80-byte window is unchanged. Decoding X0 and X1 yields the
Lean version, optional seconds and notice. Inputs have canonical upper
bits and optional tags. The stack is translated from reference coordinates.
`aligned_stack` supplies a translation for every 16-byte-aligned SP.
The translation preserves permissions, loads, stores and metadata. The
model assumes a separate instruction image and no intervening OS or
concurrent changes.

[Frames.lean](Frames.lean) tracks register provenance, flags, stack slots and
return addresses through both outcomes of conditional branches. It rejects
unknown opcodes and data reads from arbitrary initial scratch registers. On
return, X18 through X29, the return target and SP must be restored. The
overflow trap in the edit caller is a separate non-returning outcome. The
memory lemmas reconstruct saved 64-bit values and show that spilling them
leaves bytes outside the 80-byte stack unchanged. These checks assume a
separate read-only instruction image. The abstract interpreter uses SP
0x4000 as its origin. The joined timer proof permits any aligned stack.
`arithmetic_refines` proves from the reference evaluator that accepted
arithmetic steps preserve all registers still marked original or link,
advance PC by four and preserve SP, memory and status. The flag proofs
connect abstract initialization to actual NZCV writes. Branch choices
cover conditional, compare-and-branch and test-bit instructions. A linked
call writes PC+4 to X30 and RET reads the selected register.
`stack_refines` checks both timer frame shapes against the abstract push
and pop operations and the concrete saved values.

[Simulation.lean](Simulation.lean) proves a forward simulation by induction
on the instruction budget for any decoded map accepted by the frame audit.
Original and link registers denote actual saved values. Stack writes must
preserve the other occupied slots. The relation leaves data registers
unconstrained. The linked theorem applies to each entry at canonical SP.
It distinguishes faults, the explicit overflow trap and normal returns.
A normal return restores SP and X18–X29 and targets the original X30.

[Execution.lean](Execution.lean) strengthens the simulation with two
simultaneous executions. Both start running at the entry PC with SP 0x4000
and read/write permission for the five 16-byte slots. The entry's argument
registers agree. All other registers, flags and stack bytes may differ.
The edit caller takes a nonnegative millisecond clock in X7. Its signed
subtraction is proved safe under that precondition. The other entries
cannot reach the edit trap. All 70 ranges return within 64 steps and agree
on X0 and, for timer results, X1. Each restores its own return target.
These results concern modeled execution. Timing, speculative execution,
and host OS or hardware failures are outside the theorem.

The full-entry interpreter also compares 15,390 distinct results directly
with a native optimized Swift executable on Apple Silicon. Its transition
bodies are compared with the signed application's bodies. The reference
execution uses canonical arguments, a synthetic return address and writable
memory limited to the stack. Finite execution, including the caller timestamp
cases, is distinct from the symbolic path proofs. No claim is made about
other callers, unmodeled OS behavior, inlined code or the whole program.

### Application workflows

[Authority.lean](System/Authority.lean) and
[AuthorityTests.swift](../../Packages/SignalCore/Tests/SignalCoreTests/AuthorityTests.swift)
cover six additional boundaries.

* Direct and group submission attempts hold the recipients, payload and
  identity snapshot together. The proof treats the byte producer as an
  opaque function. The Swift test decodes the outgoing device JSON.
* The receive writer consumes the cached envelope alongside dispatch,
  membership checks and message insertion. A test forces rollback and
  then schedules a competing membership write before dispatch.
* Pending notification snapshots include account, device, identity,
  content and settings. The 192 SQLCipher comparisons include the exact
  deadline. Session generation is checked in the app. The OS controls
  delivery after submission.
* The [Desktop adapter](../../Tools/upstream-authority.mjs) checks 144
  linked/local/linked response sequences and nine import projections.
  Committed responses apply in delivery order, so a delivered accept
  following a block can grant sharing again. An expired item is skipped
  when the deadline is strictly earlier than import time. Remote and
  admin deletion markers carry both deletion and erasure flags. An older
  snapshot containing only the original text can still restore it.
* Session retirement closes callback admission and awaits active tickets,
  the receiver queue and refresh, and the other session workers. Completion
  requires those workers to return. The [handoff inventory](handoffs.txt)
  records the selected SwiftSyntax call arguments and requires the session's
  worker properties to match the drain calls. Inspect it with
  `sh Tools/check-bindings.sh --handoffs`. The inventory covers the named
  worker types and source paths. It cannot identify arbitrary future workers.

[Workflows.lean](System/Workflows.lean) joins the lifecycle, profile,
resend, storage and migration models. [WorkflowTests.swift](../../Packages/SignalCore/Tests/SignalCoreTests/WorkflowTests.swift)
exercises these boundaries with the production writers.

* The generated sync predicate receives two Boolean comparisons. The
  authenticated account must match and the device must differ. Swift
  checks 144 account and device combinations. Authentication and ACI
  decoding precede this predicate.
* Deletion and expiry remain terminal across callbacks, edit attempts,
  retries and restores that carry the terminal marker. An old backup
  created before deletion is outside the guarantee.
* The direct and group message routes distinguish optional redaction from
  refusal of a mandatory update or logged replay. Outside membership
  notices omit the key. Note to Self is a separate route.
* The delivery theorem tracks held content and the requesting device
  across commits, receipts, clock progress and restart. Durable rows
  represent service acceptance. Process-local rate counts can reset.
* Equal-version ordinary timer conflicts follow arrival order. A common
  nonzero dominating update settles both replicas. A changed group record
  replaces the corresponding snapshot while an unchanged ID retains the
  pending local edit.
* The migration fixture reopens the encrypted store and replays each
  schema step. It compares protected rows and checks that legacy send
  records still lack authorization.

### Source generation

After generating Swift, run `sh Tools/extract-decisions.sh --write` to
regenerate [Extracted.lean](System/Extracted.lean) and review the diff.
The [SwiftSyntax extractor](../../Tools/ExtractDecisions.swift) independently
checks the signatures of the thirteen Boolean methods in the Transitions
extension. It folds standard operators and translates parameter references,
parentheses, negation, conjunction, disjunction and ternaries. Each theorem
compares the extracted body with its Lean decision for all inputs.
`lean:system` repeats extraction and checks that unsupported expressions,
new profile-key paths and a changed decision are detected. The proof starts
at the translated expression. SwiftSyntax, overload resolution and the
translation remain trusted. The generated code ships as ordinary Swift.

[ExtractAdapters.swift](../../Tools/ExtractAdapters.swift) also translates
five handwritten methods to [Adapters.lean](System/Adapters.lean). It checks
parameter types, argument labels, call targets and the form of an early
return. The fragment includes optional Boolean equality and defaulting,
UInt8 comparisons, the notification setting enum and Boolean conditions.
[Incoming.lean](System/Incoming.lean) states the equivalence claims separately
from the extractor. The profile call is interpreted by the existing
`Disclosure.profile` contract. The checks change the receipt comparison
and the notification guard in temporary Swift copies to confirm that the
translation changes. No Lean runtime is linked into the application.

[ExtractBoundaries.swift](../../Tools/ExtractBoundaries.swift) extends this
check to four more methods. It translates single-pattern switch arms for
optional Booleans and the storage enum, `guard let` with a positive date
test, and a guarded subtraction for UTF-16 ranges. The signatures and
supported conversions are explicitly enumerated. New forms fail extraction.
The [generated definitions](System/BoundarySyntax.lean) are checked against
the separate bounds and round-trip theorems in BoundaryChecks. The Swift
operator and enum interpretation remains part of the trusted translation.

[Swift.lean](System/Swift.lean) specializes small finite functions by evaluating
both choices of each Boolean input. It emits the resulting decisions as ordinary
Swift in [VerifiedPolicy.generated.swift](../../Packages/SignalCore/Sources/PolicyCore/VerifiedPolicy.generated.swift).
The app builds the checked-in Swift without invoking Lean or linking a new runtime.
The generator has no general support for Lean compiler IR, allocation, recursion
or arbitrary numeric operations. Swift still supplies timer comparisons and
other database facts. The kernel checks `join_correct` for every optimization
and `compile_correct` for the full expression tree at arbitrary arity. The proof
ends at the Boolean expression tree. Printing, argument extraction, compilation
and integration have separate checks.

| Generated decision | Inputs checked | ARM64 instructions |
| --- | ---: | ---: |
| Direct timer version | 4 | 3 |
| Storage sharing | 4 | 3 |
| Profile permission | 32 | 6 |
| Group posting | 32 | 10 |
| Resend payload and device batch | 16 | 6 |
| View-once eligibility | 16 | 5 |
| Automatic attachment queue | 16 | 6 |

The adapters retain non-Boolean checks. Examples include looking up a current
delivery log entry, resolving the exact attachment, querying the message expiry,
checking device ownership and detecting signed integer overflow. The resend
target tests apply at submission. A preparation without a device batch still
validates the requester and the held payload.

On Apple silicon, [PolicyArm64.lean](System/PolicyArm64.lean) evaluates the
instruction lists under the low-bit semantics needed by the seven routines.
`Arm64.leaves` quantifies over every Boolean argument and initial scratch bits
and compares all results to the registry of specifications. Every sequence
must terminate with an explicit one-bit mask and return. The
[object checker](../../Tools/check-policy-arm64.py) verifies the actual symbol
ranges in the SwiftPM release build of PolicyCore, rejecting relocations inside
a routine, missing symbols and changed bytes. These results rely on the
instruction model, Swift calling convention and Mach-O extraction. They cover
the named leaves in that object.

[The linked checker](../../Tools/check-linked-policies.py) repeats the comparison on
the signed arm64 Serein executable. It reconciles the linker map with executable
symbols and function starts, checks specializations and follows a single direct
branch only when it lands on the same policy. It rejects unknown instruction
sequences. Run `Tools/build-app.sh --policy-check` for an isolated ad-hoc build.
Pass its final app path to `python3 Tools/check-linked-policies.py APP --self-test`
to compare the unchanged image and a separate one-bit change per entry in memory.
The release process checks the signed copy staged for the DMG. These checks
exclude inlined expressions, other architectures and callers other than the
explicit edit case above.

[Transitions.lean](System/Transitions.lean) also emits
[Swift state transitions](../../Packages/SignalCore/Sources/SignalCore/Messaging/Transitions.generated.swift).
The expression type tracks UInt32, Boolean, request and identity enums and
optional results. A closed set of slots determines field spelling and lookup.
The lowering proof preserves evaluation. [Rendered.lean](System/Rendered.lean)
defines a typed evaluation judgment over the generated expression strings.
`generated_correct` derives the source semantics for every lowered term in that
grammar. It assumes the Swift meanings of primitive operators, literal conversion,
names, optional encodings and the timer leaf. It does not prove that the full
Swift parser assigns this interpretation or that the enclosing Swift declarations
and call sites are correct. The timer proofs
cover saturation, explicit duration changes and the retained maximum version.
The other proofs characterize request effects and identity installation.
Swift applies the results inside the existing transactions.
[Decisions.lean](System/Decisions.lean) adds thirteen Boolean decisions to the
transition file using the existing verified compiler. They cover admission to
the pending approval list, promotion, member profile-key replacement, outgoing
edit eligibility, sender or administrator deletion, reaction eligibility and
receipt progression, linked sync, review, submission, sender-key generation,
story audiences and storage manifest ownership. For the five recipient
decisions the same registry emits the public and optimized entry proof cases
in [Independent.lean](Independent.lean). The generator checks both outputs.
On a signed policy mismatch the checker attempts a fresh candidate and
preserves the original failure. [InstructionReview.lean](InstructionReview.lean)
reports unsupported instructions with entry, address, raw word and decoder
result. This diagnostic gives no release credit.

Remaining guards such as age, sent state, group lookup,
key parsing and delivery stay in the Swift adapters. Both generated files
compile as ordinary Swift without embedding a Lean runtime.

[The binding check](../../Tools/PolicyBindings.swift) uses Xcode's SwiftParser
to record argument tokens, enclosing functions and local initializers at 35
application calls. It includes the group and sync sender/device gates. Review
`sh Tools/check-bindings.sh --print` against [bindings.txt](bindings.txt)
when a call changes. This inventory does not resolve aliases, all mutations,
or database contents. The file fingerprints and behavioral tests also apply.

[Queries.lean](System/Queries.lean) models private contact selection and the
receipt sender-state projection. It proves the row condition for a grant,
the update criterion, duplicate idempotence and rollback. The Swift suite
runs 320 profile cases (including missing rows, SQL NULL service IDs and JSON
nulls) and 24 receipt transactions over 36 messages each. It compares update
counts, repeated writes and committed state using the production SQLCipher
methods. This relies on SQLite, GRDB and JSON decoding and assumes the
projected sender and status fields. It does not establish SQL engine semantics.

[SQL.lean](System/SQL.lean) covers the SendLog.find inner and left joins,
WHERE under three-valued equality, the oldest matching payload and missing
authorization defaults. The 432 SQLCipher examples include conflicting
timestamps, peer/device mismatches, the exact age cutoff, a nullable urgency
flag and legacy rows. The model assumes the schema keys and typed bindings.

[Representation.lean](System/Representation.lean) proves little-endian
reconstruction, discriminator uniqueness and timer field round trips for
arbitrary padding and nil payloads. The joined timer theorem uses the same
register field decoder. The compiler layout itself remains an observed fact.

The standalone Swift probe checks optional and enum tags, tuple offsets
and return values under `-O` and `-Osize` with the selected Swift compiler
and a distinct Command Line Tools compiler when installed. A separate test
checks the stored ConversationState.Timer struct. Nil payload and padding
bytes are ignored. The signed build must still match the optimized catalog.
The size probe has different code. [CompilerProbe.lean](CompilerProbe.lean)
checks all identity and response inputs plus four local timer cases directly
against its words. Both size-optimized timer cores also run through the
symbolic proof with a freshly decoded path and the tail-merged helper.
The signed application's entry-through-return proof applies to its own code.
Replay rechecks the supplied probe words. Repeating the original Swift runs
requires the corresponding toolchains.

[The native probe](../../Tools/check-transitions.py) compiles the generated
sources with whole-module optimization and compares their execution with
[15,780 Lean cases](System/Native.lean). The corpus includes all six responses,
all identity flag combinations, all 352 Boolean inputs and 15,390 timer
cases covering nil, zero, high-bit and saturation boundaries. The timer set
is finite. For the four typed methods, compare the signed arm64 application's
public wrappers and specializations with the probe, checking symbol names,
function boundaries and every instruction. The only normalized offsets are
direct branches to the corresponding specialization or the checked timer leaf.
The probe relies on the Swift compiler, linker and machine executing the cases.
[TypedArm64.lean](System/TypedArm64.lean) also models the return values
of the four wrappers and their specialized bodies, totaling 133 instructions.
The proofs use the exact word sequences with hand-written semantics for
the live registers, flags and branches of each block. They cover every
request and identity discriminator and arbitrary UInt32 timer inputs, including
unconstrained payload bits for nil. The remote path invokes the modeled
three-instruction timer check. The release checker verifies external branch
destinations before normalizing their displacements and preserves the opcode.
The instruction interpretations, stack preservation, enum layout and ABI
are trusted. This is a restricted model of these compiled routines, without
a general ARM decoder, calling-context proof or memory-safety theorem.

1. Edit the Lean decision and proofs, then run `Tools/generate-policy.sh --write`.
2. Review the Swift output and the production adapters. Run
   `python3 Tools/check-policy.py --compare v0.2.11` to see changes since a release.
   This also reports tracked library and calling package changes.
3. Update the conformance cases as needed. Record the reviewed boundary with
   `python3 Tools/check-policy.py --review "explanation of the change"` and
   inspect the diff of `correspondence.json`. A compatible refactor can keep
   the same model. The file digests detect edits to listed files only.
4. Run the QA command above. The System step checks regenerated source equality,
   the 120 Boolean inputs against the oracle and single-operator mutations of
   a temporary copy. A changed predicate that passes all cases fails this step.
   The release evidence check requires the mutation result.

### Storage conflicts and Desktop parity

Signal Desktop v8.39.1 resolves a competing manifest write by syncing the
newer manifest. A changed record has a new storage ID. An unrelated pending
edit whose record ID stayed the same can still be uploaded. When the same
group was changed, the [incoming group record](https://github.com/signalapp/Signal-Desktop/blob/v8.39.1/ts/services/storageRecordOps.preload.ts#L1433-L1557)
sets archive and mute, applies the message request state and clears the upload
flag. Blocking disables sharing even if the incoming record also whitelists
the group. An unblocked, whitelisted record accepts the request and enables
sharing. With both values false the group is unblocked without enabling
sharing or changing the saved response. A pending local block can therefore
be undone by the incoming record. No per-field generation counters are used.

`desktopStorageMerge` compares 32 starting states and 16 incoming records for
each of groups and contacts. It uses the same projection for archive, mute,
block, sharing and pending upload as Lean, and also checks the response type
against [storage-merge.json](storage-merge.json). The fixture stores one row
per incoming record after checking that all local combinations agree.
`sameGroupConflictUsesPhoneRecord` forces a real 409 with the mock phone and
checks both the contested group and the survival of an unrelated contact edit.

With a local Signal-Desktop checkout, the System step also runs
`node Tools/upstream-storage-merge.mjs`. This extracts the pinned TypeScript
merge, message request, profile sharing and mute methods using Node's type
stripper. It substitutes an in-memory conversation, storage and side effects.
Storage inputs use ordinary visible contacts without name or profile-key
conflicts and a mute of zero or one future date. This comparison makes no
claim about all Desktop fields, transport retry timing or the Electron app.
To refresh the fixture after reviewing a new Desktop tag, pin its commit in
the script and run it with `--write` before reviewing the policy digests.

[upstream-decisions.mjs](../../Tools/upstream-decisions.mjs) runs an additional
1,060 cases through Desktop v8.39.1. The Swift suite reads the resulting
[fixture](desktop-decisions.json) even without a Desktop checkout. Release
evidence requires running the pinned reference as well.

| Decision | Cases | Compared outputs |
| --- | ---: | --- |
| Direct timers | 180 | Version, duration and notice count for ordinary, explicit and local changes |
| Linked-device message requests | 24 | Block, sharing, message removal, spam, saved response |
| Outgoing text edits | 384 | Eligibility and edit-count limit including Note to Self |
| Incoming edits | 8 | Displayed body, history size and duplicate handling after each arrival |
| Incoming deletes | 320 | Sender or administrator authority, conversation and age checks |
| Stored identity | 144 | Resulting key and status, profile fetch and upload flags |

The fixture supplies a fixed clock, ordinary protocol fields and in-memory
backends. It compares decision results and selected persisted effects. In
particular, the identity fixture models the protocol store write and uses
distinct test keys. The Swift side exercises the real store. Post-first-sync
key changes still need a profile fetch. Pending local edits do not override
matching-key verification updates.

[Additional scenarios](../../Tools/upstream-scenarios.mjs) exercise 32 group
posting decisions, 112 group reaction cases, 21 delivery state changes, 384
automatic download decisions, 16 story audience cases and six sync envelope
checks. Receipt and reaction cases include Desktop's `Skipped` state. The
download threshold uses padded ciphertext size and includes equality.
Sync requires our ACI and a different device. A Desktop mismatch fails verification.
Keep the pinned upstream decision unless the user explicitly approves a documented
difference. Do not regenerate expected output to conceal a mismatch.

The [fixture](desktop-scenarios.json) also records 12 delivery schedules.
Each has two competing offline edits, reordering, duplicate delivery, disconnects,
message request actions and receipt updates. Three independent Swift stores
replay 20 events each, comparing all three states after every event, including
after reopening a disconnected store. A common explicit timer change brings
the timers together. This tests specific histories, without a claim of general
convergence or a live three-device network.

[The randomized runner](../../Tools/upstream-histories.mjs) uses seeds
1 through 2,048. Each schedules 24 events across three replicas with an
offline interval, competing local timer changes, duplicate deliveries, request
responses and identity replacement. A separate identity contact avoids mixing
unrelated storage fields into message requests. Swift compares all 147,456
replica projections with the temporary Desktop trace in memory and again
through the production SQLCipher writers. The persistent run uses distinct
conversations per seed, closes and reopens the disconnected replica, copies
64 checkpointed encrypted stores to fresh paths and forces eight child
process exits before commit. It checks all replicas after each event.
Snapshots are closed database copies, separate from the Signal backup import
format. Offline and profile-refresh indicators are harness observations.
The daily drift job reruns the same methods and schedules
on candidate stable tags and compares them with the pinned baseline.

### Storage and restart

[RequestRecovery.lean](System/RequestRecovery.lean) proves that repeating the
same request across any sequence of interrupted transactions preserves ownership,
cannot restore deleted messages and cannot add sharing authority without
acceptance. One durable block-and-delete revokes the grant through further
retries. It assumes transactional rollback, the same authenticated request
and no intervening action. The SQLCipher child exits after staging all changes
or just after commit. The parent observes the peer and an unrelated contact,
then retries twice and checks the database after each reopen.

[Migration.lean](System/Migration.lean) proves preservation of the protected
row projection through sequences of additive migrations and rollbacks. It also
checks retry idempotence and that time cannot make an expired row readable again.
`migrationPrivacy` checks actual SQLCipher tables from upstream schema 1870
through all seven subsequent migrations and a normal reopen. The fixture
includes account and device ownership, identity trust, block and sharing
state, expiration, erasure and deletion. The proof assumes the modeled updates.
The Swift test checks a seeded database and the registered migration sequence.

The SQLCipher journal registers a staging directory before the first plaintext
write. Each open checks its UUID, device and inode, plus an exclusive lock and
matching lease contents, before removing abandoned staging. A child-process
exit test covers restart. The destination is never swept. The parent directory
must be trusted and accessible. Offline volumes, revoked access, replaced
directories or damaged leases can leave an unresolved entry. Directories from
older builds without a journal entry are outside this recovery rule.

Automatic downloads, including held attachments released on acceptance, have
a second limit of 16 GiB of aggregate logical costs. SQL triggers track retained
media, thumbnails, screenshots, stickers, queued job data, unprocessed envelopes
and registered export estimates. Admission also counts outstanding ciphertext
reservations and the proposed transfer. Failed transactions roll back the
counters. Multiple references can overcount one physical file. The estimate
excludes filesystem overhead, unreferenced files, avatars and unrelated caches.
It gates new automatic work and leaves existing data and manual operations alone.

## Recovery, authority and cumulative limits

Run `Tools/verify-system.sh` from the repository root. The `continuity`
oracle reads one scenario per line. Swift supplies the input and observes
production decisions. Lean computes the expected result. The existing random
viewer explorer has a separate event alphabet.

| Area | Property and Swift check |
| --- | --- |
| Backup | [Recovery](System/Recovery.lean) proves an atomic change from staged frames to history. A failed MAC, absent account, rollback or observed cancellation retains the checkpoint. The SQLCipher fixture cancels at final progress and reopens the database. Individual malformed non-account frames can still be skipped under the importer policy. |
| Link and sync | The model binds a transfer to one owner and checkpoint, appends accepted history once and orders subsequent durable deliveries after it. Swift varies the device, ephemeral key and archive location, then retries and replays. The tests count acknowledgments from HoldingListener and check message order after session startup with a mock primary. Server redelivery and durable receiver enqueue are assumptions. |
| Storage service | Completions compare the linked device, storage key and manifest base. The contact model projects explicit sharing, block and verification values. The pinned Desktop matrix covers key matching, verification state and first sync. See [Identity](../Identity/README.md) for key changes. |
| Group transitions | [Disclosure](System/Disclosure.lean) projects one ACI across an invitation, acceptance, promotion, demotion and removal. Swift applies consecutive authenticated deltas and checks the saved state again before writing. A full authenticated snapshot can skip revisions. The service supplies authorization for issuing actions. |
| Endorsements | The model requires the sent audience to match the sealed audience and be a nonempty roster subset. The cache holds the local group revision. Old entries without a revision fall back to normal sends until refreshed. Swift checks a real libsignal token against recipient sets and enforces the open interval from two hours to two days. The revision is a local condition on using the token. |
| Profile | The profile key unlocks encrypted metadata and avatars. Standalone direct key updates require a current device and key, explicit sharing, visibility and no block. The existing call-link witness remains necessary. Incoming profile and avatar results independently check current storage before applying. Regular messages carrying a profile key have separate send rules. |
| Story distribution | The planned list must still authorize the recipient at submission. My Story exclusions use current Signal connections. A reply grant requires a surviving list that permits replies. Story deletion and the exact 24-hour boundary revoke access. Existing group story and retry rules have separate checks. |
| Plaintext export | Publication compares eligible frames and media again under the database writer. A private staging directory moves to an unused sibling destination. Tests change the account, erase data, cancel from media progress and collide with an existing export. Snapshot comparison costs a second build. An unrelated change to exported data can require a retry. |
| Resource limits | [Continuity](System/Continuity.lean) proves preservation for arbitrary sequences starting within bounds. New automatic incoming attachments, stickers and previews count all outstanding jobs, including active jobs. Admission stops at 4,096 jobs or 2 GiB of estimated ciphertext. The pointer stays available for manual download. The importer counts the header and every frame against the parser's existing 2²⁶-record limit. |

The queue and import limits bound automatic backlog and work per import.
The separate aggregate check above counts additional data at admission.
Completion assumes the correct job cost is released.
The Swift tests check persisted occupancy after reopening the database.

The proofs concern model transitions. They rely on database transaction
semantics, authenticated protocol inputs, libsignal and the final transport
authorization callback. Cancellation is observed at explicit checkpoints.
Revocation cannot recall data already sent or exported. Export assumes a
trusted target directory and same-volume rename. Staging files remain
plaintext until successful cleanup or publication.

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
