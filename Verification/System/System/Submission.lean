import System.CompositionCases

namespace SereinSystem.Composition
open Rows

-- The queue handler suspends while preparing the request. Only the final
-- cancellation check can advance it to the synchronous authorization read.
inductive WorkerEvent where
  | suspend
  | resumePreparation
  | stop
  | poll
  | read
  | write (w : Write)

def project : WorkerEvent → List Event
  | .suspend | .resumePreparation => []
  | .stop => [.cancel]
  | .poll => [.resume]
  | .read => [.authorize]
  | .write w => [.writer w]

def worker (j : Job) (s : State) : WorkerEvent → State
  | .stop => {s with queue := Queue.stop s.queue}
  | .write w => {s with db := change s.db w}
  | .poll => step j s .resume
  | .read => step j s .authorize
  | _ => s

theorem projection (j : Job) (events : List WorkerEvent) (s : State) :
    events.foldl (worker j) s = (events.flatMap project).foldl (step j) s := by
  induction events generalizing s with
  | nil => rfl
  | cons e es ih =>
    rw [List.foldl_cons,ih,List.flatMap_cons,List.foldl_append]
    cases e <;> rfl

theorem cancellation (j : Job) (s : State) (h : s.phase = .suspended) :
    (worker j (worker j s .stop) .poll).phase = .closed := by
  simp [worker,step,Queue.stop,h]
  split <;> simp_all <;> grind

theorem snapshot (j : Job) (s : State) (h : s.phase = .checked) (edits : List Write) :
    let db := edits.foldl change s.db
    let after := (edits.map WorkerEvent.write).foldl (worker j) s
    (worker j after .read).phase = .submitted db.live ↔ Allowed db.live j.hold := by
  induction edits generalizing s with
  | nil => simp [worker,step,h,refine]
  | cons w ws ih => exact ih (worker j s (.write w)) h

theorem late_stop (j : Job) (s : State) (h : s.phase = .checked) :
    (worker j (worker j s .stop) .read).phase = (worker j s .read).phase := by
  simp [worker,step,h]

end SereinSystem.Composition
