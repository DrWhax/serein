/-!
# Incoming messages and permission changes: the model

What SignalCore does with an envelope from its arrival to its end (`MessageReceiver`), while
permissions change around it: accounts and groups are blocked and unblocked, our and others'
membership, administrators, announcement-only and terminated groups change, stories are turned
off, profile sharing and message requests change, and the app restarts.

* An envelope is cached, then acknowledged (`cache`). It is judged only when its turn comes
  (`process`), in one transaction with what it does, on the permissions **at that moment**.
* A group message whose group is unknown here, or older than the message says, is not judged: it
  waits (`GroupRefreshNeeded`), and nothing else is processed, until the group has been
  refreshed. If the group server cannot be asked, it waits a while and the others go on; after
  `refreshAttempts` failures it is judged on the stored state.
* `judge` is `dispatch` with `handleDataMessage`, `handleStoryMessage` and `groupDestination`:
  the same checks in the same order.

Accounts are numbers and we are account 0; account `a`'s 1:1 chat is `direct a`. What a message
says is abstracted to its kind. `done` (ghost) records, for every envelope that ended, what became
of it and the permissions it was judged on.
-/

namespace Receive

inductive Conv | direct (a : Nat) | group (g : Nat)
  deriving DecidableEq, Repr, Inhabited

/-- What the decrypted content is.
`message`: a chat message, or what a DataMessage does to another one (`MessageModifiers`, whose own
checks the Modifiers slice covers). `update`: a group change and nothing else. `call`: call
signalling. `retry`: a DecryptionErrorMessage. `none`: nothing, or a sender key alone. -/
inductive Kind | message | update | edit | story | typing | receipt | call | retry | sync | none
  deriving DecidableEq, Repr, Inhabited

structure Msg where
  /-- The envelope (unique). -/
  id : Nat
  src : Nat
  /-- Encrypted by a session or sender key (false: PlaintextContent). -/
  encrypted : Bool
  /-- It came by sealed sender. -/
  sealed : Bool
  /-- The envelope's `story` flag: the server let it in without our access key. -/
  storyFlag : Bool
  kind : Kind
  /-- The group it names, at the revision it claims. -/
  group : Option (Nat × Nat)
  /-- `storyContext`: a reply to a story. -/
  reply : Bool
  /-- A delete for everyone (allowed under the `story` flag). -/
  delete : Bool
  /-- It has a group context that does not say which group (no master key). -/
  keyless : Bool
  deriving DecidableEq, Repr, Inhabited

structure Grp where
  rev : Nat
  members : List Nat
  admins : List Nat
  announce : Bool
  terminated : Bool
  deriving DecidableEq, Repr, Inhabited

/-- The permissions stored here. -/
structure Perms where
  /-- Contacts blocked by service id, and by their number (`BlockedList`). -/
  blocked : List Nat
  blockedNumbers : List Nat
  blockedGroups : List Nat
  storiesOff : Bool
  /-- Contacts we share our profile with. -/
  shares : List Nat
  /-- Chats whose message request we accepted. -/
  accepted : List Conv
  groups : List (Nat × Grp)
  deriving DecidableEq, Repr, Inhabited

def Perms.group (p : Perms) (g : Nat) : Option Grp := (p.groups.find? (·.1 == g)).map (·.2)

/-- `BlockedList.contains(contact:)`. -/
def isBlocked (p : Perms) (a : Nat) : Bool := p.blocked.contains a || p.blockedNumbers.contains a

/-- `MessageReceiver.mayPost`. -/
def mayPost (g : Grp) (a : Nat) : Bool :=
  g.members.contains 0 && g.members.contains a && !g.terminated && (!g.announce || g.admins.contains a)

/-- `ConversationState.isAccepted`, for a chat that has messages and none of ours. -/
def isAccepted (p : Perms) : Conv → Bool
  | .direct a => p.accepted.contains (.direct a) || p.shares.contains a
  | .group g => p.accepted.contains (.group g)

/-- What judging an envelope comes to. -/
inductive Verdict
  /-- Not valid (an error is reported), or dropped without a word: nothing is kept. -/
  | invalid
  | drop
  /-- Its group must be refreshed first. -/
  | refresh (g : Nat)
  /-- Let in: the chat it goes into, and whether a delivery receipt is sent. -/
  | accept (c : Conv) (receipt : Bool)
  deriving DecidableEq, Repr, Inhabited

/-- `groupDestination`: a blocked group first, then whether the group must be refreshed, then who
may post. `sends`: whether the message, once in, is receipted. -/
def intoGroup (p : Perms) (m : Msg) (g rev : Nat) (refreshed sends : Bool) : Verdict :=
  if p.blockedGroups.contains g then .drop
  else
    let behind := match p.group g with
      | some st => decide (st.rev < rev)
      | none => true
    if behind && !refreshed then .refresh g
    else match p.group g with
      | some st => if mayPost st m.src then .accept (.group g) (sends && m.sealed && isAccepted p (.group g)) else .drop
      | none => .drop

/-- `dispatch`, in its order. -/
def judge (p : Perms) (m : Msg) (refreshed : Bool) : Verdict :=
  let ours := m.src == 0
  let data := m.kind == .message || m.kind == .update
  -- Unencrypted content is only ever a retry request.
  if !m.encrypted && m.kind != .retry then .invalid
  -- What names a group names it by its key (`checkGroupContexts`).
  else if m.keyless && (data || m.kind == .edit || m.kind == .story) then .invalid
  -- `story=true` carries a story, a group story reply or a delete.
  else if m.storyFlag && !(m.kind == .story || (data && ((m.reply && m.group.isSome) || m.delete))) then .invalid
  -- Stories and replies to them: none while off; outside a group only from someone we share with.
  else if !ours && (m.kind == .story || (data && m.reply)) && (p.storiesOff || (m.group.isNone && !p.shares.contains m.src)) then .drop
  else if !ours && isBlocked p m.src then .drop
  else
    let sends := m.kind == .message && !m.delete
    match m.kind with
    | .sync => if ours then .accept (.direct 0) false else .invalid
    | .message | .update =>
      if ours then .invalid
      else match m.group with
        | some (g, rev) => intoGroup p m g rev refreshed sends
        | none => .accept (.direct m.src) (sends && m.sealed && isAccepted p (.direct m.src))
    | .story =>
      match m.group with
      | some (g, rev) => intoGroup p m g rev refreshed false
      | none => if p.shares.contains m.src then .accept (.direct m.src) false else .drop
    | .edit =>
      match m.group with
      | some (g, _) => if (p.group g).isNone || p.blockedGroups.contains g then .drop else .accept (.group g) false
      | none => .accept (.direct m.src) false
    | .typing =>
      match m.group with
      | some (g, _) => match p.group g with
        | some st => if st.members.contains 0 && st.members.contains m.src && !st.terminated && !p.blockedGroups.contains g
            then .accept (.group g) false else .drop
        | none => .drop
      | none => .accept (.direct m.src) false
    | .receipt | .call | .retry => .accept (.direct m.src) false
    | .none => .drop

/-! ## The envelope's life -/

structure Env where
  msg : Msg
  /-- `unprocessed.attempts`: 1, and one more for every refresh that could not be made. -/
  attempts : Nat
  deriving DecidableEq, Repr, Inhabited

/-- `groupRefreshAttempts`. -/
def refreshAttempts : Nat := 4

/-- An envelope's end: what it was, the permissions it was judged on, whether its group had been
refreshed for it or given up on, and the verdict. -/
structure Done where
  msg : Msg
  perms : Perms
  refreshed : Bool
  verdict : Verdict
  deriving DecidableEq, Repr

structure S where
  perms : Perms
  /-- The cached envelopes (`unprocessed`), in the order they came. -/
  queue : List Env
  /-- A refresh is running, for this envelope and group (`groupPause`). -/
  waiting : Option (Nat × Nat)
  /-- The envelope whose group has just been refreshed for it (`processCachedNow(refreshed:)`). -/
  fresh : Option Nat
  /-- Envelopes whose refresh failed, waiting to be tried again (`deferred`). -/
  deferred : List Nat
  next : Nat
  /-- Ghost, newest first. -/
  done : List Done
  deriving Repr

def S.init (p : Perms) : S := ⟨p, [], none, none, [], 0, []⟩

inductive Ev
  /-- An envelope arrives: cached under the next number, then acknowledged. -/
  | arrive (m : Msg)
  /-- A cached envelope is processed (any of them: the proofs do not depend on the order; that
  production goes in the order of arrival is checked against `drain`, Trace.lean). -/
  | process (id : Nat)
  /-- The running refresh ends. `none`: the group server could not be asked. `some st`: it
  answered, and what is stored of the group is now `st` (nothing, if we never were in it). -/
  | refreshed (answer : Option (Option Grp))
  /-- A deferred envelope's wait is over. -/
  | wake (id : Nat)
  /-- The app stopped and started: only the cache survives. -/
  | restart
  /-- Permissions change: here, from another of our devices, or by a group change. -/
  | perms (p : Perms)
  deriving Repr

def setGroup (p : Perms) (g : Nat) : Option Grp → Perms
  | some st => { p with groups := (g, st) :: p.groups.filter (·.1 != g) }
  | none => { p with groups := p.groups.filter (·.1 != g) }

/-- `process`, on the permissions now: the envelope either waits for its group, or ends and
leaves the cache in the transaction that keeps what it did. -/
def judged (s : S) (e : Env) : S :=
  let r := s.fresh == some e.msg.id || decide (refreshAttempts < e.attempts)
  match judge s.perms e.msg r with
  | .refresh g => { s with waiting := some (e.msg.id, g), fresh := none }
  | v => { s with queue := s.queue.filter (·.msg.id != e.msg.id), done := ⟨e.msg, s.perms, r, v⟩ :: s.done }

def step (s : S) : Ev → S
  | .arrive m => { s with queue := s.queue ++ [⟨{ m with id := s.next }, 1⟩], next := s.next + 1 }
  | .process id =>
    if s.waiting.isSome || s.deferred.contains id then s
    else match s.queue.find? (·.msg.id == id) with
      | some e => judged s e
      | none => s
  | .refreshed answer =>
    match s.waiting with
    | none => s
    | some (id, g) =>
      match answer with
      | none => { s with waiting := none, deferred := id :: s.deferred,
                         queue := s.queue.map fun e => if e.msg.id == id then { e with attempts := e.attempts + 1 } else e }
      | some st => { s with waiting := none, fresh := some id, perms := setGroup s.perms g st }
  | .wake id => { s with deferred := s.deferred.filter (· != id) }
  | .restart => { s with waiting := none, fresh := none, deferred := [] }
  | .perms p => { s with perms := p }

def run (s : S) (evs : List Ev) : S := evs.foldl step s

inductive Reach : S → Prop
  | init (p : Perms) : Reach (S.init p)
  | step {s : S} (e : Ev) : Reach s → Reach (step s e)

end Receive
