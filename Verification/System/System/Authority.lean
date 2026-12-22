import System.Submission
import System.RequestRecovery
import Queue.Lifecycle

namespace SereinSystem.Authority

-- Opaque equality tokens represent the encrypted bytes, key and row IDs.
structure Device where
  account : Nat
  device : Nat
  identity : Nat
  bytes : Nat
  deriving DecidableEq

structure Attempt where
  payload : Nat
  targets : List Device
  rows : List Nat
  generation : Nat
  deriving DecidableEq

structure Live where
  key : Nat → Option Nat
  member : Nat → Bool
  readable : Nat → Bool
  generation : Nat

def authorize (s : Live) (a : Attempt) :=
  a.generation == s.generation && a.rows.all s.readable &&
  a.targets.all (fun d => s.member d.account && s.key d.account == some d.identity)

def submit (s : Live) (a : Attempt) := if authorize s a then some a else none

theorem bound (s : Live) (held wire : Attempt) (ok : submit s held = some wire) :
    wire = held ∧ wire.generation = s.generation ∧
    (∀ id ∈ wire.rows, s.readable id) ∧
    ∀ d ∈ wire.targets, s.member d.account ∧ s.key d.account = some d.identity := by
  simp [submit,authorize] at ok
  grind

-- The producer is opaque. Each requested account/device pair supplies
-- exactly one identity and wire value in the same order, including repeats.
def prepare (produce : Nat → Nat → Nat → Nat → Nat) (payload generation : Nat)
    (rows : List Nat) (target : List (Nat × Nat)) (key : Nat → Nat) : Attempt :=
  ⟨payload, target.map (fun (p,d) => ⟨p,d,key p,produce payload p d (key p)⟩),rows,generation⟩

theorem wire_projection (produce : Nat → Nat → Nat → Nat → Nat) (payload generation : Nat)
    (rows : List Nat) (target : List (Nat × Nat)) (key : Nat → Nat)
    (now : Live) (wire : Attempt)
    (ok : submit now (prepare produce payload generation rows target key) = some wire) :
    wire.payload = payload ∧ wire.rows = rows ∧ wire.generation = generation ∧
    wire.targets.map (fun d => (d.account,d.device)) = target ∧
    ∀ d ∈ wire.targets, now.key d.account = some d.identity ∧
      d.bytes = produce payload d.account d.device d.identity := by
  obtain ⟨rfl,_,_,keys⟩ := bound _ _ _ ok
  refine ⟨rfl,rfl,rfl,?_,?_⟩
  · simp [prepare,List.map_map,Function.comp_def]
  intro d hd
  refine ⟨(keys d hd).2,?_⟩
  simp only [prepare,List.mem_map] at hd
  obtain ⟨⟨p,i⟩,_,rfl⟩ := hd
  rfl

theorem changed_identity (s : Live) (a : Attempt) (d : Device) (h : d ∈ a.targets)
    (changed : s.key d.account ≠ some d.identity) : submit s a = none := by
  cases e : submit s a with
  | none => rfl
  | some wire =>
    obtain ⟨rfl,_,_,all⟩ := bound _ _ _ e
    exact False.elim (changed (all _ h).2)

-- Serialized transactions. No change can be installed between the group
-- check and the insert. Only a committed consumption can produce an event.
structure Inbox where
  permissions : Receive.Perms
  pending : Bool
  stored : Bool


def consume (s : Inbox) (j : Composition.Job) (commit : Bool) : Inbox × Bool :=
  if s.pending && commit then
    let accepted := Composition.admitted {j with atReceive := s.permissions}
    ({s with pending := false, stored := s.stored || accepted}, accepted)
  else (s,false)

theorem same_snapshot (s : Inbox) (j : Composition.Job) (commit : Bool)
    (yes : (consume s j commit).2) :
    commit ∧ s.pending ∧ (consume s j commit).1.stored ∧
    (consume s j commit).1.permissions = s.permissions ∧
    Receive.postable s.permissions j.hold.group j.hold.peer := by
  unfold consume at *
  split at yes
  · rename_i h
    rw [ite_eq_left h]
    obtain ⟨p,c⟩ := Bool.and_eq_true _ _ |>.mp h
    exact ⟨c,p, Bool.or_eq_true _ _ |>.mpr (.inr yes),rfl,
      (Composition.origin {j with atReceive := s.permissions} yes).2⟩
  · contradiction

theorem once (s : Inbox) (j j' : Composition.Job) :
    consume s j false = (s,false) ∧
    consume (consume s j true).1 j' true = ((consume s j true).1,false) := by
  cases h : s.pending <;> simp [consume,h]

structure Notice where
  account : Nat
  device : Nat
  identity : Nat
  generation : Nat
  message : Nat
  content : Nat
  settings : Nat
  deriving DecidableEq

structure Snapshot where
  row : Option Notice
  now : Nat
  deadline : Option Nat
  eligible : Bool

def available (s : Snapshot) :=
  s.eligible && !(s.deadline.any fun t => decide (t ≤ s.now))

def current (held : Notice) (s : Snapshot) :=
  available s && decide (s.row = some held) && held.settings != 0

inductive Callback where | enqueue | flush | post | completion | click

def deliver (held : Notice) (s : Snapshot) (_ : Callback) :=
  if current held s then some held else none

theorem exact_notice (held n : Notice) (s : Snapshot) (e : Callback)
    (posted : deliver held s e = some n) :
    n = held ∧ s.row = some n ∧ s.eligible ∧ n.settings ≠ 0 ∧
      ∀ t, s.deadline = some t → s.now < t := by
  simp [deliver,current,available] at posted
  rcases posted with ⟨⟨⟨⟨yes,expiry⟩,row⟩,settings⟩,rfl⟩
  refine ⟨rfl,row,yes,settings,?_⟩
  intro t ht
  simp [ht] at expiry
  exact expiry

theorem invalidated (h : Notice) (s : Snapshot) (e : Callback)
    (changed : s.row ≠ some h ∨ s.eligible = false ∨ ∃ t, s.deadline = some t ∧ t ≤ s.now) :
    deliver h s e = none := by
  cases p : deliver h s e with
  | none => rfl
  | some n =>
    obtain ⟨rfl,a,b,_,d⟩ := exact_notice _ _ _ _ p
    grind

inductive Item where | body | remote | admin deriving DecidableEq
inductive Imported where | text | erased | absent deriving DecidableEq

-- Desktop import.preload.ts checks strict expiry at import. The current
-- visibility check is inclusive at the deadline.
def restore (item : Item) (now : Nat) (deadline : Option Nat) : Imported :=
  if deadline.any (· < now) then .absent else if item = .body then .text else .erased

theorem erased (item : Item) (now : Nat) (expiry : Option Nat) (h : item ≠ .body) :
    restore item now expiry ≠ .text := by simp [restore,h]; split <;> simp

theorem historical (now : Nat) :
    restore .body now none = .text ∧ restore .body now (some now) = .text ∧
    restore .body (now+1) (some now) = .absent := by simp [restore]

open RequestRecovery
structure Response where
  owner : Nat
  peer : Nat
  action : Transitions.Request
  authenticated : Bool

def receive (s : Row) (e : Response) :=
  if e.authenticated && e.owner == s.owner && e.peer == s.peer then write s e.action else s

theorem history (s : Row) (events : List Response) :
    let t := events.foldl receive s
    t.owner = s.owner ∧ t.peer = s.peer ∧ (t.message → s.message) ∧
    (grant t s.owner s.peer → grant s s.owner s.peer ∨
      ∃ e ∈ events, e.authenticated ∧ e.owner = s.owner ∧ e.peer = s.peer ∧ e.action = .accept) := by
  induction events generalizing s with
  | nil => simp
  | cons e es ih =>
    simp only [List.foldl_cons]
    have step : (receive s e).owner = s.owner ∧ (receive s e).peer = s.peer ∧
        ((receive s e).message → s.message) ∧
        (grant (receive s e) s.owner s.peer → grant s s.owner s.peer ∨
          e.authenticated ∧ e.owner = s.owner ∧ e.peer = s.peer ∧ e.action = .accept) := by
      unfold receive
      split
      · rename_i h
        simp only [Bool.and_eq_true,beq_iff_eq] at h
        have a := RequestRecovery.authority e.action s [.durable] s.owner s.peer
        simp [reopen] at a
        grind
      · simp; exact Or.inl
    have tail := ih (receive s e)
    simp only [step.1,step.2.1,List.mem_cons] at tail ⊢
    grind

-- Keep committed deliveries in their original order. An intervening local
-- decision is itself an event. A rollback cannot suppress the next event.
def durable (events : List (Response × Cut)) :=
  (events.filter fun e => e.2 == .durable).map Prod.fst

def replay (s : Row) (e : Response × Cut) :=
  if e.2 == .durable then receive s e.1 else s

theorem recovery (s : Row) (events : List (Response × Cut)) :
    events.foldl replay s = (durable events).foldl receive s := by
  induction events generalizing s with
  | nil => rfl
  | cons e es ih =>
    simp only [List.foldl_cons, ih]
    by_cases h : e.2 == .durable <;> simp [durable,replay,h]

theorem replay_grant (s : Row) (events : List (Response × Cut))
    (off : grant s s.owner s.peer = false)
    (onGrant : grant (events.foldl replay s) s.owner s.peer) :
    ∃ e ∈ events, e.2 = .durable ∧ e.1.authenticated ∧
      e.1.owner = s.owner ∧ e.1.peer = s.peer ∧ e.1.action = .accept := by
  rw [recovery] at onGrant
  have h := (history s (durable events)).2.2.2 onGrant
  simp [off,durable] at h
  grind

theorem arrival_order (s : Row) :
    let accepted := write s .accept
    let blocked := write accepted .block
    ¬grant blocked s.owner s.peer ∧ grant (write blocked .accept) s.owner s.peer := by
  simp [write,grant,Transitions.blocked,Transitions.sharing,Transitions.rejects,Transitions.isAction,Transitions.eval]

-- Session registration closes before workers are joined. A task can be
-- cancelled without having finished. Only completion releases its ticket.
inductive Worker where
  | jobs | stickers | downloads | maintenance | preKeys | capabilities | config
  | receiver | refresh | storage | fileCleanup | events | avatars
  deriving DecidableEq

structure Retirement where
  closed : Bool
  active : List (Worker × Nat)
  generation : Nat

inductive Event where
  | beginWork (k : Worker) (id : Nat)
  | finish (k : Worker) (id : Nat)
  | cancel
  | cutover

def step (s : Retirement) : Event → Retirement
  | .beginWork k i => if s.closed then s else {s with active := (k,i) :: s.active}
  | .finish k i => {s with active := s.active.erase (k,i)}
  | .cancel => {s with closed := true}
  | .cutover => if s.closed && s.active.isEmpty then {s with generation := s.generation+1, closed := false} else s

theorem cutover (s : Retirement) (e : Event) (h : (step s e).generation ≠ s.generation) :
    e = .cutover ∧ s.closed ∧ s.active = [] := by
  cases e <;> simp [step] at * <;> split at h <;> simp_all

theorem blocked_until_finish (s : Retirement) (w : Worker) (id : Nat) (h : (w,id) ∈ s.active)
    (events : List Event) (noFinish : Event.finish w id ∉ events) :
    (events.foldl step s).generation = s.generation := by
  induction events generalizing s with
  | nil => rfl
  | cons e es ih =>
    simp only [List.foldl_cons]
    have ne : e ≠ .finish w id := by grind
    have stay : (step s e).generation = s.generation := by
      apply Classical.byContradiction
      intro diff
      have := (cutover s e diff).2.2
      simp [this] at h
    have kept : (w,id) ∈ (step s e).active := by
      cases e with
      | beginWork => simp [step]; split <;> simp [h]
      | finish k i =>
        have different : (w,id) ≠ (k,i) := by grind
        simp [step,List.mem_erase_of_ne different,h]
      | cancel => exact h
      | cutover => simp only [step]; split <;> exact h
    exact (ih _ kept (by grind)).trans stay

theorem queue_quiet (s t : Queue.S) (hr : Queue.Reach s) (es : List Queue.Ev)
    (h : Queue.Lifecycle.finish s es = some t) :
    t.loop = none ∧ t.stopWaiters = [] ∧ t.returns = [] :=
  Queue.Lifecycle.finish_quiet hr es h

private def request (n : Nat) : Option Transitions.Request :=
  match n with
  | 1 => some .accept | 2 => some .delete | 3 => some .block
  | 4 => some .blockAndDelete | 5 => some .spam | 6 => some .blockAndSpam
  | _ => none

private def projectRow (r : Row) (n : Nat) : String :=
  s!"{r.blocked.toNat} {r.sharing.toNat} {(!r.message).toNat} {r.reported.toNat} {n}"

def scenario (line : String) : Option String := do
  let args ← (line.splitOn " ").mapM String.toNat?
  match args with
  | [0,mask,a,b] =>
    let first ← request a
    let second ← request b
    let s : Row := ⟨1,2,mask.testBit 0,mask.testBit 1,true,false⟩
    let x := receive s ⟨1,2,first,true⟩
    let y := receive x ⟨1,2,second,true⟩
    let z := receive y ⟨1,2,first,true⟩
    return String.intercalate " " [projectRow x a, projectRow y b, projectRow z a]
  | [1,k,now] =>
    let item ← [Item.body,.remote,.admin][k]?
    let value := restore item now (some 3000)
    return match value with
      | .absent => "0 0 0 0 0"
      | .text => "1 1 0 0 0"
      | .erased => if k == 2 then "1 0 1 1 1" else "1 0 1 1 0"
  | [2,mask,now] =>
    let held : Notice := ⟨0,0,0,0,0,0,3⟩
    let changed := {held with
      account := (mask.testBit 0).toNat, device := (mask.testBit 1).toNat,
      identity := (mask.testBit 2).toNat, settings := if mask.testBit 3 then 1 else 3,
      content := (mask.testBit 4).toNat}
    let row := if mask.testBit 5 then none else some changed
    let s : Snapshot := ⟨row,now,some 3000,true⟩
    return toString (deliver held s .flush).isSome
  | [3,m] =>
    let keys := fun a => if a == 1 && m.testBit 0 then some 9 else some 7
    let s : Live := ⟨keys,fun _ => !m.testBit 1,fun _ => !m.testBit 2,0⟩
    let a : Attempt := ⟨1,[⟨1,2,7,11⟩,⟨1,4,7,12⟩],[4],0⟩
    return toString (submit s a).isSome
  | _ => none

end SereinSystem.Authority
