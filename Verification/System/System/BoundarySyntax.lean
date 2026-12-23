-- Generated from Swift by Tools/extract-decisions.sh.
namespace SereinSystem.BoundarySyntax

inductive Flag where | enabled | disabled | unset | unknown (raw : Int) deriving DecidableEq

def fromOptionalBool : Flag → Option Bool
  | .enabled => some true
  | .disabled => some false
  | _ => none

def toOptionalBool : Option Bool → Flag
  | some true => .enabled
  | some false => .disabled
  | none => .unset

def muteToProto : Option Int → Nat
  | none => 0
  | some v => if (v > 0) then
      if (v >= 8640000000000000) then 9223372036854775807 else v.toNat
    else 0

def rangeGuard (start len size : Int) : Prop := (start >= 0) ∧ (len > 0) ∧ (start <= size)
def fits (start len size : Int) : Bool :=
  if (start >= 0) ∧ (len > 0) ∧ (start <= size) then decide (len <= (size - start)) else false

end SereinSystem.BoundarySyntax
