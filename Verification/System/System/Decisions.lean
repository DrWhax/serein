import System.Swift

namespace SereinSystem.Decisions

def mayRequest (member pending approval : Bool) := !member && !pending && !approval
def promote (member invited : Bool) := !member && invited
def profileKey (self known : Bool) := self || !known
def edit (outgoing deleted sms poll body note recent : Bool) :=
  outgoing && !deleted && !sms && !poll && body && (note || recent)
def deletion (terminated admin isAdmin author : Bool) :=
  !terminated && (if admin then isAdmin else author)
def reaction (deleted single own same member blocked : Bool) :=
  !deleted && !single && (own || (same && member && !blocked))
def receipt (skipped later : Bool) := !skipped && later
def acceptsLinkedSync (sameDevice sameAccount : Bool) := !sameDevice && sameAccount

-- Compare opaque account identifiers only after authentication and decoding.
theorem linked_sync {A : Type} [DecidableEq A] (sender ours : A) (device localDevice : UInt32) :
    acceptsLinkedSync (device == localDevice) (decide (sender = ours)) ↔
      sender = ours ∧ device ≠ localDevice := by
  simp [acceptsLinkedSync,and_comm]

theorem member_rules (m p a : Bool) :
    (mayRequest m p a ↔ m = false ∧ p = false ∧ a = false) ∧
    (promote m p ↔ m = false ∧ p = true) ∧
    (profileKey m p ↔ m = true ∨ p = false) := by simp [mayRequest, promote, profileKey, and_assoc]

theorem edit_rule (o d s p b n r : Bool) :
    edit o d s p b n r ↔ o ∧ ¬d ∧ ¬s ∧ ¬p ∧ b ∧ (n ∨ r) := by simp [edit, and_assoc]

theorem delete_rule (t a m s : Bool) :
    deletion t a m s ↔ ¬t ∧ ((a ∧ m) ∨ (¬a ∧ s)) := by cases a <;> simp [deletion]

theorem reaction_rule (d v l c m b : Bool) :
    reaction d v l c m b ↔ ¬d ∧ ¬v ∧ (l ∨ (c ∧ m ∧ ¬b)) := by simp [reaction, and_assoc]

theorem receipt_rule (s : Bool) (old next : Nat) :
    receipt s (decide (next > old)) ↔ ¬s ∧ old < next := by simp [receipt]

def registry : List Interleaving.Policy := [
  ⟨"acceptsLinkedSync", ["sameDevice","sameAccount"], fun a => acceptsLinkedSync a[0]! a[1]!⟩,
  ⟨"mayRequest", ["member","pending","approval"], fun a => mayRequest a[0]! a[1]! a[2]!⟩,
  ⟨"promote", ["member","invited"], fun a => promote a[0]! a[1]!⟩,
  ⟨"profileKey", ["selfSource","known"], fun a => profileKey a[0]! a[1]!⟩,
  ⟨"edit", ["outgoing","deleted","sms","poll","body","note","recent"],
    fun a => edit a[0]! a[1]! a[2]! a[3]! a[4]! a[5]! a[6]!⟩,
  ⟨"deletion", ["terminated","admin","isAdmin","author"], fun a => deletion a[0]! a[1]! a[2]! a[3]!⟩,
  ⟨"reaction", ["deleted","single","local","same","member","blocked"],
    fun a => reaction a[0]! a[1]! a[2]! a[3]! a[4]! a[5]!⟩,
  ⟨"receipt", ["skipped","later"], fun a => receipt a[0]! a[1]!⟩]

def swift := "\nextension Transitions {\n" ++ String.intercalate "\n" (registry.map Interleaving.emit) ++ "}\n"

end SereinSystem.Decisions
