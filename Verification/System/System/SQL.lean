import System.Queries

/-! Equality, WHERE, inner and left joins for SendLog.find. The fields
have already been bound to compatible SQLite types. IDs are unique within
the payload and authorization tables. One recipient row per composite key. -/
namespace SereinSystem.SQL

inductive Truth where
  | yes | no | unknown
  deriving DecidableEq

def eqv (a b : Option Nat) : Truth :=
  match a,b with
  | some x, some y => if x = y then .yes else .no
  | _,_ => .unknown

def both : Truth → Truth → Truth
  | .no, _ | _, .no => .no
  | .yes, .yes => .yes
  | _, _ => .unknown

def keep (v : Truth) := decide (v = .yes)

theorem where_eq (a b : Option Nat) :
    keep (eqv a b) ↔ ∃ x, a = some x ∧ b = some x := by
  cases a <;> cases b <;> simp [keep,eqv] <;> grind

theorem where_and (a b : Truth) :
    keep (both a b) ↔ keep a ∧ keep b := by cases a <;> cases b <;> decide

structure Payload where
  id : Nat
  time : Nat
  urgent : Option Bool

structure Target where
  id : Nat
  peer : Nat
  device : Nat

structure Context where
  id : Nat
  group : Nat
  story : Bool

structure Request where
  peer : Nat
  device : Nat
  time : Nat
  cutoff : Nat

def joinOn (p : Payload) (q : Request) (r : Target) :=
  keep (both (eqv p.id r.id) (both (eqv q.peer r.peer) (eqv q.device r.device)))

def candidates (ps : List Payload) (rs : List Target) (q : Request) :=
  ps.filter fun p => keep (eqv p.time q.time) && decide (q.cutoff ≤ p.time) && rs.any (joinOn p q)

theorem inner (ps : List Payload) (rs : List Target) (q : Request) (p : Payload) :
    p ∈ candidates ps rs q ↔ p ∈ ps ∧ p.time = q.time ∧ q.cutoff ≤ p.time ∧
      ∃ r ∈ rs, p.id = r.id ∧ q.peer = r.peer ∧ q.device = r.device := by
  simp [candidates,joinOn,where_and,where_eq,and_assoc] <;> grind

def first : List Payload → Option Payload
  | [] => none
  | p :: ps =>
    match first ps with
    | none => some p
    | some x => if p.id ≤ x.id then some p else some x

theorem ordered (ps : List Payload) :
    match first ps with
    | none => ps = []
    | some x => x ∈ ps ∧ ∀ y ∈ ps, x.id ≤ y.id := by
  induction ps with
  | nil => rfl
  | cons p ps ih =>
    simp only [first]
    cases h : first ps <;> simp [h] at ih ⊢
    · simp [ih]
    · split <;> grind

def project (cs : List Context) (p : Payload) :=
  let c := cs.find? fun c => keep (eqv p.id c.id)
  (p.id, p.urgent.getD true, c.map Context.group, (c.map Context.story).getD false)

def find (ps : List Payload) (rs : List Target) (cs : List Context) (q : Request) :=
  (first (candidates ps rs q)).map (project cs)

theorem legacy (cs : List Context) (p : Payload) (h : ∀ c ∈ cs, p.id ≠ c.id) :
    project cs p = (p.id,p.urgent.getD true,none,false) := by
  have no : cs.find? (fun c => keep (eqv p.id c.id)) = none := by
    apply List.find?_eq_none.mpr
    intro c hc
    simp [where_eq,Ne.symm (h c hc)]
  simp [project,no]

theorem visibility (ps : List Payload) (rs : List Target) (cs : List Context) (q : Request) :
    (find ps rs cs q).isSome ↔ ∃ p ∈ ps, p.time = q.time ∧ q.cutoff ≤ p.time ∧
      ∃ r ∈ rs, p.id = r.id ∧ q.peer = r.peer ∧ q.device = r.device := by
  have e : ∀ p, p ∈ candidates ps rs q ↔ _ := fun p => inner ps rs q p
  simp only [find,Option.isSome_map]
  have h := ordered (candidates ps rs q)
  cases he : first (candidates ps rs q) <;> simp [he] at h ⊢
  · grind
  · grind

-- Scan in descending order to expose reliance on ORDER BY.
def scenario (line : String) : Option String := do
  let some [peer,device,time,cutoff,legacyId] := (line.splitOn " ").mapM String.toNat? | none
  let ps : List Payload := [⟨3,101,some true⟩,⟨2,100,some false⟩,⟨1,100,none⟩]
  let rs := [Target.mk 2 1 1,⟨2,1,2⟩,⟨1,1,1⟩,⟨3,2,1⟩]
  let cs := [Context.mk 1 7 true,⟨2,8,false⟩,⟨3,9,true⟩].filter (·.id != legacyId)
  match find ps rs cs ⟨peer,device,time,cutoff⟩ with
  | none => return "-"
  | some (id,urgent,group,story) =>
    return s!"{id} {urgent.toNat} {group.getD 0} {story.toNat}"

end SereinSystem.SQL
