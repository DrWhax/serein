import System.Transitions
import System.PolicyArm64

/-! Return-value semantics of the four Darwin arm64 entry points. Each matched
basic block models its live registers and flags only. The linker check resolves
external B and BL destinations before zeroing their immediate fields. Stack
save/restore, ABI conformance, and the linker's address map are assumptions. -/
namespace SereinSystem.TypedArm64
open Transitions

abbrev Words := List Nat
def timerWrapper : Words :=
  [0xa9bf7bfd,0x910003fd,0x92409c21,0x94000000,0x12002021,0xa8c17bfd,0xd65f03c0]
def responseWrapper : Words :=
  [0xa9bf7bfd,0x910003fd,0x94000000,0x12bfdfc8,0x0a080000,0xa8c17bfd,0xd65f03c0]
def identityWrapper : Words := [0x14000000]

def identityWords : Words :=
  [0x52000048,0x2a000108,0x2a210109,0x2a280048,0x12000108,0x7200009f,0x5280004a,
   0x1a9f114a,0x7200007f,0x1a9f054a,0x7200013f,0x1a8a1100,0xd65f03c0]
def responseWords : Words :=
  [0x72001c08,0x540001a0,0x121f1909,0x5280002a,0x7100151f,0x1a8a054c,0x52a0200b,
   0x7100113f,0x1a9f016b,0x7100093f,0x1a8b03e9,0x2a1f03eb,0x1a8c014a,0x14000004,
   0x52800009,0x5280000a,0x5280200b,0x5280400c,0x7100111f,0x1a8b018b,0x121e7908,
   0x52a0002c,0x7100051f,0x1a9f0188,0x2a0b0129,0x2a080128,0x2a0a0100,0xd65f03c0]
def localWords : Words :=
  [0x92601c28,0xd2c00029,0xeb09011f,0x540001e1,0x34000062,0x31000409,0x5a9f3120,
   0xd2c00029,0xeb09011f,0x1a8103e8,0x52802009,0x6b02011f,0x1a8903e8,0x7100005f,
   0x2a0003e9,0xaa028120,0x1a881501,0xd65f03c0,0x6b01005f,0x54fffe41,0x17fffff3]
def remoteWords : Words :=
  [0xa9bc5ff8,0xa90157f6,0xa9024ff4,0xa9037bfd,0x9100c3fd,0xaa0403f7,0xaa0303f3,
   0xaa0203f5,0xaa0103f6,0xaa0003f4,0x7100005f,0x1a9f07e0,0x6b14005f,0x1a9f37e1,
   0x94000000,0x370000f7,0x370000c0,0x52800009,0x2a1403e8,0xaa168100,0xd3609ec8,
   0x14000016,0x7100027f,0x2a2002e8,0x36000108,0x1a9f17e8,0x7200001f,0x1a9412a9,
   0xaa138120,0x370001b7,0x52800009,0x1400000c,0x1a9f17e8,0x92601ec9,0xd2c0002a,
   0xeb0a013f,0x1a9603e9,0x7200001f,0x1a9412aa,0xaa138140,0x6b13013f,0x54fffea0,
   0x52802009,0x2a080121,0xa9437bfd,0xa9424ff4,0xa94157f6,0xa8c45ff8,0xd65f03c0]

def programs : List (String × Words) :=
  [("identity",identityWrapper),("identity.body",identityWords),
   ("response",responseWrapper),("response.body",responseWords),
   ("localTimer",timerWrapper),("localTimer.body",localWords),
   ("remoteTimer",timerWrapper),("remoteTimer.body",remoteWords)]

/-- Include the name-to-program mapping itself in the audited closure. -/
theorem catalog : programs = [
    ("identity",identityWrapper), ("identity.body",identityWords),
    ("response",responseWrapper), ("response.body",responseWords),
    ("localTimer",timerWrapper), ("localTimer.body",localWords),
    ("remoteTimer",timerWrapper), ("remoteTimer.body",remoteWords)] := rfl

/-- ORN and EOR only contribute bit zero. W10 holds an enum discriminator. -/
def runIdentity (i : Inputs) : Words → Words → Option Nat
  | [0x14000000],
    [0x52000048,0x2a000108,0x2a210109,0x2a280048,0x12000108,0x7200009f,0x5280004a,
     0x1a9f114a,0x7200007f,0x1a9f054a,0x7200013f,0x1a8a1100,0xd65f03c0] =>
    let r8 := !i.supplied || i.first
    let r9 := r8 || !i.known
    let r8 := i.supplied || !r8
    let r10 := if i.aci then 2 else 0
    let r10 := if i.same then 1 else r10
    some (if r9 then r8.toNat else r10)
  | _, _ => none

def tag : Decision → Nat | .keep => 0 | .install => 1 | .refresh => 2
theorem identity_correct (i : Inputs) :
    runIdentity i identityWrapper identityWords = some (tag (eval i identity)) := by
  rcases i with ⟨_,_,_,_,_,_,a,b,c,d,e⟩
  cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> rfl

/-- Swift passes zero-based enum tags, independently of the wire raw value. -/
def requestTag : Request → Nat
  | .accept => 0 | .delete => 1 | .block => 2 | .blockAndDelete => 3
  | .spam => 4 | .blockAndSpam => 5

def runResponse (x : Nat) : Words → Words → Option Nat
  | [0xa9bf7bfd,0x910003fd,0x94000000,0x12bfdfc8,0x0a080000,0xa8c17bfd,0xd65f03c0],
    [0x72001c08,0x540001a0,0x121f1909,0x5280002a,0x7100151f,0x1a8a054c,0x52a0200b,
     0x7100113f,0x1a9f016b,0x7100093f,0x1a8b03e9,0x2a1f03eb,0x1a8c014a,0x14000004,
     0x52800009,0x5280000a,0x5280200b,0x5280400c,0x7100111f,0x1a8b018b,0x121e7908,
     0x52a0002c,0x7100051f,0x1a9f0188,0x2a0b0129,0x2a080128,0x2a0a0100,0xd65f03c0] =>
    let r8 := x &&& 255
    let (r9,r10,r11) := if r8 = 0 then (0,0,256) else
      let r9 := r8 &&& 254
      let r12 := if r8 = 5 then 1 else 2
      let r11 := if r9 = 4 then 16777216 else 0
      (if r9 = 2 then 0 else r11, if r9 = 2 then 1 else r12, 0)
    let r11 := if r8 = 4 then 512 else r11
    let r8 := if r8 &&& 0xfffffffd = 1 then 65536 else 0
    some ((r9 ||| r11 ||| r8 ||| r10) &&& 0x0101ffff)
  | _, _ => none

def byte (x : Option Bool) : Nat := (x.map Bool.toNat).getD 2
theorem response_correct (i : Inputs) :
    runResponse (requestTag i.request) responseWrapper responseWords =
      some (byte (eval i blocked) + 256 * byte (eval i sharing) +
            65536 * (eval i removes).toNat + 16777216 * (eval i reports).toNat) := by
  cases h : i.request <;> simp only [blocked, sharing, removes, reports, rejects, isAction, eval, Slot.read, h] <;> decide

/-- Live lanes of ORR X0, Wlo, Xhi LSL #32 and the low nine bits of W1.
Bit zero marks nil. Bit eight carries the notification flag. -/
abbrev Result := UInt32 × Option UInt32 × Bool
def pack (lo hi : UInt32) (z noticeBit : Bool) : Result :=
  (lo, if z then none else some hi, noticeBit)

def runLocal (v payload d : UInt32) (nilTag : Bool) : Words → Words → Option Result
  | [0xa9bf7bfd,0x910003fd,0x92409c21,0x94000000,0x12002021,0xa8c17bfd,0xd65f03c0],
    [0x92601c28,0xd2c00029,0xeb09011f,0x540001e1,0x34000062,0x31000409,0x5a9f3120,
     0xd2c00029,0xeb09011f,0x1a8103e8,0x52802009,0x6b02011f,0x1a8903e8,0x7100005f,
     0x2a0003e9,0xaa028120,0x1a881501,0xd65f03c0,0x6b01005f,0x54fffe41,0x17fffff3] =>
    -- B.NE to 18 tests a present value. CBZ skips ADDS for nil and zero.
    let add := if nilTag then d != 0 else d != payload
    let r9 := v + 1
    let carry := v == 0xffffffff
    let r0 := if add then (if carry then 0xffffffff else r9) else v
    let r8 := if nilTag then 0 else payload
    some (pack r0 d (d == 0) (r8 != d))
  | _, _ => none

def runRemote (v payload n d : UInt32) (nilTag explicitBit : Bool) (wrapper code : Words) : Option Result :=
  match wrapper, code.take 21, code.drop 21 with
  | [0xa9bf7bfd,0x910003fd,0x92409c21,0x94000000,0x12002021,0xa8c17bfd,0xd65f03c0],
    [0xa9bc5ff8,0xa90157f6,0xa9024ff4,0xa9037bfd,0x9100c3fd,0xaa0403f7,0xaa0303f3,
     0xaa0203f5,0xaa0103f6,0xaa0003f4,0x7100005f,0x1a9f07e0,0x6b14005f,0x1a9f37e1,
     0x94000000,0x370000f7,0x370000c0,0x52800009,0x2a1403e8,0xaa168100,0xd3609ec8],
    [0x14000016,0x7100027f,0x2a2002e8,0x36000108,0x1a9f17e8,0x7200001f,0x1a9412a9,
     0xaa138120,0x370001b7,0x52800009,0x1400000c,0x1a9f17e8,0x92601ec9,0xd2c0002a,
     0xeb0a013f,0x1a9603e9,0x7200001f,0x1a9412aa,0xaa138140,0x6b13013f,0x54fffea0,
     0x52802009,0x2a080121,0xa9437bfd,0xa9424ff4,0xa94157f6,0xa8c45ff8,0xd65f03c0] => do
    -- CSET NE / HS, then the original three-word timer program.
    let r0 ← Interleaving.Arm64.run ⟨n != 0, decide (v ≤ n), false,false,false⟩
      false false false Interleaving.Arm64.timerCode
    if explicitBit || r0 then
      let r8 := explicitBit || !r0
      let lo := if r0 then n else v
      if r8 then return pack lo d (d == 0) explicitBit
      else
        let r9 := if nilTag then 0 else payload
        return pack lo d (d == 0) (r9 != d)
    else return pack v payload nilTag false
  | _, _, _ => none

def prior (p : UInt32) (nilTag : Bool) : Option UInt32 := if nilTag then none else some p

theorem local_correct (i : Inputs) (p : UInt32) (t : Bool) (h : i.seconds = prior p t) :
    runLocal i.version p i.duration t timerWrapper localWords =
      some (eval i localVersion, eval i normalized, eval i changed) := by
  cases t <;> simp [runLocal, timerWrapper, localWords, pack, localVersion, changed,
    normalized, version, seconds, duration, eval, h, prior] <;> grind

theorem remote_correct (i : Inputs) (p : UInt32) (t : Bool) (h : i.seconds = prior p t) :
    runRemote i.version p i.incoming i.duration t i.explicitUpdate timerWrapper remoteWords =
      some (eval i remoteVersion, eval i remoteSeconds, eval i notice) := by
  have nz : (0 : UInt32) < i.incoming ↔ i.incoming ≠ 0 := by
    simp [UInt32.lt_iff_toNat_lt, ← UInt32.toNat_inj]
    omega
  cases t <;> cases he : i.explicitUpdate <;>
    simp [runRemote, timerWrapper, remoteWords, List.take, List.drop, Interleaving.Arm64.timerCode,
      Interleaving.Arm64.run, pack, remoteVersion, remoteSeconds, notice, normalized,
      advanceVersion, acceptDuration, changed, explicitUpdate, version, seconds, duration,
      incoming, eval, h, prior, he, Interleaving.acceptsTimer, nz] <;> grind

end SereinSystem.TypedArm64
