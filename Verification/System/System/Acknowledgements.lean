import System.Delivery

namespace SereinSystem.Acknowledgements

-- Service acceptance is independent of the local transaction.
structure Journal where
  accepted : Bool
  logged : Bool
  sent : Bool
  deriving DecidableEq

def attempt (j : Journal) (service reply commit : Bool) : Journal :=
  let persist := service && reply && commit
  ⟨j.accepted || service, j.logged || persist, j.sent || persist⟩

theorem atomic (j : Journal) (s r c : Bool) (consistent : j.logged = j.sent) :
    (attempt j s r c).logged = (attempt j s r c).sent := by simp [attempt,consistent]

theorem uncertain (j : Journal) (r : Bool) :
    attempt j true r false = ⟨true,j.logged,j.sent⟩ := by simp [attempt]

theorem durable (j : Journal) (s r c : Bool) (done : j.sent) :
    (attempt j s r c).sent := by simp [attempt,done]

structure Key where
  owner : Nat
  occurrence : Nat × Nat
  revision : Nat
  peer : Nat
  deriving DecidableEq

def accepts (issued current : Key) :=
  CollectionSyntax.accept (issued.owner == current.owner) (issued.occurrence == current.occurrence)
    (issued.revision == current.revision) (issued.peer == current.peer)

theorem exact_key (a b : Key) : accepts a b ↔ a = b := by
  cases a; cases b
  simp [accepts,CollectionSyntax.accept,and_assoc]

theorem mirror_latest (edited latest original : Bool) :
    CollectionSyntax.mirror edited latest original ↔ latest ∨ (¬edited ∧ original) := by
  simp [CollectionSyntax.mirror]

structure Status where
  rank : Nat := 1
  early : Nat := 0
  deriving DecidableEq

-- Pending = 1, accepted = 2, receipts have ranks 3 through 5.
def update (s : Status) (event : Nat) : Status :=
  if event = 0 then ⟨max s.rank (max 2 s.early), 0⟩
  else if s.rank < 2 then { s with early := max s.early (2 + event) }
  else { s with rank := max s.rank (2 + event) }

theorem monotone (s : Status) (e : Nat) : s.rank ≤ (update s e).rank := by
  unfold update
  repeat' split
  all_goals simp <;> omega

theorem duplicate (s : Status) (e : Nat) : update (update s e) e = update s e := by
  cases s
  unfold update
  repeat' split
  all_goals simp_all only [Status.mk.injEq] <;> grind

theorem receipt_order (s : Status) (e : Nat) (receipt : e > 0) :
    update (update s e) 0 = update (update s 0) e := by
  cases s
  unfold update
  repeat' split
  all_goals simp_all only [Status.mk.injEq] <;> grind

theorem history (s : Status) (events : List Nat) :
    s.rank ≤ (events.foldl update s).rank := by
  induction events generalizing s with
  | nil => exact Nat.le_refl _
  | cons e rest ih => exact Nat.le_trans (monotone s e) (ih _)

def write (state : Key → Status) (issued current : Key) (committed : Bool) :=
  fun k => if committed && accepts issued current && k == current then update (state k) 0 else state k

theorem isolated (state : Key → Status) (i c k : Key) (done : Bool)
    (changed : write state i c done k ≠ state k) : done ∧ i = c ∧ k = i := by
  unfold write at changed
  split at changed
  · rename_i h
    simp [exact_key] at h
    grind
  · contradiction

theorem partial_success (state : Key → Status) (k : Key) (others : List Nat) :
    2 ≤ (others.foldl update (write state k k true k)).rank := by
  apply Nat.le_trans _ (history _ _)
  simp [write,exact_key,update] <;> omega

def migrate (live saved : Option Key) := saved.or live

theorem migration_stable (live next saved : Option Key) (k : Key) (ok : migrate live saved = some k) :
    migrate next (migrate live saved) = some k := by rw [ok]; rfl

structure Snapshot where
  payload : Nat
  peers : List Nat
  deriving DecidableEq

def snapshot (bytes : Nat) (planned : List Nat) (status : Nat → Status) : Snapshot :=
  ⟨bytes, planned.filter fun p => decide (2 ≤ (status p).rank)⟩

theorem audience (bytes : Nat) (planned : List Nat) (s : Nat → Status) (p : Nat) :
    p ∈ (snapshot bytes planned s).peers ↔ p ∈ planned ∧ 2 ≤ (s p).rank := by simp [snapshot]

def sync (owner target : Nat) (held live : Snapshot) := owner == target && held == live

theorem local_only (owner target : Nat) (held live : Snapshot) (ok : sync owner target held live) :
    owner = target ∧ held.payload = live.payload ∧ held.peers = live.peers := by
  simp [sync] at ok
  exact ⟨ok.1,by rw [ok.2],by rw [ok.2]⟩

theorem lifecycle (held now : Delivery.Read) (i c : Key) (state : Key → Status)
    (submitted : Delivery.submit held now) (peer : i.peer ∈ now.plan.peers)
    (binding : i.owner = now.plan.owner ∧ i.occurrence = (now.plan.id,now.occurrence))
    (committed : accepts i c) (events : List Nat) :
    c.owner = held.plan.owner ∧ c.occurrence = (held.plan.id,held.occurrence) ∧
    c.peer ∈ held.plan.peers ∧ c.peer ∈ now.members now.revision ∧
    held.key c.peer = now.key c.peer ∧ ¬now.approval c.peer ∧ ¬now.blocked c.peer ∧
    2 ≤ (events.foldl update (write state i c true c)).rank := by
  obtain ⟨_,owner,id,_,_,_,occ,_,_,all⟩ := Delivery.composed held now submitted
  obtain ⟨planned,member,_,key,approval,blocked⟩ := all _ peer
  have same := (exact_key i c).mp committed
  subst c
  exact ⟨binding.1.trans owner.symm, by rw [binding.2,id,occ], planned,member,key,approval,blocked,
    partial_success state i events⟩

def trace (events : List Nat) : List String := Id.run do
  let mut slots : Array Status := Array.replicate 4 {}
  let mut outputs := #[]
  for e in events do
    let i := e / 4
    slots := slots.modify i fun s => update s (e % 4)
    outputs := outputs.push (String.join ([0,1,2,3,2,3].map fun j => toString (slots[j]?.getD {}).rank))
  return outputs.toList

def scenario (line : String) : Option String := do
  let cmd :: args := line.splitOn " " | none
  match cmd, ← args.mapM String.toNat? with
  | "trace", es => return String.intercalate "," (trace es)
  | "ack", [n] => return toString (CollectionSyntax.accept (n.testBit 0) (n.testBit 1) (n.testBit 2) (n.testBit 3))
  | "mirror", [n] => return toString (CollectionSyntax.mirror (n.testBit 0) (n.testBit 1) (n.testBit 2))
  | _,_ => none

end SereinSystem.Acknowledgements
