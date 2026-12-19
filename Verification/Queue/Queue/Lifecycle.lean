import Queue.Proofs

/-!
One JobQueue and its partition of the jobs table at a SignalClient handoff.
A drain allows pending actor work and handler returns. No new session starts during
this interval. A cancelled job can remain in the database even after the loop ends.
-/
namespace Queue.Lifecycle

/-- After stopAndWait begins, an empty set of pending returns means the worker is gone.
The implication does not hold for arbitrary running queues. -/
def Draining (s : S) : Prop := s.draining = 0 → s.loop = none

theorem begin_drain (s : S) : Draining (stopAndWait s) := by
  cases h : s.loop <;> simp [Draining, stopAndWait, stop, h]

theorem drain_preserves {s : S} (inv : Inv s) (h : Draining s) (e : Ev)
    (allowed : e.isDrain = true) : Draining (step s e) := by
  cases e with
  | runReturn k =>
    simp only [step]
    split
    · rename_i n hk
      exact fun _ => inv.returnNoLoop (by intro eq; simp [eq] at hk)
    · exact h
  | runLoop =>
    simp only [step]
    split
    · rename_i hl
      have nz : s.draining ≠ 0 := fun eq => by rw [h eq] at hl; contradiction
      have stopped := inv.drainingStopped nz
      have cancel := inv.drainingCancelled nz (by simp [hl])
      simp [Draining, loopStep, hl, cancel, loopEnds, stopped, nz]
    · rename_i hl
      have nz : s.draining ≠ 0 := fun eq => by rw [h eq] at hl; contradiction
      simp [Draining, loopStep, hl, nz]
    · exact h
  | runWake =>
    simp only [step]
    split
    · exact h
    · split
      · rename_i hl
        intro eq
        change s.draining = 0 at eq
        simp [h eq] at hl
      · exact h
  | handlerReturns o =>
    simp only [step]
    split
    · rename_i hl
      intro eq
      change s.draining = 0 at eq
      simp [h eq] at hl
    · exact h
  | _ => cases allowed

theorem drain_run {s : S} (inv : Inv s) (h : Draining s) (es : List Ev)
    (allowed : es.all Ev.isDrain = true) : Inv (run s es) ∧ Draining (run s es) := by
  induction es generalizing s with
  | nil => exact ⟨inv, h⟩
  | cons e es ih =>
    simp only [List.all_cons, Bool.and_eq_true] at allowed
    exact ih (inv.step e) (drain_preserves inv h e allowed.1) allowed.2

/-- An unlink may cut over only after all waiters have returned. -/
def finish (s : S) (es : List Ev) : Option S :=
  let t := run (stopAndWait s) es
  if es.all Ev.isDrain && t.draining == 0 then some t else none

theorem finish_quiet {s t : S} (hr : Reach s) (es : List Ev) (ok : finish s es = some t) :
    t.loop = none ∧ t.stopWaiters = [] ∧ t.returns = [] := by
  simp [finish] at ok
  obtain ⟨⟨allowed, zero⟩, rfl⟩ := ok
  obtain ⟨inv, quiet⟩ := drain_run (Inv.reach hr).stopAndWait (begin_drain s) es (List.all_eq_true.mpr allowed)
  exact ⟨quiet zero, by simpa [inv.draining] using zero⟩

theorem finish_possible {s : S} (hr : Reach s) :
    ∃ es t, finish s es = some t := by
  obtain ⟨es, allowed, w, r⟩ := drain_can_terminate (Reach.step .stopAndWait hr)
  have inv := (drain_run (Inv.reach hr).stopAndWait (begin_drain s) es allowed).1
  refine ⟨es, run (stopAndWait s) es, ?_⟩
  change (run (stopAndWait s) es).stopWaiters = [] at w
  change (run (stopAndWait s) es).returns = [] at r
  simp [finish, allowed, inv.draining, w, r]

/-- A projection of the durable database. Owner is the ACI retained in uuid_id.
Generation labels a successful link in the specification only. Jobs are occurrences,
so re-enqueuing the same payload represents a new occurrence. -/
structure Store where
  owner : Nat
  generation : Nat
  credentials : Bool
  jobs : List Nat
  history : List Nat
  blocks : List Nat
  deriving DecidableEq, Repr

def clear (d : Store) : Store := { d with credentials := false, jobs := [] }

def resume (d : Store) : Option S :=
  if d.credentials then some (start (S.init d.jobs)) else none

/-- Only the successful transaction is modelled. Relinking clears old work again
before saving the replacement account, even if the ACI is unchanged. -/
def relink (d : Store) (account : Nat) : Option Store :=
  if account == d.owner then
    some { clear d with credentials := true, generation := d.generation + 1 }
  else none

inductive Exit | shutdown | unlink

/-- Pass the database rows left by the worker, including any cancelled work,
to the next phase of the client. -/
def handoff (d : Store) (s : S) (es : List Ev) (why : Exit) : Option Store := do
  let t ← finish s es
  let disk := { d with jobs := t.db }
  return match why with
    | .shutdown => disk
    | .unlink => clear disk

theorem shutdown_keeps_pending (d : Store) {s t : S} (es : List Ev) (ok : finish s es = some t) :
    handoff d s es .shutdown = some { d with jobs := t.db } := by
  simp [handoff, ok]

theorem unlink_cuts_over (d : Store) {s : S} (hr : Reach s) (es : List Ev) (disk : Store)
    (ok : handoff d s es .unlink = some disk) :
    (run (stopAndWait s) es).loop = none ∧ resume disk = none ∧ disk.jobs = [] ∧
    disk.owner = d.owner ∧ disk.history = d.history ∧ disk.blocks = d.blocks := by
  cases hf : finish s es with
  | none => simp [handoff, hf] at ok
  | some t =>
    have quiet := (finish_quiet hr es hf).1
    simp [handoff, hf, clear] at ok
    subst disk
    simp [finish] at hf
    rw [hf.2]
    simp [quiet, resume]

theorem different_account_refused (d : Store) (a : Nat) (ne : a ≠ d.owner) :
    relink d a = none := by simp [relink, ne]

theorem same_account_relinks (d : Store) :
    relink d d.owner = some { d with jobs := [], credentials := true, generation := d.generation + 1 } := by
  simp [relink, clear]

/-- Replaying the same schedule after relinking produces the same queue observation
for any two prior stores, including when a job number is used again. -/
theorem relink_independent (left right : Store) (es : List Ev) :
    ((relink left left.owner).bind resume).map (fun q => run q es) =
    ((relink right right.owner).bind resume).map (fun q => run q es) := by
  simp [same_account_relinks, resume]

/-- The provenance property covers queued, executing, finishing and completed jobs. -/
def phaseOK (p : Nat → Prop) : Option Phase → Prop
  | some (.executing j) | some (.after j _) => p j
  | _ => True

structure Only (p : Nat → Prop) (s : S) : Prop where
  pending : ∀ j ∈ s.db, p j
  worker : phaseOK p s.loop
  completed : ∀ j ∈ s.done, p j

variable {p : Nat → Prop} {s : S}

private theorem append_one {xs : List Nat} {j : Nat} (old : ∀ i ∈ xs, p i) (hj : p j) :
    ∀ i ∈ xs ++ [j], p i := by
  intro i hi
  simp at hi
  rcases hi with h | rfl
  · exact old i h
  · exact hj

theorem Only.start (h : Only p s) : Only p (Queue.start s) := by
  unfold Queue.start
  split
  · exact h
  split
  · exact ⟨h.pending, h.worker, h.completed⟩
  · exact ⟨h.pending, trivial, h.completed⟩

theorem Only.loopStep (h : Only p s) : Only p (Queue.loopStep s) := by
  unfold Queue.loopStep
  split
  · split
    · unfold loopEnds
      split
      · exact Only.start ⟨h.pending, trivial, h.completed⟩
      · exact ⟨h.pending, trivial, h.completed⟩
    · split
      · rename_i j hj
        exact ⟨h.pending, h.pending j (List.mem_of_mem_head? hj), h.completed⟩
      · exact ⟨h.pending, trivial, h.completed⟩
  · rename_i j o ho
    have pj := h.worker
    rw [ho] at pj
    change p j at pj
    have db : ∀ i ∈ s.db.erase j, p i := fun i hi => h.pending i (List.mem_of_mem_erase hi)
    have done := append_one h.completed pj
    cases he : (if s.cancelled && o != .ok then Outcome.cancelled else o) <;>
      first | exact ⟨db, trivial, done⟩ | exact ⟨h.pending, trivial, h.completed⟩
  · exact h

theorem Only.step (h : Only p s) (e : Ev) (input : ∀ j, e = .enqueue j → p j) :
    Only p (Queue.step s e) := by
  cases e with
  | start => exact h.start
  | runLoop => simp only [Queue.step]; split <;> first | exact h.loopStep | exact h
  | stop => exact ⟨h.pending, h.worker, h.completed⟩
  | stopAndWait =>
    simp only [Queue.step, stopAndWait]
    split <;> exact ⟨h.pending, h.worker, h.completed⟩
  | runReturn k =>
    simp only [Queue.step]
    split <;> exact ⟨h.pending, h.worker, h.completed⟩
  | runWake =>
    simp only [Queue.step]
    split
    · exact h
    split
    · exact ⟨h.pending, trivial, h.completed⟩
    · exact ⟨h.pending, h.worker, h.completed⟩
  | handlerReturns o =>
    simp only [Queue.step]
    split
    · rename_i j hj
      have hw := h.worker
      rw [hj] at hw
      exact ⟨h.pending, hw, h.completed⟩
    · exact h
  | enqueue j =>
    refine ⟨?_, h.worker, h.completed⟩
    change ∀ i ∈ s.db ++ [j], p i
    exact append_one h.pending (input j rfl)

theorem Only.run (h : Only p s) (es : List Ev) (input : ∀ j, Ev.enqueue j ∈ es → p j) :
    Only p (Queue.run s es) := by
  induction es generalizing s with
  | nil => exact h
  | cons e es ih =>
    exact ih (h.step e fun j hj => input j (by simp [hj])) (fun j hj => input j (by simp [hj]))

/-- Every observed job has an enqueue in this link's own trace. The previous database,
including any work left there before prepareRelink, can be arbitrary. -/
theorem fresh_work_after_relink (d d' : Store) (a : Nat) (q : S)
    (linked : relink d a = some d') (loaded : resume d' = some q) (es : List Ev) :
    Only (fun j => Ev.enqueue j ∈ es) (run q es) := by
  by_cases ha : a = d.owner
  · subst a
    rw [same_account_relinks] at linked
    cases linked
    simp [resume] at loaded
    subst q
    have empty : Only (fun j => Ev.enqueue j ∈ es) (S.init []) :=
      ⟨by simp [S.init], trivial, by simp [S.init]⟩
    exact empty.start.run es (fun _ x => x)
  · rw [different_account_refused _ _ ha] at linked
    contradiction

end Queue.Lifecycle
