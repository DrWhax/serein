import Resend.Proofs

namespace Resend.Batch

abbrev Fanout := List (Nat × List Nat)

def accepted (targets : Fanout) (gone : List Nat) : Fanout :=
  targets.filter fun (a, ds) => !gone.contains a && !ds.isEmpty

theorem exact_recipients (targets : Fanout) (gone : List Nat) (a : Nat) (ds : List Nat) :
    (a, ds) ∈ accepted targets gone ↔ (a, ds) ∈ targets ∧ a ∉ gone ∧ ds ≠ [] := by
  simp [accepted, and_assoc]

def recordBatch (s : S) (ts content : Nat) (targets : Fanout) : S :=
  targets.foldl (fun acc t => record acc ts content t.1 t.2) s

theorem records_safe (s : S) (h : Inv s) (ts c : Nat) (targets : Fanout) :
    Inv (recordBatch s ts c targets) := by
  induction targets generalizing s with
  | nil => exact h
  | cons t ts ih => exact ih _ (record_inv _ _ _ _ _ h)

structure Ticket where
  who : Nat
  device : Nat
  payload : Payload

/-- The device list is taken from the actual ciphertext batch. Membership
is checked at the final read. Counts are checked at initial admission. -/
def allow (w : World) (s : S) (held : Ticket) (destination : Nat)
    (member : Bool) (devices : List Nat) : Bool :=
  member && destination == held.who && devices.contains held.device &&
  answer w s held.who held.device held.payload.ts 0 == .resend held.payload &&
  devices.all fun d => s.rows.contains ⟨held.payload.id, held.who, d⟩

theorem every_device (w : World) (s : S) (inv : Inv s) (t : Ticket) (a : Nat)
    (member : Bool) (ds : List Nat) (yes : allow w s t a member ds = true) :
    member = true ∧ a = t.who ∧ t.device ∈ ds ∧
    ∀ d ∈ ds, (t.payload.ts, t.payload.content, a, d) ∈ s.delivered := by
  simp [allow] at yes
  obtain ⟨⟨⟨⟨hm, ha⟩, hd⟩, answerEq⟩, rows⟩ := yes
  subst a
  exact ⟨hm, rfl, hd, fun d h => find_rows_delivered s inv (answer_logged _ _ _ _ _ _ _ answerEq).1 (rows d h)⟩

def restart (s : S) : S := { s with counts := [], out := [] }

theorem reopen_same_authority (w : World) (s : S) (t : Ticket) (a : Nat)
    (m : Bool) (ds : List Nat) :
    allow w (restart s) t a m ds = allow w s t a m ds := by
  rfl

theorem removed_denied (w : World) (s : S) (t : Ticket) (a : Nat) (ds : List Nat) :
    allow w s t a false ds = false := by simp [allow]

/-- Bit mask chooses service exclusion, membership, receipt, a new target,
wrong account and missing requester. Test observations bracket reopening. -/
def cases (line : String) : Option String := do
  let i ← line.toNat?
  let w : World := ⟨[]⟩
  let targets := accepted [(1, [1,2]), (2,[3])] (if i.testBit 0 then [1] else [])
  let s := recordBatch S.init 0 0 targets
  let t : Ticket := ⟨1,1,⟨1,0,0⟩⟩
  let first := allow w s t 1 true [1,2]
  let reopened := restart s
  let changed := if i.testBit 2 then receipt reopened 1 2 0 else reopened
  let ds := (if i.testBit 5 then [2] else [1,2]) ++ (if i.testBit 3 then [3] else [])
  let final := allow w changed t (if i.testBit 4 then 2 else 1) (!i.testBit 1) ds
  return s!"{s.rows.length} {first} {allow w reopened t 1 true [1,2]} {changed.rows.length} {final}"

end Resend.Batch
