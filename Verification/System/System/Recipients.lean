import System.Authority
import System.Membership
import Identity.Retained
import Send.Fanout

/-! Endpoints, keys, records and ciphertext are opaque equality tokens.
The store used at submission may have changed since review and preparation. -/
namespace SereinSystem.Recipients
open Decisions

def agrees (disk : Queue.Lifecycle.Store) (key : Nat) (s : Identity.S) (x : Identity.Snap) :=
  reviewIdentity (disk.credentials && disk.owner == s.aci) (key == s.ourKey)
    (x.aci == s.aci) (x.ourKey == s.ourKey) ((s.rows x.peer).any (·.key == x.key))

theorem review_iff (disk : Queue.Lifecycle.Store) (key : Nat) (s : Identity.S)
    (a : Identity.Retained.Action) :
    a.reviews.all (agrees disk key s) ↔ (Identity.Retained.commit disk key s a).last = .ok := by
  rw [Identity.Retained.outcome_iff]
  simp [Identity.Retained.Authorized,agrees,reviewIdentity,and_assoc,Option.any_eq_true]

-- A retained action is associated with one dialog and one live Messenger.
structure Sheet where
  dialog : Nat
  owner : Nat
  displayed : Identity.Snap

def confirm (v : Sheet) (dialog owner : Nat) (disk : Queue.Lifecycle.Store)
    (key : Nat) (s : Identity.S) (b : Bool) :=
  if dialog == v.dialog && owner == v.owner then
    some (Identity.Retained.commit disk key s (.toggle v.displayed b))
  else none

theorem displayed_key (v : Sheet) (dialog owner : Nat) (disk : Queue.Lifecycle.Store)
    (key : Nat) (s result : Identity.S) (b : Bool)
    (matched : confirm v dialog owner disk key s b = some result) (ok : result.last = .ok) :
    dialog = v.dialog ∧ owner = v.owner ∧
    ∃ r, s.rows v.displayed.peer = some r ∧ r.key = v.displayed.key ∧
      result.jobs = if r.verified == (if b then Identity.VS.verified else .dflt) then s.jobs
                    else s.jobs ++ [⟨v.displayed.peer,v.displayed.key,b⟩] := by
  simp [confirm] at matched
  obtain ⟨⟨hd,ho⟩,rfl⟩ := matched
  exact ⟨hd,ho,Identity.Retained.toggle_sync _ _ _ _ _ ok⟩

-- A common revision gates one atomic group delta. Each ACI sees its own
-- actions and the same group-wide termination and announcements settings.
structure Roster where
  revision : Nat
  people : Nat → Membership.State

inductive Change where
  | delta (version : Nat) (masks : Nat → Nat)
  | replace (version : Nat) (members : Nat → Membership.State)

def change (s : Roster) : Change → Roster
  | .delta v masks =>
    if v = s.revision + 1 then
      ⟨v,fun p => { Membership.actions (s.people p) (masks p) with rev := v }⟩
    else s
  | .replace v people =>
    if v < s.revision then s else ⟨v, fun p => {people p with rev := v}⟩

def projected (p : Nat) : Change → Membership.Update
  | .delta v masks => .delta v (masks p)
  | .replace v people => .snapshot {people p with rev := v}

theorem per_member (s : Roster) (e : Change) (p : Nat)
    (h : (s.people p).rev = s.revision) :
    ((change s e).people p).rev = (change s e).revision ∧
    (change s e).people p = Membership.advance (s.people p) (projected p e) := by
  cases e <;> simp [projected,change,Membership.advance,Membership.step,h] <;>
    (repeat' split) <;> simp_all <;> omega

theorem histories (s : Roster) (es : List Change) (p : Nat)
    (h : (s.people p).rev = s.revision) :
    (es.foldl change s).people p = (es.map (projected p)).foldl Membership.advance (s.people p) := by
  induction es generalizing s with
  | nil => rfl
  | cons e es ih =>
    obtain ⟨ok,eq⟩ := per_member s e p h
    rw [List.foldl_cons,ih _ ok,eq]; rfl

theorem competing (s : Roster) (a b : Nat → Nat) (v : Nat) (fresh : v = s.revision+1) :
    change (change s (.delta v a)) (.delta v b) = change s (.delta v a) ∧
    change s (.delta (v+1) b) = s := by
  subst v; simp [change]

theorem simultaneous (s : Roster) (masks : Nat → Nat) (p q : Nat)
    (removed : masks p = 4) (added : masks q = 2) (absent : (s.people q).role = 0) :
    let t := change s (.delta (s.revision+1) masks)
    (t.people p).role = 0 ∧ (t.people q).role = 1 := by
  simp +ground [change,Membership.actions,Membership.role,removed,added,absent]

def belongs (g : Roster) (who : Nat) :=
  (g.people who).role != 0 && !(g.people who).terminated

structure Gate where
  roster : Roster
  epoch : Option Nat
  reset : Bool
  holders : List Nat
  key : Nat → Option Nat
  pending : Nat → Bool
  blocked : Nat → Bool

def permits (g : Gate) (a : Authority.Attempt) :=
  senderGeneration g.epoch.isSome (g.epoch == some a.generation) g.reset &&
  g.holders.all (belongs g.roster) &&
  a.targets.all (fun d => belongs g.roster d.account &&
    submitIdentity (g.key d.account == some d.identity) (g.pending d.account) (g.blocked d.account))

theorem final_gate (g : Gate) (a : Authority.Attempt) (ok : permits g a) :
    g.epoch = some a.generation ∧ ¬g.reset ∧
    (∀ p ∈ g.holders, belongs g.roster p) ∧
    ∀ d ∈ a.targets, belongs g.roster d.account ∧ g.key d.account = some d.identity ∧
      ¬g.pending d.account ∧ ¬g.blocked d.account := by
  simp [permits,senderGeneration,submitIdentity,and_assoc] at ok
  grind

theorem changed_rejected (g : Gate) (a : Authority.Attempt)
    (bad : g.epoch ≠ some a.generation ∨ g.reset ∨
      (∃ p ∈ g.holders, ¬belongs g.roster p) ∨
      (∃ d ∈ a.targets, g.key d.account ≠ some d.identity)) :
    permits g a = false := by
  cases yes : permits g a with
  | false => rfl
  | true => have := final_gate g a yes; grind

-- Relate the generated epoch check to the pre-existing fanout proof.
theorem key_gate (g : Group.S) (epoch : Nat) :
    (senderGeneration true (g.epoch == epoch) g.stale &&
       g.distributed.all (fun d => g.members.contains d.1)) = Send.Fanout.keyOK g epoch := by
  have eq : (g.epoch == epoch) = (epoch == g.epoch) := by
    apply Bool.eq_iff_iff.mpr
    rw [beq_iff_eq,beq_iff_eq]; exact eq_comm
  simp [senderGeneration,Send.Fanout.keyOK,eq]

theorem reviewed_submission (disk : Queue.Lifecycle.Store) (key : Nat)
    (s : Identity.S) (xs : List Identity.Snap) (g : Gate) (a : Authority.Attempt)
    (action : (Identity.Retained.commit disk key s (.approveBatch xs)).last = .ok)
    (captured : ∀ d ∈ a.targets, ∃ x ∈ xs, x.peer = d.account ∧ x.key = d.identity)
    (ok : permits g a) :
    g.epoch = some a.generation ∧
    ∀ d ∈ a.targets, (∃ r, s.rows d.account = some r ∧ r.key = d.identity) ∧
      g.key d.account = some d.identity ∧ belongs g.roster d.account ∧
      ¬g.pending d.account ∧ ¬g.blocked d.account := by
  have auth := (Identity.Retained.outcome_iff ..).mp action
  obtain ⟨epoch,_,_,all⟩ := final_gate g a ok
  refine ⟨epoch,?_⟩
  intro d hd
  obtain ⟨x,hx,peer,identity⟩ := captured d hd
  obtain ⟨_,_,_,_,_,r,hr,hk⟩ := auth x hx
  obtain ⟨member,live,approved,unblocked⟩ := all d hd
  exact ⟨⟨r,peer ▸ hr,hk.trans identity⟩,live,member,approved,unblocked⟩

-- For a batch covering every target, derive the capture premise from the
-- same peer/key projection used to build the opaque producer's arguments.
theorem reviewed_wire (disk : Queue.Lifecycle.Store) (localKey : Nat) (s : Identity.S)
    (produce : Nat → Nat → Nat → Nat → Nat) (payload generation : Nat) (rows : List Nat)
    (targets : List (Nat × Nat)) (key : Nat → Nat) (g : Gate)
    (approved : (Identity.Retained.commit disk localKey s (.approveBatch
      (targets.map fun t => ⟨s.aci,s.ourKey,t.1,key t.1⟩))).last = .ok)
    (ok : permits g (Authority.prepare produce payload generation rows targets key)) :
    g.epoch = some generation ∧
    ∀ d ∈ (Authority.prepare produce payload generation rows targets key).targets,
      (∃ r, s.rows d.account = some r ∧ r.key = d.identity) ∧
      g.key d.account = some d.identity ∧ d.bytes = produce payload d.account d.device d.identity := by
  have captured : ∀ d ∈ (Authority.prepare produce payload generation rows targets key).targets,
      ∃ x ∈ targets.map (fun t => Identity.Snap.mk s.aci s.ourKey t.1 (key t.1)),
        x.peer = d.account ∧ x.key = d.identity := by
    intro d hd
    simp only [Authority.prepare,List.mem_map] at hd
    obtain ⟨⟨p,i⟩,ht,rfl⟩ := hd
    exact ⟨_,List.mem_map.mpr ⟨(p,i),ht,rfl⟩,rfl,rfl⟩
  obtain ⟨epoch,all⟩ := reviewed_submission _ _ _ _ _ _ approved captured ok
  refine ⟨epoch,?_⟩
  intro d hd
  obtain ⟨stored,live,_⟩ := all d hd
  refine ⟨stored,live,?_⟩
  simp only [Authority.prepare,List.mem_map] at hd
  obtain ⟨⟨p,i⟩,_,rfl⟩ := hd
  rfl

structure Audience where
  message : Nat
  list : Nat
  mine : Bool
  exclusions : Bool
  connection : Bool
  listed : Bool
  allowsReplies : Bool
  deleted : Bool
  erased : Bool
  deadline : Nat

def covers (now : Nat) (reply : Bool) (plan : List (Nat × Nat)) (a : Audience) :=
  plan.contains (a.message,a.list) && !a.deleted && !a.erased && decide (now < a.deadline) &&
  storyAudience a.mine a.exclusions a.connection a.listed reply a.allowsReplies

def share (now : Nat) (reply : Bool) (plan : List (Nat × Nat)) (rows : List Audience)
    (active retry listedAtTime : Bool) :=
  active && (!retry || listedAtTime) && rows.any (covers now reply plan)

theorem witness (now : Nat) (reply : Bool) (plan : List (Nat × Nat)) (rows : List Audience)
    (active retry listedAtTime : Bool) (ok : share now reply plan rows active retry listedAtTime) :
    active ∧ (retry → listedAtTime) ∧ ∃ a ∈ rows,
      (a.message,a.list) ∈ plan ∧ ¬a.deleted ∧ ¬a.erased ∧ now < a.deadline ∧
      (reply → a.allowsReplies) ∧
      (if a.mine ∧ a.exclusions then a.connection ∧ ¬a.listed else a.listed = true) := by
  simp only [share,covers,Bool.and_eq_true,Bool.or_eq_true,Bool.not_eq_true',List.any_eq_true,
             List.contains_iff_mem,decide_eq_true_eq,audience_rule,and_assoc] at ok
  grind

structure Base where
  owner : Nat
  version : Option Nat
  key : Nat
  deriving DecidableEq

structure Store where
  base : Base
  value : Nat
  dirty : Bool
  deriving DecidableEq

def current (held live : Base) :=
  manifestBase (held.owner == live.owner) (held.version == live.version) (held.key == live.key)

def ack (held : Base) (sent : Nat) (s : Store) : Store :=
  if current held s.base then
    {s with base.version := some (held.version.getD 0 + 1), dirty := s.value != sent}
  else s

theorem current_iff (a b : Base) : current a b ↔ a = b := by
  cases a; cases b
  simp [current,manifestBase,and_assoc]

theorem delayed (s : Store) (held : Base) (value : Nat) (stale : held ≠ s.base) :
    ack held value s = s := by simp [ack,current_iff,stale]

theorem overlapping (s : Store) (a b : Nat) :
    ack s.base b (ack s.base a s) = ack s.base a s ∧
    (ack s.base a s).value = s.value ∧ ((ack s.base a s).dirty ↔ s.value ≠ a) := by
  have diff : s.base.version ≠ some (s.base.version.getD 0 + 1) := by
    cases s.base.version <;> simp
  simp [ack,current_iff,show s.base ≠ {s.base with version := some (s.base.version.getD 0+1)} by
    intro e; exact diff (congrArg Base.version e)]
-- Re-evaluating either original story plan can still authorize delivery.
-- A replay also requires the independent positive list lookup at that time.
theorem late_story (now later : Nat) (reply : Bool) (plan : List (Nat × Nat)) (rows : List Audience)
    (active retry listed : Bool) (h : now ≤ later)
    (expired : ∀ a ∈ rows, a.deadline ≤ now) :
    share later reply plan rows active retry listed = false := by
  cases ok : share later reply plan rows active retry listed with
  | false => rfl
  | true =>
    obtain ⟨_,_,a,hmem,_,_,_,fresh,_⟩ := witness _ _ _ _ _ _ _ ok
    have := expired a hmem
    omega

theorem retry_list (now : Nat) (reply : Bool) (plan : List (Nat × Nat)) (rows : List Audience)
    (active : Bool) : share now reply plan rows active true false = false := by simp [share]

theorem untouched (s : Roster) (masks : Nat → Nat) (p : Nat) (absent : masks p = 0) :
    ((change s (.delta (s.revision+1) masks)).people p).role = (s.people p).role := by
  simp +ground [change,Membership.actions,absent]

def flags (n p : Nat) :=
  let m := n / (256^p) % 256
  (m % 128) + (m / 128)*16384 + (if n.testBit 24 then 8192 else 0) +
    (if n.testBit 25 then 65536 else 0) + (if n.testBit 26 then 131072 else 0)

def rosterCases (events : List Nat) : String := Id.run do
  let mut group : Roster := ⟨0,fun _ => {}⟩
  let mut out := []
  for event in events do
    let mode := event % 5
    let masks := flags (event / 5)
    let v := match mode with
      | 1 | 3 => group.revision
      | 2 => group.revision + 2
      | 4 => group.revision - 1
      | _ => group.revision + 1
    let update := if mode ≥ 3 then Change.replace v (fun p => Membership.actions {} (masks p))
                  else Change.delta v masks
    group := change group update
    let state := [0,1,2].map fun p => Membership.observe (group.people p) (mode == 2)
    out := String.intercalate "/" state :: out
  return String.intercalate ";" out.reverse

def storyCases (n age : Nat) :=
  let f := n.testBit
  let first : Audience := ⟨1,1,true,true,f 0,f 1,f 2,false,f 3,86400000⟩
  let second : Audience := ⟨2,2,false,false,false,f 4,f 5,f 6,false,86400000⟩
  let plan := if f 7 then [(1,1),(2,2)] else [(1,1)]
  let send := share age (f 8) plan [first,second] (!(f 9))
  let listed := f 4 && !(f 6)
  s!"{send false listed} {send true listed}"

def scenario (line : String) : Option String := do
  let args ← (line.splitOn " ").mapM String.toNat?
  match args with
  | 0 :: events => return rosterCases events
  | [1,n,age] => return storyCases n age
  | [2,n] =>
    let f := n.testBit
    let held : Base := ⟨0,if f 0 then some 0 else none,0⟩
    let live : Base := ⟨(f 1).toNat,if f 2 then some 1 else held.version,(f 3).toNat⟩
    let s : Store := ⟨live,(f 4).toNat,true⟩
    let done := ack held 0 s
    return s!"{current held live} {current held done.base}"
  | [3,n] =>
    let f := n.testBit
    let a : Authority.Attempt := ⟨1,[⟨0,1,7,0⟩,⟨1,1,7,0⟩],[],1⟩
    let roster : Roster := ⟨1, fun p => {rev := 1, role := if p == 2 && f 2 then 0 else 1}⟩
    let g : Gate := ⟨roster, some (if f 0 then 2 else 1), f 1, [0,1,2],
      fun p => some (if p == 1 && f 3 then 8 else 7), fun p => p == 0 && f 4, fun p => p == 1 && f 5⟩
    return toString (permits g a)
  | _ => none

end SereinSystem.Recipients
