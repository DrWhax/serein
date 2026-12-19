import Attachments.Handoff

/-!
A manager after stopAndWait has requested cancellation and invalidated selection
and startup. IDs name physical tasks, even for the same durable download key.
A task returns here only after its last database work has settled.
-/
namespace Attachments.Handoff

structure Drain where
  starting : Bool
  selecting : Bool
  active : List Nat
  deriving DecidableEq, Repr

inductive Return where
  | startup
  | selection
  | task (id : Nat)
  deriving DecidableEq, Repr

def retire (d : Drain) : Return → Drain
  | .startup => { d with starting := false }
  | .selection => { d with selecting := false }
  | .task id => { d with active := d.active.filter (· != id) }

def quiet (d : Drain) : Bool := !d.starting && !d.selecting && d.active.isEmpty

/-- Completion of a different physical run cannot remove a held handle. -/
theorem tracked_iff (d : Drain) (rs : List Return) (id : Nat) :
    id ∈ (rs.foldl retire d).active ↔ id ∈ d.active ∧ Return.task id ∉ rs := by
  induction rs generalizing d with
  | nil => simp
  | cons r rs ih =>
    cases r <;> simp [ih, retire, and_assoc]

theorem quiet_iff (d : Drain) (rs : List Return) :
    quiet (rs.foldl retire d) = true ↔
      (d.starting = true → Return.startup ∈ rs) ∧
      (d.selecting = true → Return.selection ∈ rs) ∧
      ∀ id ∈ d.active, Return.task id ∈ rs := by
  have flags : ((rs.foldl retire d).starting = false ↔
      (d.starting = true → Return.startup ∈ rs)) ∧
      ((rs.foldl retire d).selecting = false ↔
      (d.selecting = true → Return.selection ∈ rs)) := by
    induction rs generalizing d with
    | nil => simp
    | cons r rs ih =>
      cases r <;> simp [fun d => (ih d).1, fun d => (ih d).2, retire]
  have handles : (rs.foldl retire d).active = [] ↔ ∀ id ∈ d.active, Return.task id ∈ rs := by
    constructor
    · intro empty id hin
      apply Classical.byContradiction
      intro missing
      have present := (tracked_iff d rs id).mpr ⟨hin, missing⟩
      simp [empty] at present
    · intro all
      apply List.eq_nil_iff_forall_not_mem.mpr
      intro id present
      obtain ⟨hin, missing⟩ := (tracked_iff d rs id).mp present
      exact missing (all id hin)
  simp [quiet, flags.1, flags.2, handles, and_assoc]

theorem can_drain (d : Drain) : ∃ rs : List Return, quiet (rs.foldl retire d) = true := by
  refine ⟨.startup :: .selection :: d.active.map Return.task, (quiet_iff ..).mpr ?_⟩
  simp

/-- Successful cleanup follows the worker barrier. s is the last committed
database image, including any result committed before cancellation took effect. -/
def cutover (s : Slot) (d : Drain) (rs : List Return) : Option Slot :=
  if quiet (rs.foldl retire d) then some (unlink s) else none

theorem cutover_safe (s after : Slot) (d : Drain) (rs : List Return)
    (ok : cutover s d rs = some after) :
    (∀ id ∈ d.active, Return.task id ∈ rs) ∧ after.media = s.media ∧
    after.lease = none ∧ Queue.Lifecycle.resume after.disk = none ∧
    ∀ (t : Ticket), t.lease < s.next → ∀ es : List Event,
      complete (es.foldl step after) t = es.foldl step after := by
  unfold cutover at ok
  split at ok
  · rename_i h
    cases ok
    obtain ⟨media, lease, inactive⟩ := unlink_preserves_media s
    exact ⟨((quiet_iff d rs).mp h).2.2, media, lease, inactive, old_inert_after_unlink s⟩
  · contradiction

end Attachments.Handoff
