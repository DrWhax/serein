import Resend.Batch

namespace Resend.Acceptance
open Batch

-- No observation of physical receipt enters this writer.
def commit (s : S) (ts content : Nat) (submitted : Fanout) (gone : List Nat)
    (success durable : Bool) :=
  if success && durable then recordBatch s ts content (accepted submitted gone) else s

theorem failed (s : S) (t c : Nat) (xs : Fanout) (gone : List Nat)
    (ok saved : Bool) (h : ¬ok ∨ ¬saved) :
    commit s t c xs gone ok saved = s := by
  rcases h with h|h <;> simp [commit,h]

theorem preserved (s : S) (inv : Inv s) (t c : Nat) (xs : Fanout) (gone : List Nat)
    (ok saved : Bool) : Inv (commit s t c xs gone ok saved) := by
  unfold commit
  split
  · exact records_safe _ inv _ _ _
  · exact inv

theorem other_device (s : S) (a d ts : Nat) (row : Row)
    (different : row.recipient ≠ a ∨ row.device ≠ d) :
    row ∈ (receipt s a d ts).rows ↔ row ∈ s.rows := by
  rcases different with h|h <;> simp [receipt,h]

def observation (line : String) : Option String := do
  let i ← line.toNat?
  let gone := (if i.testBit 2 then [1] else []) ++ (if i.testBit 3 then [2] else [])
  let s := commit S.init 0 9 [(1,[1,2]),(2,[1]),(3,[])] gone (i.testBit 0) (i.testBit 1)
  let r := if i.testBit 4 then receipt s 1 1 0 else s
  let r := { r with now := if i.testBit 5 then 25 else 24 }
  return String.intercalate " " ([(1,1),(1,2),(2,1),(3,1)].map fun (a,d) =>
    toString ((find r a d 0).map (·.content) == some 9))

end Resend.Acceptance
