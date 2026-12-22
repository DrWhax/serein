import Arm64.Trusted.ISA.Decode
import Arm64.Trusted.ISA.Eval
import LinkedImage
import System.Transitions
import Lean

namespace Symbolic
open Arm64 SereinSystem LinkedImage

set_option maxHeartbeats 2400000
set_option maxRecDepth 16000

set_option linter.unusedSimpArgs false
abbrev S := Arm64.CpuState Unit Unit
abbrev X := BitVec 64
abbrev W := BitVec 32

def boot (seed : S) (pc a b c d e : X) : S :=
  { seed with pc, status := .Running, regs := ⟨fun i =>
      match i.toNat with
      | 0 => a | 1 => b | 2 => c | 3 => d | 4 => e | _ => seed.regs.read i⟩ }

-- Expose the conditional PC mux for symbolic reduction. The equality
-- below is checked for every constructor of the independent ISA.
def branch (s : S) (op : Arm64.Instr) : S :=
  match op with
  | .bCond cond offset =>
    s.setPC (if Arm64.ConditionHolds cond s.pstate then s.pc + offset else s.pc + 4)
  | .cbz w nz rt offset =>
    let val := s.readReg w rt
    s.setPC (if (if nz then (val == 0#64) != true else val == 0#64) then s.pc + offset else s.pc + 4)
  | .tbz _ nz rt pos offset =>
    s.setPC (if (s.readReg64 rt).getLsbD pos == nz then s.pc + offset else s.pc + 4)
  | _ => Arm64.execInstPure op s

theorem branch_eq (s : S) (op : Arm64.Instr) : branch s op = Arm64.execInstPure op s := by
  cases op <;> first | rfl | (simp only [branch, Arm64.execInstPure]; (repeat' split) <;> rfl)

def out (s : S) := s.regs.read 0


-- Check every incoming PC, including the target of the helper's RET.
-- Resetting to the checked constant bounds the symbolic expression size.
def check (s : S) (entry : X × Arm64.Instr) : S × Bool :=
  (branch (s.setPC entry.1) entry.2, (s.pc == entry.1))

def execute (init : S) (trace : List (X × Arm64.Instr)) : S × Bool :=
  trace.foldl (fun pair entry =>
    let next := check pair.1 entry
    (next.1, pair.2 && next.2)) (init, true)

-- Reduce the register file and flags while leaving symbolic BitVec operations
-- intact. The tactic produces a definitionally equal goal. The kernel checks
-- the resulting term and the runner audits its transitive dependencies.
open Lean Meta Elab Tactic in
partial def project (e : Expr) : MetaM Expr := do
  let rec visit (e : Expr) : MonadCacheT Expr Expr MetaM Expr :=
    checkCache e fun _ => Core.withIncRecDepth do
      if e.isFVar || !e.hasFVar then return e
      let e ← whnfHeadPred e fun x => do
        let some n := x.getAppFn.constName? | return false
        if n == ``ite then
          if !x.getAppArgs[1]!.hasFVar then return true
          return false
        return ![``HAdd.hAdd,``HSub.hSub,``HAnd.hAnd,``HOr.hOr,``HXor.hXor,``HShiftLeft.hShiftLeft,
                 ``HShiftRight.hShiftRight,``Complement.complement,``BitVec.zeroExtend,``BitVec.truncate,
                 ``BitVec.getLsbD,``BitVec.msb,``Bool.not,``Bool.and,``Bool.or,``BEq.beq,
                 ``bne,``Decidable.decide,``LE.le,``LT.lt,``OfNat.ofNat,``Eq,``And,``Or,``Not,``BitVec.ofNat].contains n
      if !e.isApp then return e
      let fn := e.getAppFn
      let mut args := e.getAppArgs
      let info ← getFunInfoNArgs fn args.size
      for i in *...args.size do
        if h : i < info.paramInfo.size then
          if info.paramInfo[i].isExplicit && (fn.isConstOf ``ite && i == 1 || !(← isType args[i]!)) then
            args ← args.modifyM i visit
      if fn.isConstOf ``ite then
        return ← mkAppM ``ite #[args[1]!,args[3]!,args[4]!]
      return mkAppN fn args
  visit e |>.run

open Lean Meta Elab Tactic in
elab "projectRegs" : tactic => withMainContext do
  let g ← getMainGoal
  let t ← project (← g.getType)
  let sub ← mkFreshExprSyntheticOpaqueMVar t
  g.assign sub
  replaceMainGoal [sub.mvarId!]

theorem inc (v : W) : (1#33 + v.setWidth 33).msb = false ↔ v ≠ 4294967295#32 := by
  simp [BitVec.msb_eq_decide, ← BitVec.toNat_inj]
  omega

theorem widen (v : W) : BitVec.setWidth 64 v = 0#64 ↔ v = 0 := by
  simp [← BitVec.toNat_inj]
  omega

theorem sub (a b : W) :
    BitVec.setWidth 32 (1#33 + (BitVec.setWidth 33 (~~~b) + BitVec.setWidth 33 a)) = 0#32 ↔ a = b := by
  simp [← BitVec.toNat_inj]
  omega

theorem sub0 (d : W) :
    BitVec.setWidth 32 (1#33 + (4294967295#33 + BitVec.setWidth 33 d)) = 0#32 ↔ d = 0 := by
  simp [← BitVec.toNat_inj]
  omega

theorem incVal (v : W) : BitVec.setWidth 32 (1#33 + BitVec.setWidth 33 v) = v + 1 := by
  simp [← BitVec.toNat_inj, Nat.add_comm]
theorem carry (v n : W) :
    (1#33 + (BitVec.setWidth 33 (~~~v) + BitVec.setWidth 33 n)).msb = false ↔ n < v := by
  simp [BitVec.msb_eq_decide, ← BitVec.toNat_inj, BitVec.lt_def]
  omega
theorem maskHi (p : X) : (p >>> 32 &&& 255#64) = (p &&& 0xff00000000#64) >>> 32 := by
  rw [BitVec.ushiftRight_and_distrib]
  rfl


theorem narrowMask (p : X) (k : Nat) :
    (BitVec.setWidth k (BitVec.setWidth 32 (p >>> 32)) &&& BitVec.ofNat k 255) =
    BitVec.setWidth k ((p &&& 0xff00000000#64) >>> 32) := by
  rw [← maskHi]
  have w : (p >>> 32).setWidth k = ((p >>> 32).setWidth 32).setWidth k := by
    simp [← BitVec.toNat_inj, Nat.shiftRight_eq_div_pow]
    have hx : p.toNat / 4294967296 < 4294967296 := by omega
    rw [Nat.mod_eq_of_lt hx]
  rw [BitVec.setWidth_and,w]
  simp [← BitVec.toNat_inj]

abbrev Step := X × Arm64.Instr

def fetch (pc : Nat) : List (Nat × List W) → Option W
  | [] => none
  | (base, ws) :: rest =>
    if base ≤ pc && pc < base + 4 * ws.length then
      if (pc-base) % 4 = 0 then ws[(pc-base)/4]? else none
    else fetch pc rest

def image := [localTimerBody, remoteTimerBody, acceptsTimer, acceptsTimerBody]
def localStart := BitVec.ofNat 64 localTimerBody.1
def remoteStart := BitVec.ofNat 64 (remoteTimerBody.1 + 20)
def remoteOffset := 4 * (remoteTimerBody.2.length - 5)
def remoteExit := BitVec.ofNat 64 (remoteTimerBody.1 + remoteOffset)

-- Decoded instruction lists are generated afresh from the executable.
-- GENERATED PATHS

def linked (path : List Step) : Prop :=
  path.map (fun s => (fetch s.1.toNat image).bind Arm64.decode) =
  path.map (fun s => some s.2)

def locals := [lp0,lp1,lp2,lp3]
def remotes := [rp0,rp1,rp2,rp3]

theorem paths_linked : linked (locals.flatten ++ remotes.flatten) := by rfl
#print axioms paths_linked
#print axioms branch_eq

theorem local0 (seed : S) (v d : W) (p : X) (h : 0#32 ≠ d) (hp : p &&& 0xff00000000 = 0x100000000) :
    let r := execute (boot seed localStart (v.zeroExtend 64) p (d.zeroExtend 64) (seed.regs.read 3) (seed.regs.read 4)) lp0
    let ver := if v == 0xffffffff then v else v+1
    (r.2 && r.1.pc == seed.regs.read 30 &&
      out r.1 == (ver.zeroExtend 64 ||| ((d.zeroExtend 64 : X) <<< 32)) &&
      r.1.regs.read 1 == (256 + (if d == 0 then 1 else 0))) = true := by
  dsimp only
  projectRegs
  simp +ground only
  simp [BitVec.truncate, inc, widen, sub, sub0, incVal, h, hp, -BitVec.setWidth_and]
  all_goals (repeat' split) <;> simp_all <;> grind
#print axioms local0

theorem local1 (seed : S) (v d : W) (p : X) (h : 0#32 = d) (hp : p &&& 0xff00000000 = 0x100000000) :
    let r := execute (boot seed localStart (v.zeroExtend 64) p (d.zeroExtend 64) (seed.regs.read 3) (seed.regs.read 4)) lp1
    let ver := v
    (r.2 && r.1.pc == seed.regs.read 30 &&
      out r.1 == (ver.zeroExtend 64 ||| ((d.zeroExtend 64 : X) <<< 32)) &&
      r.1.regs.read 1 == (0 + (if d == 0 then 1 else 0))) = true := by
  dsimp only
  projectRegs
  simp +ground only
  simp [BitVec.truncate, inc, widen, sub, sub0, incVal, h, hp, -BitVec.setWidth_and]
  all_goals (repeat' split) <;> simp_all <;> grind
#print axioms local1

theorem local2 (seed : S) (v d : W) (p : X) (h : p.setWidth 32 ≠ d) (hp : p &&& 0xff00000000 = 0) :
    let r := execute (boot seed localStart (v.zeroExtend 64) p (d.zeroExtend 64) (seed.regs.read 3) (seed.regs.read 4)) lp2
    let ver := if v == 0xffffffff then v else v+1
    (r.2 && r.1.pc == seed.regs.read 30 &&
      out r.1 == (ver.zeroExtend 64 ||| ((d.zeroExtend 64 : X) <<< 32)) &&
      r.1.regs.read 1 == (256 + (if d == 0 then 1 else 0))) = true := by
  dsimp only
  projectRegs
  simp +ground only
  simp [BitVec.truncate, inc, widen, sub, sub0, incVal, h, hp, -BitVec.setWidth_and]
  all_goals (repeat' split) <;> simp_all <;> grind
#print axioms local2

theorem local3 (seed : S) (v d : W) (p : X) (h : p.setWidth 32 = d) (hp : p &&& 0xff00000000 = 0) :
    let r := execute (boot seed localStart (v.zeroExtend 64) p (d.zeroExtend 64) (seed.regs.read 3) (seed.regs.read 4)) lp3
    let ver := v
    (r.2 && r.1.pc == seed.regs.read 30 &&
      out r.1 == (ver.zeroExtend 64 ||| ((d.zeroExtend 64 : X) <<< 32)) &&
      r.1.regs.read 1 == (0 + (if d == 0 then 1 else 0))) = true := by
  dsimp only
  projectRegs
  simp +ground only
  simp [BitVec.truncate, inc, widen, sub, sub0, incVal, h, hp, -BitVec.setWidth_and]
  all_goals (repeat' split) <;> simp_all <;> grind
#print axioms local3

theorem remote0 (seed : S) (v n d : W) (p : X)  :
    let r := execute (boot seed remoteStart (v.zeroExtend 64) p (n.zeroExtend 64) (d.zeroExtend 64) 1) rp0
    let ver := if n != 0 && decide (v ≤ n) then n else v
    (r.2 && r.1.pc == remoteExit &&
      out r.1 == (ver.zeroExtend 64 ||| ((d.zeroExtend 64 : X) <<< 32)) &&
      r.1.regs.read 1 == (256 + (if d == 0 then 1 else 0))) = true := by
  dsimp only
  projectRegs
  simp +ground only
  simp [BitVec.truncate, inc, widen, sub, sub0, incVal, -BitVec.setWidth_and]
  by_cases hn : n = 0 <;> by_cases hv : n < v <;> by_cases hd : d = 0 <;>
    simp [carry, hn, hv, hd, show (v ≤ n) ↔ ¬n < v by simp] <;> grind
#print axioms remote0

theorem remote1S (seed : S) (v n d : W) (p : X) (h : ¬(n ≠ 0 ∧ v ≤ n)) (hp : p &&& 0xff00000000 = 0)  :
    let r := execute (boot seed remoteStart (v.zeroExtend 64) p (n.zeroExtend 64) (d.zeroExtend 64) 0) rp1
    (r.2 && r.1.pc == remoteExit &&
      out r.1 == (v.zeroExtend 64 ||| (p <<< 32)) &&
      r.1.regs.read 1 == 0) = true := by
  dsimp only
  projectRegs
  simp +ground only
  simp at hp
  have hh32 := narrowMask p 32
  have hh33 := narrowMask p 33
  have hh64 := narrowMask p 64
  simp [hp,-BitVec.setWidth_and] at hh32 hh33 hh64
  simp [hh32,hh33,hh64,BitVec.truncate, inc, widen, sub, sub0, incVal, h, hp, -BitVec.setWidth_and]
  by_cases hn : n = 0
  · simp [hn,maskHi,hp,hh32,hh64]
  · have hv : n < v := by have hh : ¬ v ≤ n := fun hle => h ⟨hn,hle⟩; simpa using hh
    simp [carry,hv,maskHi,hp,hh32,hh64]
#print axioms remote1S

theorem remote1N (seed : S) (v n d : W) (p : X) (h : ¬(n ≠ 0 ∧ v ≤ n)) (hp : p &&& 0xff00000000 = 0x100000000)  :
    let r := execute (boot seed remoteStart (v.zeroExtend 64) p (n.zeroExtend 64) (d.zeroExtend 64) 0) rp1
    (r.2 && r.1.pc == remoteExit &&
      out r.1 == (v.zeroExtend 64 ||| (p <<< 32)) &&
      r.1.regs.read 1 == 1) = true := by
  dsimp only
  projectRegs
  simp +ground only
  simp at hp
  have hh32 := narrowMask p 32
  have hh33 := narrowMask p 33
  have hh64 := narrowMask p 64
  simp [hp,-BitVec.setWidth_and] at hh32 hh33 hh64
  simp [hh32,hh33,hh64,BitVec.truncate, inc, widen, sub, sub0, incVal, h, hp, -BitVec.setWidth_and]
  by_cases hn : n = 0
  · simp [hn,maskHi,hp,hh32,hh64]
  · have hv : n < v := by have hh : ¬ v ≤ n := fun hle => h ⟨hn,hle⟩; simpa using hh
    simp [carry,hv,maskHi,hp,hh32,hh64]
#print axioms remote1N

theorem remote2S (seed : S) (v n d : W) (p : X) (h : n ≠ 0 ∧ v ≤ n) (hp : p &&& 0xff00000000 = 0) (hd : p.setWidth 32 ≠ d) :
    let r := execute (boot seed remoteStart (v.zeroExtend 64) p (n.zeroExtend 64) (d.zeroExtend 64) 0) rp2
    (r.2 && r.1.pc == remoteExit &&
      out r.1 == (n.zeroExtend 64 ||| ((d.zeroExtend 64 : X) <<< 32)) &&
      r.1.regs.read 1 == (256 + (if d == 0 then 1 else 0))) = true := by
  dsimp only
  projectRegs
  simp +ground only
  simp at hp
  have hh32 := narrowMask p 32
  have hh33 := narrowMask p 33
  have hh64 := narrowMask p 64
  simp [hp,-BitVec.setWidth_and] at hh32 hh33 hh64
  simp [hh32,hh33,hh64,BitVec.truncate, inc, widen, sub, sub0, incVal, h, hp, -BitVec.setWidth_and]
  have hn := h.1
  have hv : ¬n < v := by simpa using h.2
  by_cases hz : d = 0 <;> simp [carry,hn,hv,hp,hd,hz,-BitVec.setWidth_and] <;> simp_all
#print axioms remote2S

theorem remote2N (seed : S) (v n d : W) (p : X) (h : n ≠ 0 ∧ v ≤ n) (hp : p &&& 0xff00000000 = 0x100000000) (hd : 0#32 ≠ d) :
    let r := execute (boot seed remoteStart (v.zeroExtend 64) p (n.zeroExtend 64) (d.zeroExtend 64) 0) rp2
    (r.2 && r.1.pc == remoteExit &&
      out r.1 == (n.zeroExtend 64 ||| ((d.zeroExtend 64 : X) <<< 32)) &&
      r.1.regs.read 1 == (256 + (if d == 0 then 1 else 0))) = true := by
  dsimp only
  projectRegs
  simp +ground only
  simp at hp
  have hh32 := narrowMask p 32
  have hh33 := narrowMask p 33
  have hh64 := narrowMask p 64
  simp [hp,-BitVec.setWidth_and] at hh32 hh33 hh64
  simp [hh32,hh33,hh64,BitVec.truncate, inc, widen, sub, sub0, incVal, h, hp, -BitVec.setWidth_and]
  have hn := h.1
  have hv : ¬n < v := by simpa using h.2
  by_cases hz : d = 0 <;> simp [carry,hn,hv,hp,hd,hz,-BitVec.setWidth_and] <;> simp_all
  all_goals simp [← BitVec.toNat_inj] at * <;> omega
#print axioms remote2N

theorem remote3S (seed : S) (v n d : W) (p : X) (h : n ≠ 0 ∧ v ≤ n) (hp : p &&& 0xff00000000 = 0) (hd : p.setWidth 32 = d) :
    let r := execute (boot seed remoteStart (v.zeroExtend 64) p (n.zeroExtend 64) (d.zeroExtend 64) 0) rp3
    (r.2 && r.1.pc == remoteExit &&
      out r.1 == (n.zeroExtend 64 ||| ((d.zeroExtend 64 : X) <<< 32)) &&
      r.1.regs.read 1 == (0 + (if d == 0 then 1 else 0))) = true := by
  dsimp only
  projectRegs
  simp +ground only
  simp at hp
  have hh32 := narrowMask p 32
  have hh33 := narrowMask p 33
  have hh64 := narrowMask p 64
  simp [hp,-BitVec.setWidth_and] at hh32 hh33 hh64
  simp [hh32,hh33,hh64,BitVec.truncate, inc, widen, sub, sub0, incVal, h, hp, -BitVec.setWidth_and]
  have hn := h.1
  have hv : ¬n < v := by simpa using h.2
  by_cases hz : d = 0 <;> simp [carry,hn,hv,hp,hd,hz,-BitVec.setWidth_and] <;> simp_all
#print axioms remote3S

theorem remote3N (seed : S) (v n d : W) (p : X) (h : n ≠ 0 ∧ v ≤ n) (hp : p &&& 0xff00000000 = 0x100000000) (hd : 0#32 = d) :
    let r := execute (boot seed remoteStart (v.zeroExtend 64) p (n.zeroExtend 64) (d.zeroExtend 64) 0) rp3
    (r.2 && r.1.pc == remoteExit &&
      out r.1 == (n.zeroExtend 64 ||| ((d.zeroExtend 64 : X) <<< 32)) &&
      r.1.regs.read 1 == (0 + (if d == 0 then 1 else 0))) = true := by
  dsimp only
  projectRegs
  simp +ground only
  simp at hp
  have hh32 := narrowMask p 32
  have hh33 := narrowMask p 33
  have hh64 := narrowMask p 64
  simp [hp,-BitVec.setWidth_and] at hh32 hh33 hh64
  simp [hh32,hh33,hh64,BitVec.truncate, inc, widen, sub, sub0, incVal, h, hp, -BitVec.setWidth_and]
  have hn := h.1
  have hv : ¬n < v := by simpa using h.2
  subst d
  simp at hn
  simp [carry, hn, hv, hp, maskHi, -BitVec.setWidth_and]
#print axioms remote3N

def duration (p : X) : W := if p &&& 0xff00000000 = 0 then p.setWidth 32 else 0
def valid (p : X) := p &&& 0xff00000000 = 0 ∨ p &&& 0xff00000000 = 0x100000000

def packed (v : W) (d : X) := v.zeroExtend 64 ||| (d <<< 32)
def flags (notice nilTag : Bool) : X := (if notice then 256 else 0) + (if nilTag then 1 else 0)
def result (init : S) (paths : List (List Step)) (pc lo hi : X) : Prop :=
  ∃ path ∈ paths, let r := execute init path
                  (r.2 && r.1.pc == pc && out r.1 == lo && r.1.regs.read 1 == hi) = true

def localInput (seed : S) (v d : W) (p : X) :=
  boot seed localStart (v.zeroExtend 64) p (d.zeroExtend 64) (seed.regs.read 3) (seed.regs.read 4)
def localVersionBits (v d : W) (p : X) :=
  if duration p = d then v else if v == 0xffffffff then v else v + 1

theorem local_all (seed : S) (v d : W) (p : X) (ok : valid p) :
    result (localInput seed v d p) locals (seed.regs.read 30)
      (packed (localVersionBits v d p) (d.zeroExtend 64)) (flags (duration p != d) (d == 0)) := by
  by_cases eq : duration p = d
  · have hf : (duration p != d) = false := by simp [eq]
    rw [localVersionBits, ite_eq_left eq, hf]
    rcases ok with h | h
    · have he : p.setWidth 32 = d := by rw [← eq, duration, ite_eq_left h]
      exact ⟨lp3, .tail _ (.tail _ (.tail _ (.head _))), local3 seed v d p he h⟩
    · have he : 0#32 = d := by simp at h; rw [← eq]; simp [duration, h]
      exact ⟨lp1, .tail _ (.head _), local1 seed v d p he h⟩
  · have hf : (duration p != d) = true := by simp [eq]
    rw [localVersionBits, ite_eq_right eq, hf]
    rcases ok with h | h
    · have he : p.setWidth 32 ≠ d := by rw [duration, ite_eq_left h] at eq; exact eq
      exact ⟨lp2, .tail _ (.tail _ (.head _)), local2 seed v d p he h⟩
    · have he : 0#32 ≠ d := by simp at h; simpa [duration, h] using eq
      exact ⟨lp0, .head _, local0 seed v d p he h⟩
#print axioms local_all

def remoteInput (seed : S) (v n d : W) (p : X) (e : Bool) :=
  boot seed remoteStart (v.zeroExtend 64) p (n.zeroExtend 64) (d.zeroExtend 64) (if e then 1 else 0)

def versionBits (v n : W) := if n != 0 && decide (v ≤ n) then n else v

theorem remote_all (seed : S) (v n d : W) (p : X) (e : Bool) (ok : valid p) :
    let advance := n ≠ 0 ∧ v ≤ n
    result (remoteInput seed v n d p e) remotes remoteExit
      (packed (versionBits v n) (if e ∨ advance then d.zeroExtend 64 else p))
      (flags (e || (decide advance && duration p != d))
        (if e ∨ advance then d == 0 else p &&& 0xff00000000 == 0x100000000)) := by
  dsimp only
  cases e
  case true =>
    exact ⟨rp0, .head _, remote0 seed v n d p⟩
  case false =>
    by_cases a : n ≠ 0 ∧ v ≤ n
    · have hv : versionBits v n = n := by
        unfold versionBits
        apply ite_eq_left
        simp only [Bool.and_eq_true, bne_iff_ne, decide_eq_true_eq]
        exact a
      simp only [hv, Bool.false_eq_true, false_or, Bool.false_or, ite_eq_left a, decide_eq_true a, Bool.true_and]
      by_cases eq : duration p = d
      · have hf : (duration p != d) = false := by simp [eq]
        rw [hf]
        rcases ok with h | h
        · have hd : p.setWidth 32 = d := by rw [← eq, duration, ite_eq_left h]
          exact ⟨rp3, .tail _ (.tail _ (.tail _ (.head _))), remote3S seed v n d p a h hd⟩
        · have hd : 0#32 = d := by simp at h; rw [← eq]; simp [duration,h]
          exact ⟨rp3, .tail _ (.tail _ (.tail _ (.head _))), remote3N seed v n d p a h hd⟩
      · have hf : (duration p != d) = true := by simp [eq]
        rw [hf]
        rcases ok with h | h
        · have hd : p.setWidth 32 ≠ d := by rw [duration, ite_eq_left h] at eq; exact eq
          exact ⟨rp2, .tail _ (.tail _ (.head _)), remote2S seed v n d p a h hd⟩
        · have hd : 0#32 ≠ d := by simp at h; simpa [duration,h] using eq
          exact ⟨rp2, .tail _ (.tail _ (.head _)), remote2N seed v n d p a h hd⟩
    · have hv : versionBits v n = v := by
        unfold versionBits
        split
        · rename_i h; simp only [Bool.and_eq_true, bne_iff_ne, decide_eq_true_eq] at h; exact False.elim (a h)
        · rfl
      simp only [hv, Bool.false_eq_true, false_or, Bool.false_or, ite_eq_right a, decide_eq_false a, Bool.false_and]
      rcases ok with h | h
      · rw [h]
        exact ⟨rp1, .tail _ (.head _), remote1S seed v n d p a h⟩
      · rw [h]
        exact ⟨rp1, .tail _ (.head _), remote1N seed v n d p a h⟩
#print axioms remote_all

open Transitions in
def args (v n d : W) (p : X) (e : Bool) : Inputs :=
  {version := UInt32.ofBitVec v, incoming := UInt32.ofBitVec n, duration := UInt32.ofBitVec d,
   seconds := if p &&& 0xff00000000 = 0 then some (UInt32.ofBitVec (p.setWidth 32)) else none,
   explicitUpdate := e}

open Transitions in
theorem local_spec (v d : W) (p : X) :
    let i := args v 0 d p false
    (eval i Transitions.localVersion).toBitVec = localVersionBits v d p ∧
    (eval i normalized).map UInt32.toBitVec = (if d = 0 then none else some d) ∧
    eval i changed = (Symbolic.duration p != d) := by
  simp [args, eval, localVersionBits, Transitions.localVersion, changed, normalized, version,
        Transitions.duration, seconds, Symbolic.duration, UInt32.ofBitVec]
  (repeat' split) <;> simp_all <;> grind

open Transitions in
theorem remote_spec (v n d : W) (p : X) (e : Bool) :
    let i := args v n d p e
    let a := n ≠ 0 ∧ v ≤ n
    (eval i remoteVersion).toBitVec = versionBits v n ∧
    eval i remoteSeconds = (if e ∨ a then eval i normalized else i.seconds) ∧
    eval i notice = (e || (decide a && Symbolic.duration p != d)) := by
  simp [args, eval, versionBits, remoteVersion, remoteSeconds, notice, acceptDuration,
        advanceVersion, changed, normalized, version, explicitUpdate, Transitions.duration, seconds,
        incoming, Symbolic.duration, Interleaving.acceptsTimer, UInt32.ofBitVec]
  (repeat' split) <;> simp_all <;> grind
#print axioms local_spec
#print axioms remote_spec

-- Registers held in the remote frame are reloaded by the epilogue. The
-- symbolic core leaves SP, memory, SIMD and the other saved registers intact.
def frame (regs : List (BitVec 5)) (s t : S) : Prop :=
  t.sp = s.sp ∧ t.mem = s.mem ∧ t.vregs = s.vregs ∧ t.status = s.status ∧
    regs.map t.regs.read = regs.map s.regs.read

def nonvolatile : List (BitVec 5) := [19,20,21,22,23,24,25,26,27,28,29]

theorem local_frame (s : S) (path : List Step) (h : path ∈ locals) :
    frame nonvolatile s (execute s path).1 := by
  simp only [locals, List.mem_cons, List.not_mem_nil, or_false] at h
  rcases h with rfl | rfl | rfl | rfl <;> exact ⟨rfl,rfl,rfl,rfl,rfl⟩

theorem remote_frame (s : S) (path : List Step) (h : path ∈ remotes) :
    frame [24,25,26,27,28,29] s (execute s path).1 := by
  simp only [remotes, List.mem_cons, List.not_mem_nil, or_false] at h
  rcases h with rfl | rfl | rfl | rfl <;> exact ⟨rfl,rfl,rfl,rfl,rfl⟩

#print axioms local_frame
#print axioms remote_frame

-- Equality of the checked trace and a direct fold of the upstream evaluator.
def applyOp (s : S) (op : Step) := Arm64.execInstPure op.2 s

theorem follows (s : S) (path : List Step) (ok : (execute s path).2) :
    (execute s path).1 = path.foldl applyOp s := by
  suffices ∀ t : S × Bool,
      (path.foldl (fun pair entry =>
        let next := check pair.1 entry
        (next.1, pair.2 && next.2)) t).2 →
      t.2 ∧ (path.foldl (fun pair entry =>
        let next := check pair.1 entry
        (next.1, pair.2 && next.2)) t).1 = path.foldl applyOp t.1 from
    (this (s,true) ok).2
  clear ok
  induction path with
  | nil => exact fun t h => ⟨h,rfl⟩
  | cons x xs ih =>
    intro t h
    rw [List.foldl_cons] at h
    obtain ⟨valid,done⟩ := ih _ h
    have hp := (Bool.and_eq_true _ _).mp valid
    have eq : t.1.pc = x.1 := beq_iff_eq.mp hp.2
    refine ⟨hp.1, ?_⟩
    rw [List.foldl_cons, done, List.foldl_cons]
    simp only [check, branch_eq, applyOp, ← eq]
    rfl
#print axioms follows

end Symbolic
