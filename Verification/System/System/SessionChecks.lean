import System.CollectionSyntax
import System.Dispatch
import System.BoundaryChecks

namespace SereinSystem.SessionChecks
open CollectionSyntax

-- Session IDs, request IDs, signing identifiers and credentials are opaque.
structure Ticket where
  source : Nat
  request : Nat
  kind : Nat
  deriving DecidableEq

def reply (held received : Ticket) (cancelled : Bool) :=
  !cancelled && held.source == received.source && held.request == received.request &&
    held.kind == received.kind

theorem provenance (a b : Ticket) (c : Bool) :
    reply a b c ↔ ¬c ∧ a = b := by
  cases a; cases b
  simp [reply,and_assoc]

def peer (expected actual : Nat) (sameTeam : Option Bool) :=
  expected == actual && sameTeam != some false

theorem service (a b : Nat) (s : Option Bool) :
    peer a b s ↔ a = b ∧ (s = none ∨ s = some true) := by
  cases s with
  | none => simp [peer]
  | some s => cases s <;> simp [peer]

inductive End where | reply | lost | cancel | timeout deriving DecidableEq

def finish (old : Option End) (next : End) := old.or (some next)

theorem first (e : End) (events : List End) :
    events.foldl finish (finish none e) = some e := by
  induction events with
  | nil => rfl
  | cons _ _ ih => exact ih

def drop (live : Option Nat) (id : Nat) :=
  if live == some id then none else live

theorem replacement (a b : Nat) (ne : a ≠ b) :
    drop (some a) b = some a ∧ drop (some a) a = none := by simp [drop,ne]

-- A new password is durable before the server call. A late success only
-- consumes an outstanding fallback for the exact password it used.
structure Passwords where
  active : Nat
  fallback : Option Nat
  refused : Option Nat
  deriving DecidableEq

def begin (s : Passwords) (new : Nat) :=
  if s.fallback.isSome then s else Passwords.mk new (some s.active) none

def cancel (s : Passwords) (used : Nat) :=
  match s.fallback with
  | some old => if s.active == used then Passwords.mk old none s.refused else s
  | none => s

def success (s : Passwords) (used : Nat) :=
  if s.active == used then {s with fallback := none} else s

def refuse (s : Passwords) (used : Nat) :=
  if s.active == used then
    match s.fallback.or s.refused with
    | some next => Passwords.mk next none (some s.active)
    | none => s
  else s

theorem pending (s : Passwords) (new other : Nat) (free : s.fallback = none) :
    let t := begin s new
    t.active = new ∧ t.fallback = some s.active ∧ begin t other = t ∧
    (cancel t new).active = s.active ∧ (success t new).fallback = none := by
  simp [begin,free,cancel,success]

theorem late (s : Passwords) (other : Nat) (ne : s.active ≠ other) :
    success s other = s ∧ refuse s other = s ∧ cancel s other = s := by
  cases h : s.fallback <;> simp [success,refuse,cancel,h,ne]

theorem recovery (s : Passwords) (new : Nat) (free : s.fallback = none) :
    let t := refuse (begin s new) new
    t.active = s.active ∧ t.refused = some new ∧ (refuse t s.active).active = new := by
  simp [begin,free,refuse]

-- An interrupted relink either rolls back or replaces the registration.
-- The old queue may finish only in the former case and with an identical row.
def relink (s : BoundaryChecks.Job) (owner : Nat) (commit : Bool) :=
  if commit then {s with owner} else s

theorem retired (job : BoundaryChecks.Job) (owner : Nat) (fresh : owner ≠ job.owner)
    (outcome : BoundaryChecks.Outcome) (n m : Nat) :
    let live := relink job owner true
    BoundaryChecks.settle job live outcome n m = some live := by
  apply BoundaryChecks.keep
  intro eq
  exact fresh (congrArg BoundaryChecks.Job.owner eq).symm

structure Upload where
  owner : Nat
  message : Nat
  chat : Nat
  sent : Nat
  received : Nat
  slot : Nat
  file : Nat
  deriving DecidableEq

def publish (held live : Upload) (present root erased sameSource : Bool) :=
  present && root && !erased && held == live && sameSource

theorem publication (held live : Upload) (a b c d : Bool) (ok : publish held live a b c d) :
    held = live ∧ a ∧ b ∧ ¬c ∧ d := by simp [publish] at ok; grind

structure Plan where
  id : Nat
  owner : Nat
  chat : Nat
  sent : Nat
  group : Option Nat
  peers : List Nat
  pointers : List Nat

def authorized (held current : Plan) (live : Bool) :=
  live && held.id == current.id && held.owner == current.owner &&
    held.chat == current.chat && held.sent == current.sent &&
    held.group == current.group && held.pointers == current.pointers &&
    !current.peers.isEmpty && current.peers.all held.peers.contains

theorem destination (a b : Plan) (live : Bool) (ok : authorized a b live) :
    live ∧ a.id = b.id ∧ a.owner = b.owner ∧ a.chat = b.chat ∧
    a.sent = b.sent ∧ a.group = b.group ∧ a.pointers = b.pointers ∧
    b.peers ≠ [] ∧ ∀ p ∈ b.peers, p ∈ a.peers := by
  simp [authorized] at ok
  grind

theorem no_widening (a b : Plan) (live : Bool)
    (bad : ∃ p ∈ b.peers, p ∉ a.peers) : authorized a b live = false := by
  cases h : authorized a b live with
  | false => rfl
  | true =>
    obtain ⟨p,hp,absent⟩ := bad
    exact False.elim (absent ((destination a b live h).2.2.2.2.2.2.2.2 p hp))

-- The server determines whether a presented link is current. The client
-- rechecks membership after preview and again when building an action.
inductive Join where | deny | existing | request | add deriving DecidableEq

def join (key current access : Nat) (member pending : Bool) : Join :=
  if key != current || !(access == 1 || access == 3) then .deny
  else if member || (access == 3 && pending) then .existing
  else if access == 3 then .request else .add

theorem revoked (k current access : Nat) (member pending : Bool) (changed : k ≠ current) :
    join k current access member pending = .deny := by simp [join,changed]

theorem approval (k : Nat) (pending : Bool) :
    join k k 3 false pending = if pending then .existing else .request := by
  cases pending <;> simp [join]

theorem open_link (k : Nat) (pending : Bool) :
    join k k 1 false pending = .add ∧ join k k 1 true pending = .existing := by
  cases pending <;> simp [join]

theorem disabled (k access : Nat) (m p : Bool) (a : access ≠ 1) (b : access ≠ 3) :
    join k k access m p = .deny := by simp [join,a,b]

-- UTC timestamps are milliseconds. Midnight and day are supplied by the
-- local calendar. Desktop uses elapsed milliseconds from those anchors.
def atTime (midnight hhmm : Nat) :=
  midnight + ((hhmm/100)*60 + hhmm%100) * 60000

def window (now midnight start stop : Nat) :=
  let a := atTime midnight start
  let b := atTime midnight stop
  decide (a ≤ now ∧ now ≤ (if b > a then b else b+86400000))

theorem overnight (m start stop : Nat) (late : atTime m stop ≤ atTime m start)
    (one : atTime m start ≤ atTime m stop + 86400000) :
    let last := atTime m stop + 86400000
    window last m start stop ∧ ¬window (last+1) m start stop := by
  simp [window, Nat.not_lt.mpr late, one]

theorem profile (a b : Bool) (chat : Nat) (p : Profile) :
    permits a b chat (some p) ↔
      (a ∧ p.calls) ∨ (b ∧ p.mentions) ∨ chat ∈ p.members := by
  simp [permits]

theorem without_profile (a b : Bool) (chat : Nat) : permits a b chat none := by rfl

theorem nonnegative (xs : List Int) (h : ∀ c ∈ xs, 0 ≤ c) : 0 ≤ xs.sum := by
  induction xs with
  | nil => simp
  | cons x xs ih =>
    simp only [List.forall_mem_cons] at h
    simp only [List.sum_cons]
    exact Int.add_nonneg h.1 (ih h.2)

theorem budget (left : Int) (costs : List Int) :
    fits left costs ↔ (∀ cost ∈ costs, 0 ≤ cost) ∧ costs.sum ≤ left := by
  induction costs generalizing left with
  | nil => simp [fits]
  | cons x xs ih =>
    simp only [fits, Bool.and_eq_true,decide_eq_true_eq, List.sum_cons,List.forall_mem_cons]
    split
    · rw [ih]
      grind
    · constructor
      · intro impossible; contradiction
      · intro h
        have := nonnegative xs h.1.2
        omega

theorem checked_sub (left cost : Int) (hi : left ≤ 9223372036854775807)
    (ok : 0 ≤ cost ∧ cost ≤ left) :
    0 ≤ left-cost ∧ left-cost ≤ 9223372036854775807 := by omega

def passwordStep (p : Passwords) (event : Nat) :=
  match event with
  | 0 => begin p 1
  | 1 => success p 0
  | 2 => success p 1
  | 3 => refuse p 0
  | 4 => refuse p 1
  | 5 => cancel p 0
  | _ => cancel p 1

def rotation (events : List Nat) : String := Id.run do
  let mut p : Passwords := ⟨0,none,none⟩
  let mut answers := []
  for e in events do
    p := passwordStep p e
    answers := s!"{p.active}{p.fallback.getD 2}{p.refused.getD 2}" :: answers
  return String.intercalate "," answers.reverse

def publishCase (n : Nat) :=
  let f := n.testBit
  let old : Upload := ⟨0,0,0,0,0,0,0⟩
  let current : Upload := ⟨(f 1).toNat,0,(f 2).toNat,(f 3).toNat,(f 4).toNat,(f 5).toNat,(f 6).toNat⟩
  publish old current (!(f 0)) true (f 7) (!(f 8))

def grantCase (n : Nat) :=
  let f := n.testBit
  let held : Plan := ⟨0,0,0,0,none,[1],[8,9]⟩
  let actual : Plan := ⟨(f 0).toNat,(f 1).toNat,(f 2).toNat,(f 3).toNat,
     if f 4 then some 1 else none,if f 5 then [2] else [1],if f 6 then [9,8] else [8,9]⟩
  authorized held actual (!(f 7))

def permission (n : Nat) (active : Bool) :=
  let f := n.testBit
  let p : Profile := ⟨f 1,f 2,if f 3 then [1] else []⟩
  permits (f 4) (f 5) 1 (if active then some p else none)

def schedule (time start stop day mask pm pd tm td : Nat) :=
  let enabled := !(mask.testBit 0) &&
    ((day == pd && window time pm start stop) || (day == td && window time tm start stop))
  s!"{enabled.toNat} {(permission mask enabled).toNat}"

def scenario (line : String) : Option String := do
  let cmd :: args := line.splitOn " " | none
  if cmd == "cost" then
    let limit :: costs ← args.mapM String.toInt? | none
    return toString (fits limit costs)
  match cmd, ← args.mapM String.toNat? with
  | "reply",[n] =>
    let bit := fun i => (n.testBit i).toNat
    return toString (reply ⟨0,0,0⟩ ⟨bit 0,bit 1,bit 2⟩ (n.testBit 3))
  | "peer",[n] =>
    return toString (peer 0 (n%2) (if n/2 == 0 then none else some (n/2 == 1)))
  | "password",events => return rotation events
  | "publish",[n] => return toString (publishCase n)
  | "grant",[n] => return toString (grantCase n)
  | "join",[n] =>
    let result := join 0 (n/16) (n%4) (n.testBit 2) (n.testBit 3)
    return match result with
      | .deny => "deny"
      | .existing => "existing"
      | .request => "request"
      | .add => "add"
  | "notify",[t,s,e,d,n,p,y,m,today] => return schedule t s e d n p y m today
  | _,_ => none

end SereinSystem.SessionChecks
