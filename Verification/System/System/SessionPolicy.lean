import System.Decisions
import System.Disclosure
import System.Migration

namespace SereinSystem.SessionPolicy

-- Tags are the canonical results observed by the Swift callers.
def action (permitted replay required : Bool) : Nat :=
  if permitted then 0 else if replay || required then 2 else 1

theorem action_rule (p r k : Bool) :
    (action p r k = 0 ↔ p) ∧ (action p r k = 1 ↔ ¬p ∧ ¬r ∧ ¬k) ∧
    (action p r k = 2 ↔ ¬p ∧ (r ∨ k)) := by
  cases p <;> cases r <;> cases k <;> decide

-- This models only the profile gate. Other checks can still refuse submission.
-- The sealed bytes can be refused but not edited at the final read.
def submit (prepared : Nat) (live : Bool) : Nat :=
  if prepared = 0 && !live then 2 else prepared

theorem disclosed (prepared live replay required : Bool) :
    submit (action prepared replay required) live = 0 ↔ prepared ∧ live := by
  cases prepared <;> cases live <;> cases replay <;> cases required <;> decide

theorem no_upgrade (r k : Bool) :
    submit (action false r k) true = action false r k := by simp [submit]

theorem revocation (p r k : Bool) :
    submit (action p r k) false ≠ 0 := by
  cases p <;> cases r <;> cases k <;> decide

theorem retried (r k : Bool) :
    action false r k = if r || k then 2 else 1 := rfl

theorem approved (a b c d e : Bool) :
    (!Decisions.reviewIdentity a b c d e).toNat = 0 ↔ a ∧ b ∧ c ∧ d ∧ e := by
  simp [Decisions.reviewIdentity,and_assoc]

theorem submitted (a b c : Bool) :
    (!Decisions.submitIdentity a b c).toNat = 0 ↔ a ∧ ¬b ∧ ¬c := by
  simp [Decisions.submitIdentity,and_assoc]

-- One retained group job. A legacy job has no recipient binding until
-- migration resolves the current row. Keep existing bindings verbatim.
structure Snapshot where
  schema : Nat
  deleted : Bool
  sharing : Bool
  blocked : Bool
  member : Bool
  job : Nat
  binding : Option Nat
  deriving DecidableEq

def upgrade (s : Snapshot) (c : Migration.Change) : Snapshot :=
  if c.committed && c.version == s.schema + 1 then {s with schema := c.version} else s

def plan (s : Snapshot) (current : Bool) (recipient : Nat) : Snapshot :=
  if current && !s.deleted && s.binding.isNone then {s with binding := some recipient} else s

def eligible (s : Snapshot) (recipient : Nat) :=
  !s.deleted && s.member && s.binding == some recipient

def privacy (s : Snapshot) := Disclosure.profile true true s.sharing s.blocked false

theorem protected_history (s : Snapshot) (changes : List Migration.Change) :
    let t := changes.foldl upgrade s
    t.deleted = s.deleted ∧ t.sharing = s.sharing ∧ t.blocked = s.blocked ∧
    t.member = s.member ∧ t.job = s.job ∧ t.binding = s.binding := by
  induction changes generalizing s with
  | nil => simp
  | cons c cs ih =>
    simp only [List.foldl_cons]
    obtain ⟨d,a,b,m,j,p⟩ := ih (upgrade s c)
    rw [d,a,b,m,j,p]
    unfold upgrade
    split <;> simp

theorem preserved (s : Snapshot) (cs : List Migration.Change) (r : Nat) :
    let t := cs.foldl upgrade s
    privacy t = privacy s ∧ eligible t r = eligible s r := by
  obtain ⟨d,a,b,m,_,p⟩ := protected_history s cs
  simp [privacy,eligible,d,a,b,m,p]

theorem idempotent (s : Snapshot) (owner : Bool) (r next : Nat) :
    plan (plan s owner r) owner next = plan s owner r := by
  cases h : s.binding <;> cases owner <;> cases d : s.deleted <;> simp [plan,h,d]

theorem retired (s : Snapshot) (owner : Bool) (r other : Nat) (h : s.deleted ∨ ¬s.member) :
    eligible (plan s owner r) other = false := by
  unfold plan
  split <;> rcases h with h|h <;> simp [eligible,h]

theorem no_rebind (s : Snapshot) (owner : Bool) (r other : Nat) (h : s.binding = some r)
    (diff : other ≠ r) : eligible (plan s owner other) other = false := by
  simp [eligible,plan,h,Ne.symm diff]

theorem wrong_owner (s : Snapshot) (r : Nat) : plan s false r = s := by simp [plan]

def scenario (line : String) : Option String := do
  let [m,num] := line.splitOn " " | return ← none
  let n ← num.toNat?
  let b := n.testBit
  match m with
  | "caller" =>
    let review := (!Decisions.reviewIdentity (b 0) (b 1) (b 2) (b 3) (b 4)).toNat
    let send := (!Decisions.submitIdentity (b 0) (b 1) (b 2)).toNat
    return s!"{review} {send} {action (b 0) (b 1) (b 2)}"
  | "profile" =>
    let held := action (b 0) (b 3) (b 4)
    let live := if b 5 then b 0 else b 1
    return s!"{held} {submit held live} {action (b 2) (b 3) (b 4)}"
  | "migration" =>
    let start := n / 16 + 1
    let old : Snapshot := ⟨start,b 0,b 1,b 2,b 3,n,none⟩
    let versions := (List.range' (start+1) (8-start)).map fun v => Migration.Change.mk v true none
    let upgraded := versions.foldl upgrade old
    let live := plan upgraded true 1
    return s!"{live.schema} {live.deleted} {privacy live} {live.member} {live.binding.isSome} {eligible live 1}"
  | _ => none
end SereinSystem.SessionPolicy
