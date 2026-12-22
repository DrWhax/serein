-- Emit candidate paths from the current linked image. TimerPaths rechecks
-- all addresses, decodings and control transfers for symbolic inputs.
import LinkedImage
import Arm64.Trusted.ISA.Decode
import Arm64.Trusted.ISA.Eval

open LinkedImage Arm64
namespace PathGenerator

def find (pc : Nat) : Option Instr := do
  for (base, words) in [localTimerBody, remoteTimerBody, acceptsTimer, acceptsTimerBody] do
    if base ≤ pc && pc < base + 4 * words.length then
      guard ((pc-base) % 4 == 0)
      let w ← words[(pc-base)/4]?
      return ← decode w
  none

def trace (name : String) (start stop : Nat) (values : List Nat) : IO Unit := do
  let mut s : CpuState Unit Unit :=
    { os := (), pc := BitVec.ofNat 64 start
      regs := ⟨fun i => BitVec.ofNat 64 (if i.toNat == 30 then stop else values[i.toNat]?.getD 0)⟩ }
  for _ in [0:64] do
    if s.pc.toNat == stop then return
    let some op := find s.pc.toNat | throw (IO.userError "unknown instruction")
    IO.println s!"path {name} {s.pc.toNat} {((repr op).pretty 10000)}"
    s := execInstPure op s
    if s.status != .Running then throw (IO.userError "execution stopped")
  throw (IO.userError "path did not reach exit")

#eval show IO Unit from do
  let l := localTimerBody.1
  trace "lp0" l 32768 [3,4294967296,60]
  trace "lp1" l 32768 [3,4294967296,0]
  trace "lp2" l 32768 [3,90,60]
  trace "lp3" l 32768 [3,60,60]
  let r := remoteTimerBody.1
  let exit := r + 4 * (remoteTimerBody.2.length - 5)
  trace "rp0" (r+20) exit [3,60,2,60,1]
  trace "rp1" (r+20) exit [3,60,2,60,0]
  trace "rp2" (r+20) exit [3,90,4,60,0]
  trace "rp3" (r+20) exit [3,60,4,60,0]

end PathGenerator
