import System.Recovery
import System.Disclosure

namespace SereinSystem.Continuity
open Recovery Disclosure

/-- Persistent queue occupancy and work within one import are independent.
Finishing a download frees storage but does not refund import work. -/
structure Usage where
  jobs : Nat
  bytes : Nat
  frames : Nat
  deriving DecidableEq

def bounded (u : Usage) : Bool :=
  u.jobs ≤ 4096 && u.bytes ≤ 2147483648 && u.frames ≤ 67108864

inductive Event where
  | enqueue (bytes : Nat)
  | finish (bytes : Nat)
  | batch (frames : Nat)
  | reopen

def advance (u : Usage) (e : Event) : Usage :=
  let candidate := match e with
    | .enqueue n => { u with jobs := u.jobs + 1, bytes := u.bytes + n }
    | .finish n => { u with jobs := u.jobs - 1, bytes := u.bytes - n }
    | .batch n => { u with frames := u.frames + n }
    | .reopen => u
  if bounded candidate then candidate else u

theorem preserved (u : Usage) (es : List Event) (h : bounded u = true) :
    bounded (es.foldl advance u) = true := by
  induction es generalizing u with
  | nil => exact h
  | cons e es ih =>
    apply ih
    cases e <;> simp only [advance] <;> split <;> assumption

theorem no_refund (u : Usage) (es : List Event) :
    u.frames ≤ (es.foldl advance u).frames := by
  induction es generalizing u with
  | nil => exact Nat.le_refl _
  | cons e es ih =>
    apply Nat.le_trans _ (ih (advance u e))
    cases e <;> simp only [advance] <;> split <;> simp

theorem saturation (u : Usage) (n : Nat) (h : u.jobs ≥ 4096 ∨ u.bytes + n > 2147483648) :
    advance u (.enqueue n) = u := by
  simp [advance, bounded]
  <;> grind

private def flag (n : Nat) := n == 1
private def bit (b : Bool) := if b then "1" else "0"
private def role (r : Nat) : Role :=
  match r with | 1 => .invited | 2 => .member | 3 => .admin | _ => .absent
private def roleId : Role → Nat
  | .absent => 0 | .invited => 1 | .member => 2 | .admin => 3

/-- Numeric columns are independent observations from the production fixtures. -/
def scenario (line : String) : Option String := do
  let name :: cols := line.splitOn " " | none
  let args ← cols.mapM String.toNat?
  match name, args with
  | "restore", [o, k, mac, acc, cancel, commit] =>
    let d : Disk := ⟨1, some 1, [], []⟩
    let r := restore d ⟨o, k, [1,2,3,4,5,6], flag mac, flag acc, flag cancel, flag commit⟩
    return s!"{r.history.length} {bit r.pending.isSome}"
  | "base", [o,k,v] => return bit (current 1 1 7 o k v)
  | "contact", [trustPending,lb,ls,lt,rb,rs,rt] =>
    let c := reconcile (flag trustPending) ⟨flag lb, flag ls, flag lt⟩ ⟨flag rb, flag rs, flag rt⟩
    return bit c.blocked ++ bit c.sharing ++ bit c.trusted
  | "group", [r,v,n,op] =>
    let (next, rev) := applyDelta (role r) v n op
    return s!"{roleId next} {rev}"
  | "token", [live,seconds,recipient] => return bit (token 7 live 0 seconds [1,2] [recipient] [recipient])
  | "profile", [o,k,a,b,h] => return bit (profile (flag o) (flag k) (flag a) (flag b) (flag h))
  | "story", [blocked,deleted,reply,age,active,exclude,listed,connected,replies] =>
    return bit (story (flag blocked) (flag deleted) (flag reply) 0 age
      [⟨flag active, flag exclude, flag listed, flag connected, flag replies⟩])
  | "export", [occupied,owner,cancel,version] =>
    let dest := if flag occupied then some 0 else none
    return bit (publish dest (flag owner) (flag cancel) 1 version == some 1)
  | "queue", [n,b,size] => return bit ((advance ⟨n,b,0⟩ (.enqueue size)).jobs == n + 1)
  | "frames", [n,count] => return bit ((advance ⟨0,0,n⟩ (.batch count)).frames == n + count)
  | _, _ => none

example : (restore ⟨1, some 1, [], []⟩ ⟨1, 1, [1], true, true, false, true⟩).history = [1] := by decide
example : token 7 7 0 7200 [1] [1] [1] = false := by decide
example : (advance ⟨4095,2147483647,0⟩ (.enqueue 1)).jobs = 4096 := by decide

end SereinSystem.Continuity
