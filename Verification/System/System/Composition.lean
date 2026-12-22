import System.Rows
import Receive.Proofs
import Queue.Model

/-! A fresh, profile-bearing reply to the group sender. The receive permissions
belong to the inbound event. The reply uses the committed outbound view at
the authorization read. Neither event implies delivery by the transport. -/
namespace SereinSystem.Composition
open Rows

structure Job where
  inbound : Receive.Msg
  atReceive : Receive.Perms
  refreshed : Bool
  hold : Hold

def admitted (j : Job) : Bool :=
  j.inbound.kind == .message && j.inbound.src == j.hold.peer &&
    match Receive.judge j.atReceive j.inbound j.refreshed with
    | .accept (.group g) _ => g == j.hold.group
    | _ => false

theorem origin (j : Job) (h : admitted j) :
    j.inbound.src = j.hold.peer ∧ Receive.postable j.atReceive j.hold.group j.hold.peer := by
  simp only [admitted, Bool.and_eq_true, beq_iff_eq] at h
  obtain ⟨⟨kind, src⟩, ok⟩ := h
  refine ⟨src, ?_⟩
  split at ok
  · rename_i g b eq
    have he := Receive.judge_authorized _ _ _ _ _ eq
    have hp := Receive.authorized_posts _ _ _ _ he (Or.inl kind)
    simpa [src, show g = j.hold.group by simpa using ok] using hp
  · contradiction

inductive Phase where
  | suspended
  | checked
  | closed
  | submitted (witness : Store)

structure State where
  db : Transaction
  queue : Queue.S
  phase : Phase

/-- Job admitted by the receive projection and selected by the queue worker.
The suspended worker has captured the immutable encryption inputs. -/
def start (j : Job) (s : Store) : State :=
  let empty := Queue.S.init []
  let q := if admitted j then Queue.step empty (.enqueue j.hold.message) else empty
  ⟨⟨s, none⟩, Queue.step (Queue.start q) .runLoop, .suspended⟩

inductive Event where
  | writer (change : Write)
  | cancel
  | resume
  | authorize

def step (j : Job) (s : State) : Event → State
  | .writer w => {s with db := change s.db w}
  | .cancel => {s with queue := Queue.step s.queue .stop}
  | .resume =>
    match s.phase with
    | .suspended =>
      if s.queue.loop == some (.executing j.hold.message) && !s.queue.cancelled then
        {s with phase := .checked}
      else {s with phase := .closed}
    | _ => s
  | .authorize =>
    match s.phase with
    | .checked =>
      let ok := allows s.db.live j.hold
      {s with phase := if ok then .submitted s.db.live else .closed,
              queue := Queue.step s.queue (.handlerReturns (if ok then .ok else .permanent))}
    | _ => s

def Safe (j : Job) (s : State) : Prop :=
  match s.phase with
  | .suspended => s.queue.loop = some (.executing j.hold.message) → admitted j
  | .checked => admitted j
  | .closed => True
  | .submitted w => admitted j ∧ Allowed w j.hold

theorem initial (j : Job) (s : Store) : Safe j (start j s) := by
  cases h : admitted j <;> simp [start, Safe, h, Queue.step, Queue.start, Queue.loopStep, Queue.S.init]

theorem preserve (j : Job) (s : State) (e : Event) (h : Safe j s) : Safe j (step j s e) := by
  cases s with
  | mk db q p =>
    cases e <;> cases p <;> simp [step, Safe, Queue.step, Queue.stop] at h ⊢ <;>
      (repeat' split) <;> grind [Rows.refine]

theorem history (j : Job) (s : Store) (events : List Event) :
    Safe j (events.foldl (step j) (start j s)) := by
  suffices ∀ x, Safe j x → Safe j (events.foldl (step j) x) from this _ (initial j s)
  induction events with
  | nil => exact fun _ h => h
  | cons e es ih => exact fun x h => ih _ (preserve j x e h)

/-- Combining the actual receive, worker, group plan, identity and payload gates. -/
theorem submitted (j : Job) (s w : Store) (events : List Event)
    (result : (events.foldl (step j) (start j s)).phase = .submitted w) :
    Receive.postable j.atReceive j.hold.group j.hold.peer ∧
    w.account = some j.hold.owner ∧
    Send.Submission.Eligible ctx (view w j.hold) (held j.hold) ∧
    ¬(Group.planOf ((view w j.hold).send.members j.hold.group) [j.hold.peer] false).1.isEmpty := by
  have h := history j s events
  rw [Safe, result] at h
  have ok := (Rows.refine w j.hold).mpr h.2
  have permit := (Bool.and_eq_true _ _).mp ok |>.2
  refine ⟨(origin j h.1).2, h.2.1, (Send.Submission.permits_iff _ _ _).mp permit, ?_⟩
  have member := (Bool.and_eq_true _ _).mp ((Bool.and_eq_true _ _).mp permit).1 |>.1
  have hm := (Bool.and_eq_true _ _).mp member |>.2
  change (!((Group.planOf ((view w j.hold).send.members j.hold.group) [j.hold.peer] false).1.isEmpty)) = true at hm
  simpa using hm

theorem cancelled (j : Job) (db : Transaction) (q : Queue.S) :
    (step j (step j ⟨db,q,.suspended⟩ .cancel) .resume).phase = .closed := by
  simp [step, Queue.step, Queue.stop]
  grind

private theorem report (b : Bool) (w : Store) :
    (if b then Phase.submitted w else Phase.closed) = Phase.submitted w ↔ b := by
  cases b <;> simp

/-- Cancellation is cooperative. A cancellation after Task.checkCancellation
does not undo a successful authorization read. Revocation before that read does. -/
theorem commit_cut (j : Job) (db : Transaction) (q : Queue.S) (w : Store) :
    let staged := step j ⟨db,q,.checked⟩ (.writer (.stage w))
    let committed := step j staged (.writer .commit)
    (step j (step j committed .cancel) .authorize).phase = .submitted w ↔ Allowed w j.hold := by
  simp [step, change]
  rw [← Rows.refine]
  exact report (allows w j.hold) w

theorem rollback_cut (j : Job) (db : Transaction) (q : Queue.S) (w : Store) :
    let staged := step j ⟨db,q,.checked⟩ (.writer (.stage w))
    let rolled := step j staged (.writer .rollback)
    (step j rolled .authorize).phase = .submitted db.live ↔ Allowed db.live j.hold := by
  simp [step, change]
  rw [← Rows.refine]
  exact report (allows db.live j.hold) db.live

end SereinSystem.Composition
