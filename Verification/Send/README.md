# Send authorization: a Lean model, proofs, and conformance with production Swift

The third verification slice: what may reach the transport. It contains:

- a Lean 4 model of SignalCore's send authorization: the payload classifier
  (`OutgoingPayload.onlyRetracts`), the decision (`MessageSender.authorization`), a group send's
  recipients (`GroupSender.sendableRecipients`), and a send pipeline in which blocks and deletions
  can happen between a send's start and its submission;
- machine-checked proofs of the properties below;
- Swift tests that compare production's decisions with the model on random database states and
  random protobuf payloads, and a test of the submission boundary in the transport.

**The app is not formally verified.** The proofs are about the model; production's decisions
are compared with it on many cases, not proved.

```
Tools/verify-send.sh                 # everything
SKIP_SWIFT=1 Tools/verify-send.sh    # the Lean side only
```

## 1. The submission boundary

Every send path of `SocketManager` (`authenticatedRequest`, `unauthenticatedRequest`,
`sendMultiRecipient`) sets up its connection, then calls `authorize()`, then hands the request to
libsignal. `MessageSender` and `GroupSender` pass `MessageSender.authorization(...)` as
`authorize`, so the decision is a database read made immediately before submission, for every
attempt (and once more when the send starts). **Submission** is the call into libsignal after
that read. What was submitted is not recalled by a later block or deletion; the model's pipeline
has no such step.

## 2. What is modelled

| Model | Production |
|---|---|
| `Data` (`retract`, `extra`) | a DataMessage: does it have a `delete` or `adminDelete`; does it have any field beyond those and the envelope (timestamp, profile key, group context) |
| `Content.data / sent / content / other` | `Content.dataMessage`; `syncMessage.sent` (a transcript, or a recipient update, possibly carrying a story or an edit); `editMessage` / `storyMessage`; everything else (receipts, typing, calls, other syncs) |
| `Content.onlyRetracts` | `OutgoingPayload.onlyRetracts` |
| `Content.carries` | the specification of "message content" (production has no such function) |
| `authorized s t c ids` | `MessageSender.authorization(to:groupId:messageIds:retracting:)` |
| `recipients s g` | `GroupSender.sendableRecipients`: members not blocked by service id or number |
| `start`, `submit` | a send's first check (and, for a group, its recipients); each submission's check |

## 3. What is proved

| Theorem | Statement |
|---|---|
| `onlyRetracts_carries` | **The exemption needs no content**: a payload that qualifies as retraction-only carries no message content. |
| `onlyRetracts_extra` | Adding any content field (a body, attachments, …) to a delete disqualifies it. |
| `content_needs_live` | An authorized payload that carries content names only live (existing, unerased) messages. |
| `retraction_ignores_messages` | A retraction's authorization does not read the messages it names: **an otherwise authorized retraction is not refused because its local source was removed.** |
| `blocked_contact_refused`, `blocked_group_refused` | A direct payload to a contact blocked by id or number, or a group payload to a blocked group, is refused. |
| `group_ignores_contacts`, `direct_ignores_groups` | Direct and group blocking are separate decisions: a group payload's authorization never reads a contact's block, a direct one never a group's. |
| `recipients_mem` | A group send's recipients are exactly the members not blocked when it starts. |
| `step_out` | Only a submit step submits, and only what its own check authorized at that moment. |
| `submitAuthorized_holds` | **Forbidden content never submits**: every submission is authorized in the state at the boundary. |
| `contentNeedsSource_holds` | A submission carrying content names only live messages. |
| `retractionGoes_holds` | A started retraction to an unblocked target is submitted whatever happened to its messages. |
| `groupRecipients_holds` | A started group send chose exactly its unblocked members. |

**What the proofs are worth.** The classifier theorems (`onlyRetracts_carries`,
`onlyRetracts_extra`, `retraction_ignores_messages`, the blocking ones) are about the decision
production's functions are compared with. The pipeline theorems (`step_out` and the `_holds`
ones) follow from the model's structure — each submission is checked at its moment — and state
the boundary precisely; what ties production to them is the conformance of `authorization` and
the boundary test, not a proof.

## 4. Production changes made for this slice

**S1: a delete that carries content no longer qualifies as a retraction.** `onlyRetracts`
accepted any DataMessage with a `delete`, so a payload with a delete *and* a body or attachments
skipped the removed-message check. Now it must have nothing but the delete (or an admin delete)
and the envelope fields; a transcript must not carry a story or an edit. The comparison is with
the field-for-field rebuilt message, so unknown fields also disqualify. `adminDelete` now counts
as a retraction too (it had not, so an admin delete of a removed message would have been refused
if it named it).

**S2: contacts we blocked no longer receive our group messages** (upstream parity:
`getValidRecipients`, `getMessageRecipients` drop blocked recipients from every group send).
`GroupSender` chose all members. Now it leaves out members blocked by service id or number, when
the send starts, and reports them; a group message's send state then drops them, so it is not
left waiting (which the start-up repair would turn into "failed"). One `MessageSender.isBlocked`
serves both the direct check and the group's recipients.

## 5. What is only tested against Swift

`SendAuthorizationConformanceTests.randomDecisions` (SignalCore tests): 5,000 cases. Each sets
a real database's block lists (service ids, numbers, the group), four messages (live, erased,
or gone), a random target (a contact, ourselves, the group) and a random protobuf payload with
random fields, and compares production's `authorization` result, `onlyRetracts`, and group
recipients with the oracle. `productionRetractionsQualify`: the payloads production builds for a
delete for everyone, an admin delete and a story recipient update qualify, and the same delete
with a body does not. `SubmissionBoundaryTests`: each transport path refuses when `authorize`
throws.

## 6. Assumptions and limitations

- The pipeline (start, then submit, with anything in between) is modelled from the code; it is
  not run against production, which would need a server. Production's two checks are the same
  function (`authorization`), compared with the model; the boundary test shows the transport calls
  it before sending.
- A group member blocked after the send started is not taken out of that send (its payload is
  already encrypted for them); the group's own block is checked again at submission. Upstream
  chooses recipients once too.
- The original pipeline abstracts identity trust. Section 8 covers the final peer-key
  and approval check for single-recipient encrypted sends.
- "Content" is defined by the rig's list of fields (`randomData`); a field production adds later
  counts as content to `onlyRetracts` automatically (it is not in the rebuilt message).

## 7. Files

| File | Contents |
|---|---|
| `Send/Model.lean` | Payloads, the decision, recipients, the pipeline. |
| `Send/Props.lean`, `Send/Proofs.lean` | The properties and proofs. |
| `Send/Trace.lean`, `Main.lean` | Notation and the `oracle` (`decide`, `check`, `explore`). |
| `Audit.lean`, `audit-expected.txt`, `explore-expected.txt`, `traces/regressions.txt` | What the script compares. |

## Cross-slice async regressions

`CrossSliceSendTests` gates real sends after encryption and real attachment uploads through an
injected upload-form source. Blocking, deleting the source message, or changing the peer identity
while suspended must prevent submission. An allowed retry after unblocking must succeed.
Encryption now captures the peer identity in its transaction; authorization checks that exact
key again at submission, even if a different key has since been approved. Group distribution
also uses this direct-send boundary. Group-key generation/reset checks remain in the Group slice.

The same suite tests real group sends followed by membership removal or group blocking before
resend, and a retained Messenger after account replacement/logout. `Send/Nonvacuity.lean`
independently checks positive model behavior.

## 8. Held encrypted sends and retries

[Submission.lean](Send/Submission.lean) models the final database read for an encrypted
send to a single peer, including an individual send within a group. A held request fixes
the peer, key used for encryption and either a new body or a retry device and payload.
The database view at submission can differ arbitrarily from the earlier view. The proof
assumes a consistent read, a non-self destination and correctly captured request fields.

| Theorem | Guarantee |
|---|---|
| `permits_iff` | The decision accepts exactly the requests satisfying the row-level conditions in `Eligible`. This includes positive behavior. |
| `identity_iff`, `member_iff` | The key must match a trusted row. Ordinary group content requires current membership. |
| `grant_for_encryption_key`, `replaced_key_refused` | In a reachable identity state, any approval or verification used belongs to that key. A user grant implies a matching review. A different key fails even when approved. |
| `live_sources` | Every source ID named by a content-bearing payload is live. A pure retraction can omit this check. |
| `retry_provenance` | In a reachable log, the requester is unblocked, its device previously received the exact payload, the time bound holds, and a distribution-list story still has an eligible list. |

Group sends use the group's block state at the final read. A retry additionally checks
the requesting contact. The retry limiter applies at admission. The last read repeats the
lookup without consuming another attempt. The model uses a stable, injective token for
the full immutable payload context, including bytes, flags, group and ordered source IDs.
This encoding and the binding between the request and captured ciphertext are assumptions.

### Libsignal interface and upgrade checks

[LibsignalContract.lean](Send/LibsignalContract.lean) specifies the host's outgoing
`IdentityKeyStore` callbacks for a peer with well-formed rows. `first_contact` allows
initial key establishment. `persisted_and_trusted` requires both a matching stored key and
a positive trust decision for a held send. `submission_preserves_key` links the captured
and final keys even when there have been intervening changes. It does not assert continuous
trust between those reads.

`SubmissionConformanceTests.heldSubmissions` holds the Swift authorization closure across
database changes. The test compares three outputs per case with `oracle submission` in
this order: permission to submit, stored key match, outgoing trust. The input format is
`group retract log contactBlock groupBlock member erased key`. Six boolean fields,
four log states (fresh, retry, receipt, reused ID with different urgency) and four
identity states (same, replaced and approved, unverified, missing) give 1,024 cases.
The matrix covers these combinations only. The existing Send, Identity and Resend suites
cover additional payloads, approval timing, retry limits and story policy.

Run `Tools/verify-send.sh` after rebuilding with a new libsignal revision. Lake uses local
path dependencies on Identity, Group and Resend. The Send audit also hashes imported
definitions used by the theorem statements. Compare changes with each affected model's
own audit before refreshing the baseline.

The Swift test calls the host store through the libsignal interface. It does not establish
which callbacks the compiled library invokes. Section 8 excludes account changes, malformed
store rows, self sends, group updates, multi-recipient sender-key sends, network delivery,
and the Swift and libsignal machine code.

## 9. Group fan-out and rotation

[Fanout.lean](Send/Fanout.lean) connects the [Group state machine](../Group/README.md) to
the final Send decision. The model distinguishes three points in time.

1. **Planning.** `Group.planOf` partitions the requested accounts against local membership.
   The caller excludes self and filters blocked contacts from both lists. Only a group
   update can have an outside audience. Those recipients receive individual sends.
2. **Distribution and encryption.** Planning reserves devices before delivery. A key
   distribution is an individual send with a captured peer identity and no source message
   IDs. At encryption the sender-key generation must still be current, free of a reset
   request, and reserved only for current members.
3. **Submission.** The multi-recipient check repeats the sender-key check, verifies every
   addressed account's membership, and checks the group's block and source messages.
   This applies even to an update. A pure retraction can name a removed source.

### Proofs

| Theorem | Guarantee |
|---|---|
| `plan_inside`, `plan_outside`, `outside_update_only` | Planning filters contacts on both routes. A non-member can receive only an individually encrypted update. |
| `multi_iff`, `individual_iff`, `source_iff` | The decisions allow exactly the requests satisfying their respective conditions, including valid sends. |
| `individual_agrees` | On a consistent membership snapshot, individual delivery other than an update agrees with the single-peer model in section 8. |
| `holders_current`, `submission_authorized` | For every reachable Group state, all holders of the generation used for an allowed send are members, including holders outside this request's address list. |
| `rotation_retires`, `stale_refused`, `rotating_plan_refuses_old` | A pending reset prevents submission. A plan that rotates invalidates every earlier generation. |
| `submission_output`, `emitted_authorized` | A ready member-only job emits exactly its addressed batch if authorized and nothing otherwise. Every recipient and the key's holders satisfy the membership rule, and content names only live sources. |
| `distribution_authorized`, `distribute_reachable`, `submit_reachable` | A key goes only to a member with the matching trusted identity in an unblocked group. Both gated transitions preserve Group reachability. |

[FanoutCases.lean](Send/FanoutCases.lean) checks a concrete sequence in the kernel.
An overlapping plan reserves a device for a third account, then that account leaves.
The original two-member send is refused. Replanning rotates the key. After fresh
distributions the two remaining members receive the content in the model.

### Swift comparison

`FanoutConformanceTests.groupFanout` runs through `Tools/verify-send.sh`. It compares
3,456 cases using the real database, generation IDs, reservation and delivery methods,
and held authorization closures.

- Six histories cover a stable key, an additional reservation, confirmed delivery,
  a requested reset, a retired generation and a fresh send after rotation.
- The test varies three payload kinds, eight membership subsets, contact and group
  blocks independently, three source states, and matching or different peer keys.
- Observations include generation equality, authorization at encryption and submission,
  the two individual decisions, both planned audiences and reserved and delivered devices.

The oracle takes `history kind membershipMask contactBlocked groupBlocked source keyMatches`.
Run these examples from `Verification/Send` after building.

```sh
printf 'steady message 7 0 0 live 1\nreserved update 3 0 0 live 1\nfresh retract 6 0 0 gone 1\n' | .lake/build/bin/oracle fanout
```

### Scope

The plan and final decision are separate observations. For example, a contact block
introduced after planning does not itself revoke an already prepared group batch.
The model assumes a consistent database read, correct payload classification, and a
generation token bound to the encryption operation. It uses local membership and the
Group model's device and holder abstractions. The caller chooses the route and binds
the packet to its job. Endorsements, network delivery, scheduling and retries after a
refusal are outside this comparison. The tests exercise Swift decisions locally.
