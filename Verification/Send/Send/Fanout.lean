import Send.Submission
import Group.Proofs

/-!
Compose Group's sender-key state machine with Send's final database check.
The Group state supplies membership at this read. Send supplies blocks and
source rows. The caller has already excluded self and classified the protobuf.
-/
namespace Send.Fanout

inductive Kind | message | retract | update | distribution
  deriving DecidableEq, Repr

structure Packet where
  group : Nat
  kind : Kind
  ids : List Nat

def Kind.content : Kind → Content
  | .message => .data ⟨false, true⟩
  | .retract => .data ⟨true, false⟩
  | .update => .data ⟨false, false⟩
  | .distribution => .other

/-- GroupSendPlan.make then sendableRecipients. Blocking a contact is checked
when planning, independently from checking the group's own block at submission. -/
def plan (s : Send.S) (g : Group.S) (kind : Kind) (requested : List Nat) :
    List Nat × List Nat :=
  let (inside, outside) := Group.planOf g.members requested (kind == .update)
  (inside.filter (!s.blocked ·), outside.filter (!s.blocked ·))

def sourceOK (s : Send.S) (p : Packet) : Bool :=
  authorized s (.group p.group) p.kind.content p.ids

/-- The same check is used while encrypting and at the final authorization read.
The generation token names the key actually used, even across a later plan. -/
def keyOK (g : Group.S) (gen : Nat) : Bool :=
  gen == g.epoch && !g.stale && g.distributed.all (fun d => g.members.contains d.1)

/-- The multi-recipient path always checks membership, even for an update. -/
def multi (s : Send.S) (g : Group.S) (p : Packet) (gen : Nat) (targets : List Nat) : Bool :=
  sourceOK s p && targets.all g.members.contains && keyOK g gen

/-- One-by-one fallback, outside updates and single-recipient key distributions.
A new distribution has no source message IDs. -/
def individual (s : Send.S) (g : Group.S) (i : Identity.S) (p : Packet) (peer key : Nat) : Bool :=
  let body : Submission.Body := ⟨some p.group, p.kind.content, p.ids⟩
  sourceOK s p && (p.kind == .update || g.members.contains peer) &&
    Submission.sameIdentity i ⟨peer, key, .fresh body⟩

def Eligible (s : Send.S) (g : Group.S) (p : Packet) (gen : Nat) (targets : List Nat) : Prop :=
  p.group ∉ s.blockedGroups ∧
  (p.kind = .retract ∨ ∀ id ∈ p.ids, s.msgs id = .live) ∧
  (∀ a ∈ targets, a ∈ g.members) ∧
  gen = g.epoch ∧ g.stale = false ∧
  ∀ d ∈ g.distributed, d.1 ∈ g.members

theorem plan_inside (s : Send.S) (g : Group.S) (kind : Kind) (rs : List Nat) (a : Nat) :
    a ∈ (plan s g kind rs).1 ↔ a ∈ rs ∧ a ∈ g.members ∧ s.blocked a = false := by
  simp [plan, Group.planOf, and_comm]

theorem plan_outside (s : Send.S) (g : Group.S) (kind : Kind) (rs : List Nat) (a : Nat) :
    a ∈ (plan s g kind rs).2 ↔
      kind = .update ∧ a ∈ rs ∧ a ∉ g.members ∧ s.blocked a = false := by
  cases kind <;> simp [plan, Group.planOf, and_comm]

theorem source_iff (s : Send.S) (p : Packet) :
    sourceOK s p = true ↔ p.group ∉ s.blockedGroups ∧
      (p.kind = .retract ∨ ∀ id ∈ p.ids, s.msgs id = .live) := by
  cases hk : p.kind <;>
    simp [sourceOK, authorized, hk, Kind.content, Content.onlyRetracts, Data.onlyDeletes]

theorem multi_iff (s : Send.S) (g : Group.S) (p : Packet) (gen : Nat) (targets : List Nat) :
    multi s g p gen targets = true ↔ Eligible s g p gen targets := by
  simp [multi, keyOK, Eligible, source_iff, and_assoc]

theorem individual_iff (s : Send.S) (g : Group.S) (i : Identity.S) (p : Packet) (peer key : Nat) :
    individual s g i p peer key = true ↔
      p.group ∉ s.blockedGroups ∧
      (p.kind = .retract ∨ ∀ id ∈ p.ids, s.msgs id = .live) ∧
      (p.kind = .update ∨ peer ∈ g.members) ∧
      ∃ r, i.rows peer = some r ∧ r.key = key ∧ r.verified ≠ .unverified ∧
        r.needsApproval = false := by
  simp [individual, source_iff, Submission.identity_iff, and_assoc]

/-- Ordinary individual sends and key distributions use the same permission
decision as the single-peer proof when both views describe the same membership. -/
theorem individual_agrees (c : Submission.Context) (v : Submission.View) (g : Group.S)
    (p : Packet) (peer key : Nat) (ordinary : p.kind ≠ .update)
    (same : v.send.members p.group = g.members) :
    individual v.send g v.identity p peer key = true ↔
      Submission.permits c v ⟨peer, key, .fresh ⟨some p.group, p.kind.content, p.ids⟩⟩ = true := by
  simp [individual, sourceOK, ordinary, Submission.permits, Submission.Held.body,
    Submission.Body.target, Submission.retryValid, Submission.member_iff, same]

/-- Every actual holder of this generation must still be a member, including
those reached by a concurrent send who are outside the final address list. -/
theorem holders_current (g : Group.S) (reachable : Group.Reach g) (gen : Nat)
    (ok : keyOK g gen = true) :
    ∀ h ∈ g.holders, h.2.2 = gen → h.1 ∈ g.members := by
  simp only [keyOK, Bool.and_eq_true, beq_iff_eq, List.all_eq_true] at ok
  intro h hh generation
  have reserved := (Group.Inv.reach reachable).recorded h hh (generation.trans ok.1.1)
  simpa using ok.2 (h.1, h.2.1) reserved

/-- Combined guarantee at submission, for any reachable history of preparations,
distributions, rotations, removals and retries. -/
theorem submission_authorized (s : Send.S) (g : Group.S) (reachable : Group.Reach g)
    (p : Packet) (gen : Nat) (targets : List Nat) (ok : multi s g p gen targets = true) :
    Eligible s g p gen targets ∧
    (∀ h ∈ g.holders, h.2.2 = gen → h.1 ∈ g.members) ∧
    (p.kind.content.carries = true → ∀ id ∈ p.ids, s.msgs id = .live) := by
  have eligible := (multi_iff ..).mp ok
  simp only [multi, Bool.and_eq_true] at ok
  refine ⟨eligible, holders_current g reachable gen ok.2, ?_⟩
  intro carries
  have live := content_needs_live s ok.1.1 carries
  simpa using live

theorem rotation_retires (s : Send.S) (g : Group.S) (p : Packet) (gen : Nat)
    (targets : List Nat) (changed : gen ≠ g.epoch) :
    multi s g p gen targets = false := by simp [multi, keyOK, changed]

theorem stale_refused (s : Send.S) (g : Group.S) (p : Packet) (gen : Nat)
    (targets : List Nat) (reset : g.stale = true) :
    multi s g p gen targets = false := by simp [multi, keyOK, reset]

/-- A plan that rotates, either because it must reset or because its new audience
excludes a reservation, retires every previously captured generation. -/
theorem rotating_plan_refuses_old (s : Send.S) (g : Group.S) (p : Packet) (gen k : Nat)
    (old : gen ≤ g.epoch) (j : Group.Job) (job : g.jobs[k]? = some j)
    (before : List Nat)
    (rotate : let targets := (Group.planOf g.members j.rs j.update).1.filter fun a => !(g.devices a).isEmpty
              (Group.rotation g.distributed (Group.devs g targets) targets).1 || g.stale) :
    multi s (Group.step g (.plan k)) p gen before = false := by
  apply rotation_retires
  dsimp only at rotate
  simp only [Group.step, Group.stepCore, job, Group.planJob, rotate, ite_true]
  exact Nat.ne_of_lt (Nat.lt_succ_of_le old)

/-- An update may reach a non-member only on the individually encrypted route. -/
theorem outside_update_only (s : Send.S) (g : Group.S) (i : Identity.S) (p : Packet)
    (peer key gen : Nat) (targets : List Nat) (outside : peer ∉ g.members)
    (sent : individual s g i p peer key = true) (addressed : peer ∈ targets) :
    p.kind = .update ∧ multi s g p gen targets = false := by
  have kind := ((individual_iff ..).mp sent).2.2.1.resolve_right outside
  refine ⟨kind, ?_⟩
  cases hm : multi s g p gen targets
  · rfl
  · exact absurd (((multi_iff ..).mp hm).2.2.1 peer addressed) outside

/-- Restrict Group's submit transition to the sender-key portion of a group send.
The separately addressed outside portion has already been handled by individual.
The original queue entry and plan are held fixed across the last database read. -/
def submit (s : Send.S) (g : Group.S) (p : Packet) (k : Nat) : Group.S :=
  if p.kind != .distribution && sourceOK s p then Group.step g (.submit k) else g

theorem submission_output (s : Send.S) (g : Group.S) (p : Packet) (k : Nat)
    (j : Group.Job) (targets : List Nat) (job : g.jobs[k]? = some j)
    (ready : j.plan = some (targets, [], [])) (kind : j.update = (p.kind == .update)) :
    Group.newOut g (submit s g p k) =
      if p.kind != .distribution && multi s g p j.generation targets then
        targets.map (·, if p.kind == .update then "update" else "content")
      else [] := by
  simp only [submit, multi, keyOK, Group.newOut, Group.step, Group.stepCore, job, ready, kind]
  by_cases hd : p.kind = .distribution
  · simp [hd]
  simp only [show (p.kind != .distribution) = true by simp [hd], Bool.true_and]
  by_cases hs : sourceOK s p = true
  · simp only [hs, ite_true, Bool.true_and, Bool.and_assoc]
    split <;> simp [Group.unplan]
  · simp [hs]

/-- Every output of a ready, member-only job obeys the group and source rules,
and every holder of the encryption generation is still a member. -/
theorem emitted_authorized (s : Send.S) (g : Group.S) (reachable : Group.Reach g)
    (p : Packet) (k : Nat) (j : Group.Job) (targets : List Nat)
    (job : g.jobs[k]? = some j) (ready : j.plan = some (targets, [], []))
    (kind : j.update = (p.kind == .update)) (a : Nat) (label : String)
    (sent : (a, label) ∈ Group.newOut g (submit s g p k)) :
    a ∈ targets ∧ a ∈ g.members ∧ p.group ∉ s.blockedGroups ∧
    j.generation = g.epoch ∧ g.stale = false ∧
    (∀ h ∈ g.holders, h.2.2 = j.generation → h.1 ∈ g.members) ∧
    (p.kind.content.carries = true → ∀ id ∈ p.ids, s.msgs id = .live) := by
  rw [submission_output s g p k j targets job ready kind] at sent
  split at sent
  · rename_i ok
    have output := (Bool.and_eq_true_iff.mp ok).2
    obtain ⟨eligible, holders, live⟩ := submission_authorized s g reachable p _ _ output
    obtain ⟨x, hx, emitted⟩ := List.mem_map.mp sent
    have eq : x = a := congrArg Prod.fst emitted
    subst x
    exact ⟨hx, eligible.2.2.1 a hx, eligible.1, eligible.2.2.2.1,
      eligible.2.2.2.2.1, holders, live⟩
  · simp at sent

theorem submit_reachable (s : Send.S) (g : Group.S) (reachable : Group.Reach g)
    (p : Packet) (k : Nat) : Group.Reach (submit s g p k) := by
  unfold submit
  split
  · exact .step _ reachable
  · exact reachable

/-- Key distribution is a separate single-peer send, never a group update.
The source IDs of the subsequent group content are checked on that later send. -/
def distribute (s : Send.S) (g : Group.S) (i : Identity.S) (group k key : Nat) : Group.S :=
  match g.jobs[k]? with
  | some j => match j.plan with
    | some (_, _, peer :: _) =>
      if individual s g i ⟨group, .distribution, []⟩ peer key then Group.step g (.distribute k) else g
    | _ => g
  | none => g

theorem distribute_reachable (s : Send.S) (g : Group.S) (reachable : Group.Reach g)
    (i : Identity.S) (group k key : Nat) : Group.Reach (distribute s g i group k key) := by
  unfold distribute
  split
  · split
    · split
      · exact .step _ reachable
      · exact reachable
    · exact reachable
  · exact reachable

theorem distribution_authorized (s : Send.S) (g : Group.S) (i : Identity.S)
    (group k key a : Nat) (sent : (a, "key") ∈ Group.newOut g (distribute s g i group k key)) :
    group ∉ s.blockedGroups ∧ a ∈ g.members ∧
      ∃ r, i.rows a = some r ∧ r.key = key ∧ r.verified ≠ .unverified ∧
        r.needsApproval = false := by
  unfold distribute at sent
  split at sent
  · rename_i j job
    split at sent
    · rename_i targets outside peer rest plan
      split at sent
      · rename_i granted
        have auth := (individual_iff ..).mp granted
        have member : peer ∈ g.members := auth.2.2.1.resolve_left (by simp)
        simp [Group.newOut, Group.step, Group.stepCore, job, plan, member] at sent
        subst a
        exact ⟨auth.1, member, auth.2.2.2⟩
      · simp [Group.newOut] at sent
    · simp [Group.newOut] at sent
  · simp [Group.newOut] at sent

end Send.Fanout
