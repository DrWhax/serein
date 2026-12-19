namespace Codecs.Arm64

def countWords : List Nat := [0xb100043f, 0xfa40c020, 0x1a9f37e0, 0xd65f03c0]

def signed (x : Nat) : Int :=
  if x < 2^63 then x else (x : Int) - 2^64

/-- Only GT from CMN and carry from CCMP are live. Adding one overflows
signed arithmetic at Int64.max. GT means Z=0 and N=V. -/
def cmnGT (x : Nat) : Bool :=
  let sum := (x + 1) % 2^64
  decide (sum ≠ 0 ∧ (2^63 ≤ sum ↔ x + 1 = 2^63))

def executeCount (x0 x1 : Nat) (flag : Bool) : List Nat → Option Nat
  | [] => none
  | 0xb100043f :: rest => executeCount x0 x1 (cmnGT x1) rest
  | 0xfa40c020 :: rest => executeCount x0 x1 (flag && decide (x0 ≤ x1)) rest
  | 0x1a9f37e0 :: rest => executeCount (if flag then 1 else 0) x1 flag rest
  | 0xd65f03c0 :: _ => some x0
  | _ => none

theorem cmn_nonnegative (x : Nat) (bound : x < 2^64) :
    cmnGT x = true ↔ 0 ≤ signed x := by
  simp only [cmnGT, decide_eq_true_eq, signed]
  split <;> omega

theorem count_leaf (count limit : BitVec 64) (flag : Bool) :
    executeCount count.toNat limit.toNat flag countWords =
      some (if 0 ≤ signed count.toNat ∧ signed count.toNat ≤ signed limit.toNat then 1 else 0) := by
  have hc : count.toNat < 2^64 := count.isLt
  have hl : limit.toNat < 2^64 := limit.isLt
  simp only [executeCount, countWords, Bool.and_eq_true, decide_eq_true_eq, cmn_nonnegative _ hl]
  unfold signed
  repeat' split
  all_goals first | rfl | omega

end Codecs.Arm64
