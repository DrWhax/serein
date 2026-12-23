import Crypto.Formats

namespace Crypto.Envelope

-- The primitive is opaque. We check the adapter's framing and its use
-- of the functional primitive contract, not an implementation of AES.
inductive Result | length | rejected | plaintext (n : Nat)
  deriving DecidableEq

def decode (key : Key) (keyBytes wireBytes : Nat) (origin : Origin Nat) : Result :=
  if keyBytes != 32 || wireBytes < 28 then .length
  else match opens key origin with
       | some n => .plaintext n
       | none => .rejected

theorem framing (key : Key) (size len : Nat) (o : Origin Nat) :
    decode key size len o = .length ↔ size ≠ 32 ∨ len < 28 := by
  unfold decode
  split
  · simp_all
  · split <;> simp_all

theorem roundtrip (k : Key) (n : Nat) :
    decode k 32 (12 + n + 16) (.sealed k n) = .plaintext n := by
  simp [decode,opens,show ¬12 + n + 16 < 28 by omega]

theorem wrong_material (k other : Key) (n : Nat) (h : other.material ≠ k.material) :
    decode k 32 (12 + n + 16) (.sealed other n) = .rejected := by
  simp [decode,opens,h,show ¬12 + n + 16 < 28 by omega]

def observation (line : String) : Option String := do
  let [n,i] ← (line.splitOn " ").mapM String.toNat? | none
  let k := Key.profile 0
  let origin := if i == 1 then Origin.sealed (.profile 1) n
    else if i == 2 then Origin.other else Origin.sealed k n
  let verdict := decode k (if i == 3 then 31 else 32) (if i == 4 then 27 else 28+n) origin
  return match verdict with
    | .plaintext m => s!"ok {m}"
    | .length => "length"
    | .rejected => "rejected"

end Crypto.Envelope
