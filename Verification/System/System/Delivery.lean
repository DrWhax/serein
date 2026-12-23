import System.SessionChecks
import System.Decisions

namespace SereinSystem.Delivery
open SessionChecks Decisions

-- Pointer tokens represent equality of all fields after incremental MAC limiting.
theorem order (body : Option Nat) (files : List Nat) :
    CollectionSyntax.ordered body files = body.toList ++ files := by cases body <;> rfl

theorem exact_files (body : Option Nat) (files wire : List Nat) :
    CollectionSyntax.matchesWire (CollectionSyntax.ordered body files) wire ↔
    body.toList ++ files = wire := by simp [CollectionSyntax.matchesWire, order]

theorem retry_rule (p c s : Bool) :
    CollectionSyntax.retry p c s ↔ p ∧ c ∧ ¬s := by simp [CollectionSyntax.retry,and_assoc]

-- The current revision can advance. The group state supplying membership
-- must be the state read at submission, not the old upload snapshot.
structure Read where
  plan : Plan
  occurrence : Nat
  revision : Nat
  members : Nat → List Nat
  sent : List Nat
  key : Nat → Nat
  approval : Nat → Bool
  blocked : Nat → Bool
  live : Bool

def permits (held now : Read) (p : Nat) :=
  CollectionSyntax.retry (held.plan.peers.contains p) ((now.members now.revision).contains p) (now.sent.contains p) &&
  submitIdentity (held.key p == now.key p) (now.approval p) (now.blocked p)

def submit (held now : Read) :=
  authorized held.plan now.plan now.live && held.occurrence == now.occurrence &&
  now.plan.peers.all (permits held now)

theorem composed (held now : Read) (ok : submit held now) :
    now.live ∧ held.plan.owner = now.plan.owner ∧ held.plan.id = now.plan.id ∧
    held.plan.chat = now.plan.chat ∧ held.plan.sent = now.plan.sent ∧
    held.plan.group = now.plan.group ∧ held.occurrence = now.occurrence ∧
    held.plan.pointers = now.plan.pointers ∧ now.plan.peers ≠ [] ∧
    ∀ p ∈ now.plan.peers, p ∈ held.plan.peers ∧ p ∈ now.members now.revision ∧ p ∉ now.sent ∧
      held.key p = now.key p ∧ ¬now.approval p ∧ ¬now.blocked p := by
  simp only [submit,Bool.and_eq_true,beq_iff_eq,List.all_eq_true] at ok
  obtain ⟨⟨ha,ho⟩,hp⟩ := ok
  obtain ⟨l,i,a,c,t,g,f,n,_⟩ := destination _ _ _ ha
  refine ⟨l,a,i,c,t,g,ho,f,n,?_⟩
  intro p h
  have k := hp p h
  simp [permits,retry_rule,submission_rule] at k
  exact ⟨k.1.1,k.1.2.1,k.1.2.2,by simpa using k.2⟩

-- Repeated restarts, partial success and membership changes. Only the
-- attempted subset changes. The durable plan is retained across the trace.
def narrow (peers members sent : List Nat) :=
  peers.filter fun p => CollectionSyntax.retry true (members.contains p) (sent.contains p)

def attempts (original sent : List Nat) : List (List Nat × List Nat) → List (List Nat)
  | [] => []
  | (members, receipts) :: rest =>
      narrow original members sent :: attempts original (receipts ++ sent) rest

theorem retries (peers sent : List Nat) (history : List (List Nat × List Nat)) :
    ∀ batch ∈ attempts peers sent history, ∀ p ∈ batch, p ∈ peers ∧ p ∉ sent := by
  induction history generalizing sent with
  | nil => simp [attempts]
  | cons h rest ih =>
    rcases h with ⟨members,receipts⟩
    intro batch hb p hp
    simp only [attempts,List.mem_cons] at hb
    rcases hb with rfl | hb
    · simp [narrow,retry_rule] at hp
      exact ⟨hp.1,hp.2.2⟩
    · have r := ih _ batch hb p hp
      simp at r
      exact ⟨r.1,r.2.2⟩

theorem partial_success :
    attempts [1,2] [] [([1,3],[1]),([1,2,3],[])] = [[1],[2]] := by decide

structure ListGrant where
  id : Nat
  mine : Bool
  exclusions : Bool
  connection : Bool
  listed : Bool
  replies : Bool
  live : Bool

def story (planned : List Nat) (reply : Bool) (lists : List ListGrant) :=
  lists.any fun g => planned.contains g.id && g.live &&
    storyAudience g.mine g.exclusions g.connection g.listed reply g.replies

theorem overlap (planned : List Nat) (reply : Bool) (lists : List ListGrant) :
    story planned reply lists ↔ ∃ g ∈ lists, g.id ∈ planned ∧ g.live ∧
      (reply → g.replies) ∧ (if g.mine ∧ g.exclusions then g.connection ∧ ¬g.listed else g.listed = true) := by
  simp [story,audience_rule,and_assoc]

def commit (old current : Upload) (present root erased source cancelled : Bool) :=
  CollectionSyntax.publish (publish old current present root erased source) present cancelled

theorem publication_live (a b : Upload) (p r e s c : Bool) (ok : commit a b p r e s c) :
    a = b ∧ p ∧ r ∧ ¬e ∧ s ∧ ¬c := by
  simp only [commit,CollectionSyntax.publish,Bool.and_eq_true] at ok
  obtain ⟨h,i,j,k,l⟩ := publication a b p r e s ok.1.2
  exact ⟨h,i,j,k,l,by simpa using ok.1.1⟩

-- Pending removals survive a failed unlink and a process restart. A path
-- referenced by any other copy is skipped, even after its first owner retires.
def sweep (queued referenced removed : Bool) :=
  (queued && !referenced && removed, queued && !referenced && !removed)

theorem retained (q r : Bool) : (sweep q true r).1 = false := by simp [sweep]
theorem recover : sweep true false false = (false,true) ∧
    sweep (sweep true false false).2 false true = (true,false) := by decide

def scenario (line : String) : Option String := do
  let cmd :: args := line.splitOn " " | none
  match cmd, ← args.mapM String.toNat? with
  | "desktop", [isStory,n,status] =>
    let b := fun i => n.testBit i
    let current := if isStory == 1 then !b 5 else b 1
    return toString (CollectionSyntax.retry (b 0) current (status >= 2) &&
      submitIdentity true (b 4) (b 2) && !b 3)
  | "retry", [n] =>
    let b := fun i => n.testBit i
    return toString (CollectionSyntax.retry (b 0) (b 1) (b 2))
  | "publish", [n] =>
    let b := fun i => n.testBit i
    return toString (CollectionSyntax.publish (b 0) (b 1) (b 2))
  | "story", [n] =>
    let b := fun i => n.testBit i
    let grant := fun i => ListGrant.mk i false false false (b i) (b (i+2)) (b (i+4))
    return toString (story [0,1] (b 6) [grant 0,grant 1,⟨2,false,false,false,true,true,true⟩])
  | "files", body :: count :: rest =>
    let long := if body == 0 then none else some body
    return toString (CollectionSyntax.matchesWire (CollectionSyntax.ordered long (rest.take count)) (rest.drop count))
  | _,_ => none
end SereinSystem.Delivery
