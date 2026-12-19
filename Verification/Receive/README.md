# Incoming messages under changing permissions

The fourteenth verification slice: what an incoming envelope may do, from its arrival to its end,
while the permissions it depends on change. Contacts and groups are blocked and unblocked, people
join and leave groups, administrators change, stories are turned off, message requests are
accepted. The envelope may be cached, waiting for its group, put off after a failed refresh, or
tried again after a restart when that happens. It contains a Lean 4 model of `MessageReceiver`,
machine-checked proofs, Swift tests that compare production with the model, and mutants.

**The app is not formally verified.** The proofs are about the model.

```
Tools/verify-receive.sh                 # everything
SKIP_MUTANTS=1 Tools/verify-receive.sh
SKIP_SWIFT=1 Tools/verify-receive.sh    # the Lean side only
```

## 1. When a permission change takes effect

**At once, for everything that has not ended.** An envelope is judged when it is processed, in the
transaction that stores what it does, on the permissions stored at that moment. Nothing is decided
when it arrives. So a message that was cached before its sender was blocked is dropped, and one
that waited for its group is judged on the group as refreshed. What was let in before the change
stays (upstream does the same).

The decision (`judge`), in production's order:

| Check | Applies to |
|---|---|
| Encrypted, unless it is a retry request | everything |
| A group is named by its 32-byte master key | messages, edits, stories |
| The `story` flag only on a story, a group story reply or a delete | everything |
| Stories are on; outside a group, we share our profile with the sender | stories and story replies |
| The sender is not blocked, by service id or by number | everything but our own devices |
| Only our own devices send syncs, and they send no messages | syncs, messages |
| The group is not blocked; it is refreshed if the message names a newer revision; then we and the sender are members, it is not terminated, and the sender is an administrator if only they may post | messages, group updates, stories |
| We have the group, and it is not blocked | edits |
| Both are members of a group that is neither terminated nor blocked | typing |
| A delivery receipt only for a sealed message in an accepted chat | messages |

## 2. What is proved

| Theorem | Statement |
|---|---|
| `judge_authorized` | **What is let in is authorized**: never from a blocked contact, always into its own chat, and into a group only from someone who may post there. A receipt goes only to an accepted chat, for a sealed message. |
| `judge_current`, `ended_current` | A message is let in on a group older than it names only if the group was just refreshed for it, or could not be refreshed `refreshAttempts` (4) times. |
| `ended_authorized`, `step_done` | **Judged on the permissions of the moment**: whatever ends in a step ended by the decision on the permissions at that step, whatever they were when it arrived or while it waited. |
| `blocked_stays_out` | **Once a contact is blocked, nothing of theirs gets in until they are unblocked**, over any run: not what was cached, waiting for its group, or tried again after a restart. |
| `shut_stays_out` | **Once someone may not post in a group, nothing they post gets into it until they may again**: they or we left or were removed, it was blocked or terminated, or only administrators may post. |
| `reach_once`, `ended_not_again` | Every envelope is cached or has ended, never both. It ends at most once and none is lost, through refreshes, failures and restarts. |
| `waiting_holds` | Nothing is judged while a group is being refreshed. |
| `run_done` | The lemma the two "stays out" theorems come from: a condition on the permissions that a run keeps holds for everything that ends in it. |

**What the proofs are worth.** `judge_authorized` is about the function production's decisions are
compared with. The theorems over runs follow from one design fact, that the decision is made at
the end and not at arrival, and the run comparison ties production to it. `Regression.lean` checks
that the properties reject a message kept on the permissions of its arrival, and an envelope lost.

## 3. Production changes made for this slice

Upstream (Signal-Desktop) is the reference.

- **I1: a contact blocked by number alone is blocked.** Only the service id was looked at, so a
  block that came by number (an old or imported one) did not count, here or when sending. Blocking
  and unblocking now change both lists, and the phone's Blocked sync is compared as a whole.
- **I2: a group context without a master key is refused** (upstream: "groupV2 context without
  masterKey"). It counted as a group for the story checks and as a 1:1 message after them. With it,
  a sender without our access key could use the story endpoint to put a message in our 1:1 chat.
- **I3: delivery receipts** go only to accepted chats, for sealed messages. A message request was
  answered with a receipt, which told the sender we are there.
- **I4: a quote that names a group** is dropped unless it is a private reply to our own message.
- **I5: an envelope put off after a failed refresh** is released by its own timer. It was compared
  with the wall clock, so a clock set back could hold it until the next start.

## 4. What is only tested against Swift

`ReceiveConformanceTests` (SignalCore):
- **`decisions`**: 3,000 random messages of every kind on random permissions, through
  `MessageReceiver.dispatch` on a real database. The answer is read from what it did: the events,
  the chat it went into, the receipt queued.
- **`runs`**: 200 runs of 30 to 45 events through the pipeline itself (`handleIncoming`,
  `processCachedNow`, `refreshGroup`), with envelopes encrypted by libsignal, sealed and not. The
  group server answers, answers something else, or fails (in some runs nearly always). Permissions
  change between events, and the receiver restarts. After every event the cache, its attempts and
  the refresh under way are compared with the model. At the end so are what became of every
  envelope and the order in which they were let in.

`ReceivePermissionTests`: the permission changes as the app makes them (a block, an unblock, a
Blocked sync), the group contexts without a key, and the quotes.

30 mutants (step 6), each of which must fail step 5: every check in the table removed or weakened,
blocks read once, envelopes kept, dropped, reordered or processed too early, and the changes of §3
undone.

## 5. Assumptions and limitations

- **As upstream, not stricter:** an edit in a group is checked for a group we have that is not
  blocked, not for membership; the modifier's own checks come after (Modifiers slice). A blocked
  sender's sender key is still stored. A message that names no newer revision is judged on the
  group stored here, even if the server has since removed its sender.
- After four failed refreshes a message is judged on the stored group. That is production's rule,
  and the theorems say so.
- Permissions are changed between events. That a change cannot fall inside a decision rests on the
  database: the decision and what it stores are one write transaction. This is not modelled.
- Envelopes that do not decrypt, the retry requests sent for them, and what happens when the parser
  is unavailable are not modelled. Neither is the content of a message.
- What a kind does once it is let in is another slice's (Modifiers, Media, Attachments,
  CallBoundary) or only tested.
- Whether a chat is accepted is modelled for a chat that has messages and none of ours. The other
  ways (`ConversationState.isAccepted`) are only tested.
- That the group server's answer is what the group is, is the group service's to check.

## 6. Files

`Receive/Model.lean`, `Receive/Props.lean`, `Receive/Proofs.lean`, `Receive/Regression.lean` and
`Receive/Nonvacuity.lean` (cases the kernel evaluates), `Receive/Trace.lean`, `Main.lean` (the
`oracle`: `judge`, `run`, `explore`), `Audit.lean`, `audit-expected.txt`, `explore-expected.txt`.
