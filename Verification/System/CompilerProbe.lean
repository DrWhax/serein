-- Appended to the reference interpreter definitions from Independent.lean.
-- The runner supplies three single-entry ranges from the size-optimized probe.
-- GENERATED PROBE

theorem sizeIdentity_ok (a b c d e : Bool) :
    returned (run [sizeIdentity] 64 (boot (BitVec.ofNat 64 sizeIdentity.1) (bit a) (bit b) (bit c) (bit d) (bit e)))
      (tag (Transitions.eval { first:=a, known:=b, supplied:=c, same:=d, aci:=e } Transitions.identity)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms sizeIdentity_ok

theorem sizeResponse_ok (a : Transitions.Request) :
    returned (run [sizeResponse] 64 (boot (BitVec.ofNat 64 sizeResponse.1) (requestTag a) 0 0 0 0))
      (responseSpec a) := by
  cases a <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms sizeResponse_ok

def sizeCase (v : UInt32) (s : Option UInt32) (d junk : UInt32) : Bool :=
  let i : Transitions.Inputs := {version := v, seconds := s, duration := d}
  agrees (timer [sizeLocalTimer] sizeLocalTimer.1 false i junk) i false

theorem sizeLocalTimer_ok :
    sizeCase 0 none 0 0xffffffff ∧ sizeCase 1 none 60 0xffffffff ∧
    sizeCase 9 (some 60) 60 0 ∧ sizeCase 0xffffffff (some 60) 0 0 :=
  ⟨rfl,rfl,rfl,rfl⟩
#print axioms sizeLocalTimer_ok

end SereinISA
