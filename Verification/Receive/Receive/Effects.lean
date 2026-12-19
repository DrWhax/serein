import Receive.Proofs

/-!
Observable effects for a fresh ordinary chat message. The input describes small,
valid, distinct attachment pointers and the preferences at the time of processing.
The notification observation is eligibility at the policy read, before OS delivery.
-/
namespace Receive.Effects

inductive FileKind | photo | document
  deriving DecidableEq, Repr

structure Input where
  files : List FileKind
  photos : Bool
  documents : Bool
  muted : Bool
  deriving DecidableEq, Repr

def enabled (i : Input) : FileKind → Bool
  | .photo => i.photos
  | .document => i.documents

/-- One newly stored incoming message and its message event. Files and downloads
refer to this row only. A receipt means a queued delivery receipt, not a read receipt. -/
structure Output where
  id : Nat
  sender : Nat
  chat : Conv
  receipt : Bool
  notify : Bool
  files : List FileKind
  downloads : List FileKind
  deriving DecidableEq, Repr

def ordinary (m : Msg) : Bool := m.kind == .message && !m.reply && !m.delete

def project (i : Input) (d : Done) : Option Output :=
  if ordinary d.msg then
    match d.verdict with
    | .accept c b =>
      let jobs := if isAccepted d.perms c then i.files.filter (enabled i) else []
      some ⟨d.msg.id, d.msg.src, c, b, !i.muted, i.files, jobs⟩
    | _ => none
  else none

/-- Abstract transaction log, newest first. Inputs are attached to the original
decision, never reevaluated when preferences change. -/
def outputs (input : Nat → Input) (ds : List Done) : List Output :=
  ds.filterMap fun d => project (input d.msg.id) d

def delta (input : Nat → Input) (s : S) (e : Ev) :=
  outputs input (newDone s (step s e))

theorem rejected_silent (i : Input) (d : Done) (no : d.verdict.accepted = false) :
    project i d = none := by
  cases h : d.verdict <;> simp [Verdict.accepted, h, project] at *

theorem project_iff (i : Input) (d : Done) (o : Output) :
    project i d = some o ↔ ordinary d.msg = true ∧ d.verdict = .accept o.chat o.receipt ∧
      o.id = d.msg.id ∧ o.sender = d.msg.src ∧ o.notify = !i.muted ∧ o.files = i.files ∧
      o.downloads = (if isAccepted d.perms o.chat then i.files.filter (enabled i) else []) := by
  cases o
  cases hv : d.verdict <;> cases ho : ordinary d.msg <;> simp [project, ho, hv] <;> grind

/-- The permission read before insertion controls disclosure to the network. A
pending request can still store the incoming message and its attachment pointers. -/
theorem network_effects {s t : S} {d : Done} (ended : Ended s t d) (i : Input)
    (o : Output) (kept : project i d = some o) :
    (o.receipt = true → d.msg.sealed = true ∧ isAccepted s.perms o.chat = true) ∧
    (∀ f ∈ o.downloads, f ∈ o.files ∧ enabled i f = true ∧ isAccepted s.perms o.chat = true) := by
  obtain ⟨_, verdict, _, _, _, files, jobs⟩ := (project_iff ..).mp kept
  constructor
  · intro receipt
    have auth := ended_authorized ended verdict
    simp only [authorized, Bool.and_eq_true] at auth
    have disclosure := auth.2
    simp [receipt] at disclosure
    exact ⟨disclosure.1.2, disclosure.2⟩
  · intro f hf
    rw [jobs, ended.perms] at hf
    split at hf
    · rename_i accepted
      obtain ⟨mem, allowed⟩ := List.mem_filter.mp hf
      exact ⟨files.symm ▸ mem, allowed, accepted⟩
    · contradiction

theorem request_private {s t : S} {d : Done} (ended : Ended s t d) (i : Input)
    (o : Output) (kept : project i d = some o) (request : isAccepted s.perms o.chat = false) :
    o.receipt = false ∧ o.downloads = [] ∧ o.files = i.files := by
  obtain ⟨_, _, _, _, _, files, jobs⟩ := (project_iff ..).mp kept
  have receipt := (network_effects ended i o kept).1
  simp [ended.perms, request] at jobs
  exact ⟨by grind, jobs, files⟩

theorem muted_silent (i : Input) (d : Done) (o : Output)
    (kept : project i d = some o) (mute : i.muted = true) : o.notify = false := by
  have hn := ((project_iff ..).mp kept).2.2.2.2.1
  simp [hn, mute]

theorem step_origin (input : Nat → Input) (s : S) (e : Ev) (o : Output)
    (ho : o ∈ delta input s e) :
    ∃ d, (step s e).done = d :: s.done ∧ Ended s (step s e) d ∧
      project (input d.msg.id) d = some o := by
  rcases step_done s e with same | ⟨d, hd, ended, _⟩
  · simp [delta, outputs, newDone, same] at ho
  · refine ⟨d, hd, ended, ?_⟩
    simpa [delta, outputs, newDone, hd] using ho

/-- Every step only prepends this transaction's effects. Refresh attempts,
permission edits and cache maintenance cannot replay earlier observations. -/
theorem ledger_step (input : Nat → Input) (s : S) (e : Ev) :
    outputs input (step s e).done = delta input s e ++ outputs input s.done ∧
      (delta input s e).length ≤ 1 := by
  rcases step_done s e with same | ⟨d, hd, _⟩
  · simp [delta, outputs, newDone, same]
  · cases h : project (input d.msg.id) d <;> simp [delta, outputs, newDone, hd, h]

theorem unique_effects (input : Nat → Input) (s : S) (reachable : Reach s) :
    ((outputs input s.done).map (·.id)).Nodup := by
  have h := (List.nodup_append.mp (reach_once reachable).1).2.1
  suffices ∀ ds : List Done, (ds.map (·.msg.id)).Nodup →
      ((outputs input ds).map (·.id)).Nodup from this _ h
  intro ds
  induction ds with
  | nil => simp [outputs]
  | cons d ds ih =>
    intro nd
    obtain ⟨head, tail⟩ := List.nodup_cons.mp nd
    cases h : project (input d.msg.id) d with
    | none => simpa [outputs, h] using ih tail
    | some o =>
      have eq : outputs input (d :: ds) = o :: outputs input ds := by simp [outputs, h]
      rw [eq, List.map_cons]
      refine List.nodup_cons.mpr ⟨?_, ih tail⟩
      intro old
      obtain ⟨o', mem, same⟩ := List.mem_map.mp old
      obtain ⟨d', prior, fromPrior⟩ := List.mem_filterMap.mp mem
      have left := ((project_iff ..).mp fromPrior).2.2.1
      have right := ((project_iff ..).mp h).2.2.1
      exact head (List.mem_map.mpr ⟨d', prior, left.symm.trans (same.trans right)⟩)

/-- Every visible effect comes from a cached envelope that left the queue in
this step, authorized on this step's permissions, in exactly its admitted chat. -/
theorem effect_authorized (input : Nat → Input) (s : S) (e : Ev) (o : Output)
    (ho : o ∈ delta input s e) :
    ∃ env ∈ s.queue, env.msg.id = o.id ∧ env.msg.src = o.sender ∧
      authorized s.perms env.msg o.chat o.receipt = true ∧
      (step s e).queue = s.queue.filter (·.msg.id != o.id) := by
  obtain ⟨d, _, ended, kept⟩ := step_origin input s e o ho
  obtain ⟨_, verdict, id, sender, _⟩ := (project_iff ..).mp kept
  obtain ⟨env, he, same, _⟩ := ended.cached
  rw [id, sender]
  exact ⟨env, he, by rw [same], by rw [same], same.symm ▸ ended_authorized ended verdict, ended.gone⟩

theorem waiting_silent (input : Nat → Input) (s : S) (id : Nat) (wait : s.waiting.isSome = true) :
    delta input s (.process id) = [] := by
  simp [delta, waiting_holds s id wait, newDone, outputs]

theorem rejected_step (input : Nat → Input) (s : S) (e : Ev) (d : Done)
    (hd : (step s e).done = d :: s.done) (reject : d.verdict.accepted = false) :
    delta input s e = [] := by
  simp [delta, newDone, outputs, hd, rejected_silent _ d reject]

theorem never_again (input : Nat → Input) (s : S) (hr : Reach s) (d : Done)
    (done : d ∈ s.done) (e : Ev) (o : Output) (ho : o ∈ delta input s e) :
    o.id ≠ d.msg.id := by
  obtain ⟨fresh, hd, _, kept⟩ := step_origin input s e o ho
  rw [((project_iff ..).mp kept).2.2.1]
  exact ended_not_again hr d fresh done e hd

/-- No stored row or dependent effects for that sender during a continuous
block, even if a cached message crosses a refresh or restart. -/
theorem blocked_run (input : Nat → Input) (a : Nat) (other : a ≠ 0) (s : S) (es : List Ev)
    (blocked : isBlocked s.perms a = true) (kept : Keeps (isBlocked · a = true) s es) :
    ∃ new, (run s es).done = new ++ s.done ∧ ∀ o ∈ outputs input new, o.sender ≠ a := by
  obtain ⟨new, hn, out⟩ := blocked_stays_out a other s es blocked kept
  refine ⟨new, hn, ?_⟩
  intro o ho equal
  obtain ⟨d, hd, h⟩ := List.mem_filterMap.mp ho
  have sender := ((project_iff ..).mp h).2.2.2.1
  rw [rejected_silent _ d (out d hd (sender.symm.trans equal))] at h
  contradiction

theorem closed_group_run (input : Nat → Input) (g a : Nat) (s : S) (es : List Ev)
    (closed : shut g a s.perms) (kept : Keeps (shut g a) s es) :
    ∃ new, (run s es).done = new ++ s.done ∧
      ∀ o ∈ outputs input new, o.sender = a → o.chat ≠ .group g := by
  obtain ⟨new, hn, out⟩ := shut_stays_out g a s es closed kept
  refine ⟨new, hn, ?_⟩
  intro o ho sender chat
  obtain ⟨d, hd, h⟩ := List.mem_filterMap.mp ho
  obtain ⟨ordinaryMsg, verdict, _, src, _⟩ := (project_iff ..).mp h
  simp [ordinary] at ordinaryMsg
  rw [chat] at verdict
  exact out d hd (src.symm.trans sender) (.inl ordinaryMsg.1.1) _ verdict

end Receive.Effects
