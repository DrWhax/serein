import System.HandoffSyntax
import System.Acknowledgements
import System.LinkedSync

namespace SereinSystem.Handoffs
open HandoffSyntax

-- A group publication follows a successful local write and reread. The
-- revision is the value seen at that read, including any intervening update.
structure Publication where
  remote : Option Nat
  linked : Option Nat
  deriving DecidableEq

def publish (committed : Option Nat) (syncOnly remoteOK : Bool) : Publication :=
  match committed with
  | none => ⟨none,none⟩
  | some v => if groupRemote syncOnly then ⟨some v,if remoteOK then some v else none⟩
              else ⟨none,some v⟩

theorem rollback (s ok : Bool) : publish none s ok = ⟨none,none⟩ := rfl

theorem same_revision (r : Option Nat) (s ok : Bool) (a b : Nat)
    (sent : (publish r s ok).remote = some a) (copied : (publish r s ok).linked = some b) :
    r = some a ∧ a = b ∧ ok := by
  cases r <;> cases s <;> cases ok <;> simp_all [publish,groupRemote]

theorem order (v : Nat) : publish (some v) false false = ⟨some v,none⟩ := rfl

theorem local_only (v : Nat) (ok : Bool) : publish (some v) true ok = ⟨none,some v⟩ := rfl

theorem recipient (c p i n q o : Bool) :
    groupRecipient c p i n q o ↔ (c ∨ p ∨ (i ∧ ¬n) ∨ q) ∧ ¬o := by
  simp [groupRecipient,or_assoc]

theorem size (n : Nat) : groupEmbed n ↔ n ≤ 2048 := by simp [groupEmbed]

theorem disclosure (sharing key : Bool) (targets members invited : List Nat)
    (sent : groupProfile sharing key targets members invited)
    (p : Nat) (target : p ∈ targets) :
    sharing ∧ key ∧ (p ∈ members ∨ p ∈ invited) := by
  simp [groupProfile] at sent
  exact ⟨sent.1.1,sent.1.2,sent.2 p target⟩

theorem removed (s k : Bool) (targets members invited : List Nat)
    (p : Nat) (target : p ∈ targets) (gone : p ∉ members) (noInvite : p ∉ invited) :
    groupProfile s k targets members invited = false := by
  cases h : groupProfile s k targets members invited with
  | false => rfl
  | true => exact False.elim ((disclosure s k targets members invited h p target).2.2.elim gone noInvite)

theorem concurrent_description (stored live : Nat) :
    reconcile true true stored live stored = some live := by simp [reconcile]

theorem stale_state (k s : Bool) (old live server : Nat) (h : ¬k ∨ ¬s) :
    reconcile k s old live server = none := by
  rcases h with h|h <;> simp [reconcile,h]

theorem competing_description (old live server : Nat) (l : live ≠ old) (r : server ≠ old) :
    reconcile true true old live server = none := by simp [reconcile,l,r]

def commitNotice (keys stable : Bool) (old live server revision : Nat) (syncOnly sent : Bool) :=
  publish ((reconcile keys stable old live server).map (fun _ => revision)) syncOnly sent

theorem publication_requires_commit (k s : Bool) (old live server rev : Nat) (localCopy sent : Bool)
    (visible : commitNotice k s old live server rev localCopy sent ≠ ⟨none,none⟩) :
    k ∧ s ∧ (server = old ∨ live = old) := by
  have h : reconcile k s old live server ≠ none := by
    intro e
    exact visible (by simp [commitNotice,e,rollback])
  simp [reconcile,and_assoc] at h
  grind

theorem queued (s e a f r : Bool) :
    queuedRoute s e a f r ↔ s ∧ ¬e ∧ a ∧ f = r := by simp [queuedRoute,and_assoc]

theorem destination (o d i : Bool) : syncRoute o d i ↔ o ∧ d ∧ i := by
  simp [syncRoute,and_assoc]

-- Count external acceptances separately from the durable transaction.
structure RecoveryState where
  journal : Acknowledgements.Journal
  count : Nat
  deriving DecidableEq

def initial : RecoveryState := ⟨⟨false,false,false⟩,0⟩
def eligible (s : RecoveryState) (current : Bool) :=
  queuedRoute true false (CollectionSyntax.retry true current s.journal.sent) false false

def submit (s : RecoveryState) (current service reply commit : Bool) : RecoveryState :=
  if eligible s current then
    ⟨Acknowledgements.attempt s.journal service reply commit,s.count + service.toNat⟩
  else s

theorem no_retry (s : RecoveryState) (c a b d : Bool) (done : s.journal.sent ∨ ¬c) :
    submit s c a b d = s := by
  rcases done with h|h <;> simp [submit,eligible,queuedRoute,CollectionSyntax.retry,h]

theorem consistent (s : RecoveryState) (c a b d : Bool)
    (inv : s.journal.logged = s.journal.sent) :
    (submit s c a b d).journal.logged = (submit s c a b d).journal.sent := by
  unfold submit
  split
  · exact Acknowledgements.atomic _ _ _ _ inv
  · exact inv

theorem retry_after_loss (reply commit : Bool) (lost : ¬reply ∨ ¬commit) :
    submit (submit initial true true reply commit) true true true true =
      ⟨⟨true,true,true⟩,2⟩ := by
  cases reply <;> cases commit <;> first | rfl | simp at lost

theorem no_third (a b c d : Bool) :
    let s := submit (submit initial true true a b) true true true true
    submit s true c d true = s := by
  cases a <;> cases b <;> rfl

-- The Swift subtraction is interpreted in Int on its representable domain.
theorem deadline (start seconds now : Int) :
    expired start seconds now ↔ 0 < seconds ∧ start + seconds * 1000 ≤ now := by
  simp [expired]; omega

theorem subtraction_fits (seconds now : Int) (s : 0 ≤ seconds) (u : seconds ≤ 4294967295)
    (n : 0 ≤ now) (l : now ≤ 9223372036854775807) :
    -9223372036854775808 ≤ now - seconds * 1000 ∧ now - seconds * 1000 ≤ 9223372036854775807 := by
  omega

open LinkedSync in
theorem replay_delete (r : Row) (earlier later : List LinkedSync.Event) :
    Closed (later.foldl LinkedSync.step (LinkedSync.step ((earlier.foldl LinkedSync.step ⟨some r,[]⟩)) .remove)) := by
  have populated (xs : List LinkedSync.Event) (x : Row) :
      ∃ y, xs.foldl LinkedSync.step ⟨some x,[]⟩ = ⟨some y,[]⟩ := by
    induction xs generalizing x with
    | nil => exact ⟨x,rfl⟩
    | cons e es ih =>
      rw [List.foldl_cons]
      cases e <;> exact ih _
  obtain ⟨y,hy⟩ := populated earlier r
  rw [hy]
  exact retained _ _ (deletion y)

-- Restoring a pre-deletion snapshot requires the deletion to arrive again.
-- A retained marker, in contrast, survives arbitrary delayed events.
open LinkedSync in
theorem restored (r : Row) (a b c d e : List LinkedSync.Event) :
    Closed (b.foldl LinkedSync.step (LinkedSync.step (a.foldl LinkedSync.step ⟨some r,[]⟩) .remove)) ∧
    Closed (d.foldl LinkedSync.step (LinkedSync.step (c.foldl LinkedSync.step ⟨some r,[]⟩) .remove)) ∧
    Closed (e.foldl LinkedSync.step (LinkedSync.step ⟨some r,[]⟩ .remove)) :=
  ⟨replay_delete r a b,replay_delete r c d,retained _ _ (deletion r)⟩

def replicaTrace (checkpoint : Nat) (events : List Nat) := Id.run do
  let mut s : LinkedSync.Replica := ⟨some {},[]⟩
  if checkpoint == 1 then s := LinkedSync.step s (.revision 2)
  if checkpoint == 2 then s := LinkedSync.step s .remove
  let mut out := #[]
  for n in events do
    s := LinkedSync.step s (if n == 8 then .remove else LinkedSync.decode n)
    if let some r := s.row then
      out := out.push s!"{r.body}:{r.revisions.length}:{r.deleted}"
  return String.intercalate "," out.toList

def scenario (line : String) : Option String := do
  let mode :: rest := line.splitOn " " | none
  match mode, ← rest.mapM String.toNat? with
  | "merge", [n] =>
    let b := n.testBit
    let live := if b 0 then 1 else 0
    let server := if b 1 then 2 else 0
    let next := reconcile (!(b 2)) (!(b 3)) 0 live server
    return s!"{next.isSome} {next.getD live}"
  | "restore", cut :: es => return replicaTrace cut es
  | "retry", [n] =>
    let b := n.testBit
    let first := submit initial true (b 0) (b 1) (b 2)
    let next := submit first (b 3) (b 4) (b 5) (b 6)
    let final := submit next (b 3) true true true
    let describe := fun (s : RecoveryState) =>
      s!"{s.count}:{s.journal.sent}:{s.journal.logged}:{eligible s (b 3)}"
    return String.intercalate "," ([first,next,final].map describe)
  | "group", [rev,ok,sync,success] =>
    let out := publish (if ok == 1 then some rev else none) (sync == 1) (success == 1)
    return s!"{(out.remote.map toString).getD "-"} {(out.linked.map toString).getD "-"}"
  | "audience", [n,size] =>
    let b := n.testBit
    let target := groupRecipient (b 0) (b 1) (b 2) (b 3) (b 4) (b 5)
    let list := fun (x : Bool) => if x then [1] else []
    let allowed := groupProfile (b 6) (b 7) (list target) (list (b 0)) (list (b 2))
    return s!"{target} {groupEmbed size} {allowed}"
  | "expire", [start,seconds,now] => return toString (expired start seconds now)
  | _,_ => none

end SereinSystem.Handoffs
