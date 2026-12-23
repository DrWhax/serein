import System.TypedArm64
import System.Representation

namespace SereinSystem.ResultABI
open Transitions TypedArm64

def responseBytes (i : Inputs) :=
  (Representation.optBool (eval i blocked)).toNat +
  256 * (Representation.optBool (eval i sharing)).toNat +
  65536 * (eval i removes).toNat + 16777216 * (eval i reports).toNat

theorem optional (x : Option Bool) :
    (Representation.optBool x).toNat = byte x := by
  rcases x with _|(_|_) <;> rfl

theorem response (i : Inputs) :
    runResponse (Representation.requestCode i.request).toNat responseWrapper responseWords =
      some (responseBytes i) := by
  have same : (Representation.requestCode i.request).toNat = requestTag i.request := by
    cases i.request <;> rfl
  rw [same,response_correct]
  simp only [responseBytes,optional]

theorem decision (i : Inputs) :
    runIdentity i identityWrapper identityWords =
      some (Representation.decisionCode (eval i identity)).toNat := by
  rw [identity_correct]
  cases eval i identity <;> rfl

def scenario (line : String) : Option String := do
  let n ← line.toNat?
  if n < 6 then
    let r ← [Request.accept,.delete,.block,.blockAndDelete,.spam,.blockAndSpam][n]?
    let code := (Representation.requestCode r).toNat
    let value ← runResponse code responseWrapper responseWords
    return s!"{code} {value}"
  let m := n - 6
  let i : Inputs := { first := m.testBit 0, known := m.testBit 1, supplied := m.testBit 2,
                       same := m.testBit 3, aci := m.testBit 4 }
  return toString (← runIdentity i identityWrapper identityWords)

end SereinSystem.ResultABI
