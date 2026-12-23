import System.ResultABI
import System.Recovery
import System.Disclosure

namespace SereinSystem.Production
open Transitions TypedArm64

-- Authentication of a fetch and authorization to send one's key are separate.
def access (owner recipient : Nat) (retryAuthenticated : Bool) : Bool :=
  owner != recipient && !retryAuthenticated

theorem anonymous_target (x y : Nat) (retry : Bool) :
    access x y retry = true ↔ x ≠ y ∧ retry = false := by simp [access]

def version (recipient key : Nat) (expected : Bool) :=
  if expected then some (recipient,key) else none

theorem conditioned (r k s v : Nat) (e : Bool) :
    version r k e = some (s,v) ↔ e = true ∧ r = s ∧ k = v := by
  cases e <;> simp [version]

theorem revoked (sameOwner sameKey allowed blocked hidden : Bool)
    (h : sameOwner = false ∨ sameKey = false ∨ allowed = false ∨ blocked ∨ hidden) :
    Disclosure.profile sameOwner sameKey allowed blocked hidden = false := by
  rcases h with h|h|h|h|h <;> simp [Disclosure.profile,h]

-- True marks a base supplied by the caller. At equal revisions the DB wins.
def base (stored known : Option Nat) : Option (Nat × Bool) :=
  match stored,known with
  | none,none => none
  | some s,none => some (s,false)
  | none,some k => some (k,true)
  | some s,some k => if s < k then some (k,true) else some (s,false)

theorem newest (s k : Nat) :
    base (some s) (some k) = some (max s k,decide (s < k)) := by
  by_cases h : s < k
  · simp [base,h,Nat.max_eq_right (Nat.le_of_lt h)]
  · simp [base,h,Nat.max_eq_left (Nat.le_of_not_lt h)]

inductive Action | refresh | renew | expired | fail deriving DecidableEq

def failure (status elapsed : Nat) (renewed : Bool) : Action :=
  if status = 409 then (if elapsed ≤ 60000 then .refresh else .expired)
  else if status = 400 ∧ !renewed then .renew else .fail

theorem deadline (s t : Nat) (r : Bool) :
    failure s t r = .refresh ↔ s = 409 ∧ t ≤ 60000 := by
  unfold failure
  split <;> split <;> simp_all

theorem once (s t : Nat) : failure s t true ≠ .renew := by
  unfold failure
  split <;> split <;> simp_all

-- A trace lists the observable steps on each PATCH attempt. 0..4 select
-- in-time conflict, expired conflict, credential error, refusal or no change.
def attempts (n : Nat) (renewed : Bool) : Nat → List Char
  | 0 => []
  | fuel+1 =>
    let event := n % 5
    let status := if event < 2 then 409 else if event = 2 then 400 else 403
    if event = 4 then ['N'] else
    match failure status (if event = 1 then 60001 else 60000) renewed with
    | .refresh => 'R' :: attempts (n/5) renewed fuel
    | .renew => 'C' :: attempts (n/5) true fuel
    | .expired => ['X']
    | .fail => ['F']

theorem retry_bound (n fuel : Nat) (r : Bool) : (attempts n r fuel).length ≤ fuel := by
  induction fuel generalizing n r with
  | zero => simp [attempts]
  | succ fuel ih =>
    rw [attempts]
    split
    · simp
    · split <;> simp [ih]

structure Row where
  blocked : Bool
  sharing : Bool
  deleted : Bool
  spam : Bool
  staged : Bool
  raw : Nat
  deriving DecidableEq

def field (byte : Nat) (old : Bool) := if byte = 2 then old else byte == 1
def consume (row : Row) (tag word : Nat) : Row :=
  let share := word / 256 % 256
  ⟨field (word % 256) row.blocked, field share row.sharing,
   row.deleted || word / 65536 % 256 == 1, row.spam || word / 16777216 % 256 == 1,
   row.staged && share != 1, tag+1⟩

def response (row : Row) (r : Request) : Option Row :=
  let tag := (Representation.requestCode r).toNat
  (runResponse tag responseWrapper responseWords).map (consume row tag)

def spec (row : Row) (r : Request) : Row :=
  let i : Inputs := {request := r}
  ⟨(eval i blocked).getD row.blocked, (eval i sharing).getD row.sharing,
   row.deleted || eval i removes, row.spam || eval i reports,
   row.staged && eval i sharing != some true, requestTag r + 1⟩

theorem caller (row : Row) (r : Request) : response row r = some (spec row r) := by
  cases r <;> rfl

def persist (row : Row) (r : Request) (inner outer : Bool) :=
  if inner && outer then (response row r).getD row else row

theorem transaction (row : Row) (r : Request) (save commit : Bool) :
    persist row r save commit = if save && commit then spec row r else row := by
  simp [persist, caller]

theorem aborted (row : Row) (r : Request) (save commit : Bool)
    (h : save = false ∨ commit = false) : persist row r save commit = row := by
  rcases h with h|h <;> simp [persist,h]

-- Backup parser has drained the inflater. No commit before a valid end.
def complete (gzip : Bool) (pending records : Nat) := gzip && pending == 0 && records != 0
def finish (d : Recovery.Disk) (a : Recovery.Attempt) (gzip : Bool) (pending records : Nat) :=
  if complete gzip pending records then Recovery.restore d a else d

theorem incomplete (d : Recovery.Disk) (a : Recovery.Attempt) (g : Bool) (n m : Nat)
    (h : g = false ∨ n ≠ 0 ∨ m = 0) : finish d a g n m = d := by
  rcases h with h|h|h <;> simp [complete,finish,h]

theorem resume (d : Recovery.Disk) (a b : Recovery.Attempt) (g : Bool) (n m : Nat)
    (h : g = false ∨ n ≠ 0 ∨ m = 0) :
    finish (finish d a g n m) b true 0 1 = Recovery.restore d b := by
  rw [incomplete _ _ _ _ _ h]; rfl

theorem wrong_owner (d : Recovery.Disk) (a : Recovery.Attempt) (g : Bool) (n m : Nat)
    (h : d.owner ≠ a.owner ∨ d.pending ≠ some a.transfer) : finish d a g n m = d := by
  unfold finish
  split
  · apply Recovery.rollback
    exact h.imp_right Or.inl
  · rfl

-- Purging after an upload. A second owner protects the file. SQL rollback
-- after unlink restores the queued path but cannot put the bytes back.
structure File where
  owner : Bool
  queued : Bool
  present : Bool
  deriving DecidableEq

def sweep (f : File) (io commit : Bool) : File :=
  let remove := f.queued && !f.owner && f.present
  ⟨f.owner,f.queued && (!commit || (remove && !io)),f.present && !(remove && io)⟩

theorem retained (f : File) (io commit : Bool) (h : f.owner) :
    (sweep f io commit).present = f.present := by simp [sweep,h]

theorem retry_unlink (f : File) (io commit : Bool) :
    sweep (sweep f io commit) true true = sweep f true true := by
  rcases f with ⟨a,b,c⟩
  cases a <;> cases b <;> cases c <;> cases io <;> cases commit <;> rfl

-- Only synthetic generation identifiers enter the model. Freshness and
-- successful Security framework operations are explicit assumptions.
abbrev Keys := Nat → Option Nat
def erase (keys : Keys) (account i : Nat) := if account = i then none else keys i
def load (keys : Keys) (account fresh : Nat) := (keys account).getD fresh

theorem isolation (keys : Keys) (a b fresh : Nat) (h : a ≠ b) :
    load (erase keys a) b fresh = load keys b fresh := by simp [load,erase,h]

theorem replacement (keys : Keys) (a fresh old : Nat) (h : fresh ≠ old) :
    load (erase (erase keys a) a) a fresh ≠ old := by simp [load,erase,h]

def fileString (f : File) := s!"{f.owner} {f.queued} {f.present}"

def scenario (line : String) : Option String := do
  let [name,raw] := line.splitOn " " | return ← none
  let n ← raw.toNat?
  let b := n.testBit
  match name with
  | "keychain" =>
    let keys : Keys := fun i => some (i+1)
    let deleted := erase (erase keys 0) 0
    let first := load keys 0 4
    let other := load deleted 1 4
    let current := load deleted 0 3
    let cleared := erase (erase (fun i => if i = 0 then some current else deleted i) 0) 1
    return s!"{first != other} {(deleted 0).isNone} {current != first} {first != current} {(cleared 0).isNone && (cleared 1).isNone}"
  | "profile" =>
    let peer := (b 0).toNat
    return s!"{access 0 peer (b 1)} {(version peer 0 (b 2)).isSome} {Disclosure.profile (b 3) (b 4) (b 5) (b 6) (b 7)}"
  | "group" =>
    let k := if n%4 == 0 then none else some (n%4-1)
    let s := if n/4%4 == 0 then none else some (n/4%4-1)
    let (rev,known) := (base s k).getD (9,false)
    return s!"{rev} {known}"
  | "retry" => return String.ofList (attempts n false 5)
  | "request" =>
    let r ← [Request.accept,.delete,.block,.blockAndDelete,.spam,.blockAndSpam][n/64]?
    let v := persist ⟨b 0,b 1,false,b 2,b 3,0⟩ r (b 4) (b 5)
    return s!"{v.blocked} {v.sharing} {v.deleted} {v.spam} {v.staged} {v.raw}"
  | "stream" => return toString (complete (b 0) (b 1).toNat (b 2).toNat)
  | "resume" =>
    let d : Recovery.Disk := ⟨0,some 1,[],[]⟩
    let a : Recovery.Attempt := ⟨(b 0).toNat,if b 1 then 2 else 1,[1],true,true,b 2,true⟩
    let v := finish d a true 0 1
    return s!"{v.history.length} {v.pending.isSome}"
  | "file" =>
    let f : File := ⟨!(b 0) || b 1,b 0,true⟩
    let v := sweep f (b 2) (b 3)
    return s!"{fileString v}/{fileString (sweep v true true)}"
  | _ => none

end SereinSystem.Production
