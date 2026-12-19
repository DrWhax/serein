#!/bin/sh
# Verifies the model of incoming messages under changing permissions (Verification/Receive) and its
# conformance with the production SignalCore, in one go:
#   1. no `sorry`, `admit`, axioms or other escape hatches in the Lean sources;
#   2. `lake build`: the kernel checks every proof;
#   3. the audit: property definitions, a hash of every definition the theorem statements depend
#      on (transitively), and the theorem statements must equal audit-expected.txt, and every
#      theorem may depend only on propext, Classical.choice and Quot.sound;
#   4. the explorer's verdict per property (fixed seed) must equal explore-expected.txt;
#   5. Swift: MessageReceiver.dispatch's decisions (on a real database), and whole runs of the receive
#      pipeline with envelopes encrypted by libsignal while permissions change, against the Lean
#      oracle (SEREIN_RECEIVE_CASES decisions, default 3000, and a fifteenth as many runs), and the
#      permission changes the app makes (ReceivePermissionTests);
#   6. mutants: each check weakened in production must make step 5 fail. Each is applied to the
#      working tree and the file restored afterwards (also on interrupt).
#
#   Tools/verify-receive.sh                    everything
#   SKIP_SWIFT=1 Tools/verify-receive.sh       only the Lean side
#   SKIP_MUTANTS=1 Tools/verify-receive.sh     without step 6
#   ONLY='<part of a name>' Tools/verify-receive.sh   only those mutants
#   UPDATE_EXPECTED=1 Tools/verify-receive.sh  rewrite the expected files (review the diff!)
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
dir="$root/Verification/Receive"
cd "$dir"

if ! command -v lake >/dev/null 2>&1 && [ -f "$HOME/.elan/env" ]; then . "$HOME/.elan/env"; fi
command -v lake >/dev/null 2>&1 || { echo "error: Lean is not installed (brew install elan-init)" >&2; exit 1; }
echo "toolchain: $(cat lean-toolchain)"

echo "== 1. escape hatches"
if grep -rnE '\b(sorry|admit|native_decide|implemented_by|extern|unsafe|axiom)\b|skipKernelTC|ofReduceBool|debug\.' \
     --include='*.lean' Receive Main.lean Receive.lean Audit.lean; then
  echo "error: forbidden construct (above)" >&2; exit 1
fi
echo "none"

echo "== 2. lake build (the kernel checks every proof)"
if ! lake build > /dev/null 2>&1; then lake build; exit 1; fi
echo "ok"

echo "== 3. audit: definitions, statements, axioms"
tmp=$(mktemp -d)
backup="$tmp/backup"
mutated=""
restore() { if [ -n "$mutated" ]; then cp "$backup" "$mutated"; mutated=""; fi; }
trap 'restore; rm -rf "$tmp"' EXIT
trap 'restore; rm -rf "$tmp"; exit 130' INT TERM
if ! lake env lean Audit.lean > "$tmp/audit" 2>&1; then cat "$tmp/audit" >&2; exit 1; fi
if [ "${UPDATE_EXPECTED:-}" = 1 ]; then cp "$tmp/audit" audit-expected.txt; fi
if ! diff -u audit-expected.txt "$tmp/audit"; then
  echo "error: definitions or theorem statements changed (review, then UPDATE_EXPECTED=1)" >&2; exit 1
fi
total=$(grep -c ' depends on axioms: ' "$tmp/audit")
bad=$(grep ' depends on axioms: ' "$tmp/audit" | sed 's/.* depends on axioms: \[\(.*\)\]$/\1/' | tr ',' '\n' | tr -d ' ' \
      | grep -vxE '(propext|Classical\.choice|Quot\.sound)?' || true)
if [ -n "$bad" ] || [ "$total" -eq 0 ]; then
  echo "error: unexpected axioms:" >&2; echo "$bad" >&2; exit 1
fi
echo "$total theorems; axioms used: propext, Classical.choice, Quot.sound; $(grep -m1 ' definitions$' "$tmp/audit") in the audited closure"

echo "== 4. explorer verdicts (40000 random runs of 60 events, seed 2026)"
./.lake/build/bin/oracle explore 2026 40000 60 > "$tmp/explore-raw"
grep -E '^(OK|FAIL)' "$tmp/explore-raw" | sed -E 's/^(OK|FAIL) ([A-Za-z0-9-]+).*/\2 \1/' > "$tmp/explore"
if [ "${UPDATE_EXPECTED:-}" = 1 ]; then cp "$tmp/explore" explore-expected.txt; fi
if ! diff -u explore-expected.txt "$tmp/explore"; then
  echo "error: a property's verdict changed (review, then UPDATE_EXPECTED=1)" >&2; exit 1
fi
echo "$(grep -c ' OK$' explore-expected.txt) hold, $(grep -c ' FAIL$' explore-expected.txt) falsified"

if [ "${SKIP_SWIFT:-}" = 1 ]; then echo "== 5. Swift: skipped"; exit 0; fi
oracle="$dir/.lake/build/bin/oracle"
cd "$root/Packages/SignalCore"

echo "== 5. Swift: decisions and runs against the oracle"
status=0
SEREIN_RECEIVE_ORACLE="$oracle" SEREIN_RECEIVE_CASES="${SEREIN_RECEIVE_CASES:-3000}" \
  swift test --filter 'ReceiveConformanceTests|ReceivePermissionTests' > "$tmp/swift" 2>&1 || status=$?
grep -E 'Test run|passed after|failed after|disagree|model |no run had' "$tmp/swift" | tail -40
[ "$status" -eq 0 ] || exit "$status"

if [ "${SKIP_MUTANTS:-}" = 1 ]; then echo "== 6. mutants: skipped"; exit 0; fi
echo "== 6. mutants: each planted bug must make production and the model disagree"
killed=0
# mutant <name> <file> <perl substitution> [what must fail]
mutant() {
  name="$1"
  case "$name" in *"${ONLY:-}"*) ;; *) return ;; esac
  file="$root/Packages/SignalCore/Sources/SignalCore/$2"; expr="$3"; expect="${4:-disagree.* at step}"
  cp "$file" "$backup"
  mutated="$file"
  perl -0pi -e "$expr" "$file"
  if cmp -s "$file" "$backup"; then echo "error: mutant '$name' did not apply" >&2; exit 1; fi
  if [ "${DRY_RUN:-}" = 1 ]; then restore; echo "applies: $name"; return; fi
  SEREIN_RECEIVE_ORACLE="$oracle" SEREIN_RECEIVE_CASES=900 \
    swift test --filter 'ReceiveConformanceTests|ReceivePermissionTests' > "$tmp/mutant" 2>&1 && survived=1 || survived=0
  restore
  if [ "$survived" = 1 ]; then echo "error: mutant '$name' survived the conformance tests" >&2; exit 1; fi
  if ! grep -qE "$expect" "$tmp/mutant"; then
    echo "error: mutant '$name' failed, but not as expected (did it build?)" >&2; grep -E 'error:|✘' "$tmp/mutant" | cut -c1-300 | head -20 >&2; exit 1
  fi
  killed=$((killed + 1))
  echo "killed: $name — $(grep -m1 -E "$expect" "$tmp/mutant" | sed 's/^[^a-zA-Z]*//' | cut -c1-120)"
}
receiver=Messaging/MessageReceiver.swift
gate=Messaging/GroupMessageGate.swift
state=Messaging/ConversationState.swift
lists=StorageService/StorageLocal.swift

# The decision.
mutant "a blocked sender gets through" $receiver \
  's/if !fromOurDevice, try BlockedList\.contains\(db, contact: d\.sender\) \{ return events \}//'
mutant "a block by number alone does not count" $lists \
  's/return try number\.map \{ try numbers\.blockedAt\(db, \$0\)\.blocked \} \?\? false/return number == nil \&\& false/'
mutant "someone who is not a member posts" $gate 's/state\.isMember\(ourAci\), state\.isMember\(sender\), !state\.terminated/state.isMember(ourAci), !state.terminated/'
mutant "messages of a group we left get in" $gate 's/state\.isMember\(ourAci\), state\.isMember\(sender\), !state\.terminated/state.isMember(sender), !state.terminated/'
mutant "a terminated group goes on" $gate 's/state\.isMember\(sender\), !state\.terminated else/state.isMember(sender) else/'
mutant "anyone posts in an announcement group" $gate 's/return !state\.announcementsOnly \|\| state\.isAdmin\(sender\)/return true/'
mutant "a blocked group is refreshed" $gate 's/        if try BlockedList\.groups\.blockedAt\(db, keys\.groupId\.base64EncodedString\(\)\)\.blocked \{ return nil \}\n//'
mutant "a message from a newer revision is judged on the old group" $gate 's/Int\(g\.revision\) > \$0\.revision/Int(g.revision) < 0 \&\& \$0.revision < 0/'
mutant "a message already refreshed for waits again" $gate 's/if behind, !groupRefreshed, groupRefresher != nil/if behind, groupRefresher != nil/'
mutant "unencrypted content is accepted" $receiver 's/if !d\.wasEncrypted \{/if !d.wasEncrypted, c.content == nil {/'
mutant "anything comes in as a story" $receiver 's/guard isStory \|\| isGroupStoryReply \|\| data\?\.hasDelete == true else/guard isStory || isGroupStoryReply || data != nil else/'
mutant "stories come in while they are off" $receiver 's/if try InboundLimits\.storiesDisabled\(db\) \{ return events \}//'
mutant "anyone replies to stories" $receiver 's/if !isGroup, try !InboundLimits\.sharesProfile\(db, sender: d\.sender\) \{ return events \}/_ = isGroup/'
mutant "a group context needs no key" $receiver 's/guard g\.masterKey\.count == 32 else \{ throw/guard g.masterKey.count >= 0 else { throw/'
mutant "anyone sends syncs" $receiver 's/guard fromOurDevice else \{ throw ReceiveError\.invalidEnvelope\("SyncMessage from \\\(d\.sender\)"\) \}//'
mutant "someone outside a group types in it" $receiver 's/state\.isMember\(account\.aci\), state\.isMember\(d\.sender\),\n/state.isMember(account.aci),\n/'
mutant "a blocked group types" $receiver 's/!state\.terminated, try !BlockedList\.groups\.blockedAt\(db, t\.groupID\.base64EncodedString\(\)\)\.blocked else/!state.terminated else/'
mutant "a blocked group is edited" $receiver 's/(An edit for a blocked group is dropped[^\n]*\n            if try )MessageModifiers\.isBlocked\(db, conversationId: conversation, sender: d\.sender\)/$1MessageModifiers.isBlocked(db, conversationId: "", sender: d.sender)/'
mutant "a message request is told its message arrived" $receiver 's/let sendsReceipt = try d\.sealed && ConversationState\.isAccepted\([^\n]*\)\n/let sendsReceipt = d.sealed\n/'
mutant "an unsealed message gets a receipt" $receiver 's/let sendsReceipt = try d\.sealed && /let sendsReceipt = try /'

# The lifecycle.
mutant "a block waits for the next start" $receiver \
  's/if !fromOurDevice, try BlockedList\.contains\(db, contact: d\.sender\) \{ return events \}/let known = try known.withLock { k in if k[d.sender] == nil { k[d.sender] = try BlockedList.contains(db, contact: d.sender) }; return k[d.sender] == true }\n        if !fromOurDevice, known { return events }/; s/    let groupPause = Mutex\(false\)/    let groupPause = Mutex(false)\n    let known = Mutex<[String: Bool]>([:])/'
mutant "a message that ended stays cached" $receiver 's/(let events = try self\.decryptAndDispatch[^\n]*\n) *try db\.execute\(sql: "DELETE FROM unprocessed WHERE id = \?", arguments: \[id\]\)\n/$1/'
mutant "a message is judged on the old group after one failure" $receiver 's/attempts > Self\.groupRefreshAttempts/attempts > 1/'
mutant "a message arriving during a refresh does not wait" $receiver 's/        if groupPause\.withLock\(\{ \$0 \}\) \{ return \}\n        process/        process/'
mutant "a deferred message is tried at every pass" $receiver 's/            if waiting\.contains\(id\) \{ continue \}\n/            _ = waiting\n/'
mutant "a deferred message is never tried again" $receiver 's/self\.deferred\.withLock \{ _ = \$0\.remove\(heldId\) \}/self.deferred.withLock { _ = \$0.contains(heldId) }/'
mutant "the newest is processed first" $receiver 's/SELECT \* FROM unprocessed ORDER BY receivedAtCounter"/SELECT * FROM unprocessed ORDER BY receivedAtCounter DESC"/'

# The changes themselves.
mutant "unblocking leaves the number blocked" $state \
  's/(!e164\.isEmpty) \{/$1, blocked {/' 'blockingStopsMessagesAndUnblockingLetsThemIn\(\) recorded'
mutant "the Blocked sync compares ids alone" $receiver \
  's/let block = acis\.contains\(id\) \|\| [^\n]*/let block = acis.contains(id)/' 'thePhonesBlockedListWorksByNumberToo\(\) recorded'
mutant "a quote may name any group" $receiver \
  's/guard q\.hasGroupID, !q\.groupID\.isEmpty else \{ return true \}/guard q.hasGroupID, q.groupID.isEmpty else { return true }/' 'onlyAPrivateReplyToOurGroupMessageMayNameAGroup\(\) recorded'
[ "${DRY_RUN:-}" = 1 ] || echo "$killed mutants killed"
