import System.Decisions
import System.Disclosure

/-! Selected SQLCipher rows after binding the statement parameters. Numeric
identifiers preserve equality. Status 4 is Skipped and 5 is a missing recipient.
The model projects status only, ignoring the wall clock and other JSON fields. -/
namespace SereinSystem.Queries

structure Contact where
  direct : Bool
  peer : Option Nat
  sharing : Option Bool
  hidden : Bool

def matchesPeer (peer : Nat) (c : Contact) := c.direct && c.peer == some peer

def grant (rows : List Contact) (peer : Nat) (owner key blocked : Bool) :=
  (rows.find? (matchesPeer peer)).any fun c =>
    Disclosure.profile owner key (c.sharing.getD false) blocked c.hidden

theorem grant_row (rows : List Contact) (peer : Nat) (o k b : Bool)
    (h : grant rows peer o k b) :
    ∃ c ∈ rows, c.direct ∧ c.peer = some peer ∧ c.sharing = some true ∧
      o ∧ k ∧ ¬b ∧ ¬c.hidden := by
  unfold grant at h
  cases e : rows.find? (matchesPeer peer) with
  | none => simp [e] at h
  | some c =>
    have m := List.find?_some e
    simp [matchesPeer] at m
    simp [e, Disclosure.profile] at h
    refine ⟨c,List.mem_of_find?_eq_some e,m.1,m.2,?_⟩
    cases he : c.sharing <;> simp [he] at h ⊢ <;> grind

structure Message where
  sent : Nat
  kind : Nat
  status : Nat

structure Query where
  sent : Nat
  messages : Bool
  stories : Bool
  rank : Nat

def selected (q : Query) (r : Message) :=
  r.sent == q.sent && ((r.kind == 0 && q.messages) || (r.kind == 1 && q.stories))

def updates (q : Query) (r : Message) :=
  selected q r && r.status != 5 &&
  Decisions.receipt (r.status == 4) (decide (q.rank > r.status))

def write (q : Query) (r : Message) :=
  if updates q r then {r with status := q.rank} else r

def transaction (q : Query) (rows : List Message) (commit : Bool) :=
  (rows.countP (updates q), if commit then rows.map (write q) else rows)

theorem update_iff (q : Query) (r : Message) :
    updates q r ↔ r.sent = q.sent ∧ ((r.kind = 0 ∧ q.messages) ∨ (r.kind = 1 ∧ q.stories)) ∧
      r.status ≠ 5 ∧ r.status ≠ 4 ∧ r.status < q.rank := by
  simp [updates, selected, Decisions.receipt, and_assoc]

theorem duplicate (q : Query) (rows : List Message) :
    transaction q (transaction q rows true).2 true = (0,(transaction q rows true).2) := by
  have stable (r : Message) : updates q (write q r) = false := by
    unfold write
    split <;> simp_all [updates,Decisions.receipt]
  change transaction q (rows.map (write q)) true = (0,rows.map (write q))
  induction rows with
  | nil => rfl
  | cons r rs ih =>
    simp only [transaction, ↓reduceIte, Prod.mk.injEq] at ih
    have id : write q (write q r) = write q r := ite_eq_right (by simp [stable])
    simp [transaction, stable, id, ih.1, ih.2]

theorem rollback (q : Query) (rows : List Message) :
    (transaction q rows false).2 = rows := by rfl

-- Shared corpus order is timestamp, type, status. Count is observed inside
-- the writer. The second column is the count on a duplicate timestamp.
def corpus : List Message := [7,9].flatMap fun t =>
  [0,1,2].flatMap fun k => (List.range 6).map fun s => ⟨t,k,s⟩

def scenario (line : String) : Option String := do
  let fields ← (line.splitOn " ").mapM String.toNat?
  match fields with
  | [0,m,s,rank,commit] =>
    let q : Query := ⟨7,m == 1,s == 1,rank⟩
    let (count, rows) := transaction q corpus (commit == 1)
    let again := (transaction q (transaction q corpus true).2 true).1
    return String.intercalate " " ((count :: again :: rows.map Message.status).map toString)
  | [1,kind,share,hidden,owner,key,blocked] =>
    let c : Contact := ⟨kind != 2, if kind == 3 then none else some (if kind == 4 then 2 else 1),
      if share < 2 then none else some (share == 3), hidden == 1⟩
    let ok := grant (if kind == 0 then [] else [c]) 1 (owner == 1) (key == 1) (blocked == 1)
    return if ok then "1" else "0"
  | _ => none

end SereinSystem.Queries
