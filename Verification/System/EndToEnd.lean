import Frames
import TimerProof

/-! Entry through the Swift return, with the exact wrapper words, checked
branch path and arbitrary stack bytes. The fixed stack has the permissions
of Frames.initialCPU. The optional tag is canonical and its payload can
contain any UInt32 even when nil. Code is fetched separately from RAM. -/
namespace EndToEnd
open Arm64 LinkedImage Symbolic

set_option maxHeartbeats 4000000
set_option maxRecDepth 32000
set_option linter.unusedSimpArgs false

def readAt (pc : X) : Option Instr :=
  ((fetch pc.toNat image).or (fetch pc.toNat [localTimer, remoteTimer])).bind decode

inductive Reach : S → S → Prop where
  | refl (s : S) : Reach s s
  | step (s : S) (op : Instr) (fetch : readAt s.pc = some op) :
    Reach s (execInstPure op s)
  | trans {s t u} : Reach s t → Reach t u → Reach s u

def state (t : S) (pc sp : X) (m : Frames.M) (r : RegFile) : S :=
  { t with sp, pc, mem := m, regs := r }
def ram (b : X → BitVec 8) := (Frames.initialCPU RegFile.empty b).mem
def push := Instr.stp .W64 (.gpr 29) (.gpr 30) (.PreIndex .sp 0xfffffffffffffff0)
def pop := Instr.ldp .W64 false (.gpr 29) (.gpr 30) (.PostIndex .sp 16)

theorem save (t : S) (pc : X) (b : X → BitVec 8) (r : RegFile) :
    execInstPure push (state t pc 0x4000 (ram b) r) =
      state t (pc+4) 0x3ff0 (Frames.frame16 r (ram b)) r := by
  simp only [push, execInstPure, execStp, checkAddrSPAligned, checkRegSPAligned, AddrMode.baseReg, CpuState.spAligned,
    evalAddrMode, state, CpuState.readReg64, CpuState.writeReg64, CpuState.setMem, CpuState.advancePC, BitVec.reduceAnd, BitVec.reduceAdd, BitVec.reduceBEq, Bool.not_true, Bool.false_eq_true, ↓reduceIte, ram, Frames.initialCPU, MemWidth.bytes]
  rfl

-- Addresses are taken from LinkedImage. The two BL targets are resolved by
-- the independent decoder; no relocated branch immediate is substituted.
def entry (remote : Bool) : X := BitVec.ofNat 64 (if remote then remoteTimer.1 else localTimer.1)
def body (remote : Bool) : X := BitVec.ofNat 64 (if remote then remoteTimerBody.1 else localTimerBody.1)
def link (remote : Bool) := entry remote + 16
def set (r : RegFile) (i : BitVec 5) (x : X) := r.write i x
theorem hop {s t u : S} (op : Instr) (fe : readAt s.pc = some op)
    (ex : execInstPure op s = t) (tail : Reach t u) : Reach s u := by
  rw [← ex] at tail
  exact .trans (.step _ _ fe) tail

def clear (x : X) := x &&& 0xffffffffff#64
def callRegs (r : RegFile) (remote : Bool) :=
  set (set (set r 29 0x3ff0) 1 (clear (r.read 1))) 30 (link remote)

theorem enter (t : S) (b : X → BitVec 8) (r : RegFile) (remote : Bool) :
    Reach (state t (entry remote) 0x4000 (ram b) r)
      (state t (body remote) 0x3ff0 (Frames.frame16 r (ram b)) (callRegs r remote)) := by
  let m := Frames.frame16 r (ram b)
  let pc := entry remote
  let r1 := set r 29 0x3ff0
  let r2 := set r1 1 (clear (r.read 1))
  apply hop (t := state t (pc+4) 0x3ff0 m r) push (by dsimp only [state,pc]; cases remote <;> rfl) (save t pc b r)
  apply hop (t := state t (pc+8) 0x3ff0 m r1)
    (.addSubImm .W64 .ADD (.gpr 29) .sp 0 false) (by dsimp only [state,pc]; cases remote <;> rfl)
  · cases remote <;> rfl
  apply hop (t := state t (pc+12) 0x3ff0 m r2)
    (.logicalImm .W64 .AND (.gpr 1) (.gpr 1) 0xffffffffff) (by dsimp only [state,pc]; cases remote <;> rfl)
  · cases remote <;> rfl
  apply hop (.bl (body remote - (pc + 12))) (by dsimp only [state,pc]; cases remote <;> rfl) _ (.refl _)
  simp only [execInstPure, CpuState.setPC, CpuState.writeReg64, state, pc, callRegs, r1, r2, link, Reg.lr, set]
  cases remote <;> rfl

def pair (m : Frames.M) (addr x y : X) := (m.write64 addr x).write64 (addr+8) y

def fullRegs (r : RegFile) := set (callRegs r true) 29 0x3fe0
def fullMem (r : RegFile) (b : X → BitVec 8) := Frames.stack r (ram b) (link true)

local macro "simplifyPair" : tactic =>
  `(tactic| (simp only [execInstPure, execStp, execLdp, CpuState.setMem, CpuState.writeReg, checkAddrSPAligned,
    checkRegSPAligned, AddrMode.baseReg, CpuState.spAligned, evalAddrMode, state,
    CpuState.readReg64, CpuState.writeReg64, CpuState.advancePC, BitVec.reduceAnd,
    BitVec.reduceAdd, BitVec.reduceBEq, Bool.not_true, Bool.false_eq_true, ↓reduceIte,
    MemWidth.bytes]; rfl))

theorem saveRemote (t : S) (b : X → BitVec 8) (r : RegFile) :
    Reach (state t (body true) 0x3ff0 (Frames.frame16 r (ram b)) (callRegs r true))
          (state t remoteStart 0x3fb0 (fullMem r b) (fullRegs r)) := by
  let u := callRegs r true
  let m1 := pair (Frames.frame16 r (ram b)) 0x3fb0 (r.read 24) (r.read 23)
  let m2 := pair m1 0x3fc0 (r.read 22) (r.read 21)
  let m3 := pair m2 0x3fd0 (r.read 20) (r.read 19)
  apply hop (t := state t (body true+4) 0x3fb0 m1 u)
    (.stp .W64 (.gpr 24) (.gpr 23) (.PreIndex .sp 0xffffffffffffffc0)) (by dsimp only [state]; rfl)
  · simplifyPair
  apply hop (t := state t (body true+8) 0x3fb0 m2 u)
    (.stp .W64 (.gpr 22) (.gpr 21) (.Offset .sp 16)) (by dsimp only [state]; rfl)
  · simplifyPair
  apply hop (t := state t (body true+12) 0x3fb0 m3 u)
    (.stp .W64 (.gpr 20) (.gpr 19) (.Offset .sp 32)) (by dsimp only [state]; rfl)
  · simplifyPair
  apply hop (t := state t (body true+16) 0x3fb0 (fullMem r b) u)
    (.stp .W64 (.gpr 29) (.gpr 30) (.Offset .sp 48)) (by dsimp only [state]; rfl)
  · simplifyPair
  apply hop (.addSubImm .W64 .ADD (.gpr 29) .sp 48 false) (by dsimp only [state]; rfl) _ (.refl _)
  simp only [execInstPure, execAddSubImm, state, CpuState.writeReg, CpuState.writeReg64, CpuState.advancePC]
  rfl

def reload (u : RegFile) (m : Frames.M) (idx jdx : BitVec 5) (a : X) :=
  set (set u idx (m.read64 a)) jdx (m.read64 (a+8))

def recover (u r : RegFile) :=
  let f := set (set u 29 0x3ff0) 30 (link true)
  let f := set (set f 20 (r.read 20)) 19 (r.read 19)
  let f := set (set f 22 (r.read 22)) 21 (r.read 21)
  set (set f 24 (r.read 24)) 23 (r.read 23)

theorem reloads (u r : RegFile) (b : X → BitVec 8) :
    let m := fullMem r b
    reload (reload (reload (reload u m 29 30 0x3fe0) m 20 19 0x3fd0)
      m 22 21 0x3fc0) m 24 23 0x3fb0 = recover u r := by
  dsimp only [reload, recover]
  have a := Frames.restored (ram b) r (link true)
  dsimp only at a
  obtain ⟨_,_,x24,x23,x22,x21,x20,x19,x29,x30⟩ := a
  simp only [fullMem, BitVec.reduceAdd]
  erw [x24,x23,x22,x21,x20,x19,x29,x30]

theorem leaveRemote (t : S) (b : X → BitVec 8) (r u : RegFile) :
    Reach (state t remoteExit 0x3fb0 (fullMem r b) u)
      (state t (link true) 0x3ff0 (fullMem r b) (recover u r)) := by
  let m := fullMem r b
  let r1 := reload u m 29 30 0x3fe0
  let r2 := reload r1 m 20 19 0x3fd0
  let r3 := reload r2 m 22 21 0x3fc0
  let r4 := reload r3 m 24 23 0x3fb0
  apply hop (t := state t (remoteExit+4) 0x3fb0 m r1)
    (.ldp .W64 false (.gpr 29) (.gpr 30) (.Offset .sp 48)) (by dsimp only [state]; rfl)
  · simplifyPair
  apply hop (t := state t (remoteExit+8) 0x3fb0 m r2)
    (.ldp .W64 false (.gpr 20) (.gpr 19) (.Offset .sp 32)) (by dsimp only [state]; rfl)
  · simplifyPair
  apply hop (t := state t (remoteExit+12) 0x3fb0 m r3)
    (.ldp .W64 false (.gpr 22) (.gpr 21) (.Offset .sp 16)) (by dsimp only [state]; rfl)
  · simplifyPair
  apply hop (t := state t (remoteExit+16) 0x3ff0 m r4)
    (.ldp .W64 false (.gpr 24) (.gpr 23) (.PostIndex .sp 64)) (by dsimp only [state]; rfl)
  · simplifyPair
  have hr : r4 = recover u r := reloads u r b
  rw [hr]
  apply hop (.ret (.gpr 30)) (by dsimp only [state]; rfl) _ (.refl _)
  simp only [state, execInstPure, CpuState.readReg64, CpuState.setPC]
  rfl


def stackFor (r : RegFile) (b : X → BitVec 8) (remote : Bool) :=
  if remote then fullMem r b else Frames.frame16 r (ram b)
def masked (x : X) : X :=
  let x32 := (x.truncate 32).zeroExtend 64
  ((evalLogical .W32 .AND x32 0x1ff000001ff default).1.truncate 32).zeroExtend 64
def finish (u r : RegFile) :=
  set (set (set u 1 (masked (u.read 1))) 29 (r.read 29)) 30 (r.read 30)

theorem leave (t : S) (b : X → BitVec 8) (r u : RegFile) (remote : Bool) :
    let m := stackFor r b remote
    Reach (state t (link remote) 0x3ff0 m u)
      (state t (r.read 30) 0x4000 m (finish u r)) := by
  let m := stackFor r b remote
  let v := set u 1 (masked (u.read 1))
  let pc := link remote
  apply hop (t := state t (pc+4) 0x3ff0 m v)
    (.logicalImm .W32 .AND (.gpr 1) (.gpr 1) 0x1ff000001ff)
    (by dsimp only [state]; cases remote <;> rfl)
  · rfl
  apply hop (t := state t (pc+8) 0x4000 m (finish u r)) pop
    (by dsimp only [state,pc]; cases remote <;> rfl)
  · have reads : m.read64 0x3ff0 = r.read 29 ∧ m.read64 0x3ff8 = r.read 30 := by
      cases remote
      · exact ⟨Frames.rejoin _, Frames.rejoin _⟩
      · have h := Frames.restored (ram b) r (link true)
        exact ⟨h.1,h.2.1⟩
    have e : reload v m 29 30 0x3ff0 = finish u r := by
      unfold reload
      erw [reads.1, reads.2]
      rfl
    rw [← e]
    simp only [push, pop, execInstPure, execStp, execLdp, CpuState.writeReg, checkAddrSPAligned, checkRegSPAligned, AddrMode.baseReg, CpuState.spAligned,
    evalAddrMode, state, CpuState.readReg64, CpuState.writeReg64, CpuState.setMem, CpuState.advancePC, BitVec.reduceAnd, BitVec.reduceAdd, BitVec.reduceBEq, Bool.not_true, Bool.false_eq_true, ↓reduceIte, ram, Frames.initialCPU, MemWidth.bytes]
    cases remote <;> rfl
  apply hop (.ret (.gpr 30)) (by dsimp only [state,pc]; cases remote <;> rfl) _ (.refl _)
  rfl

theorem fetched (x : Step) (h : x ∈ locals.flatten ++ remotes.flatten) :
    readAt x.1 = some x.2 := by
  have hx := List.map_eq_map_iff.mp paths_linked x h
  unfold readAt
  cases a : fetch x.1.toNat image <;> simp [a] at hx ⊢
  exact hx

def tick (t : S × Bool) (x : Step) :=
  ((check t.1 x).1, t.2 && (check t.1 x).2)

theorem walk (path : List Step) (inside : ∀ x ∈ path, x ∈ locals.flatten ++ remotes.flatten)
    (t : S × Bool) (h : (path.foldl tick t).2) :
    t.2 ∧ Reach t.1 (path.foldl tick t).1 := by
  induction path generalizing t with
  | nil => exact ⟨h,.refl _⟩
  | cons x xs ih =>
    obtain ⟨ok, tail⟩ := ih (fun y hy => inside y (by simp [hy])) (tick t x) h
    simp only [tick, check, Bool.and_eq_true, beq_iff_eq] at ok
    have f := fetched x (inside x (by simp))
    rw [← ok.2] at f
    refine ⟨ok.1,.trans (.step _ _ f) ?_⟩
    rw [List.foldl_cons]
    have he : (tick t x).1 = execInstPure x.2 t.1 := by simp only [tick,check,branch_eq,← ok.2]; rfl
    rw [← he]
    exact tail

theorem core {s : S} {paths : List (List Step)} {pc lo hi : X}
    (sub : ∀ p ∈ paths, ∀ x ∈ p, x ∈ locals.flatten ++ remotes.flatten)
    (good : result s paths pc lo hi) :
    ∃ path ∈ paths, let u := (execute s path).1
                    Reach s u ∧ u.pc = pc ∧ out u = lo ∧ u.regs.read 1 = hi := by
  obtain ⟨path,hp,h⟩ := good
  simp only [Bool.and_eq_true, beq_iff_eq] at h
  exact ⟨path,hp,(walk path (sub path hp) (s,true) h.1.1.1).2,h.1.1.2,h.1.2,h.2⟩


def start (seed : S) (remote : Bool) (v n d : W) (p : X) (e : Bool) :=
  boot seed (entry remote) (v.zeroExtend 64) p
    (if remote then n.zeroExtend 64 else d.zeroExtend 64)
    (if remote then d.zeroExtend 64 else seed.regs.read 3)
    (if remote then (if e then 1 else 0) else seed.regs.read 4)

def prologue (t : S) (b : X → BitVec 8) (r : RegFile) (remote : Bool) :=
  if remote then state t remoteStart 0x3fb0 (fullMem r b) (fullRegs r)
  else state t localStart 0x3ff0 (Frames.frame16 r (ram b)) (callRegs r false)

theorem ready (seed : S) (b : X → BitVec 8) (remote : Bool) (v n d : W) (p : X) (e : Bool)
    (hp : clear p = p) :
    let t := start seed remote v n d p e
    let s := prologue t b t.regs remote
    (if remote then remoteInput s v n d p e else localInput s v d p) = s := by
  dsimp only
  cases remote <;> simp only [localInput,remoteInput,prologue,state, Bool.false_eq_true, ↓reduceIte,
    fullRegs, callRegs, set, start, boot, RegFile.write, RegFile.read, BitVec.toNat_ofNat,
    Nat.reducePow,Nat.reduceMod,hp] <;> congr 2 <;> funext i <;> split <;> simp_all <;> grind


def payload (remote : Bool) (v n d : W) (p : X) (e : Bool) :=
  if remote then packed (versionBits v n) (if e ∨ (n ≠ 0 ∧ v ≤ n) then d.zeroExtend 64 else p)
  else packed (localVersionBits v d p) (d.zeroExtend 64)
def tags (remote : Bool) (v n d : W) (p : X) (e : Bool) :=
  let advance := n ≠ 0 ∧ v ≤ n
  if remote then flags (e || (decide advance && duration p != d))
    (if e ∨ advance then d == 0 else p &&& 0xff00000000 == 0x100000000)
  else flags (duration p != d) (d == 0)

theorem masked_tags (remote : Bool) (v n d : W) (p : X) (e : Bool) :
    masked (tags remote v n d p e) = tags remote v n d p e := by
  have h (a b : Bool) : masked (flags a b) = flags a b := by cases a <;> cases b <;> rfl
  cases remote <;> apply h

def preserved (r u : RegFile) := nonvolatile.map u.read = nonvolatile.map r.read

theorem runBody (seed : S) (b : X → BitVec 8) (remote : Bool) (v n d : W) (p : X) (e : Bool)
    (hp : clear p = p) (ok : valid p) :
    let t := start seed remote v n d p e
    let r := t.regs
    let s := prologue t b r remote
    ∃ u, Reach s u ∧ u.sp = s.sp ∧ u.mem = s.mem ∧ u.status = s.status ∧ u.vregs = s.vregs ∧
      u.pc = (if remote then remoteExit else link false) ∧
      out u = payload remote v n d p e ∧ u.regs.read 1 = tags remote v n d p e ∧
      preserved r (finish (if remote then recover u.regs r else u.regs) r) := by
  intro t r s
  have eq := ready seed b remote v n d p e hp
  change (if remote then remoteInput s v n d p e else localInput s v d p) = s at eq
  cases remote
  · have good := local_all s v d p ok
    change localInput s v d p = s at eq
    rw [eq] at good
    obtain ⟨path,hp',reach,pc,lo,hi⟩ := core
      (fun a ha x hx => List.mem_append_left _ (List.mem_flatten.mpr ⟨a,ha,hx⟩)) good
    obtain ⟨sp,mem,simd,st,regs⟩ := local_frame s path hp'
    refine ⟨_,reach,sp,mem,st,simd,pc,lo,hi,?_⟩
    exact congrArg (fun l : List X => l.take 10 ++ [r.read 29]) regs
  · have good := remote_all s v n d p e ok
    change remoteInput s v n d p e = s at eq
    rw [eq] at good
    obtain ⟨path,hp',reach,pc,lo,hi⟩ := core
      (fun a ha x hx => List.mem_append_right _ (List.mem_flatten.mpr ⟨a,ha,hx⟩)) good
    obtain ⟨sp,mem,simd,st,regs⟩ := remote_frame s path hp'
    refine ⟨_,reach,sp,mem,st,simd,pc,lo,hi,?_⟩
    exact congrArg (fun l : List X => [r.read 19,r.read 20,r.read 21,r.read 22,r.read 23,r.read 24] ++
      (l.drop 1).take 4 ++ [r.read 29]) regs


open SereinSystem

def unpack (lo hi : X) : W × Option W × Bool :=
  (lo.setWidth 32, if hi &&& 1 = 0 then some ((lo >>> 32).setWidth 32) else none,
   hi &&& 256 == 256)

theorem fields (v : W) (d : X) (notice nilTag : Bool) :
    unpack (packed v d) (flags notice nilTag) =
      (v, if nilTag then none else some (d.setWidth 32), notice) := by
  have a : (packed v d).setWidth 32 = v := by
    apply BitVec.eq_of_getLsbD_eq
    intro i hi
    simp [packed,BitVec.getLsbD_setWidth,BitVec.getLsbD_shiftLeft,hi,show ¬32 ≤ i by omega]
  have b : ((packed v d) >>> 32).setWidth 32 = d.setWidth 32 := by
    apply BitVec.eq_of_getLsbD_eq
    intro i hi
    simp [packed,BitVec.getLsbD_setWidth,BitVec.getLsbD_shiftLeft,BitVec.getLsbD_ushiftRight,hi,
      show 32 + i < 64 by omega,show ¬32 + i < 32 by omega]
    rfl
  unfold unpack
  rw [a,b]
  cases notice <;> cases nilTag <;> rfl

open Transitions in
def expected (remote : Bool) (v n d : W) (p : X) (e : Bool) : W × Option W × Bool :=
  if remote then
    let i := args v n d p e
    ((eval i remoteVersion).toBitVec,(eval i remoteSeconds).map UInt32.toBitVec,eval i notice)
  else
    let i := args v 0 d p false
    ((eval i Transitions.localVersion).toBitVec,(eval i normalized).map UInt32.toBitVec,eval i changed)

theorem decode_result (remote : Bool) (v n d : W) (p : X) (e : Bool) (ok : valid p) :
    unpack (payload remote v n d p e) (tags remote v n d p e) = expected remote v n d p e := by
  cases remote
  · obtain ⟨h1,h2,h3⟩ := local_spec v d p
    simp only [payload, tags, expected, Bool.false_eq_true, ↓reduceIte, fields,h1,h2,h3,beq_iff_eq]
    simp
  · obtain ⟨h1,h2,h3⟩ := remote_spec v n d p e
    simp only [payload,tags,expected,↓reduceIte,fields,h1,h2,h3]
    rcases ok with hp | hp <;>
      simp [args, Transitions.eval, Transitions.normalized, Transitions.duration, hp, UInt32.ofBitVec] <;>
      (repeat' split) <;> simp_all <;> grind

theorem complete (seed : S) (b : X → BitVec 8) (remote : Bool) (v n d : W) (p : X) (e : Bool)
    (hp : clear p = p) (ok : valid p) :
    let t := start seed remote v n d p e
    let r := t.regs
    ∃ u, Reach (state t (entry remote) 0x4000 (ram b) r) u ∧
      u.pc = r.read 30 ∧ u.sp = 0x4000 ∧ u.status = .Running ∧ u.vregs = seed.vregs ∧
      preserved r u.regs ∧ u.regs.read 30 = r.read 30 ∧
      out u = payload remote v n d p e ∧ u.regs.read 1 = tags remote v n d p e ∧
      unpack (out u) (u.regs.read 1) = expected remote v n d p e ∧
      ∀ a, Frames.Outside a → u.mem.cells a = (ram b).cells a := by
  intro t r
  let s := prologue t b r remote
  have before : Reach (state t (entry remote) 0x4000 (ram b) r) s := by
    cases remote
    · exact enter t b r false
    · exact .trans (enter t b r true) (saveRemote t b r)
  obtain ⟨u,h,sp,mem,st,simd,pc,lo,hi,saved⟩ := runBody seed b remote v n d p e hp ok
  let reg := if remote then recover u.regs r else u.regs
  let m := stackFor r b remote
  have after : Reach u (state u (link remote) 0x3ff0 m reg) := by
    have eq : u = state u (if remote then remoteExit else link false) s.sp s.mem u.regs := by
      rw [← pc, ← sp, ← mem]; rfl
    conv => lhs; rw [eq]
    cases remote
    · exact .refl _
    · exact leaveRemote u b r u.regs
  have low : (finish reg r).read 0 = payload remote v n d p e := by cases remote <;> exact lo
  have h1 : (finish reg r).read 1 = masked (u.regs.read 1) := by cases remote <;> rfl
  have high := h1.trans ((congrArg masked hi).trans (masked_tags remote v n d p e))
  refine ⟨_, .trans before (.trans h (.trans after (leave u b r reg remote))),rfl,rfl,
          st.trans ?_,simd.trans ?_,saved,rfl,low,high,?_,?_⟩
  · cases remote <;> rfl
  · cases remote <;> rfl
  · change unpack ((finish reg r).read 0) ((finish reg r).read 1) = _
    rw [low,high]
    exact decode_result remote v n d p e ok
  · intro a ha
    change m.cells a = _
    cases remote
    · change (Frames.frame16 r (ram b)).cells a = _
      unfold Frames.frame16
      repeat' first | rfl | (rw [Frames.write_window _ _ a _ ha (by decide) (by decide)])
    · exact Frames.confined _ _ _ _ ha
#print axioms fields
#print axioms decode_result
#print axioms complete

end EndToEnd
