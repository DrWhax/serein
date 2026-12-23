import Simulation

/-! Lockstep execution for the accepted ARM64 subset. Start fixes the
entry address, canonical aligned SP, running status and stack rights.
The two states can differ on every other input except argument registers.
The signed time precondition applies only at the edit caller. -/

namespace Execution
open Arm64 Frames Simulation LinkedImage

set_option maxHeartbeats 4000000
set_option maxRecDepth 24000
set_option linter.unusedSimpArgs false

-- Permissions of Unit metadata do not change when an instruction spills.
def Ready (m : M) : Prop :=
  ∀ a, legalSlot a →
    m.canRead (word a) 8 ∧ m.canRead (word a+8#64) 8 ∧
    m.canWrite (word a) 8 ∧ m.canWrite (word a+8#64) 8

theorem canonical (r : RegFile) (b : X → BitVec 8) : Ready (initialCPU r b).mem := by
  intro a legal
  rcases positions _ legal with rfl|rfl|rfl|rfl|rfl <;> exact ⟨rfl,rfl,rfl,rfl⟩

theorem bytes (m : M) (p a : X) (v : BitVec 8) :
    (m.write8 p v).perm a = m.perm a ∧ (m.write8 p v).metaReadable a = m.metaReadable a := by
  by_cases e : a = p
  · subst a
    simp only [AsmCore.Mem.perm,AsmCore.Mem.metaReadable,AsmCore.Mem.write8,↓reduceIte]
    cases m.cells p with
    | none => exact ⟨rfl,rfl⟩
    | some pair => rcases pair with ⟨_|⟨p,u⟩,z⟩ <;> exact ⟨rfl,rfl⟩
  · simp [AsmCore.Mem.perm,AsmCore.Mem.metaReadable,AsmCore.Mem.write8,e]

theorem grant (m : M) (p a : X) (v : BitVec 8) (f : Option AsmCore.Perm → Bool) (n : Nat) :
    (m.write8 p v).allPerm f a n = m.allPerm f a n ∧
    (m.write8 p v).allMetaReadable a n = m.allMetaReadable a n := by
  induction n generalizing a with
  | zero => exact ⟨rfl,rfl⟩
  | succ n ih =>
    simp only [AsmCore.Mem.allPerm,AsmCore.Mem.allMetaReadable,(bytes m p a v).1,
               (bytes m p a v).2,(ih (a+1#64)).1,(ih (a+1#64)).2,and_self]

theorem write8 (m : M) (p : X) (v : BitVec 8) (ok : Ready m) : Ready (m.write8 p v) := by
  intro a h
  have same (b : X) (f : Option AsmCore.Perm → Bool) := (grant m p b v f 8).1
  have mOkay (b : X) := (grant m p b v (fun _ => false) 8).2
  simpa only [AsmCore.Mem.canRead,AsmCore.Mem.canWrite,same,mOkay] using ok a h

theorem write_pair (m : M) (a : Nat) (x y : X) (h : Ready m) : Ready (spill m a x y) := by
  unfold spill AsmCore.Mem.write64
  repeat' apply write8
  exact h

def validSP (sp : Nat) := (word sp &&& 15#64) = 0#64

theorem aligned (sp : Nat) (lo : 0x3fb0 ≤ sp) (hi : sp ≤ 0x4000) (h : sp % 16 = 0) :
    validSP sp := by
  have pos : sp = 0x3fb0 ∨ sp = 0x3fc0 ∨ sp = 0x3fd0 ∨ sp = 0x3fe0 ∨ sp = 0x3ff0 ∨ sp = 0x4000 := by omega
  rcases pos with rfl|rfl|rfl|rfl|rfl|rfl <;> rfl

theorem safe_pair (c : S) (s a sp : Nat) (load : Bool) (addr : AddrMode) (i j : I)
    (hs : c.sp = word s) (h : addresses s load addr = some (a,sp)) (legal : legalSlot a)
    (ready : Ready c.mem) (live : c.status = .Running) (ok : validSP s) :
    (execInstPure (ins load (.gpr i) (.gpr j) addr) c).status = .Running := by
  have align : checkAddrSPAligned c addr = true := by
    unfold addresses at h
    split at h <;> try contradiction
    all_goals simp [checkAddrSPAligned,checkRegSPAligned,AddrMode.baseReg,CpuState.spAligned,hs,
                    show (word s &&& 15#64) = 0#64 from ok]
  obtain ⟨e,wb⟩ := ea c s a sp load addr hs h
  obtain ⟨r1,r2,w1,w2⟩ := ready a legal
  cases load <;>
    simp only [ins,Bool.false_eq_true,↓reduceIte,execInstPure,execStp,execLdp,e,align,
      Bool.not_true,MemWidth.bytes,r1,r2,w1,w2,Bool.true_and]
  all_goals
    rcases wb with wb | ⟨wb,_⟩ <;> rw [wb] <;>
      simp [CpuState.writeReg,CpuState.writeReg64,CpuState.advancePC,CpuState.setMem,live]


def SameRegs (s : Machine) (a b : RegFile) :=
  ∀ i : I, s.regs i.toNat = .data → a.read i = b.read i

def Saved (s : Machine) (a b : M) :=
  ∀ p x y, (p,x,y) ∈ s.slots →
    (x = .data → a.read64 (word p) = b.read64 (word p)) ∧
    (y = .data → a.read64 (word p+8) = b.read64 (word p+8))

structure Same (s : Machine) (a b : S) : Prop where
  file : SameRegs s a.regs b.regs
  flags : s.flags → a.pstate = b.pstate
  slots : Saved s a.mem b.mem

theorem update (s : Machine) (a b : RegFile) (i : I) (v : Value) (x y : X)
    (h : SameRegs s a b) (eq : v = .data → x = y) :
    SameRegs (put s i v) (a.write i x) (b.write i y) := by
  intro j
  by_cases e : j = i
  · subst j; simpa [put,RegFile.read,RegFile.write] using eq
  · have n : j.toNat ≠ i.toNat := fun h => e (BitVec.toNat_inj.mp h)
    simpa [put,RegFile.read,RegFile.write,e,n] using h j

theorem read64 (s : Machine) (a b : S) (sp : a.sp = b.sp) (h : Same s a b)
    (r : Reg) (k : known s r) : a.readReg64 r = b.readReg64 r := by
  cases r with
  | xzr => rfl
  | sp => exact sp
  | gpr i =>
    have data : s.regs i.toNat = .data := by
      cases e : s.regs i.toNat <;> first | rfl | (simp only [known,e] at k; contradiction)
    simp only [CpuState.readReg64,h.file i data]

theorem read (s : Machine) (a b : S) (sp : a.sp = b.sp) (h : Same s a b)
    (w : Width) (r : Reg) (k : known s r) : a.readReg w r = b.readReg w r := by
  cases w <;> simp [CpuState.readReg,CpuState.readReg32,read64 s a b sp h r k]

-- Compare the value assigned and the optional NZCV write. Unknown
-- destinations may start different, including the UBFM destination.
def effect (a : S) : Instr → X × Option PState
  | .condCompareImm w sub x imm flags cc =>
      (0,some (compareFlags w sub (a.readReg w x) imm flags cc a.pstate))
  | .logicalShift w op _ x y shift n =>
      evalLogical w op (a.readReg w x) (shiftVal w (a.readReg w y) shift n) default
  | .logicalImm w op _ x m => evalLogical w op (a.readReg w x) m default
  | .addSubImm w op _ x imm shift =>
      evalAddSub w op (a.readReg w x) (if shift then imm.zeroExtend 64 <<< 12 else imm.zeroExtend 64)
  | .addSubShift w op _ x y shift n =>
      evalAddSub w op (a.readReg w x) (shiftVal w (a.readReg w y) shift n)
  | .addSubExt w op _ x y ext n =>
      evalAddSub w op (a.readReg w x) (extendVal w (a.readReg64 y) ext n)
  | .moveWide w op rd imm hw =>
      let v := imm.zeroExtend 64 <<< hw
      (match op with
       | .MOVZ => v
       | .MOVN => ~~~v
       | .MOVK => (a.readReg w rd &&& ~~~(0xffff#64 <<< hw)) ||| v, none)
  | .bitfield w .UBFM _ x imm bits => (evalBitfield w .UBFM 0 (a.readReg w x) imm bits,none)
  | .condSelect w op _ x y cc =>
      let v := a.readReg w y
      (if ConditionHolds cc a.pstate then a.readReg w x else
       match op with
       | .CSEL => v
       | .CSINC => v+1
       | .CSINV => ~~~v
       | .CSNEG => 0-v,none)
  | _ => (0,none)

theorem computed (s : Machine) (a b : S) (op : Instr) (rd : Reg) (f : Bool)
    (sp : a.sp = b.sp) (h : Same s a b) (ha : alu s op = some (rd,f)) :
    effect a op = effect b op := by
  have rr := read s a b sp h
  have rr64 := read64 s a b sp h
  unfold alu at ha
  split at ha <;> try contradiction
  all_goals
    split at ha <;> try contradiction
    rename_i k
    try simp only [Bool.and_eq_true,Bool.or_eq_true] at k
  all_goals
    solve
    | simp only [effect,rr _ _ k.1,rr _ _ k.2,rr64 _ k.2]
    | simp only [effect,rr _ _ k]
    | simp only [effect,rr _ _ k.1.2,rr _ _ k.2,h.flags k.1.1]
    | simp only [effect,rr _ _ k.2,h.flags k.1]
    | rename_i w op rd imm hw
      cases op <;> try rfl
      have hk := k.resolve_left (by decide)
      simp only [effect,rr _ _ hk]

def width : Instr → Width
  | .logicalShift w .. | .logicalImm w .. | .moveWide w .. | .bitfield w ..
  | .addSubImm w .. | .addSubShift w .. | .addSubExt w .. | .condSelect w .. => w
  | _ => .W64

theorem implements (s : Machine) (c : S) (op : Instr) (rd : Reg) (f : Bool)
    (ha : alu s op = some (rd,f)) :
    (execInstPure op c).regs = (c.writeReg (width op) rd (effect c op).1).regs ∧
    nzcv c op = (effect c op).2 := by
  unfold alu at ha
  split at ha <;> try contradiction
  all_goals
    split at ha <;> try contradiction
    simp only [Option.some.injEq,Prod.mk.injEq] at ha
    obtain ⟨rfl,rfl⟩ := ha
    constructor
    · first
      | rfl
      | simp only [execInstPure,execCondCompare]
        repeat' split
        all_goals rfl
      | simp only [execInstPure,execLogicalImm,execLogicalShift,execAddSubImm,execAddSubExt,execAddSubShift]
        split <;> rfl
    · rfl

theorem alu_regs (s t : Machine) (a b : S) (op : Instr)
    (sp : a.sp = b.sp) (same : Same s a b) (ok : arithmetic s op = some t) :
    Same t (execInstPure op a) (execInstPure op b) := by
  have ha := flag_state s t a op ok
  have hb := flag_state s t b op ok
  unfold arithmetic at ok
  obtain ⟨⟨rd,f⟩,hd,h⟩ := Option.bind_eq_some_iff.mp ok
  change assign s rd f = some t at h
  have eq := computed s a b op rd f sp same hd
  obtain ⟨ra,na⟩ := implements s a op rd f hd
  obtain ⟨rb,nb⟩ := implements s b op rd f hd
  have matchFlags : nzcv a op = nzcv b op := by rw [na,nb,eq]
  constructor
  · rw [ra,rb,eq]
    cases rd with
    | sp => contradiction
    | xzr =>
      simp [assign] at h
      subst t
      exact same.file
    | gpr i =>
      simp only [assign] at h
      split at h <;> try contradiction
      rename_i good
      have valid : (i == 31#5) = false := by
        simp [← BitVec.toNat_inj] at good ⊢
        omega
      cases h
      simp only [CpuState.writeReg,CpuState.writeReg64,valid,Bool.false_eq_true,↓reduceIte]
      exact update s _ _ i .data _ _ same.file (by intro; rfl)
  · rw [ha.1,ha.2,hb.2,matchFlags]
    cases nzcv b op <;> simp
    exact same.flags
  · have saved : t.slots = s.slots := by
      simp only [assign] at h
      split at h <;> try contradiction
      all_goals try split at h
      all_goals cases h <;> rfl
    have hm (c : S) : (execInstPure op c).mem = c.mem :=
      (arithmetic_refines s t c op (by unfold arithmetic; rw [hd]; exact h)).2.1
    unfold Saved
    rw [saved,hm,hm]
    exact same.slots

-- Both executions start with the same arguments, but the two initial
-- register files, NZCV and stack contents are otherwise independent.
structure Valid (r : RegFile) (s : Machine) (c : S) : Prop extends Agree r s c where
  live : c.status = .Running
  ready : Ready c.mem
  align : validSP s.sp

theorem pair_valid (r : RegFile) (s t : Machine) (c : S) (l : Bool) (a b : Reg) (addr : AddrMode)
    (ok : Valid r s c) (h : pair s l a b addr = some t) :
    Valid r t (execInstPure (ins l a b addr) c) := by
  have agree := paired r s t c l a b addr ok.toAgree h
  unfold pair at h
  split at h <;> try contradiction
  rename_i i j offset sp he
  split at h <;> try contradiction
  rename_i legal
  simp only [Bool.and_eq_true,decide_eq_true_eq] at legal
  have hl : legalSlot offset := by grind
  have runs := safe_pair c s.sp offset sp l addr i j ok.sp he hl ok.ready ok.live ok.align
  have final : t.sp = sp := by
    repeat' split at h
    all_goals cases h <;> rfl
  refine ⟨(agree runs).2,runs,?_,?_⟩
  · rw [pair_exec c s.sp offset sp l addr i j ok.sp he (by grind) (by grind) runs]
    cases l
    · exact write_pair _ _ _ _ ok.ready
    · exact ok.ready
  · rw [final]
    apply aligned <;> grind

theorem valid_step (r : RegFile) (s t : Machine) (c : S) (op : Instr)
    (ok : Valid r s c) (h : Frames.next s op = some t) : Valid r t (execInstPure op c) := by
  unfold Frames.next at h
  split at h
  · exact pair_valid _ _ _ _ false _ _ _ ok h
  · exact pair_valid _ _ _ _ true _ _ _ ok h
  · obtain ⟨_,agree⟩ := plain _ _ _ _ _ ok.toAgree h
    obtain ⟨_,mem,_,st,_⟩ := arithmetic_refines s t c _ h
    refine ⟨agree,st.trans ok.live,by rw [mem]; exact ok.ready,?_⟩
    unfold arithmetic at h
    obtain ⟨⟨rd,f⟩,_,ha⟩ := Option.bind_eq_some_iff.mp h
    change assign s rd f = some t at ha
    simp only [assign] at ha
    split at ha <;> try contradiction
    all_goals try split at ha
    all_goals cases ha <;> exact ok.align

theorem pair_same (r q : RegFile) (s t : Machine) (a b : S) (l : Bool) (x y : Reg) (addr : AddrMode)
    (left : Valid r s a) (right : Valid q s b) (same : Same s a b)
    (h : pair s l x y addr = some t) :
    Same t (execInstPure (ins l x y addr) a) (execInstPure (ins l x y addr) b) := by
  have la := (pair_valid _ _ _ _ _ _ _ _ left h).live
  have lb := (pair_valid _ _ _ _ _ _ _ _ right h).live
  unfold pair at h
  split at h <;> try contradiction
  rename_i i j offset sp he
  split at h <;> try contradiction
  rename_i legal
  simp only [Bool.and_eq_true,decide_eq_true_eq] at legal
  have hl : legalSlot offset := by grind
  rw [pair_exec a s.sp offset sp l addr i j left.sp he (by grind) (by grind) la,
      pair_exec b s.sp offset sp l addr i j right.sp he (by grind) (by grind) lb]
  split at h
  · subst l
    split at h <;> try contradiction
    rename_i loc u v rest hh
    split at h <;> try contradiction
    rename_i hx
    have e := beq_iff_eq.mp hx
    subst loc
    cases h
    have sv := same.slots offset u v (by rw [hh]; simp)
    refine ⟨update _ _ _ j v _ _ (update _ _ _ i u _ _ same.file sv.1) sv.2,same.flags,?_⟩
    intro p x y hm
    exact same.slots p x y (by rw [hh]; exact .tail _ hm)
  · have : l = false := by simp_all
    subst l
    split at h <;> try contradiction
    rename_i fresh
    cases h
    refine ⟨same.file,same.flags,?_⟩
    intro p x y hm
    simp only [List.mem_cons,Prod.mk.injEq] at hm
    simp only [concrete,Bool.false_eq_true,↓reduceIte]
    rcases hm with ⟨rfl,rfl,rfl⟩|old
    · rw [(readback _ _ _ _ hl).1,(readback _ _ _ _ hl).1,
          (readback _ _ _ _ hl).2,(readback _ _ _ _ hl).2]
      exact ⟨same.file i,same.file j⟩
    · have hp := (left.stack _ _ _ old).1
      have ne : p ≠ offset := by
        intro e
        exact fresh (List.any_eq_true.mpr ⟨(p,x,y),old,by simp [e]⟩)
      rw [(disjoint _ _ _ _ _ hl hp ne).1,(disjoint _ _ _ _ _ hl hp ne).1,
          (disjoint _ _ _ _ _ hl hp ne).2,(disjoint _ _ _ _ _ hl hp ne).2]
      exact same.slots _ _ _ old

theorem same_step (r q : RegFile) (s t : Machine) (a b : S) (op : Instr)
    (left : Valid r s a) (right : Valid q s b) (same : Same s a b)
    (h : Frames.next s op = some t) :
    Same t (execInstPure op a) (execInstPure op b) := by
  unfold Frames.next at h
  split at h
  · exact pair_same _ _ _ _ _ _ false _ _ _ left right same h
  · exact pair_same _ _ _ _ _ _ true _ _ _ left right same h
  · exact alu_regs _ _ _ _ _ (left.sp.trans right.sp.symm) same h

-- Refine the certificate at terminal instructions. The timer ABI also
-- returns the optional tag and notice in X1. Only the edit caller has
-- an intentional signed arithmetic trap.
def required (wide trap : Bool) (s : Machine) {op : Option Instr} : Action op → Bool
  | .ret _ => !wide || s.regs 1 == .data
  | .trap => trap
  | _ => true

def verify (code : Nat → Option Instr) (wide trap : Bool) : Nat → Nat → Machine → Bool
  | 0, _, _ => false
  | n+1, pc, s =>
    let action := classify (code (word pc).toNat)
    checkAt (verify code wide trap n) pc s action && required wide trap s action

def image (pc : Nat) := lookup pc roots
def wideAt (pc : Nat) := [localTimer.1,localTimerBody.1,remoteTimer.1,remoteTimerBody.1,toFlagAdapter.1].contains pc
def audited (entry : Frames.Range × Nat) :=
  verify image (wideAt entry.1.1) (entry.1.1 == editCaller.1) 64 entry.1.1 (initial entry.2)

theorem entries : roots.all audited = true := by decide +kernel

-- There is deliberately no rule for a fault or unresolved fetch. Both
-- runs take the same branches and return the same complete result.
inductive Together (code : Nat → Option Instr) (wide trap : Bool) (r q : RegFile) :
    Nat → S → S → Prop where
  | step {n : Nat} {a b : S} (op : Instr)
      (samePC : a.pc = b.pc) (fetch : code a.pc.toNat = some op)
      (left : (execInstPure op a).status = .Running)
      (right : (execInstPure op b).status = .Running)
      (rest : Together code wide trap r q n (execInstPure op a) (execInstPure op b)) :
      Together code wide trap r q (n+1) a b
  | exit {n : Nat} {a b : S}
      (samePC : a.pc = b.pc) (fetch : code a.pc.toNat = some (.ret (.gpr 30)))
      (left : ABI r a) (right : ABI q b)
      (lr : a.regs.read 30 = r.read 30) (rr : b.regs.read 30 = q.read 30)
      (lo : a.regs.read 0 = b.regs.read 0) (hi : wide → a.regs.read 1 = b.regs.read 1) :
      Together code wide trap r q (n+1) a b
  | overflow {n : Nat} {a b : S} (allowed : trap)
      (samePC : a.pc = b.pc) (fetch : code a.pc.toNat = some (.system true 1))
      (onlyEdit : a.pc = word (editCaller.1 + 64)) (left : ABI r a) (right : ABI q b) :
      Together code wide trap r q (n+1) a b

theorem normal (s : Machine) (i : I) (h : (s.regs i.toNat == .data) = true) : s.regs i.toNat = .data := by
  cases e : s.regs i.toNat <;> first | rfl | (rw [e] at h; contradiction)

theorem branch {code : Nat → Option Instr} {wide trap : Bool} {n pc : Nat} {a b : S}
    {s : Machine} {r q : RegFile} {op : Instr} {d : X}
    (ih : ∀ (pc : Nat) (s : Machine) (a b : S), a.pc = word pc → b.pc = word pc → Valid r s a → Valid q s b →
      Same s a b → verify code wide trap n pc s → Together code wide trap r q n a b)
    (pa : a.pc = word pc) (pb : b.pc = word pc)
    (left : Valid r s a) (right : Valid q s b) (same : Same s a b)
    (fetch : code a.pc.toNat = some op)
    (choices : (execInstPure op a = a.setPC (a.pc+d) ∧ execInstPure op b = b.setPC (b.pc+d)) ∨
      (execInstPure op a = a.advancePC ∧ execInstPure op b = b.advancePC))
    (yes : verify code wide trap n (target pc d) s) (no : verify code wide trap n (pc+4) s) :
    Together code wide trap r q (n+1) a b := by
  apply Together.step _ (pa.trans pb.symm) fetch
  · rcases choices with h|h <;> rw [h.1] <;> exact left.live
  · rcases choices with h|h <;> rw [h.2] <;> exact right.live
  rcases choices with h|h <;> rw [h.1,h.2]
  · refine ih _ _ _ _ ?_ ?_ ?_ ?_ ?_ yes
    · change a.pc + d = _; rw [pa,target_pc]
    · change b.pc + d = _; rw [pb,target_pc]
    · exact ⟨⟨left.sp,left.file,left.stack⟩,left.live,left.ready,left.align⟩
    · exact ⟨⟨right.sp,right.file,right.stack⟩,right.live,right.ready,right.align⟩
    · exact ⟨same.file,same.flags,same.slots⟩
  · refine ih _ _ _ _ ?_ ?_ ?_ ?_ ?_ no
    · change a.pc + 4 = _; rw [pa,next_pc]
    · change b.pc + 4 = _; rw [pb,next_pc]
    · exact ⟨⟨left.sp,left.file,left.stack⟩,left.live,left.ready,left.align⟩
    · exact ⟨⟨right.sp,right.file,right.stack⟩,right.live,right.ready,right.align⟩
    · exact ⟨same.file,same.flags,same.slots⟩

theorem lockstep (code : Nat → Option Instr) (wide trap : Bool) (r q : RegFile)
    (n pc : Nat) (s : Machine) (a b : S)
    (pa : a.pc = word pc) (pb : b.pc = word pc)
    (left : Valid r s a) (right : Valid q s b) (same : Same s a b)
    (h : verify code wide trap n pc s) : Together code wide trap r q n a b := by
  induction n generalizing pc s a b with
  | zero => contradiction
  | succ n ih =>
    let go := verify code wide trap n
    change (checkAt go pc s (classify (code (word pc).toNat)) &&
      required wide trap s (classify (code (word pc).toNat))) = true at h
    rw [← pa] at h
    generalize fetch : code a.pc.toNat = op at h
    generalize classify op = action at h
    have pcEq := pa.trans pb.symm
    have sp := left.sp.trans right.sp.symm
    cases action <;> simp only [checkAt,required,Bool.and_eq_true,and_true] at h
    · rename_i d
      refine .step _ pcEq fetch left.live right.live (ih _ _ _ _ ?_ ?_ ?_ ?_ ?_ h)
      · change a.pc + d = _; rw [pa,target_pc]
      · change b.pc + d = _; rw [pb,target_pc]
      · exact ⟨⟨left.sp,left.file,left.stack⟩,left.live,left.ready,left.align⟩
      · exact ⟨⟨right.sp,right.file,right.stack⟩,right.live,right.ready,right.align⟩
      · exact ⟨same.file,same.flags,same.slots⟩
    · rename_i d
      refine .step _ pcEq fetch left.live right.live (ih _ _ _ _ ?_ ?_ ?_ ?_ ?_ h)
      · change a.pc + d = _; rw [pa,target_pc]
      · change b.pc + d = _; rw [pb,target_pc]
      · refine ⟨⟨left.sp,?_,left.stack⟩,left.live,left.ready,left.align⟩
        exact Simulation.update r a.regs s 30 _ (a.pc+4) left.file
          (show a.pc+4 = word (pc+4) by rw [pa,next_pc])
      · refine ⟨⟨right.sp,?_,right.stack⟩,right.live,right.ready,right.align⟩
        exact Simulation.update q b.regs s 30 _ (b.pc+4) right.file
          (show b.pc+4 = word (pc+4) by rw [pb,next_pc])
      · exact ⟨update s _ _ 30 (.link (some (pc+4))) (a.pc+4) (b.pc+4) same.file (by simp),
               same.flags,same.slots⟩
    · rename_i cc d
      refine branch ih pa pb left right same fetch ?_ h.1.2 h.2
      simp only [execInstPure,same.flags h.1.1]
      split <;> simp [CpuState.advancePC,CpuState.setPC]
    · rename_i w nz reg d
      refine branch ih pa pb left right same fetch ?_ h.1.2 h.2
      simp only [execInstPure,read s a b sp same w reg h.1.1]
      grind
    · rename_i w nz reg bit d
      refine branch ih pa pb left right same fetch ?_ h.1.2 h.2
      simp only [execInstPure,read64 s a b sp same reg h.1.1]
      grind
    · rename_i i
      have lv := left.file i
      have rv := right.file i
      obtain ⟨h,hi⟩ := h
      split at h <;> try contradiction
      · rename_i hr
        simp only [Bool.and_eq_true,beq_iff_eq] at h
        rw [hr] at lv rv
        have e : i = 30 := BitVec.toNat_inj.mp h.1
        subst i
        refine .exit pcEq fetch (restored r s a left.toAgree h.2) (restored q s b right.toAgree h.2) lv rv ?_ ?_
        · have h0 := h.2
          simp only [restoredRegs,Bool.and_eq_true] at h0
          exact same.file 0 (normal s 0 h0.1.2)
        · intro hw
          simp [hw] at hi
          exact same.file 1 (normal s 1 hi)
      · rename_i dest hr
        simp only [Bool.and_eq_true,beq_iff_eq] at h
        rw [hr] at lv rv
        have e : i = 30 := BitVec.toNat_inj.mp h.1
        subst i
        exact .step _ pcEq fetch left.live right.live (ih dest s _ _ lv rv
          ⟨⟨left.sp,left.file,left.stack⟩,left.live,left.ready,left.align⟩
          ⟨⟨right.sp,right.file,right.stack⟩,right.live,right.ready,right.align⟩
          ⟨same.file,same.flags,same.slots⟩ h.2)
    · exact .overflow h.2 pcEq fetch (by rw [pa,beq_iff_eq.mp h.1.1])
        (restored _ _ _ left.toAgree h.1.2) (restored _ _ _ right.toAgree h.1.2)
    · rename_i op
      split at h <;> try contradiction
      rename_i t hn
      have va := valid_step _ _ _ _ _ left hn
      have vb := valid_step _ _ _ _ _ right hn
      have ea := (next_step _ _ _ _ _ left.toAgree hn va.live).1
      have eb := (next_step _ _ _ _ _ right.toAgree hn vb.live).1
      exact .step op pcEq fetch va.live vb.live (ih _ _ _ _
        (by rw [ea,pa,next_pc]) (by rw [eb,pb,next_pc]) va vb
        (same_step _ _ _ _ _ _ _ left right same hn) h)
    · contradiction

def inputs (m : Nat) (a b : S) : Prop :=
  ∀ i : I, i.toNat < m → a.regs.read i = b.regs.read i

structure Start (pc : Nat) (a : S) : Prop where
  pcEq : a.pc = word pc
  stack : a.sp = word 0x4000
  live : a.status = .Running
  ready : Ready a.mem

theorem initial (a b : S) (n : Nat) (h : inputs n a b) :
    Same (Frames.initial n) a b := by
  refine ⟨?_,by simp [Frames.initial],by simp [Saved,Frames.initial]⟩
  intro i
  simp only [Frames.initial]
  split
  · rename_i hi; exact fun _ => h i hi
  · split <;> simp

theorem startValid (pc : Nat) (a : S) (n : Nat) (st : Start pc a) :
    Valid a.regs (Frames.initial n) a :=
  ⟨initial_agrees a n st.stack, st.live,st.ready,aligned 0x4000 (by decide) (by decide) (by decide)⟩

theorem all_entries_safe (entry : Frames.Range × Nat) (member : entry ∈ roots)
    (a b : S) (left : Start entry.1.1 a) (right : Start entry.1.1 b)
    (args : inputs entry.2 a b) :
    Together image (wideAt entry.1.1) (entry.1.1 == editCaller.1) a.regs b.regs 64 a b := by
  exact lockstep _ _ _ _ _ _ _ _ _ _ left.pcEq right.pcEq
    (startValid _ _ _ left) (startValid _ _ _ right) (initial _ _ _ args)
    (List.all_eq_true.mp entries _ member)

#print axioms safe_pair
#print axioms valid_step
#print axioms computed
#print axioms same_step
#print axioms entries
#print axioms lockstep
#print axioms all_entries_safe


-- The only intentional trap checks signed subtraction in the edit caller.
-- An application clock in milliseconds since the epoch is nonnegative.
def startEdit := editCaller.1
def testNote := Instr.tbz .W32 false (.gpr 5) 0 12
def yes := Instr.moveWide .W32 .MOVZ (.gpr 6) 1 0
def skipAge := Instr.b 28
def mov := Instr.moveWide .W64 .MOVN (.gpr 8) 0x5bff 0
def keep := Instr.moveWide .W64 .MOVK (.gpr 8) 0xfad9 16
def age := Instr.addSubShift .W64 .ADDS (.gpr 8) (.gpr 7) (.gpr 8) .LSL 0
def overflow := Instr.bCond .VS 40

theorem time_safe (n : X) (h : n.toNat < 2^63) :
    (AddWithCarry64 n 0xfffffffffad9a400 false).2.v = false := by
  have high : n.msb = false := by simp [BitVec.msb_eq_decide]; omega
  have ext : n.signExtend 65 = n.zeroExtend 65 := by
    exact BitVec.signExtend_eq_setWidth_of_msb_false high
  simp only [AddWithCarry64,ext]
  simp +ground [BitVec.msb_eq_decide,BitVec.truncate]
  omega

def stamp (a : S) := (a.regs.read 7).toNat < 2^63

def setPC (a : S) (d : Nat) := a.setPC (word (startEdit+d))

def fast (a : S) := execInstPure skipAge (execInstPure yes (setPC a 4))

def timed (a : S) := execInstPure age (execInstPure keep (execInstPure mov (setPC a 12)))

def beforeAge (a : S) := execInstPure keep (execInstPure mov (setPC a 12))

theorem before_regs (a : S) :
    (beforeAge a).regs = a.regs.write 8 0xfffffffffad9a400 := by
  simp [beforeAge,mov,keep,execInstPure,execMoveWide,CpuState.advancePC,CpuState.writeReg,
    CpuState.writeReg64,CpuState.readReg,CpuState.readReg64,RegFile.write,RegFile.read,setPC,CpuState.setPC]
  congr 1
  funext i
  by_cases e : i = 8#5 <;> simp [e]

theorem age_v (s : S) : (execInstPure age s).pstate.v =
    (AddWithCarry64 (s.regs.read 7) (s.regs.read 8) false).2.v := by
  simp [age,execInstPure,execAddSubShift,CpuState.readReg,CpuState.readReg64,
        CpuState.advancePC,CpuState.setPState,evalAddSub,shiftVal,shift64]

theorem age_safe (a : S) (h : stamp a) :
    execInstPure overflow (timed a) = (timed a).advancePC := by
  have op : (timed a).pstate.v = false := by
    change (execInstPure age (beforeAge a)).pstate.v = false
    rw [age_v,before_regs]
    exact time_safe _ h
  simp only [overflow,execInstPure,ConditionHolds,op,Bool.false_eq_true,↓reduceIte]

theorem suffixes :
    verify image false false 61 (startEdit+36) (Frames.initial 7) ∧
    verify image false false 59 (startEdit+28) (Frames.initial 9) := by decide +kernel

-- Validate the two prefixes and join the verified suffix at its actual PC.
theorem atTest (a : S) (start : Start startEdit a) :
    execInstPure testNote a =
      if (a.regs.read 5).getLsbD 0 then setPC a 4 else setPC a 12 := by
  simp only [testNote,execInstPure,CpuState.readReg64]
  change (if (a.regs.read 5).getLsbD 0 == false then a.setPC (a.pc+12) else a.advancePC) = _
  cases (a.regs.read 5).getLsbD 0 <;> simp [setPC,CpuState.setPC,CpuState.advancePC,start.pcEq] <;> rfl

theorem assign_prefix (a b : S) (n : Nat) (st : Start startEdit a)
    (eq : ∀ i : I, n ≤ i.toNat → b.regs.read i = a.regs.read i)
    (unchanged : b.sp = a.sp ∧ b.mem = a.mem ∧ b.status = a.status) :
    Valid a.regs (Frames.initial n) b := by
  refine ⟨⟨unchanged.1.trans st.stack,?_,by simp [slots,Frames.initial]⟩,
          unchanged.2.2.trans st.live,by rw [unchanged.2.1]; exact st.ready,
          aligned 0x4000 (by decide) (by decide) (by decide)⟩
  intro i
  by_cases e : i.toNat < n
  · simp [Frames.initial,e,holds]
  rw [eq i (by omega)]
  exact (initial_agrees a n st.stack).file i

theorem fast_regs (a : S) : (fast a).regs = a.regs.write 6 1 := by rfl

theorem age_regs (s : S) : (execInstPure age s).regs =
    s.regs.write 8 (AddWithCarry64 (s.regs.read 7) (s.regs.read 8) false).1 := by
  simp [age,execInstPure,execAddSubShift,CpuState.readReg,CpuState.readReg64,evalAddSub,shiftVal,
        shift64,CpuState.advancePC,CpuState.setPState,CpuState.writeReg,CpuState.writeReg64]

theorem final_regs (a : S) : (timed a).regs =
    (a.regs.write 8 0xfffffffffad9a400).write 8
      (AddWithCarry64 (a.regs.read 7) 0xfffffffffad9a400 false).1 := by
  change (execInstPure age (beforeAge a)).regs = _
  rw [age_regs,before_regs]
  rfl

theorem fast_valid (a : S) (st : Start startEdit a) :
    Valid a.regs (Frames.initial 7) (fast a) := by
  refine assign_prefix a (fast a) 7 st ?_ ⟨rfl,rfl,rfl⟩
  intro i hi
  rw [fast_regs]
  have ne : i ≠ 6#5 := by intro e; subst i; revert hi; decide
  simp [RegFile.read,RegFile.write,ne]

theorem timed_valid (a : S) (st : Start startEdit a) :
    Valid a.regs (Frames.initial 9) (timed a).advancePC := by
  refine assign_prefix a (timed a).advancePC 9 st ?_ ⟨rfl,rfl,rfl⟩
  intro i hi
  simp only [CpuState.advancePC,final_regs]
  have ne : i ≠ 8#5 := by intro e; subst i; revert hi; decide
  simp [RegFile.read,RegFile.write,ne]

theorem fast_inputs (a b : S) (eq : inputs 8 a b) : inputs 7 (fast a) (fast b) := by
  intro i hi
  rw [fast_regs,fast_regs]
  have h := eq i (by omega)
  simp [RegFile.read,RegFile.write] at *
  rw [h]

theorem timed_inputs (a b : S) (eq : inputs 8 a b) :
    inputs 9 (timed a).advancePC (timed b).advancePC := by
  intro i hi
  simp only [CpuState.advancePC,final_regs,eq 7 (by decide)]
  by_cases k : i = 8
  · subst i; rfl
  · have less : i.toNat ≠ 8 := fun e => k (BitVec.toNat_inj.mp e)
    have h := eq i (by omega)
    simp [RegFile.read,RegFile.write] at *
    rw [h]

theorem edit_fetch :
    image (startEdit+0) = some testNote ∧
    image (startEdit+4) = some yes ∧
    image (startEdit+8) = some skipAge ∧
    image (startEdit+12) = some mov ∧
    image (startEdit+16) = some keep ∧
    image (startEdit+20) = some age ∧
    image (startEdit+24) = some overflow := by decide +kernel

theorem edit_normal (a b : S) (la : Start startEdit a) (lb : Start startEdit b)
    (args : inputs 8 a b) (time : stamp a) :
    Together image false false a.regs b.regs 64 a b := by
  obtain ⟨f0,f1,f2,f3,f4,f5,f6⟩ := edit_fetch
  have same := args 5 (by decide)
  have live (u : S) (st : Start startEdit u) : (execInstPure testNote u).status = .Running := by
    rw [atTest u st]
    split <;> exact st.live
  refine .step testNote (la.pcEq.trans lb.pcEq.symm) (by rw [la.pcEq]; exact f0) (live a la) (live b lb) ?_
  rw [atTest a la,atTest b lb,same]
  split
  · refine .step yes rfl f1 la.live lb.live ?_
    refine .step skipAge rfl f2 la.live lb.live ?_
    exact lockstep _ _ _ _ _ _ _ _ (fast a) (fast b) rfl rfl
      (fast_valid a la) (fast_valid b lb) (initial _ _ _ (fast_inputs a b args)) suffixes.1
  · have tb : stamp b := by unfold stamp; rw [← args 7 (by decide)]; exact time
    refine .step mov rfl f3 la.live lb.live ?_
    refine .step keep rfl f4 la.live lb.live ?_
    refine .step age rfl f5 la.live lb.live ?_
    change Together image false false _ _ 60 (timed a) (timed b)
    refine .step overflow rfl f6 (by rw [age_safe a time]; exact la.live)
      (by rw [age_safe b tb]; exact lb.live) ?_
    rw [age_safe a time,age_safe b tb]
    exact lockstep _ _ _ _ _ _ _ _ (timed a).advancePC (timed b).advancePC rfl rfl
      (timed_valid a la) (timed_valid b lb) (initial _ _ _ (timed_inputs a b args)) suffixes.2

#print axioms time_safe
#print axioms edit_normal

theorem edit_arity :
    roots.all (fun e => e.1.1 != startEdit || e.2 == 8) = true ∧
    wideAt startEdit = false := by decide +kernel

def clockOK (entry : Frames.Range × Nat) (a : S) := entry.1.1 = startEdit → stamp a

theorem normal_paths (entry : Frames.Range × Nat) (member : entry ∈ roots)
    (a b : S) (left : Start entry.1.1 a) (right : Start entry.1.1 b)
    (args : inputs entry.2 a b) (time : clockOK entry a) :
    Together image (wideAt entry.1.1) false a.regs b.regs 64 a b := by
  by_cases edit : entry.1.1 = startEdit
  · have arity := List.all_eq_true.mp edit_arity.1 entry member
    simp [edit] at arity
    rw [arity] at args
    rw [edit,edit_arity.2]
    rw [edit] at left right
    exact edit_normal a b left right args (time edit)
  · have h := all_entries_safe entry member a b left right args
    have e : (entry.1.1 == editCaller.1) = false := by simp [startEdit] at edit; simp [edit]
    rw [e] at h
    exact h

-- Every fetched instruction is defined and leaves the CPU running.
-- The result includes X1 only for the two-register timer ABI.
def result (wide : Bool) (c : S) := (c.regs.read 0, if wide then c.regs.read 1 else 0)

inductive Returns (code : Nat → Option Instr) (r : RegFile) : Nat → S → S → Prop where
  | step {n : Nat} {c out : S} (op : Instr) (fetch : code c.pc.toNat = some op)
      (live : c.status = .Running) (tail : Returns code r n (execInstPure op c) out) :
      Returns code r (n+1) c out
  | done {n : Nat} {c : S} (fetch : code c.pc.toNat = some (.ret (.gpr 30)))
      (live : c.status = .Running) (frame : ABI r c) (link : c.regs.read 30 = r.read 30) :
      Returns code r (n+1) c (execInstPure (.ret (.gpr 30)) c)

theorem finish {code : Nat → Option Instr} {n : Nat} {a b : S} {r q : RegFile} {w : Bool}
    (path : Together code w false r q n a b) (la : a.status = .Running) (lb : b.status = .Running) :
    ∃ x y, Returns code r n a x ∧ Returns code q n b y ∧ result w x = result w y := by
  induction path with
  | step op pc fetch l r _ ih =>
    obtain ⟨x,y,hx,hy,eq⟩ := ih l r
    exact ⟨x,y,.step op fetch la hx,.step op (pc ▸ fetch) lb hy,eq⟩
  | exit pc fetch l r lr rr lo hi =>
    refine ⟨_,_,.done fetch la l lr,.done (pc ▸ fetch) lb r rr,?_⟩
    change result w _ = result w _
    cases w
    · exact Prod.ext lo rfl
    · exact Prod.ext lo (hi rfl)
  | overflow h => contradiction

theorem independent (entry : Frames.Range × Nat) (member : entry ∈ roots)
    (a b : S) (left : Start entry.1.1 a) (right : Start entry.1.1 b)
    (args : inputs entry.2 a b) (time : clockOK entry a) :
    ∃ x y, Returns image a.regs 64 a x ∧ Returns image b.regs 64 b y ∧
      result (wideAt entry.1.1) x = result (wideAt entry.1.1) y :=
  finish (normal_paths entry member a b left right args time) left.live right.live

theorem fault_free (entry : Frames.Range × Nat) (member : entry ∈ roots)
    (a : S) (start : Start entry.1.1 a) (time : clockOK entry a) :
    ∃ x, Returns image a.regs 64 a x := by
  obtain ⟨x,_,ret,_,_⟩ := independent entry member a a start start (fun _ _ => rfl) time
  exact ⟨x,ret⟩
#print axioms independent
#print axioms fault_free

theorem arbitrary_bytes (entry : Frames.Range × Nat) (member : entry ∈ roots)
    (r q : RegFile) (xs ys : X → BitVec 8)
    (args : ∀ i : I, i.toNat < entry.2 → r.read i = q.read i)
    (time : entry.1.1 = startEdit → (r.read 7).toNat < 2^63) :
    let a := (initialCPU r xs).setPC (word entry.1.1)
    let b := (initialCPU q ys).setPC (word entry.1.1)
    ∃ x y, Returns image r 64 a x ∧ Returns image q 64 b y ∧
      result (wideAt entry.1.1) x = result (wideAt entry.1.1) y := by
  intro a b
  exact independent entry member a b ⟨rfl,rfl,rfl,canonical r xs⟩
    ⟨rfl,rfl,rfl,canonical q ys⟩ args time
#print axioms arbitrary_bytes
end Execution
