import CallBoundary.Roster

/-! Local authority at the Signal, SFU and capture boundaries. Real key
material is opaque. Each rotation installs the previously announced key. -/
namespace CallBoundary.Session

structure Evidence where
  encryptedIdentity : Bool
  addressed : Bool
  fresh : Bool
  sameRoom : Bool
  sameDevice : Bool
  complete : Bool
  identityCurrent : Bool
  membershipCurrent : Bool

def corroborated (w : Evidence) : Bool :=
  w.encryptedIdentity && w.addressed && w.fresh && w.sameRoom && w.sameDevice &&
  w.complete && w.identityCurrent && w.membershipCurrent

def disclose (w : Evidence) (r : Roster.Report) (s : Roster.Snapshot)
    (t : Roster.Scope) (a : Nat) (sharing blocked : Bool) :=
  corroborated w && Roster.profile r s t a sharing blocked

theorem disclosure_requires_both (w r s t a sharing blocked)
    (ok : disclose w r s t a sharing blocked = true) :
    corroborated w = true ∧ Roster.confirms r s [a] = true ∧
    Roster.live t = true ∧ sharing = true ∧ blocked = false := by
  simpa only [disclose, Bool.and_eq_true, Roster.profile_iff] using ok

theorem signal_required (w : Evidence) (r s t a sharing blocked)
    (absent : w.encryptedIdentity = false ∨ w.sameRoom = false ∨ w.sameDevice = false ∨
              w.identityCurrent = false ∨ w.membershipCurrent = false) :
    disclose w r s t a sharing blocked = false := by
  rcases absent with h|h|h|h|h <;> simp [disclose, corroborated, h]

/-- The extra constraint on the helper's room-bound key request. -/
def keyAllowed (joined complete sameRoom : Bool) (localId sender : Nat) :=
  joined && complete && sameRoom && localId != 0 && localId % 16 == 0 && sender == localId

theorem key_exact (j c r l d) : keyAllowed j c r l d = true ↔
    j = true ∧ c = true ∧ r = true ∧ l ≠ 0 ∧ l % 16 = 0 ∧ d = l := by
  simp [keyAllowed, and_assoc]

/-- At most one outstanding app roster read has authority to publish.
Starting a newer read or revoking the local generation retires the old one. -/
structure Read where
  version : Nat
  ready : Bool
  deriving DecidableEq

def beginRead (r : Read) : Read := ⟨r.version + 1, false⟩
def finishRead (r : Read) (v : Nat) (agrees : Bool) : Read :=
  if r.version = v then { r with ready := agrees } else r

theorem superseded (r : Read) (ok : Bool) :
    finishRead (beginRead r) r.version ok = beginRead r := by
  simp [finishRead, beginRead]

theorem conflict (r : Read) :
    (finishRead r r.version false).ready = false := by simp [finishRead]

/-- No sequence of delayed completions from a retired generation restores
permission after a conflicting response or call replacement. -/
theorem old_replies (r : Read) (replies : List (Nat × Bool))
    (old : ∀ p ∈ replies, p.1 < r.version) :
    replies.foldl (fun s p => finishRead s p.1 p.2) r = r := by
  induction replies with
  | nil => rfl
  | cons p tail ih =>
    have earlier := old p (by simp)
    have ignored : finishRead r p.1 p.2 = r := by
      simp [finishRead, Nat.ne_of_gt earlier]
    rw [List.foldl_cons, ignored]
    exact ih fun q h => old q (List.mem_cons_of_mem _ h)

structure Controls where
  admitted : Bool
  peers : Bool
  connected : Bool
  ended : Bool
  live : Bool
  microphone : Bool
  video : Bool
  presenting : Bool

def active (c : Controls) := c.admitted && c.peers && c.connected && !c.ended && c.live
def audio (c : Controls) := active c && c.microphone
def camera (c : Controls) := active c && c.video && !c.presenting
def screen (c : Controls) := active c && c.video && c.presenting

theorem silence (c : Controls) (off : c.admitted = false ∨ c.peers = false ∨
    c.connected = false ∨ c.ended = true ∨ c.live = false) :
    audio c = false ∧ camera c = false ∧ screen c = false := by
  rcases off with h|h|h|h|h <;> simp [audio, camera, screen, active, h]

theorem local_consent (c : Controls) :
    (audio c = true → c.microphone = true) ∧ (camera c = true → c.video = true ∧ c.presenting = false) ∧
    (screen c = true → c.video = true ∧ c.presenting = true) ∧ ¬(camera c = true ∧ screen c = true) := by
  simp [audio, camera, screen]
  grind

theorem reconnect (c : Controls) :
    let restored := { c with connected := true }
    (audio restored = true → c.microphone = true ∧ c.admitted = true ∧ c.live = true) ∧
    (screen restored = true → c.presenting = true ∧ c.video = true ∧ c.live = true) := by
  simp [audio, screen, active]
  grind

/-- A receiver is indexed by a demux ID. The old owner must still own that
slot at every transition. Only an explicit install can add a receiver. -/
def retain (before after : Option Nat) (installed : Bool) :=
  installed && after.isSome && before == after

theorem receiver_revoked (before after : Option Nat) (installed : Bool)
    (lost : after = none ∨ before ≠ after) : retain before after installed = false := by
  rcases lost with h|h <;> simp [retain, h]

theorem receiver_stays_revoked (updates : List (Option Nat × Option Nat)) :
    updates.foldl (fun live p => retain p.1 p.2 live) false = false := by
  induction updates with
  | nil => rfl
  | cons p tail ih => exact ih

/-- Times are milliseconds. Generation counts rotations, not ratchet steps.
The pending key is a fresh generation whose disclosure precedes activation. -/
structure Keys where
  generation : Nat := 0
  ratchet : Nat := 0
  due : Option Nat := none
  again : Bool := false
  deriving DecidableEq, Repr

def change (k : Keys) (now : Nat) (added lost : Bool) : Keys :=
  let next := if added then { k with ratchet := (k.ratchet + 1) % 256 } else k
  if lost then
    if next.due.isSome then { next with again := true }
    else { next with due := some (now + 5000), again := false }
  else next

def tick (k : Keys) (now : Nat) : Keys :=
  if k.due.any (· ≤ now) then
    ⟨k.generation + 1, 0, if k.again then some (now + 5000) else none, false⟩
  else k

theorem addition_advances (k : Keys) (now : Nat) :
    (change k now true false).ratchet = (k.ratchet + 1) % 256 := rfl

theorem departure (k : Keys) (now : Nat) (first : k.due = none) (added : Bool) :
    (change k now added true).due = some (now + 5000) ∧
    (tick (change k now added true) (now + 5000)).generation = k.generation + 1 := by
  cases added <;> simp [change, tick, first]

theorem before_due (k : Keys) (now d : Nat) (due : k.due = some d) (early : now < d) :
    tick k now = k := by simp [tick, due, Nat.not_le_of_lt early]

theorem overlapping (k : Keys) (d left now : Nat) (scheduled : k.due = some d)
    (ready : d ≤ now) (added : Bool) :
    let next := tick (change k left added true) now
    next.due = some (now + 5000) ∧ (tick next (now + 5000)).generation = k.generation + 2 := by
  cases added <;> simp [change, tick, scheduled, ready]

def controlsCase (i : Nat) : String :=
  let c : Controls := ⟨i.testBit 0, i.testBit 1, i.testBit 2, i.testBit 3,
    i.testBit 4, i.testBit 5, i.testBit 6, i.testBit 7⟩
  s!"{audio c} {camera c} {screen c}"

def evidenceCase (i : Nat) : String :=
  let w : Evidence := ⟨!i.testBit 0,!i.testBit 1,!i.testBit 2,!i.testBit 3,
    !i.testBit 4,!i.testBit 5,!i.testBit 6,!i.testBit 7⟩
  s!"{corroborated w} {keyAllowed (!i.testBit 0) (!i.testBit 5) (!i.testBit 3) 16 (if i.testBit 4 then 32 else 16)}"

/-- Fixed device labels. Replacements can retain the same account. -/
def roster (mask : Nat) : List (Nat × Nat) :=
  (if mask.testBit 0 then [(16,1)] else []) ++
  (if mask.testBit 1 then [(32,1)] else []) ++
  (if mask.testBit 2 then [(48,2)] else [])

def keysCase (seed : Nat) : String := Id.run do
  let mut k : Keys := {}
  let mut before : List (Nat × Nat) := []
  let mut out := []
  let mut now := 0
  let mut n := seed.toUInt64
  for i in [0:32] do
    n := n * 6364136223846793005 + 1442695040888963407
    let mask := (n >>> 32).toNat % 8
    let elapsed := [0,1,4999,5000,5001][n.toNat % 5]!
    now := now + elapsed
    let fresh := i == 16
    if fresh then
      k := {}
      before := []
    k := tick k now
    let after := roster mask
    k := change k now (after.any (!before.contains ·)) (before.any (!after.contains ·))
    before := after
    out := s!"{mask}.{elapsed}.{k.generation}.{k.ratchet}.{k.due.isSome}" :: out
  return " ".intercalate out.reverse

end CallBoundary.Session
