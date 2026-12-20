import CallBoundary.Admission

/-! The additional app-side authorization after the helper picks a route.
Each list is a successfully decoded, unique device-to-ACI map. The response
comes from an app-constructed request using the secret parameters of this
room. Only participants in the response's joined list enter the map. -/
namespace CallBoundary.Roster
open Admission

abbrev Device := Nat × Nat -- demux ID, ACI

structure Report where
  era : Nat
  localDevice : Nat
  devices : List Device

structure Snapshot where
  era : Nat
  joined : List Device
  pending : List Device

def confirms (r : Report) (s : Snapshot) (ids : Audience) : Bool :=
  r.era == s.era && s.joined.contains (r.localDevice, selfId) &&
  distinct ids && !ids.contains selfId &&
  ids.all (fun a => r.devices.any (fun d => d.2 == a)) &&
  r.devices.all (fun d => !ids.contains d.2 || s.joined.contains d) &&
  s.joined.all (fun d => !ids.contains d.2 || r.devices.contains d)

structure Scope where
  version : Nat
  current : Nat
  age : Nat
  retained : Bool

def live (t : Scope) : Bool := t.version == t.current && t.age < 15 && t.retained

def permit (r : Report) (s : Snapshot) (t : Scope) (ids : Audience) :=
  confirms r s ids && live t

def profile (r : Report) (s : Snapshot) (t : Scope) (peer : Nat) (sharing blocked : Bool) :=
  permit r s t [peer] && sharing && !blocked

def submit (st : Admission.State) (r : Report) (s : Snapshot) (t : Scope)
    (room : Bool) (ids : Audience) : Route :=
  if permit r s t ids then route st room ids else .refuse

theorem confirmed_devices (r : Report) (s : Snapshot) (ids : Audience)
    (h : confirms r s ids = true) :
    r.era = s.era ∧ (r.localDevice, selfId) ∈ s.joined ∧
    ∀ a ∈ ids, ∃ d ∈ r.devices, d.2 = a ∧ d ∈ s.joined := by
  simp only [confirms, Bool.and_eq_true, beq_iff_eq, List.contains_iff_mem,
    List.any_eq_true, List.all_eq_true, Bool.or_eq_true] at h
  obtain ⟨⟨⟨⟨⟨⟨era, localId⟩, _⟩, _⟩, reported⟩, checked⟩, _⟩ := h
  refine ⟨era, localId, ?_⟩
  intro a ha
  obtain ⟨d,hd,eq⟩ := reported a ha
  exact ⟨d,hd,eq, (checked d hd).resolve_left (by simpa [eq] using ha)⟩

theorem exact_device_sets (r : Report) (s : Snapshot) (ids : Audience)
    (h : confirms r s ids = true) (d : Device) (who : d.2 ∈ ids) :
    d ∈ r.devices ↔ d ∈ s.joined := by
  simp only [confirms, Bool.and_eq_true, List.all_eq_true, Bool.or_eq_true, List.contains_iff_mem] at h
  exact ⟨fun hd => (h.1.2 d hd).resolve_left (by simpa using who),
         fun hd => (h.2 d hd).resolve_left (by simpa using who)⟩

theorem pending_irrelevant (r : Report) (s : Snapshot) (ids : Audience) (xs : List Device) :
    confirms r { s with pending := xs } ids = confirms r s ids := rfl

theorem both_routes (st : Admission.State) (r : Report) (s : Snapshot) (t : Scope)
    (room : Bool) (ids : Audience) (sent : submit st r s t room ids ≠ .refuse) :
    room = true ∧ eligible st ids = true ∧ confirms r s ids = true ∧ live t = true := by
  unfold submit at sent
  split at sent
  · rename_i ok
    simp [permit] at ok
    unfold route at sent
    split at sent
    · rename_i ready
      simp at ready
      exact ⟨ready.1, ready.2, ok⟩
    · contradiction
  · contradiction

theorem stale_denied (r : Report) (s : Snapshot) (t : Scope) (ids : Audience)
    (stale : t.version ≠ t.current ∨ 15 ≤ t.age ∨ t.retained = false) :
    permit r s t ids = false := by
  rcases stale with v | a | h
  · simp [permit, live, v]
  · simp [permit, live, Nat.not_lt_of_ge a]
  · simp [permit, live, h]

theorem profile_iff (r : Report) (s : Snapshot) (t : Scope) (a : Nat) (sharing blocked : Bool) :
    profile r s t a sharing blocked = true ↔
      confirms r s [a] = true ∧ live t = true ∧ sharing = true ∧ blocked = false := by
  simp [profile, permit, and_assoc]

/-- A confirmed SFU claim, even with valid endorsements, cannot establish
the user's local permission to disclose a profile. -/
theorem server_cannot_grant_profile (r : Report) (s : Snapshot) (t : Scope) (a : Nat) (blocked : Bool) :
    profile r s t a false blocked = false := by simp [profile]

/-- Each observation exercises the report, deferred authorization and local
profile check separately. A remote user can be pending without being joined. -/
def observation (i : Nat) : String :=
  let r : Report := ⟨1,16,[(32,1)]⟩
  let guest : Device := (if i.testBit 2 then 48 else 32, if i.testBit 3 then 2 else 1)
  let s : Snapshot := ⟨if i.testBit 0 then 2 else 1,
    [(16, if i.testBit 1 then 2 else 0)] ++ (if i.testBit 4 then [] else [guest]),
    if i.testBit 4 then [guest] else []⟩
  let t : Scope := ⟨0, if i.testBit 5 then 1 else 0, if i.testBit 6 then 15 else 14, !i.testBit 7⟩
  s!"{confirms r s [1]} {permit r s t [1]} {profile r s t 1 (i.testBit 8) (i.testBit 9)}"

end CallBoundary.Roster
