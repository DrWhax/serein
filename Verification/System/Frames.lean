import LinkedImage
import Arm64.Trusted.ISA.Decode
import Arm64.Trusted.ISA.Eval

namespace Frames
open Arm64 LinkedImage
abbrev X := BitVec 64
abbrev S := CpuState Unit Unit
abbrev M := AsmCore.Mem Unit
set_option maxHeartbeats 6500000
set_option maxRecDepth 24000

theorem rejoin (x : X) :
    x.extractLsb' 56 8 ++ x.extractLsb' 48 8 ++ x.extractLsb' 40 8 ++ x.extractLsb' 32 8 ++
    x.extractLsb' 24 8 ++ x.extractLsb' 16 8 ++ x.extractLsb' 8 8 ++ x.extractLsb' 0 8 = x := by
  repeat' rw [BitVec.extractLsb'_append_extractLsb'_eq_extractLsb' (by rfl)]
  change x.extractLsb' 0 64 = x
  simp

def stack (r : RegFile) (m : M) (lr fp : X) : M :=
  let m := (m.write64 0x3ff0 (r.read 29)).write64 0x3ff8 (r.read 30)
  let m := (m.write64 0x3fb0 (r.read 24)).write64 0x3fb8 (r.read 23)
  let m := (m.write64 0x3fc0 (r.read 22)).write64 0x3fc8 (r.read 21)
  let m := (m.write64 0x3fd0 (r.read 20)).write64 0x3fd8 (r.read 19)
  (m.write64 0x3fe0 fp).write64 0x3fe8 lr


def Outside (a : X) := a.toNat < 0x3fb0 ∨ 0x4000 ≤ a.toNat

theorem write_window (m : M) (a k v : X) (h : Outside k)
    (lo : 0x3fb0 ≤ a.toNat) (hi : a.toNat ≤ 0x3ff8) :
    (m.write64 a v).cells k = m.cells k := by
  have away (n : X) (bound : n.toNat < 8) : k ≠ a + n := by
    unfold Outside at h
    intro eq
    rw [eq, BitVec.toNat_add] at h
    omega
  simp only [AsmCore.Mem.write64, AsmCore.Mem.write8,
    ite_eq_right (away 0#64 (by decide)),
    ite_eq_right (away 1#64 (by decide)),
    ite_eq_right (away 2#64 (by decide)),
    ite_eq_right (away 3#64 (by decide)),
    ite_eq_right (away 4#64 (by decide)),
    ite_eq_right (away 5#64 (by decide)),
    ite_eq_right (away 6#64 (by decide)),
    ite_eq_right (away 7#64 (by decide))]

theorem confined (m : M) (r : RegFile) (lr fp k : X) (h : Outside k) :
    (stack r m lr fp).cells k = m.cells k := by
  unfold stack
  dsimp only
  repeat' first | rfl | (rw [write_window _ _ k _ h (by decide) (by decide)])

theorem restored (m : M) (r : RegFile) (lr fp : X) :
    let f := stack r m lr fp
    f.read64 0x3ff0 = r.read 29 ∧
    f.read64 0x3ff8 = r.read 30 ∧
    f.read64 0x3fb0 = r.read 24 ∧
    f.read64 0x3fb8 = r.read 23 ∧
    f.read64 0x3fc0 = r.read 22 ∧
    f.read64 0x3fc8 = r.read 21 ∧
    f.read64 0x3fd0 = r.read 20 ∧
    f.read64 0x3fd8 = r.read 19 ∧
    f.read64 0x3fe0 = fp ∧
    f.read64 0x3fe8 = lr := by
  exact ⟨rejoin (r.read 29),
         rejoin (r.read 30),
         rejoin (r.read 24),
         rejoin (r.read 23),
         rejoin (r.read 22),
         rejoin (r.read 21),
         rejoin (r.read 20),
         rejoin (r.read 19),
         rejoin fp,
         rejoin lr⟩

#print axioms confined
#print axioms restored

/-- The remaining certificate is a conservative register and frame analysis
of the independently decoded words. Both successors of each conditional
are checked, even for flag combinations that cannot arise at runtime. -/
abbrev Range := Nat × List (BitVec 32)
def roots : List (Range × Nat) := [
  (fitsAdapter,3), (muteAdapter,2), (fromFlagAdapter,2), (toFlagAdapter,1), (noticeAdapter,3),
  (transcriptAdapter,2), (visibleAdapter,3), (acceptAdapter,4), (mirrorAdapter,3), (retryAdapter,3), (publishAdapter,3),
  (deletionCaller,4), (reactionCaller,6), (receiptCaller,3), (profileCaller,5), (responseCaller,1),
  (reviewIdentityCaller,5), (submitIdentityCaller,3), (profileActionCaller,3),
  (acceptsTimer,2),
  (acceptsTimerBody,2),
  (storageSharing,2),
  (storageSharingBody,2),
  (profile,5),
  (profileBody,5),
  (mayPost,5),
  (mayPostBody,5),
  (resend,4),
  (resendBody,4),
  (viewOnce,4),
  (viewOnceBody,4),
  (attachment,4),
  (attachmentBody,4),
  (identity,5),
  (identityBody,5),
  (response,1),
  (responseBody,1),
  (localTimer,3),
  (localTimerBody,3),
  (remoteTimer,5),
  (remoteTimerBody,5),
  (mayRequest,3),
  (mayRequestBody,3),
  (promote,2),
  (promoteBody,2),
  (profileKey,2),
  (profileKeyBody,2),
  (edit,7),
  (editBody,7),
  (deletion,4),
  (deletionBody,4),
  (reaction,6),
  (reactionBody,6),
  (receipt,2),
  (receiptBody,2),
  (acceptsLinkedSync,2),
  (acceptsLinkedSyncBody,2),
  (reviewIdentity,5), (reviewIdentityBody,5),
  (submitIdentity,3), (submitIdentityBody,3),
  (senderGeneration,3), (senderGenerationBody,3),
  (storyAudience,6), (storyAudienceBody,6),
  (manifestBase,3), (manifestBaseBody,3),
  (editCopy,7),
  (shared,2),
  (editCaller,8)]

def lookup (pc : Nat) : List (Range × Nat) → Option Instr
  | [] => none
  | ((base, words),_) :: rest =>
    if base ≤ pc && pc < base + 4 * words.length then do
      guard ((pc-base)%4 == 0)
      decode (← words[(pc-base)/4]?)
    else lookup pc rest

/-- A register contains a value determined by arguments, an arbitrary
initial value of a named register, or a return address. The latter is an
opaque caller token (none) until changed by BL. -/
inductive Value where
  | data
  | original (register : Nat)
  | link (target : Option Nat)
  deriving DecidableEq, BEq, Repr

structure Machine where
  regs : Nat → Value
  flags : Bool := false
  sp : Nat := 0x4000
  slots : List (Nat × Value × Value) := []

def initial (count : Nat) : Machine :=
  {regs := fun n => if n < count then .data else if n == 30 then .link none else .original n}

def known (s : Machine) : Reg → Bool
  | .gpr i => s.regs i.toNat == .data
  | .xzr | .sp => true

def put (s : Machine) (r : BitVec 5) (v : Value) : Machine :=
  {s with regs := fun i => if i == r.toNat then v else s.regs i}

def assign (s : Machine) (r : Reg) (flags : Bool) : Option Machine :=
  let t := {s with flags := s.flags || flags}
  match r with
  | .gpr i => if i.toNat == 18 || i.toNat ≥ 30 then none else some (put t i .data)
  | .xzr => some t
  | .sp => none

def addresses (sp : Nat) (load : Bool) : AddrMode → Option (Nat × Nat)
  | .PreIndex .sp off =>
    let next := (BitVec.ofNat 64 sp + off).toNat
    if !load && next < sp then some (next,next) else none
  | .Offset .sp off => some (sp + off.toNat, sp)
  | .PostIndex .sp off => if load then some (sp,sp+off.toNat) else none
  | _ => none

def legalSlot (ea : Nat) := ea % 16 == 0 && decide (0x3fb0 ≤ ea) && decide (ea + 16 ≤ 0x4000)

def pair (s : Machine) (load : Bool) (a b : Reg) (addr : AddrMode) : Option Machine :=
  match a,b,addresses s.sp load addr with
  | .gpr i,.gpr j,some (ea,sp) =>
    if i != j && i.toNat ≥ 19 && j.toNat ≥ 19 && i.toNat ≤ 30 && j.toNat ≤ 30 &&
       sp % 16 == 0 && sp ≥ 0x3fb0 && sp ≤ 0x4000 && legalSlot ea && ea ≥ min s.sp sp then
      if load then
        match s.slots with
        | (atSlot,x,y) :: rest =>
          if atSlot == ea then some {put (put s i x) j y with slots := rest, sp} else none
        | [] => none
      else if s.slots.any (fun slot => slot.1 == ea) then none
      else some {s with slots := (ea, s.regs i.toNat, s.regs j.toNat) :: s.slots, sp}
    else none
  | _,_,_ => none

def restoredRegs (s : Machine) : Bool :=
  s.sp == 0x4000 && s.slots.isEmpty && s.regs 0 == .data &&
  (List.range 12).all (fun n => s.regs (18+n) == .original (18+n))

def alu (s : Machine) : Instr → Option (Reg × Bool)
  | .logicalShift _ op rd x y _ _ =>
    if known s x && known s y then some (rd, op == .ANDS || op == .BICS) else none
  | .logicalImm _ op rd x _ =>
    if known s x then some (rd, op == .ANDS || op == .BICS) else none
  | .moveWide _ op rd _ _ =>
    if op != .MOVK || known s rd then some (rd, false) else none
  | .bitfield _ .UBFM rd x _ _ => if known s x then some (rd, false) else none
  | .addSubImm _ op rd x _ _ =>
    if known s x then some (rd, op == .ADDS || op == .SUBS) else none
  | .addSubShift _ op rd x y _ _ | .addSubExt _ op rd x y _ _ =>
    if known s x && known s y then some (rd, op == .ADDS || op == .SUBS) else none
  | .condSelect _ _ rd x y _ =>
    if s.flags && known s x && known s y then some (rd, false) else none
  | .condCompareImm _ _ x _ _ _ =>
    if s.flags && known s x then some (.xzr, true) else none
  | _ => none

def arithmetic (s : Machine) (op : Instr) : Option Machine :=
  (alu s op).bind fun (rd, flags) => assign s rd flags

section
set_option linter.unusedSimpArgs false

-- A successful abstract assignment can only clobber the declared destination.
-- Instantiate at arbitrary registers and memory, independently of seed tests.
def writesOnly (cpu : S) (op : Instr) (rd : Reg) : Prop :=
  let t := execInstPure op cpu
  t.sp = cpu.sp ∧ t.mem = cpu.mem ∧ t.pc = cpu.pc + 4 ∧ t.status = cpu.status ∧
  ∀ i, rd ≠ .gpr i → t.regs.read i = cpu.regs.read i

theorem alu_writes (s : Machine) (cpu : S) (op : Instr) (rd : Reg) (f : Bool)
    (h : alu s op = some (rd,f)) (nsp : rd ≠ .sp) : writesOnly cpu op rd := by
  unfold alu at h
  split at h <;> try contradiction
  all_goals
    split at h <;> try contradiction
    simp only [Option.some.injEq, Prod.mk.injEq] at h
    obtain ⟨hr,_⟩ := h
    unfold writesOnly
    simp only [execInstPure, execLogicalShift, execLogicalImm, execMoveWide, execBitfield,
      execAddSubImm, execAddSubShift, execAddSubExt, execCondSelect]
    first
    | simp only [execCondCompare]
      repeat' split
      all_goals simp [CpuState.advancePC,CpuState.setPState]
    | rw [hr]
    all_goals cases rd <;> try contradiction
    all_goals
      simp only [CpuState.writeReg, CpuState.writeReg64, CpuState.advancePC, CpuState.setPState,
        RegFile.read, RegFile.write]
      repeat' split
      all_goals simp [CpuState.setPState, RegFile.read, RegFile.write] <;> intros <;> grind

theorem arithmetic_refines (s t : Machine) (cpu : S) (op : Instr)
    (h : arithmetic s op = some t) :
    let u := execInstPure op cpu
    u.sp = cpu.sp ∧ u.mem = cpu.mem ∧ u.pc = cpu.pc + 4 ∧ u.status = cpu.status ∧
    ∀ i : BitVec 5, t.regs i.toNat ≠ .data →
      t.regs i.toNat = s.regs i.toNat ∧ u.regs.read i = cpu.regs.read i := by
  unfold arithmetic at h
  obtain ⟨⟨rd,f⟩,hd,ha⟩ := Option.bind_eq_some_iff.mp h
  change assign s rd f = some t at ha
  have nsp : rd ≠ .sp := by intro he; rw [he] at ha; contradiction
  obtain ⟨sp,m,p,st,wr⟩ := alu_writes s cpu op rd f hd nsp
  refine ⟨sp,m,p,st,?_⟩
  intro i hi
  cases rd with
  | sp => contradiction
  | xzr =>
    simp [assign] at ha
    subst t
    exact ⟨rfl,wr _ (by simp)⟩
  | gpr r =>
    unfold assign at ha
    simp only at ha
    split at ha <;> try contradiction
    cases ha
    have ne : i.toNat ≠ r.toNat := by intro e; simp [put, e] at hi
    exact ⟨by simp [put, ne], wr _ (by simp; grind)⟩

#print axioms arithmetic_refines
end

def next (s : Machine) : Instr → Option Machine
  | .stp .W64 a b addr => pair s false a b addr
  | .ldp .W64 false a b addr => pair s true a b addr
  | op => arithmetic s op

def target (pc : Nat) (offset : X) : Nat := (BitVec.ofNat 64 pc + offset).toNat

-- Carry the decoded operation as an index. The executor and the audit
-- therefore use exactly the same operands even in the fallback case.
inductive Action : Option Instr → Type where
  | jump (d : X) : Action (some (.b d))
  | call (d : X) : Action (some (.bl d))
  | branch (cc : CondCode) (d : X) : Action (some (.bCond cc d))
  | cmp (w : Width) (nz : Bool) (r : Reg) (d : X) : Action (some (.cbz w nz r d))
  | test (w : Width) (nz : Bool) (r : Reg) (bit : Nat) (d : X) : Action (some (.tbz w nz r bit d))
  | ret (i : BitVec 5) : Action (some (.ret (.gpr i)))
  | trap : Action (some (.system true 1))
  | normal (op : Instr) : Action (some op)
  | missing : Action none

def classify : (op : Option Instr) → Action op
  | some (.b d) => .jump d
  | some (.bl d) => .call d
  | some (.bCond cc d) => .branch cc d
  | some (.cbz w nz r d) => .cmp w nz r d
  | some (.tbz w nz r bit d) => .test w nz r bit d
  | some (.ret (.gpr i)) => .ret i
  | some (.system true 1) => .trap
  | some op => .normal op
  | none => .missing

def checkAt (go : Nat → Machine → Bool) (pc : Nat) (s : Machine) {op : Option Instr} : Action op → Bool
  | .jump delta => go (target pc delta) s
  | .call delta => go (target pc delta) (put s 30 (.link (some (pc+4))))
  | .branch _ delta => s.flags && go (target pc delta) s && go (pc+4) s
  | .cmp _ _ r delta | .test _ _ r _ delta =>
    known s r && go (target pc delta) s && go (pc+4) s
  | .ret r =>
    match s.regs r.toNat with
    | .link none => r.toNat == 30 && restoredRegs s
    | .link (some dest) => r.toNat == 30 && go dest s
    | _ => false
  | .trap => pc == editCaller.1 + 64 && restoredRegs s
  | .normal op =>
    match next s op with
    | some t => go (pc+4) t
    | none => false
  | .missing => false

def auditFor (code : Nat → Option Instr) : Nat → Nat → Machine → Bool
  | 0, _, _ => false
  | n+1, pc, s => checkAt (auditFor code n) pc s (classify (code (BitVec.ofNat 64 pc).toNat))

def audit := auditFor (fun pc => lookup pc roots)

def checks (r : Range × Nat) := audit 64 r.1.1 (initial r.2)

theorem all_entries : roots.length = 70 ∧ roots.all checks = true := by decide +kernel
#print axioms all_entries
-- Relate the wrapper to the actual stack instructions at both ends.
set_option exponentiation.threshold 2048
set_option linter.unusedSimpArgs false
def initialCPU (seed : RegFile) (bytes : X → BitVec 8) : S :=
  { os := (), sp := 0x4000, regs := seed
    mem := AsmCore.Mem.ofFn bytes (fun a => if 0x3fb0 ≤ a.toNat && a.toNat < 0x4000 then some AsmCore.Perm.rw else none) }

def push (s : S) := Arm64.execInstPure (.stp .W64 (.gpr 29) (.gpr 30) (.PreIndex .sp 0xfffffffffffffff0)) s
def pop (s : S) := Arm64.execInstPure (.ldp .W64 false (.gpr 29) (.gpr 30) (.PostIndex .sp 16)) s


def frame16 (r : RegFile) (m : M) := (m.write64 0x3ff0 (r.read 29)).write64 0x3ff8 (r.read 30)

theorem wrapper_save (r : RegFile) (b : X → BitVec 8) :
    let st := initialCPU r b
    push st = {st with mem := frame16 r st.mem, sp := 0x3ff0, pc := 4} := by
  simp +ground only [push, pop, Arm64.execInstPure, execStp, execLdp, checkAddrSPAligned,
    checkRegSPAligned, AddrMode.baseReg, CpuState.spAligned, evalAddrMode, CpuState.readReg64,
    CpuState.writeReg, CpuState.writeReg64, CpuState.setMem, CpuState.advancePC, initialCPU]
  rfl
theorem wrapper_restore (r u : RegFile) (b : X → BitVec 8) :
    let s := initialCPU r b
    let t := pop { s with regs := u, mem := frame16 r s.mem, sp := 0x3ff0 }
    t.sp = 0x4000 ∧ t.regs.read 29 = r.read 29 ∧ t.regs.read 30 = r.read 30 := by
  simp +ground only [push, pop, Arm64.execInstPure, execStp, execLdp, checkAddrSPAligned,
    checkRegSPAligned, AddrMode.baseReg, CpuState.spAligned, evalAddrMode, CpuState.readReg64,
    CpuState.writeReg, CpuState.writeReg64, CpuState.setMem, CpuState.advancePC, initialCPU]
  exact ⟨rfl, rejoin (r.read 29), rejoin (r.read 30)⟩

#print axioms wrapper_save
#print axioms wrapper_restore

theorem wrapper_words :
    [localTimer,remoteTimer,response].map (fun entry =>
      (entry.2.head?.bind decode, entry.2[5]?.bind decode, entry.2[6]?.bind decode)) =
    List.replicate 3 (some (.stp .W64 (.gpr 29) (.gpr 30) (.PreIndex .sp 0xfffffffffffffff0)),
                      some (.ldp .W64 false (.gpr 29) (.gpr 30) (.PostIndex .sp 16)),
                      some (.ret (.gpr 30))) := by rfl

theorem remote_words :
    ((remoteTimerBody.2.take 4 ++ remoteTimerBody.2.drop 44).map decode) =
      [some (Arm64.Instr.stp (AsmCore.RegWidth.W64) (Arm64.Reg.gpr 0x18#5) (Arm64.Reg.gpr 0x17#5) (Arm64.AddrMode.PreIndex (Arm64.Reg.sp) 0xffffffffffffffc0#64)),
       some (Arm64.Instr.stp (AsmCore.RegWidth.W64) (Arm64.Reg.gpr 0x16#5) (Arm64.Reg.gpr 0x15#5) (Arm64.AddrMode.Offset (Arm64.Reg.sp) 0x0000000000000010#64)),
       some (Arm64.Instr.stp (AsmCore.RegWidth.W64) (Arm64.Reg.gpr 0x14#5) (Arm64.Reg.gpr 0x13#5) (Arm64.AddrMode.Offset (Arm64.Reg.sp) 0x0000000000000020#64)),
       some (Arm64.Instr.stp (AsmCore.RegWidth.W64) (Arm64.Reg.gpr 0x1d#5) (Arm64.Reg.gpr 0x1e#5) (Arm64.AddrMode.Offset (Arm64.Reg.sp) 0x0000000000000030#64)),
       some (Arm64.Instr.ldp (AsmCore.RegWidth.W64) false (Arm64.Reg.gpr 0x1d#5) (Arm64.Reg.gpr 0x1e#5) (Arm64.AddrMode.Offset (Arm64.Reg.sp) 0x0000000000000030#64)),
       some (Arm64.Instr.ldp (AsmCore.RegWidth.W64) false (Arm64.Reg.gpr 0x14#5) (Arm64.Reg.gpr 0x13#5) (Arm64.AddrMode.Offset (Arm64.Reg.sp) 0x0000000000000020#64)),
       some (Arm64.Instr.ldp (AsmCore.RegWidth.W64) false (Arm64.Reg.gpr 0x16#5) (Arm64.Reg.gpr 0x15#5) (Arm64.AddrMode.Offset (Arm64.Reg.sp) 0x0000000000000010#64)),
       some (Arm64.Instr.ldp (AsmCore.RegWidth.W64) false (Arm64.Reg.gpr 0x18#5) (Arm64.Reg.gpr 0x17#5) (Arm64.AddrMode.PostIndex (Arm64.Reg.sp) 0x0000000000000040#64)),
       some (Arm64.Instr.ret (Arm64.Reg.gpr 0x1e#5))] := by rfl
#print axioms wrapper_words
#print axioms remote_words

-- Independent concrete cross-check of the abstract footprint. The call
-- arguments are fixed for each pair of runs, all other GPRs and bytes vary.
def stepCPU (s : S) : S :=
  match lookup s.pc.toNat roots with
  | some op => execInstPure op s
  | none => s.setStatus (.Exception "outside code")

def vary (n i : Nat) : X :=
  BitVec.ofNat 64 ((n+1)*6364136223846793005 + (i+1)*1442695040888963407)

def exercise (entry : Range) (arity sample seed : Nat) : IO (X × X) := do
  let ret := 0x8000#64
  let timer := entry.1 == remoteTimer.1 || entry.1 == remoteTimerBody.1 ||
               entry.1 == localTimer.1 || entry.1 == localTimerBody.1
  let arg (i : Nat) : X :=
    if entry.1 == response.1 || entry.1 == responseBody.1 || entry.1 == responseCaller.1 then BitVec.ofNat 64 (sample % 6)
    else if entry.1 == toFlagAdapter.1 then BitVec.ofNat 64 (sample % 3)
    else if entry.1 == fromFlagAdapter.1 then
      if sample % 4 == 3 then (if i == 0 then vary sample i else 0)
      else if i == 0 then BitVec.ofNat 64 (sample % 4) else 1
    else if entry.1 == noticeAdapter.1 && i == 0 then BitVec.ofNat 64 (sample % 4)
    else if entry.1 == fitsAdapter.1 || (entry.1 == muteAdapter.1 && i == 0) then vary sample i
    else if timer then
      if i == 4 then BitVec.ofNat 64 (sample % 2)
      else if i == 1 && sample % 3 == 0 then 0x100000000
      else vary sample i &&& 0xffffffff
    else if entry.1 == editCaller.1 && i ≥ 6 then
      if i == 7 then 1900000000000 else BitVec.ofNat 64 (1899913599999 + sample % 3)
    else BitVec.ofNat 64 (sample.testBit i).toNat
  let regs : RegFile := ⟨fun i =>
    if i == 30 then ret else if i.toNat < arity then arg i.toNat else vary seed i.toNat⟩
  let init := initialCPU regs (fun a => (vary seed a.toNat).truncate 8)
  let mut s := {init with pc := BitVec.ofNat 64 entry.1}
  for _ in [0:64] do
    if s.pc == ret then break
    s := stepCPU s
    unless s.status == .Running do throw (IO.userError "ISA fault during ABI check")
  unless s.pc == ret && s.sp == init.sp &&
      (List.range 12).all (fun i => s.regs.read (BitVec.ofNat 5 (18+i)) == regs.read (BitVec.ofNat 5 (18+i))) do
    throw (IO.userError s!"frame mismatch at {entry.1}")
  return (s.regs.read 0, if timer || entry.1 == toFlagAdapter.1 then s.regs.read 1 else 0)

#eval show IO Unit from do
  let mut count := 0
  for (entry,arity) in roots do
    for sample in [0:32] do
      let first ← exercise entry arity sample (2*sample)
      let second ← exercise entry arity sample (2*sample+1)
      unless first == second do throw (IO.userError "scratch-dependent return")
      count := count+2
  IO.println s!"ABI executions {count}"

end Frames

namespace Frames
open Arm64
set_option maxHeartbeats 3000000

-- Extract the NZCV write as an option. A non-writing operation preserves
-- the incoming flags. Only a real producer may initialize unknown flags.
def compareFlags (w : Width) (sub : Bool) (x : X) (imm : BitVec 5)
    (fallback : BitVec 4) (cond : CondCode) (flags : PState) : PState :=
  if ConditionHolds cond flags then
    (evalAddSub w (if sub then .SUBS else .ADDS) x (imm.zeroExtend 64) none).2.getD flags
  else PState.ofBits4 fallback

def nzcv (s : S) : Instr → Option PState
  | .condCompareImm w sub x imm flags cc =>
    some (compareFlags w sub (s.readReg w x) imm flags cc s.pstate)
  | .logicalShift w op _ x y shift n =>
    (evalLogical w op (s.readReg w x) (shiftVal w (s.readReg w y) shift n) s.pstate).2
  | .logicalImm w op _ x imm =>
    (evalLogical w op (s.readReg w x) imm s.pstate).2
  | .addSubImm w op _ x imm shift =>
    (evalAddSub w op (s.readReg w x) (if shift then imm.zeroExtend 64 <<< 12 else imm.zeroExtend 64)).2
  | .addSubShift w op _ x y shift n =>
    (evalAddSub w op (s.readReg w x) (shiftVal w (s.readReg w y) shift n)).2
  | .addSubExt w op _ x y ext n =>
    (evalAddSub w op (s.readReg w x) (extendVal w (s.readReg64 y) ext n)).2
  | _ => none

theorem logic (w : Width) (op : LogicalOp) (x y : X) (p : PState) :
    (evalLogical w op x y p).2.isSome = (op == .ANDS || op == .BICS) := by
  cases w <;> cases op <;> rfl

theorem add (w : Width) (op : AddSubOp) (x y : X) :
    (evalAddSub w op x y).2.isSome = (op == .ADDS || op == .SUBS) := by
  cases w <;> cases op <;> rfl

theorem compare_state (cpu : S) (w : Width) (sub : Bool) (rn : Reg)
    (imm : BitVec 5) (flags : BitVec 4) (cc : CondCode) :
    (execInstPure (.condCompareImm w sub rn imm flags cc) cpu).pstate =
      compareFlags w sub (cpu.readReg w rn) imm flags cc cpu.pstate := by
  simp only [execInstPure,execCondCompare,compareFlags]
  split
  · cases w <;> cases sub <;> rfl
  · rfl

theorem flag_effect (s : Machine) (cpu : S) (op : Instr) (rd : Reg) (f : Bool)
    (h : alu s op = some (rd,f)) :
    (nzcv cpu op).isSome = f ∧
    (execInstPure op cpu).pstate = (nzcv cpu op).getD cpu.pstate := by
  unfold alu at h
  split at h <;> try contradiction
  all_goals
    split at h <;> try contradiction
    simp only [Option.some.injEq,Prod.mk.injEq] at h
    obtain ⟨_,rfl⟩ := h
    constructor
    · simp only [nzcv,logic,add] <;> rfl
    · first
      | rfl
      | exact compare_state ..
      | simp only [execInstPure,nzcv,execLogicalImm,execLogicalShift,execAddSubImm,
          execAddSubShift,execAddSubExt]
        split <;> rename_i heq <;> rw [heq] <;> rfl

theorem flag_state (s t : Machine) (cpu : S) (op : Instr)
    (h : arithmetic s op = some t) :
    t.flags = (s.flags || (nzcv cpu op).isSome) ∧
    (execInstPure op cpu).pstate = (nzcv cpu op).getD cpu.pstate := by
  unfold arithmetic at h
  obtain ⟨⟨rd,f⟩,hd,ha⟩ := Option.bind_eq_some_iff.mp h
  obtain ⟨e,v⟩ := flag_effect s cpu op rd f hd
  rw [e]
  refine ⟨?_,v⟩
  change assign s rd f = some t at ha
  unfold assign at ha
  simp only at ha
  split at ha <;> try contradiction
  all_goals try split at ha
  all_goals cases ha <;> rfl

def follows (s : S) (op : Instr) (d : X) :=
  execInstPure op s = s.setPC (s.pc + d) ∨ execInstPure op s = s.advancePC

theorem branch_choices (s : S) (d : X) (c : CondCode) (w : Width) (r : Reg) (n : Nat) (nz : Bool) :
    follows s (.bCond c d) d ∧ follows s (.cbz w nz r d) d ∧ follows s (.tbz w nz r n d) d := by
  unfold follows
  simp only [execInstPure]
  grind

theorem call_return (s : S) (d : X) (r : Reg) :
    let call := execInstPure (.bl d) s
    call.pc = s.pc + d ∧ call.regs.read 30 = s.pc + 4 ∧
    (execInstPure (.ret (.gpr 30)) call).pc = s.pc + 4 ∧
    execInstPure (.ret r) s = s.setPC (s.readReg64 r) ∧
    execInstPure (.b d) s = s.setPC (s.pc+d) := by
  exact ⟨rfl,rfl,rfl,rfl,rfl⟩

#print axioms flag_effect
#print axioms flag_state
#print axioms branch_choices
#print axioms call_return
end Frames
