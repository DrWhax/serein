import Receive.Props

/-! # The proofs -/

namespace Receive

/-! ## The decision -/

/-- **What is let in is authorized**, on the permissions it was judged on: never from a blocked
contact, in its own chat, into a group only from those who may post there. -/
theorem judge_authorized (p : Perms) (m : Msg) (r : Bool) (c : Conv) (b : Bool) (h : judge p m r = .accept c b) :
    authorized p m c b = true := by
  unfold judge intoGroup at h
  unfold authorized postable
  cases hk : m.kind <;> cases hg : m.group <;> simp only [hk, hg] at h <;> repeat' split at h
  all_goals first
    | (simp at h; done)
    | (injection h with h1 h2
       subst h1; subst h2
       simp at *
       grind [mayPost, Option.isSome_iff_ne_none])

/-- A group message is judged on an older group than it names only when nothing more can be learnt. -/
theorem judge_current (p : Perms) (m : Msg) (r : Bool) (h : (judge p m r).accepted = true)
    (hk : m.kind = .message ∨ m.kind = .update ∨ m.kind = .story) (g rev : Nat) (hg : m.group = some (g, rev)) :
    (∃ st, p.group g = some st ∧ rev ≤ st.rev) ∨ r = true := by
  unfold judge intoGroup at h
  rcases hk with hk | hk | hk <;> simp only [hk, hg] at h <;> repeat' split at h
  all_goals simp_all [Verdict.accepted]
  all_goals grind

/-! ## One step -/

/-- What ended in this step: judged now, on these permissions, from the cache. -/
structure Ended (s s' : S) (d : Done) : Prop where
  perms : d.perms = s.perms
  verdict : d.verdict = judge s.perms d.msg d.refreshed
  settled : ∀ g, d.verdict ≠ .refresh g
  cached : ∃ e ∈ s.queue, e.msg = d.msg ∧ d.refreshed = (s.fresh == some d.msg.id || decide (refreshAttempts < e.attempts))
  idle : s.waiting = none
  gone : s'.queue = s.queue.filter (·.msg.id != d.msg.id)

/-- A step ends at most one envelope, and only `process` does. -/
theorem step_done (s : S) (e : Ev) :
    (step s e).done = s.done ∨ ∃ d, (step s e).done = d :: s.done ∧ Ended s (step s e) d ∧ (step s e).next = s.next := by
  cases e with
  | process id =>
    simp only [step]
    split
    · exact .inl rfl
    · rename_i hw
      split
      · rename_i e he
        have hm := List.mem_of_find?_eq_some he
        simp only [judged]
        split
        · exact .inl rfl
        · rename_i hv
          refine .inr ⟨_, rfl, ⟨rfl, rfl, fun g h => hv g h, ⟨e, hm, rfl, rfl⟩, ?_, rfl⟩, rfl⟩
          simp at hw; exact hw.1
      · exact .inl rfl
  | refreshed a =>
    left; simp only [step]
    split
    · rfl
    · split <;> rfl
  | _ => exact .inl rfl

/-- **Nothing is kept, sent or shown for an envelope that was not authorized at the moment it
ended** — whatever the permissions were when it arrived or while it waited. -/
theorem ended_authorized {s s' : S} {d : Done} (h : Ended s s' d) {c : Conv} {b : Bool} (hv : d.verdict = .accept c b) :
    authorized s.perms d.msg c b = true :=
  judge_authorized _ _ d.refreshed _ _ (by rw [← h.verdict, hv])

/-- **Not on an older group**: let in on a group older than it names only if the group had just
been refreshed for it, or could not be more than `refreshAttempts` times. -/
theorem ended_current {s s' : S} {d : Done} (h : Ended s s' d) (ha : d.verdict.accepted = true)
    (hk : d.msg.kind = .message ∨ d.msg.kind = .update ∨ d.msg.kind = .story) (g rev : Nat) (hg : d.msg.group = some (g, rev)) :
    (∃ st, s.perms.group g = some st ∧ rev ≤ st.rev) ∨ s.fresh = some d.msg.id ∨
      ∃ e ∈ s.queue, e.msg = d.msg ∧ refreshAttempts < e.attempts := by
  rw [h.verdict] at ha
  rcases judge_current _ _ _ ha hk g rev hg with h1 | h1
  · exact .inl h1
  · obtain ⟨e, he, hm, hr⟩ := h.cached
    rw [hr] at h1
    simp at h1
    rcases h1 with h1 | h1
    · exact .inr (.inl h1)
    · exact .inr (.inr ⟨e, he, hm, h1⟩)

/-- **Nothing is judged while a group is being refreshed.** -/
theorem waiting_holds (s : S) (id : Nat) (h : s.waiting.isSome = true) : step s (.process id) = s := by
  simp [step, h]

/-! ## Permission changes over a whole run -/

/-- The permissions a step leaves. -/
def keeps (P : Perms → Prop) (s : S) : Ev → Prop
  | .perms p => P p
  | .refreshed (some st) => ∀ w, s.waiting = some w → P (setGroup s.perms w.2 st)
  | _ => True

/-- Every step of a run keeps `P`. -/
def Keeps (P : Perms → Prop) : S → List Ev → Prop
  | _, [] => True
  | s, e :: es => keeps P s e ∧ Keeps P (step s e) es

theorem step_keeps {P : Perms → Prop} {s : S} {e : Ev} (hp : P s.perms) (hk : keeps P s e) : P (step s e).perms := by
  cases e with
  | process id =>
    simp only [step]
    split
    · exact hp
    · split
      · simp only [judged]; split <;> exact hp
      · exact hp
  | refreshed a =>
    simp only [step]
    split
    · exact hp
    · rename_i id g hw
      cases a with
      | none => exact hp
      | some st => exact hk (id, g) hw
  | perms p => exact hk
  | _ => exact hp

/-- While `P` is kept, everything that ends is judged on permissions with `P`. -/
theorem run_done {P : Perms → Prop} : ∀ (evs : List Ev) (s : S), P s.perms → Keeps P s evs →
    ∃ new, (run s evs).done = new ++ s.done ∧ ∀ d ∈ new, P d.perms ∧ d.verdict = judge d.perms d.msg d.refreshed
  | [], s, _, _ => ⟨[], rfl, by simp⟩
  | e :: es, s, hp, hk => by
    obtain ⟨new, hn, hall⟩ := run_done es (step s e) (step_keeps hp hk.1) hk.2
    have hr : run s (e :: es) = run (step s e) es := rfl
    rcases step_done s e with h | ⟨d, h, hd, _⟩
    · exact ⟨new, by rw [hr, hn, h], hall⟩
    · refine ⟨new ++ [d], by rw [hr, hn, h]; simp, fun x hx => ?_⟩
      rcases List.mem_append.mp hx with hx | hx
      · exact hall x hx
      · simp at hx; subst hx
        rw [hd.perms]; exact ⟨hp, hd.verdict⟩

/-- **Once a contact is blocked, nothing of theirs gets in until they are unblocked**: not what
arrived before and was still cached, waiting for its group, or tried again after a restart. -/
theorem blocked_stays_out (a : Nat) (ha : a ≠ 0) (s : S) (evs : List Ev) (hb : isBlocked s.perms a = true)
    (hk : Keeps (isBlocked · a = true) s evs) :
    ∃ new, (run s evs).done = new ++ s.done ∧ ∀ d ∈ new, d.msg.src = a → d.verdict.accepted = false := by
  obtain ⟨new, hn, hall⟩ := run_done evs s hb hk
  refine ⟨new, hn, fun d hd hsrc => ?_⟩
  obtain ⟨hp, hv⟩ := hall d hd
  cases hd' : d.verdict with
  | accept c b =>
    have := judge_authorized _ _ _ _ _ (hv.symm.trans hd')
    unfold authorized at this
    rw [hsrc, hp] at this
    simp [ha] at this
  | _ => rfl

theorem authorized_posts (p : Perms) (m : Msg) (g : Nat) (b : Bool)
    (h : authorized p m (.group g) b = true) (hk : m.kind = .message ∨ m.kind = .update ∨ m.kind = .story) :
    postable p g m.src = true := by
  unfold authorized at h
  cases hg : m.group with
  | none => rcases hk with hk | hk | hk <;> simp [hg, hk] at h
  | some x =>
    rcases hk with hk | hk | hk <;> simp only [hg, hk, Bool.and_eq_true] at h <;> grind

/-- Whether `a` may post into `g`, as far as the stored group says. -/
def shut (g a : Nat) (p : Perms) : Prop := postable p g a = false

/-- **Once someone may not post into a group, nothing of theirs is let into it until they may
again** — they were removed or left, we were or did, it was blocked or terminated, or only its
administrators may post and they no longer are one. -/
theorem shut_stays_out (g a : Nat) (s : S) (evs : List Ev) (h : shut g a s.perms) (hk : Keeps (shut g a) s evs) :
    ∃ new, (run s evs).done = new ++ s.done ∧ ∀ d ∈ new, d.msg.src = a →
      (d.msg.kind = .message ∨ d.msg.kind = .update ∨ d.msg.kind = .story) → ∀ b, d.verdict ≠ .accept (.group g) b := by
  obtain ⟨new, hn, hall⟩ := run_done evs s h hk
  refine ⟨new, hn, fun d hd hsrc hkind b hv => ?_⟩
  obtain ⟨hp, hj⟩ := hall d hd
  have hau := judge_authorized _ _ _ _ _ (hj.symm.trans hv)
  unfold shut at hp
  have hpost := authorized_posts _ _ _ _ hau hkind
  rw [hsrc, hp] at hpost
  exact absurd hpost (by decide)

/-! ## Each envelope ends once -/

def ids (s : S) : List Nat := s.queue.map (·.msg.id) ++ s.done.map (·.msg.id)

/-- Every envelope that arrived is cached or has ended; not both, and not twice. -/
def Once (s : S) : Prop := (ids s).Nodup ∧ ∀ i, i ∈ ids s ↔ i < s.next

theorem once_perm {s s' : S} (h : Once s) (hn : s'.next = s.next) (hp : (ids s').Perm (ids s)) : Once s' :=
  ⟨hp.nodup_iff.mpr h.1, fun i => by rw [hp.mem_iff, hn]; exact h.2 i⟩

theorem ended_perm {s s' : S} {d : Done} (hnd : (ids s).Nodup) (h : Ended s s' d) (hd : s'.done = d :: s.done) : (ids s').Perm (ids s) := by
  obtain ⟨e, he, hm, _⟩ := h.cached
  unfold ids
  rw [h.gone, hd, List.map_cons]
  refine List.perm_middle.trans ?_
  rw [← List.cons_append]
  refine List.Perm.append_right _ ?_
  have hq : (s.queue.map (·.msg.id)).Nodup := (List.nodup_append.mp hnd).1
  rw [← hm]
  have hf : (s.queue.filter (·.msg.id != e.msg.id)).map (·.msg.id) = (s.queue.map (·.msg.id)).filter (· != e.msg.id) := by
    rw [List.filter_map]; rfl
  have hmem : e.msg.id ∈ s.queue.map (·.msg.id) := List.mem_map_of_mem he
  rw [hf, ← hq.erase_eq_filter]
  exact (List.perm_cons_erase hmem).symm

theorem step_once (s : S) (e : Ev) (h : Once s) : Once (step s e) := by
  rcases step_done s e with hd | ⟨d, hd, hend, hn⟩
  · cases e with
    | arrive m =>
      constructor
      · simp only [ids, step, List.map_append, List.map_cons, List.map_nil]
        have hp : (s.queue.map (·.msg.id) ++ [s.next] ++ s.done.map (·.msg.id)).Perm (s.next :: ids s) := by
          rw [List.append_assoc]; exact List.perm_middle
        rw [hp.nodup_iff, List.nodup_cons]
        exact ⟨fun hc => Nat.lt_irrefl _ ((h.2 _).mp hc), h.1⟩
      · intro i
        have := h.2 i
        simp only [ids, step, List.map_append, List.map_cons, List.map_nil, List.mem_append, List.mem_singleton] at this ⊢
        constructor
        · rintro ((h1 | h1) | h1)
          · exact Nat.lt_succ_of_lt (this.mp (.inl h1))
          · exact h1 ▸ Nat.lt_succ_self _
          · exact Nat.lt_succ_of_lt (this.mp (.inr h1))
        · intro h1
          rcases Nat.lt_succ_iff_lt_or_eq.mp h1 with h1 | h1
          · rcases this.mpr h1 with h1 | h1
            · exact .inl (.inl h1)
            · exact .inr h1
          · exact .inl (.inr h1)
    | process id =>
      have hs : ids (step s (.process id)) = ids s ∧ (step s (.process id)).next = s.next := by
        simp only [step] at hd ⊢
        split
        · exact ⟨rfl, rfl⟩
        · rename_i hw
          rw [ite_eq_right hw] at hd
          split
          · rename_i e he
            simp only [he, judged] at hd ⊢
            split
            · exact ⟨rfl, rfl⟩
            · rename_i hv
              split at hd
              · rename_i g hv'; exact absurd hv' (hv g)
              · simp at hd
          · exact ⟨rfl, rfl⟩
      exact once_perm h hs.2 (hs.1 ▸ .refl _)
    | refreshed a =>
      refine once_perm h ?_ ?_ <;> simp only [step]
      · split
        · rfl
        · split <;> rfl
      · split
        · exact .refl _
        · split
          · rename_i id _ _ _
            have : (s.queue.map fun e => if e.msg.id == id then { e with attempts := e.attempts + 1 } else e).map (·.msg.id) =
                s.queue.map (·.msg.id) := by
              rw [List.map_map]
              refine List.map_congr_left fun x _ => ?_
              simp only [Function.comp]; split <;> rfl
            simp only [ids, this]
            exact .refl _
          · exact .refl _
    | wake id => exact once_perm h rfl (.refl _)
    | restart => exact once_perm h rfl (.refl _)
    | perms p => exact once_perm h rfl (.refl _)
  · exact once_perm h hn (ended_perm h.1 hend hd)

/-- **Each envelope ends at most once, and none is lost**: what was acknowledged is cached until
it ends, through refreshes, failures and restarts. -/
theorem reach_once {s : S} (h : Reach s) : Once s := by
  induction h with
  | init p => exact ⟨by simp [ids, S.init], by simp [ids, S.init]⟩
  | step e _ ih => exact step_once _ e ih

/-- An envelope that ended is never judged again. -/
theorem ended_not_again {s : S} (h : Reach s) (d d' : Done) (hd : d ∈ s.done) (e : Ev) (he : (step s e).done = d' :: s.done) :
    d'.msg.id ≠ d.msg.id := by
  have hn := (reach_once (.step e h)).1
  unfold ids at hn
  rw [he] at hn
  have := (List.nodup_append.mp hn).2.1
  simp only [List.map_cons, List.nodup_cons] at this
  intro heq
  exact this.1 (heq ▸ List.mem_map_of_mem hd)

end Receive
