import Attachments.Model

namespace Attachments.Budget

structure Usage where
  jobs : Nat
  memory : Nat
  disk : Nat
  work : Nat
  deriving DecidableEq, Repr

def limits : Usage := ⟨6, 256 * 1048576, 192 * 1048576, 8⟩
def empty : Usage := ⟨0,0,0,0⟩

def charge (padded size cost : Nat) : Usage :=
  let bytes := ciphertextSize padded
  ⟨1, min limits.memory (bytes + margin + 1 + (if cost > 1 then size else 0)),
    min limits.disk bytes, cost⟩

def add (a b : Usage) : Usage :=
  ⟨a.jobs + b.jobs, a.memory + b.memory, a.disk + b.disk, a.work + b.work⟩

def within (u : Usage) : Bool :=
  decide (u.jobs ≤ limits.jobs ∧ u.memory ≤ limits.memory ∧ u.disk ≤ limits.disk ∧ u.work ≤ limits.work)

def take (u : Usage) (costs : List Usage) : Usage :=
  match costs with
  | [] => u
  | c :: tail => if within (add u c) then take (add u c) tail else u

theorem bounded (u : Usage) (costs : List Usage) (ok : within u = true) :
    within (take u costs) = true := by
  induction costs generalizing u with
  | nil => exact ok
  | cons c tail ih =>
    rw [take]
    split
    · exact ih _ (by assumption)
    · exact ok

theorem progress (pad size cost : Nat) (valid : cost ≤ 3) :
    within (add empty (charge pad size cost)) = true := by
  simp [within, add, charge, empty, limits]
  omega

theorem no_overbooking (used c : Usage) (full : used.memory + c.memory > limits.memory ∨
    used.disk + c.disk > limits.disk ∨ used.jobs + c.jobs > limits.jobs ∨
    used.work + c.work > limits.work) (tail : List Usage) :
    take used (c :: tail) = used := by
  have stop : within (add used c) = false := by
    cases h : within (add used c) with
    | false => rfl
    | true =>
      unfold within at h
      obtain ⟨hj, hm, hd, hw⟩ := of_decide_eq_true h
      rcases full with m | d | j | w
      · exact False.elim (Nat.not_lt_of_ge hm m)
      · exact False.elim (Nat.not_lt_of_ge hd d)
      · exact False.elim (Nat.not_lt_of_ge hj j)
      · exact False.elim (Nat.not_lt_of_ge hw w)
  simp [take, stop]

/-- Every input line gives one priority ordered batch. Emit each prefix
including the first deferred job and all remaining candidates. -/
def observations (line : String) : Option String := do
  let mut costs := []
  let mut out := []
  for item in line.splitOn " " do
    let [pad,size,cost] := item.splitOn "." | none
    costs := costs ++ [charge (← pad.toNat?) (← size.toNat?) (← cost.toNat?)]
    let u := take empty costs
    out := s!"{u.jobs}.{u.memory}.{u.disk}.{u.work}" :: out
  return " ".intercalate out.reverse

end Attachments.Budget
