import System.CollectionSyntax

namespace SereinSystem.LinkedSync
open CollectionSyntax

theorem route (update existsRow : Bool) :
    transcript update existsRow ↔ update = existsRow := by simp [transcript]

theorem can_show (a b c : Bool) :
    visible a b c ↔ ¬a ∧ ¬b ∧ ¬c := by simp [visible,and_assoc]

-- One peer's projection. Zero is absent, two is Sent. Read, Viewed
-- and Skipped have higher ranks. Sealed delivery evidence is cumulative.
structure Peer where
  rank : Nat := 0
  sealed : Bool := false
  deriving DecidableEq

def join (a b : Peer) : Peer := ⟨max a.rank b.rank, a.sealed || b.sealed⟩

theorem progressive (a b : Peer) :
    a.rank ≤ (join a b).rank ∧ (a.sealed → (join a b).sealed) := by
  simp [join]; grind

theorem repeat_update (a b : Peer) : join (join a b) b = join a b := by
  simp [join,Nat.max_assoc]

theorem commute (a b c : Peer) : join (join a b) c = join (join a c) b := by
  simp [join,Nat.max_assoc,Bool.or_assoc,Nat.max_comm b.rank c.rank,Bool.or_comm b.sealed c.sealed]

theorem permutation (a : Peer) {xs ys : List Peer} (order : xs.Perm ys) :
    xs.foldl join a = ys.foldl join a := by
  induction order generalizing a with
  | nil => rfl
  | cons _ _ ih => exact ih _
  | swap x y _ => simp only [List.foldl_cons,commute a x y]
  | trans _ _ ih jh => exact (ih a).trans (jh a)

-- All devices have received the same original. No order condition on
-- subsequent recipient updates and receipts, for any particular peer.
theorem three_replicas (initial : Peer) (a b c : List Peer) (ab : a.Perm b) (bc : b.Perm c) :
    a.foldl join initial = b.foldl join initial ∧ b.foldl join initial = c.foldl join initial :=
  ⟨permutation initial ab,permutation initial bc⟩

structure Row where
  body : Nat := 1
  revisions : List Nat := []
  a : Peer := ⟨2,false⟩
  b : Peer := {}
  deleted : Bool := false
  erased : Bool := false
  expired : Bool := false
  deriving DecidableEq

def live (r : Row) := visible r.erased r.deleted r.expired

def edit (r : Row) (id : Nat) :=
  if live r && !r.revisions.contains id then
    {r with body := id, revisions := id :: r.revisions}
  else r

def mark (r : Row) (first : Bool) (info : Peer) :=
  if first then {r with a := join r.a info} else {r with b := join r.b info}

theorem metadata_only (r : Row) (first : Bool) (info : Peer) :
    (mark r first info).body = r.body ∧ (mark r first info).revisions = r.revisions ∧
    live (mark r first info) = live r := by cases first <;> exact ⟨rfl,rfl,rfl⟩

theorem duplicate_edit (r : Row) (i : Nat) : edit (edit r i) i = edit r i := by
  unfold edit
  split <;> simp_all [live]

structure Replica where
  row : Option Row := none
  pending : List Nat := []
  deriving DecidableEq

inductive Event where
  | original (viewOnce expired : Bool)
  | update (first : Bool)
  | read
  | revision (id : Nat)
  | remove
  | expire
  | reopen

def step (s : Replica) : Event → Replica
  | .original once late =>
    if transcript false s.row.isSome && !late then
      let newRow : Row := { erased := once, body := if once then 0 else 1 }
      ⟨some (s.pending.foldl edit newRow),[]⟩
    else s
  | .update first =>
    if transcript true s.row.isSome then
      {s with row := s.row.map fun r => mark r first ⟨2,true⟩}
    else s
  | .read => {s with row := s.row.map fun r => mark r true ⟨4,false⟩}
  | .revision i =>
    match s.row with
    | none => {s with pending := s.pending ++ [i]}
    | some r => {s with row := some (edit r i)}
  | .remove => {s with row := s.row.map fun r => {r with deleted := true, body := 0, revisions := []}}
  | .expire => {s with row := s.row.map fun r => {r with expired := true, body := 0, revisions := []}}
  | .reopen => s

theorem missing_update (p : List Nat) (a : Bool) :
    step ⟨none,p⟩ (.update a) = ⟨none,p⟩ := rfl

theorem duplicate_original (r : Row) (p : List Nat) (v t : Bool) :
    step ⟨some r,p⟩ (.original v t) = ⟨some r,p⟩ := rfl

theorem expired_replay (s : Replica) (v : Bool) : step s (.original v true) = s := by
  simp [step]

theorem pending_order (p : List Nat) :
    step ⟨none,p⟩ (.original false false) = ⟨some (p.foldl edit {}),[]⟩ := rfl

theorem competing :
    (([2,3].foldl edit ({} : Row)).body = 3) ∧
    (([3,2].foldl edit ({} : Row)).body = 2) := by decide

def Closed (s : Replica) := ∃ r, s.row = some r ∧ live r = false ∧ r.body = 0 ∧ r.revisions = []

theorem closed_step (s : Replica) (e : Event) (h : Closed s) : Closed (step s e) := by
  obtain ⟨r,hr,hl,hb,hh⟩ := h
  cases e with
  | original v t => simp [Closed,step,hr,transcript,hl,hb,hh]
  | update first => cases first <;> simp [Closed,step,hr,transcript,mark,live,visible,hb,hh] at * <;> assumption
  | read => simp [Closed,step,hr,mark,live,visible,hb,hh] at * <;> assumption
  | revision i => simp [Closed,step,hr,edit,hl,hb,hh]
  | remove | expire => simp [Closed,step,hr,live,visible]
  | reopen => exact ⟨r,hr,hl,hb,hh⟩

theorem retained (s : Replica) (events : List Event) (h : Closed s) :
    Closed (events.foldl step s) := by
  induction events generalizing s with
  | nil => exact h
  | cons e rest ih => exact ih _ (closed_step _ _ h)

theorem view_once (p : List Nat) : Closed (step ⟨none,p⟩ (.original true false)) := by
  let r : Row := { erased := true, body := 0 }
  have unchanged : p.foldl edit r = r := by
    induction p with
    | nil => rfl
    | cons i rest ih => exact ih
  exact ⟨r,congrArg some unchanged,rfl,rfl,rfl⟩

theorem deletion (r : Row) : Closed (step ⟨some r,[]⟩ .remove) :=
  ⟨{r with deleted := true, body := 0, revisions := []},rfl,by simp [live,visible],rfl,rfl⟩

theorem expiration (r : Row) : Closed (step ⟨some r,[]⟩ .expire) :=
  ⟨{r with expired := true, body := 0, revisions := []},rfl,by simp [live,visible],rfl,rfl⟩

def decode : Nat → Event
  | 0 | 4 => .original false false
  | 1 => .update false
  | 2 => .update true
  | 3 => .read
  | 5 => .revision 2
  | 6 => .revision 3
  | _ => .reopen

def project (s : Replica) : String :=
  match s.row with
  | none => "000000"
  | some r => String.join ([r.body,r.a.rank,r.b.rank,r.a.sealed.toNat,r.b.sealed.toNat,
      if r.revisions.isEmpty then 0 else r.revisions.length+1].map toString)

def trace (events : List Nat) : String := Id.run do
  let mut s : Replica := {}
  let mut values := #[]
  for e in events do
    s := step s (decode e)
    values := values.push (project s)
  return String.intercalate "," values.toList

def scenario (line : String) : Option String := do
  let cmd :: args := line.splitOn " " | none
  match cmd, ← args.mapM String.toNat? with
  | "trace", es => return trace es
  | "route", [n] => return toString (transcript (n.testBit 0) (n.testBit 1))
  | "visible", [n] => return toString (visible (n.testBit 0) (n.testBit 1) (n.testBit 2))
  | _,_ => none
end SereinSystem.LinkedSync
