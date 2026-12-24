import CallBoundary.Poll

namespace CallBoundary.Origin

-- A pump is a fresh object, even if its endpoint starts with generation zero.
structure Stamp where
  pump : Nat
  generation : Nat
  request : Nat
  deriving DecidableEq

def deliver (issued live : Stamp) (openEndpoint spent : Bool) :=
  issued == live && openEndpoint && !spent

theorem routed (a b : Stamp) (up used : Bool) :
    deliver a b up used ↔ a = b ∧ up ∧ ¬used := by simp [deliver,and_assoc]

theorem reused_number (a b : Stamp) (up used : Bool)
    (different : a.pump ≠ b.pump ∨ a.generation ≠ b.generation) :
    deliver a b up used = false := by
  have h : a ≠ b := by intro eq; subst b; simp at different
  simp [deliver,h]

theorem single_use (a b : Stamp) (up : Bool) : deliver a b up true = false := by simp [deliver]

def room (closed : Bool) (version issued current : Nat) (number : Option Nat) :=
  !closed && version == issued && (number.isNone || number == some current)

theorem current_room (c : Bool) (v i p : Nat) (n : Option Nat) :
    room c v i p n ↔ ¬c ∧ v = i ∧ (n = none ∨ n = some p) := by
  cases n <;> simp [room,and_assoc]

def reserve (last pending : Nat) (closed : Bool) :=
  if !closed && pending < 64 && last < 4294967295 then some (last+1) else none

theorem fresh (last count id : Nat) (closed : Bool) (start : 2147483647 ≤ last)
    (h : reserve last count closed = some id) :
    last < id ∧ 2147483648 ≤ id ∧ id ≤ 4294967295 ∧ count < 64 ∧ ¬closed := by
  unfold reserve at h
  split at h <;> simp_all <;> omega

theorem exhausted (n : Nat) (c : Bool) : reserve 4294967295 n c = none := by
  simp [reserve]

theorem chain (a b c : Nat) (n m : Nat) (up down : Bool)
    (h : reserve a n up = some b) (k : reserve b m down = some c) : a < b ∧ b < c := by
  unfold reserve at h k
  split at h <;> split at k <;> simp_all <;> omega

def observation (n : Nat) :=
  let b := n.testBit
  let issued : Stamp := ⟨0,0,2147483649⟩
  let live : Stamp := ⟨(b 0).toNat,(b 1).toNat,issued.request⟩
  let poll := if b 5 then some (b 6).toNat else none
  let first := deliver issued live (!(b 2)) false
  let accepted := room (b 4) (b 3).toNat 0 0 poll
  s!"{first} {deliver issued live (!(b 2)) true} {accepted}"

end CallBoundary.Origin
