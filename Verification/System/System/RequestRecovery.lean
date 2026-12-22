import System.Transitions

namespace SereinSystem.RequestRecovery
open Transitions

structure Row where
  owner : Nat
  peer : Nat
  blocked : Bool
  sharing : Bool
  message : Bool
  reported : Bool
  deriving DecidableEq

def grant (s : Row) (owner peer : Nat) : Bool :=
  s.owner == owner && s.peer == peer && !s.blocked && s.sharing

def write (s : Row) (r : Request) : Row :=
  let i : Inputs := { request := r }
  {s with blocked := (eval i blocked).getD s.blocked
          sharing := (eval i sharing).getD s.sharing
          message := s.message && !(eval i removes)
          reported := s.reported || eval i reports}

inductive Cut where
  | before
  | staged
  | durable
  deriving DecidableEq

/-- A crash discards the in-flight transaction. A retry supplies the same
authenticated response, with no intervening user decision. -/
def reopen (r : Request) (s : Row) (cut : Cut) :=
  if cut == .durable then write s r else s

theorem atomic (r : Request) (s : Row) (cut : Cut) :
    reopen r s cut = s ∨ reopen r s cut = write s r := by
  cases cut <;> simp [reopen]

theorem idempotent (r : Request) (s : Row) : write (write s r) r = write s r := by
  cases r <;> simp [write, blocked, sharing, removes, reports, rejects, isAction, eval]

theorem retries (r : Request) (s : Row) (cuts : List Cut) :
    cuts.foldl (reopen r) s = if cuts.contains .durable then write s r else s := by
  induction cuts generalizing s with
  | nil => simp
  | cons c cs ih =>
    rw [List.foldl_cons, ih]
    cases c <;> simp [reopen, List.contains_cons, idempotent]

theorem authority (r : Request) (s : Row) (cuts : List Cut) (a p : Nat) :
    let t := cuts.foldl (reopen r) s
    t.owner = s.owner ∧ t.peer = s.peer ∧
    (t.message → s.message) ∧ (grant t a p → grant s a p ∨ r = .accept) := by
  rw [retries]
  split
  · cases r <;> simp [grant, write, blocked, sharing, removes, rejects, isAction, eval]
  · simp
    exact Or.inl

theorem revoked (s : Row) (cuts : List Cut) (a p : Nat) (h : cuts.contains .durable) :
    let t := cuts.foldl (reopen .blockAndDelete) s
    t.blocked ∧ !t.sharing ∧ !t.message ∧ !grant t a p := by
  rw [retries, if_pos h]
  simp [grant, write, blocked, sharing, removes, rejects, isAction, eval]

end SereinSystem.RequestRecovery
