import Queue.Model

namespace Queue.Drain

-- Two stopAndWait callers are waiting for the same in-flight job.
def held (job : Nat) : S :=
  run (S.init [job]) [.start,.runLoop,.stopAndWait,.stopAndWait]

-- Scheduler turns alone cannot manufacture a return from a suspended handler.
theorem still_waiting (job turns : Nat) :
    run (held job) (List.replicate turns .runLoop) = held job := by
  induction turns with
  | zero => rfl
  | succ n ih => rw [List.replicate_succ]; exact ih

def finish (s : S) (outcome : Outcome) (reverse : Bool) :=
  run s [.handlerReturns outcome,.runLoop,.runLoop,.runReturn reverse.toNat,.runReturn 0]

theorem both_return (j : Nat) (o : Outcome) (reverse : Bool) :
    let s := finish (held j) o reverse
    s.loop = none ∧ s.draining = 0 ∧ s.returned = (if reverse then [1,0] else [0,1]) := by
  cases o <;> cases reverse <;>
    simp [finish,held,run,step,stopAndWait,stop,start,loopStep,loopEnds,S.init]

theorem persistence (j : Nat) (o : Outcome) (reverse : Bool) :
    (finish (held j) o reverse).db = (if o == .ok then [] else [j]) := by
  cases o <;> cases reverse <;>
    simp [finish,held,run,step,stopAndWait,stop,start,loopStep,loopEnds,S.init]

def observation (i : Nat) : String :=
  let outcome := [Outcome.ok,.permanent,.retry,.cancelled][i % 4]?.getD .ok
  let s := finish (held 1) outcome (i.testBit 2)
  s!"{(held 1).draining} {s.returned.length} {s.draining} {s.db.length} {s.done.length}"

end Queue.Drain
