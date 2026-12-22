-- Appended to the frame definitions before the certificate is evaluated.
-- This is an early diagnostic. The full proofs still check reachability,
-- initialization, stack bounds, return values and the actual branches.
def recognized (pc : Nat) (word : BitVec 32) : Bool :=
  match decode word with
  | none => false
  | some (.b _) | some (.bl _) | some (.bCond ..) | some (.cbz ..) | some (.tbz ..) => true
  | some (.ret (.gpr r)) => r == 30
  | some (.system true 1) => pc == editCaller.1 + 64
  | some (.stp .W64 (.gpr _) (.gpr _) mode) => (addresses 0x4000 false mode).isSome
  | some (.ldp .W64 false (.gpr _) (.gpr _) mode) => (addresses 0x3fb0 true mode).isSome
  | some op => (alu {regs := fun _ => .data, flags := true} op).isSome

def diagnostic (addr : Nat) (word : BitVec 32) : String :=
  s!"{addr} {word.toNat} {((repr (decode word)).pretty 10000)}"

#eval show IO Unit from do
  if recognized 0 0 || recognized 0 0xd503201f then
    throw (IO.userError "instruction review control failed")
  IO.println s!"control {diagnostic 1 0xd503201f}"
  let mut count := 0
  for ((pc,words),_) in roots do
    for word in words, i in [:words.length] do
      let addr := pc + 4*i
      if !recognized addr word then
        IO.println s!"unsupported {diagnostic addr word}"
      count := count + 1
  IO.println s!"scanned {count}"

end Frames
