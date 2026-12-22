import Frames
/-! Forward simulation of Frames.auditFor for an arbitrary decoded code
map and fuel bound. Frame locations use the checker's canonical SP.
Data registers are unconstrained. Other registers and occupied stack
slots must denote their saved values or the recorded return addresses.
The conclusion distinguishes faults and the edit trap from ABI returns. -/
namespace Simulation
open Arm64 Frames LinkedImage
set_option maxHeartbeats 4000000
set_option maxRecDepth 24000
set_option linter.unusedSimpArgs false

abbrev I := BitVec 5
def word (n : Nat) := BitVec.ofNat 64 n
def holds (r : RegFile) : Value → X → Prop
  | .data, _ => True
  | .link none, x => x = r.read 30
  | .link (some pc), x => x = word pc
  | .original i, x => x = r.read (BitVec.ofNat 5 i)
def regs (r : RegFile) (s : Machine) (u : RegFile) :=
  ∀ i : I, holds r (s.regs i.toNat) (u.read i)
def slots (r : RegFile) (s : Machine) (m : M) :=
  ∀ a x y, (a,x,y) ∈ s.slots → legalSlot a ∧
    holds r x (m.read64 (word a)) ∧ holds r y (m.read64 (word a+8))

structure Agree (r : RegFile) (s : Machine) (c : S) : Prop where
  sp : c.sp = word s.sp
  file : regs r s c.regs
  stack : slots r s c.mem

theorem update (r u : RegFile) (s : Machine) (i : I) (v : Value) (a : X)
    (h : regs r s u) (ok : holds r v a) :
    regs r (put s i v) (u.write i a) := by
  intro j
  by_cases e : j = i
  · subst j; simpa [put,RegFile.write,RegFile.read] using ok
  · have n : j.toNat ≠ i.toNat := fun h => e (BitVec.toNat_inj.mp h)
    simpa [put,RegFile.write,RegFile.read,n,e] using h j

def spill (m : M) (a : Nat) (x y : X) := (m.write64 (word a) x).write64 (word a+8) y

theorem positions (a : Nat) (h : legalSlot a) :
    a = 0x3fb0 ∨ a = 0x3fc0 ∨ a = 0x3fd0 ∨ a = 0x3fe0 ∨ a = 0x3ff0 := by
  simp [legalSlot] at h
  omega

theorem readback (a : Nat) (m : M) (x y : X) (h : legalSlot a) :
    (spill m a x y).read64 (word a) = x ∧ (spill m a x y).read64 (word a+8) = y := by
  rcases positions a h with rfl|rfl|rfl|rfl|rfl <;> exact ⟨Frames.rejoin _,Frames.rejoin _⟩

theorem disjoint (a b : Nat) (m : M) (x y : X) (ha : legalSlot a) (hb : legalSlot b) (ne : b ≠ a) :
    (spill m a x y).read64 (word b) = m.read64 (word b) ∧
    (spill m a x y).read64 (word b+8) = m.read64 (word b+8) := by
  rcases positions a ha with rfl|rfl|rfl|rfl|rfl <;>
    rcases positions b hb with rfl|rfl|rfl|rfl|rfl <;> first | contradiction | exact ⟨rfl,rfl⟩

def loadRegs (c : S) (a : Nat) (i j : I) :=
  (c.regs.write i (c.mem.read64 (word a))).write j (c.mem.read64 (word a+8))
def concrete (load : Bool) (c : S) (a sp : Nat) (i j : I) : S :=
  { c with
    sp := word sp, pc := c.pc+4,
    regs := if load then loadRegs c a i j else c.regs,
    mem := if load then c.mem else spill c.mem a (c.regs.read i) (c.regs.read j) }
def ins (load : Bool) (i j : Reg) (addr : AddrMode) :=
  if load then Instr.ldp .W64 false i j addr else Instr.stp .W64 i j addr

theorem ea (c : S) (s a sp : Nat) (load : Bool) (addr : AddrMode)
    (hs : c.sp = word s) (h : addresses s load addr = some (a,sp)) :
    (evalAddrMode c addr).1 = word a ∧
    ((evalAddrMode c addr).2 = some (.sp,word sp) ∨
      (evalAddrMode c addr).2 = none ∧ c.sp = word sp) := by
  unfold addresses at h
  split at h <;> try contradiction
  all_goals
    try dsimp only at h
    try split at h
    all_goals
      first
      | contradiction
      | simp only [Option.some.injEq,Prod.mk.injEq] at h
        obtain ⟨rfl,rfl⟩ := h
        simp [evalAddrMode,CpuState.readReg64,hs,word,BitVec.ofNat_add] <;> simp [← BitVec.toNat_inj]

theorem pair_exec (c : S) (s a sp : Nat) (load : Bool) (addr : AddrMode) (i j : I)
    (hs : c.sp = word s) (h : addresses s load addr = some (a,sp))
    (hi : i.toNat ≤ 30) (hj : j.toNat ≤ 30)
    (runs : (execInstPure (ins load (.gpr i) (.gpr j) addr) c).status = .Running) :
    execInstPure (ins load (.gpr i) (.gpr j) addr) c = concrete load c a sp i j := by
  have ni : (i == 31#5) = false := by simp [← BitVec.toNat_inj]; omega
  have nj : (j == 31#5) = false := by simp [← BitVec.toNat_inj]; omega
  obtain ⟨e,wb⟩ := ea c s a sp load addr hs h
  cases load <;>
    simp only [ins,Bool.false_eq_true,↓reduceIte,execInstPure,execStp,execLdp,e] at runs ⊢
  all_goals
    split <;> simp_all only [CpuState.setStatus, reduceCtorEq, ↓reduceIte]
    split <;> simp_all only [CpuState.setStatus, reduceCtorEq, ↓reduceIte]
    rcases wb with wb|⟨wb,w⟩
    all_goals
      simp only [wb,CpuState.writeReg,CpuState.writeReg64,CpuState.readReg64,ni,nj,
        CpuState.setMem,CpuState.advancePC,Bool.false_eq_true,↓reduceIte,concrete]
      first | rfl | (rw [hs,w]; rfl)

def advances (r : RegFile) (s : Machine) (c t : S) := t.pc = c.pc+4 ∧ Agree r s t

theorem paired (r : RegFile) (s t : Machine) (c : S) (l : Bool) (a b : Reg) (addr : AddrMode)
    (ok : Agree r s c) (h : pair s l a b addr = some t)
    (runs : (execInstPure (ins l a b addr) c).status = .Running) :
    advances r t c (execInstPure (ins l a b addr) c) := by
  unfold pair at h
  split at h <;> try contradiction
  rename_i i j ea sp he
  split at h <;> try contradiction
  rename_i legal
  simp only [Bool.and_eq_true,decide_eq_true_eq] at legal
  have hi : i.toNat ≤ 30 := by grind
  have hj : j.toNat ≤ 30 := by grind
  have hl : legalSlot ea := by grind
  rw [pair_exec c s.sp ea sp l addr i j ok.sp he hi hj runs]
  split at h
  · subst l
    split at h <;> try contradiction
    rename_i atSlot x y rest hh
    split at h <;> try contradiction
    rename_i hx
    have same := beq_iff_eq.mp hx
    subst atSlot
    cases h
    have saved := ok.stack ea x y (by rw [hh]; simp)
    refine ⟨rfl,rfl,update _ _ _ j y _ (update _ _ _ i x _ ok.file saved.2.1) saved.2.2,?_⟩
    intro p v w hm
    exact ok.stack p v w (by rw [hh]; exact .tail _ hm)
  · rename_i load
    have : l = false := by simp_all
    subst l
    split at h <;> try contradiction
    rename_i fresh
    cases h
    refine ⟨rfl,rfl,ok.file,?_⟩
    intro p x y hm
    simp only [List.mem_cons,Prod.mk.injEq] at hm
    rcases hm with ⟨rfl,rfl,rfl⟩|old
    · obtain ⟨a1,a2⟩ := readback p c.mem (c.regs.read i) (c.regs.read j) hl
      refine ⟨hl,?_,?_⟩ <;> simp only [concrete,Bool.false_eq_true,↓reduceIte,a1,a2] <;> apply ok.file
    · obtain ⟨hp,hx,hy⟩ := ok.stack p x y old
      have ne : p ≠ ea := by
        intro e
        exact fresh (List.any_eq_true.mpr ⟨(p,x,y),old,by simp [e]⟩)
      obtain ⟨a1,a2⟩ := disjoint ea p c.mem (c.regs.read i) (c.regs.read j) hl hp ne
      exact ⟨hp,by simpa only [concrete,Bool.false_eq_true,↓reduceIte,a1] using hx,
        by simpa only [concrete,Bool.false_eq_true,↓reduceIte,a2] using hy⟩

theorem plain (r : RegFile) (s t : Machine) (c : S) (op : Instr)
    (ok : Agree r s c) (h : arithmetic s op = some t) :
    advances r t c (execInstPure op c) := by
  obtain ⟨sp,m,pc,_,pres⟩ := arithmetic_refines s t c op h
  have frame : t.sp = s.sp ∧ t.slots = s.slots := by
    unfold arithmetic at h
    obtain ⟨⟨rd,f⟩,_,ha⟩ := Option.bind_eq_some_iff.mp h
    change assign s rd f = some t at ha
    unfold assign at ha
    simp only at ha
    split at ha <;> try contradiction
    all_goals try split at ha
    all_goals cases ha <;> exact ⟨rfl,rfl⟩
  refine ⟨pc,sp.trans (ok.sp.trans (congrArg word frame.1.symm)),?_,?_⟩
  · intro i
    by_cases e : t.regs i.toNat = .data
    · rw [e]; trivial
    · rw [(pres i e).1,(pres i e).2]; exact ok.file i
  · unfold slots
    rw [frame.2,m]
    exact ok.stack

theorem next_step (r : RegFile) (s t : Machine) (c : S) (op : Instr)
    (ok : Agree r s c) (h : Frames.next s op = some t)
    (runs : (execInstPure op c).status = .Running) :
    advances r t c (execInstPure op c) := by
  unfold Frames.next at h
  split at h
  · exact paired _ _ _ _ false _ _ _ ok h runs
  · exact paired _ _ _ _ true _ _ _ ok h runs
  · exact plain _ _ _ _ _ ok h

-- The checker admits returning paths and the explicit edit overflow trap.
-- A fault is distinct from both. No assumption about permission success is
-- required to establish that a normal return restores the frame.
def ABI (r : RegFile) (c : S) : Prop :=
  c.sp = word 0x4000 ∧ ∀ i : I, 18 ≤ i.toNat → i.toNat ≤ 29 → c.regs.read i = r.read i

theorem restored (r : RegFile) (s : Machine) (c : S)
    (ok : Agree r s c) (h : restoredRegs s) : ABI r c := by
  simp only [restoredRegs,Bool.and_eq_true,beq_iff_eq,List.all_eq_true,List.mem_range] at h
  refine ⟨by rw [ok.sp,h.1.1.1],?_⟩
  intro i lo hi
  have hv := h.2 (i.toNat - 18) (by omega)
  rw [show 18 + (i.toNat-18) = i.toNat by omega] at hv
  have e : s.regs i.toNat = .original i.toNat := by
    cases hx : s.regs i.toNat <;> rw [hx] at hv <;> try contradiction
    rename_i k
    exact congrArg Value.original (show k = i.toNat from beq_iff_eq.mp hv)
  have a := ok.file i
  rw [e] at a
  simpa [holds] using a

variable (code : Nat → Option Instr)

inductive Run (code : Nat → Option Instr) (r : RegFile) : Nat → S → Prop where
  | fault {n : Nat} {c : S} (op : Instr) (fetch : code c.pc.toNat = some op)
      (h : (execInstPure op c).status ≠ .Running) : Run code r (n+1) c
  | step {n : Nat} {c : S} (op : Instr) (fetch : code c.pc.toNat = some op)
      (runs : (execInstPure op c).status = .Running)
      (rest : Run code r n (execInstPure op c)) : Run code r (n+1) c
  | exit {n : Nat} {c : S} (fetch : code c.pc.toNat = some (.ret (.gpr 30)))
      (frame : ABI r c) (target : (execInstPure (.ret (.gpr 30)) c).pc = r.read 30) : Run code r (n+1) c
  | trap {n : Nat} {c : S} (fetch : code c.pc.toNat = some (.system true 1))
      (atEdit : c.pc = word (editCaller.1+64)) (frame : ABI r c) : Run code r (n+1) c

theorem target_pc (pc : Nat) (d : X) : word pc + d = word (target pc d) := by
  simp [word,target,← BitVec.toNat_inj]

theorem next_pc (pc : Nat) : word pc + 4 = word (pc+4) := by
  simp [word,BitVec.ofNat_add]

theorem follow {n : Nat} {s : Machine} {r : RegFile} {c : S} {pc : Nat} {op : Instr} {d : X}
    (ih : ∀ (p : Nat) (m : Machine) (u : S), u.pc = word p → Agree r m u →
      auditFor code n p m → Run code r n u)
    (eq : c.pc = word pc) (ok : Agree r s c) (fetch : code c.pc.toNat = some op)
    (paths : follows c op d) (yes : auditFor code n (target pc d) s) (no : auditFor code n (pc+4) s) :
    Run code r (n+1) c := by
  by_cases live : (execInstPure op c).status = .Running
  · apply Run.step op fetch live
    rcases paths with h|h <;> rw [h]
    · exact ih _ _ _ (show c.pc + d = _ by rw [eq,target_pc]) ⟨ok.sp,ok.file,ok.stack⟩ yes
    · exact ih _ _ _ (show c.pc + 4 = _ by rw [eq,next_pc]) ⟨ok.sp,ok.file,ok.stack⟩ no
  · exact Run.fault op fetch live

theorem simulate (r : RegFile) (n pc : Nat) (s : Machine) (c : S) (eq : c.pc = word pc)
    (ok : Agree r s c) (h : auditFor code n pc s) : Run code r n c := by
  induction n generalizing pc s c with
  | zero => contradiction
  | succ n ih =>
    change checkAt (auditFor code n) pc s (classify (code (word pc).toNat)) = true at h
    rw [← eq] at h
    generalize fetch : code c.pc.toNat = op at h
    generalize classify op = action at h
    cases action <;> simp only [checkAt] at h
    · rename_i d
      by_cases live : (execInstPure (.b d) c).status = .Running
      · exact .step _ fetch live (ih _ _ _ (show c.pc + d = _ by rw [eq]; exact target_pc pc d)
          ⟨ok.sp,ok.file,ok.stack⟩ h)
      · exact .fault _ fetch live
    · rename_i d
      by_cases live : (execInstPure (.bl d) c).status = .Running
      · apply Run.step _ fetch live
        apply ih _ _ _ _ _ h
        · change c.pc + d = _
          rw [eq]; exact target_pc pc d
        · refine ⟨ok.sp,?_,ok.stack⟩
          exact update r c.regs s 30 _ (c.pc+4) ok.file
            (show c.pc+4 = word (pc+4) by rw [eq]; exact next_pc pc)
      · exact .fault _ fetch live
    · rename_i cond d
      simp only [Bool.and_eq_true] at h
      exact follow code ih eq ok fetch (branch_choices c d cond .W64 .xzr 0 false).1 h.1.2 h.2
    · rename_i w nz reg d
      simp only [Bool.and_eq_true] at h
      exact follow code ih eq ok fetch (branch_choices c d .EQ w reg 0 nz).2.1 h.1.2 h.2
    · rename_i w nz reg bit d
      simp only [Bool.and_eq_true] at h
      exact follow code ih eq ok fetch (branch_choices c d .EQ w reg bit nz).2.2 h.1.2 h.2
    · rename_i i
      have hv := ok.file i
      split at h <;> try contradiction
      · rename_i hr
        simp only [Bool.and_eq_true,beq_iff_eq] at h
        rw [hr] at hv
        have e : i = 30 := BitVec.toNat_inj.mp h.1
        subst i
        exact .exit fetch (restored r s c ok h.2) hv
      · rename_i dest hr
        simp only [Bool.and_eq_true,beq_iff_eq] at h
        rw [hr] at hv
        have e : i = 30 := BitVec.toNat_inj.mp h.1
        subst i
        by_cases live : (execInstPure (.ret (.gpr 30)) c).status = .Running
        · exact .step _ fetch live (ih dest s _ hv ⟨ok.sp,ok.file,ok.stack⟩ h.2)
        · exact .fault _ fetch live
    · simp only [Bool.and_eq_true,beq_iff_eq] at h
      exact .trap fetch (by rw [eq,h.1]) (restored r s c ok h.2)
    · rename_i op
      split at h <;> try contradiction
      rename_i t hn
      by_cases live : (execInstPure op c).status = .Running
      · obtain ⟨hp,ht⟩ := next_step r s t c op ok hn live
        exact .step _ fetch live (ih _ _ _ (by rw [hp,eq]; exact next_pc pc) ht h)
      · exact .fault _ fetch live
    · contradiction

theorem initial_agrees (c : S) (n : Nat) (sp : c.sp = word 0x4000) :
    Agree c.regs (initial n) c := by
  refine ⟨sp,?_,by simp [slots,initial]⟩
  intro i
  simp only [initial]
  split
  · trivial
  split
  · rename_i e
    have h : i = 30 := BitVec.toNat_inj.mp (beq_iff_eq.mp e)
    subst i
    rfl
  · simp [holds]

theorem all_linked (entry : Range × Nat) (h : entry ∈ roots) (c : S)
    (start : c.pc = word entry.1.1) (sp : c.sp = word 0x4000) :
    Run (fun pc => lookup pc roots) c.regs 64 c := by
  have checked := List.all_eq_true.mp all_entries.2 entry h
  exact simulate _ c.regs 64 entry.1.1 (initial entry.2) c start (initial_agrees c _ sp) checked

#print axioms paired
#print axioms next_step
#print axioms simulate
#print axioms all_linked

end Simulation
