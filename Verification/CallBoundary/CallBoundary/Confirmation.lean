import CallBoundary.Roster

namespace CallBoundary.Confirmation
open Roster

-- A target that has left a fresh joined snapshot cannot be confirmed,
-- even if its device remains in the helper's view or the pending list.
theorem departed (r : Report) (s : Snapshot) (ids : List Nat) (a : Nat)
    (target : a ∈ ids) (absent : ∀ d ∈ s.joined, d.2 ≠ a) :
    confirms r s ids = false := by
  cases h : confirms r s ids with
  | false => rfl
  | true =>
    obtain ⟨d,_,same,joined⟩ := (confirmed_devices r s ids h).2.2 a target
    exact False.elim (absent d joined same)

theorem changed_device (r : Report) (s : Snapshot) (ids : List Nat) (d : Device)
    (target : d.2 ∈ ids) (seen : d ∈ r.devices) (gone : d ∉ s.joined) :
    confirms r s ids = false := by
  cases h : confirms r s ids with
  | false => rfl
  | true => exact False.elim (gone ((exact_device_sets r s ids h d target).mp seen))

-- The independent physical roster must be an explicit hypothesis.
theorem present_if_accurate (r : Report) (s : Snapshot) (ids : List Nat)
    (physical : List Device) (accurate : ∀ d ∈ s.joined, d ∈ physical)
    (ok : confirms r s ids) (a : Nat) (target : a ∈ ids) :
    ∃ d ∈ physical, d.2 = a := by
  obtain ⟨d,_,same,joined⟩ := (confirmed_devices r s ids ok).2.2 a target
  exact ⟨d,accurate d joined,same⟩

def observation (i : Nat) : String :=
  let pair := (32,1)
  let second := (48,1)
  let report : Report := ⟨1,16,[pair] ++ (if i.testBit 0 then [second] else [])⟩
  let joined := [(16,0)] ++ (if i.testBit 1 then [pair] else []) ++
    (if i.testBit 2 then [second] else []) ++ (if i.testBit 3 then [(64,2)] else [])
  let pending := if !i.testBit 1 && i.testBit 4 then [pair] else []
  let view : Snapshot := ⟨if i.testBit 5 then 2 else 1,joined,pending⟩
  toString (confirms report view [1])

end CallBoundary.Confirmation
