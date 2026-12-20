import CallBoundary.Model

/-! Call-link signaling for one room. Cryptographic verification is a trusted
input. The roster comes from the calling endpoint, independently of issuance.
A command asking for approval is distinct from observing a joined participant. -/
namespace CallBoundary.Admission

abbrev Audience := List Nat

def distinct (xs : Audience) : Bool :=
  !xs.isEmpty && xs.length ≤ 4096 && decide xs.Nodup

structure Cache where
  epoch : Nat := 0
  members : Audience := []
  valid : Bool := false
  deriving Repr, DecidableEq

/-- An undecodable header or malformed member list fails before the epoch
comparison. A decoded older response is ignored. A failed verification
disables lookup, retaining previously checked members for same-epoch repair. -/
def update (c : Cache) (now expiry : Nat) (users : Audience) (verified : Bool) : Cache :=
  if !distinct users then { c with valid := false }
  else if expiry < c.epoch then c
  else if expiry ≤ now || !verified then { c with valid := false }
  else
    let merged := if expiry == c.epoch then (users ++ c.members).eraseDups else users
    if merged.length > 4096 then {} else ⟨expiry, merged, true⟩

def covered (c : Cache) (now : Nat) (users : Audience) : Bool :=
  c.valid && now < c.epoch && distinct users && users.all (c.members.contains ·)

structure State where
  now : Nat := 0
  joined : Bool := false
  roster : Audience := []
  cache : Cache := {}
  /-- One captured authorization closure. It stays retired until another capture. -/
  held : Option Audience := none
  deriving Repr

def eligible (s : State) (users : Audience) : Bool :=
  s.joined && distinct users && users.all (fun a => a != selfId && s.roster.contains a)

inductive Route | refuse | individual | grouped
  deriving DecidableEq, Repr

def route (s : State) (roomMatches : Bool) (users : Audience) : Route :=
  if roomMatches && eligible s users then
    if covered s.cache s.now users then .grouped else .individual
  else .refuse

inductive Decision | approve | deny | remove | block
  deriving Repr, DecidableEq

inductive Event
  | request (decision : Decision) (user : Nat)
  | joined
  | roster (users : Audience)
  | issue (expiry : Nat) (users : Audience) (verified : Bool)
  | malformed
  | clear
  | hold (users : Audience)
  | advance (days : Nat)
  | leave
  deriving Repr

def step (s : State) : Event → State
  | .request _ _ => s
  | .joined => { s with joined := true }
  | .roster users =>
    { s with roster := users, held := s.held.filter fun ids => ids.all (users.contains ·) }
  | .issue date users ok => { s with cache := update s.cache s.now date users ok }
  | .malformed => { s with cache.valid := false }
  | .clear => { s with cache := {} }
  | .hold users => { s with held := if eligible s users then some users else none }
  | .advance days => { s with now := s.now + days }
  | .leave => { now := s.now }

theorem exact_group (s : State) (room : Bool) (ids : Audience) :
    route s room ids = .grouped ↔
    room = true ∧ s.joined = true ∧ distinct ids = true ∧
    (∀ a ∈ ids, a ≠ selfId ∧ a ∈ s.roster) ∧ s.cache.valid = true ∧
    s.now < s.cache.epoch ∧ (∀ a ∈ ids, a ∈ s.cache.members) := by
  simp [route, eligible, covered, and_assoc]
  grind

theorem fallback (s : State) (room : Bool) (ids : Audience) :
    route s room ids = .individual ↔
    room = true ∧ eligible s ids = true ∧ covered s.cache s.now ids = false := by
  cases room <;> cases a : eligible s ids <;> cases b : covered s.cache s.now ids <;>
    simp [route, a, b]

theorem pending (s : State) (h : s.joined = false) (ids : Audience) :
    route s true ids = .refuse := by simp [route, eligible, h]

theorem outside_roster (s : State) (ids : Audience) (a : Nat) (requested : a ∈ ids)
    (absent : a ∉ s.roster) : route s true ids = .refuse := by
  have no : eligible s ids ≠ true := by
    intro yes
    simp [eligible] at yes
    exact absent (yes.2 a requested).2
  simp [route, no]

theorem older_ignored (c : Cache) (now date : Nat) (ids : Audience) (ok : Bool)
    (shape : distinct ids = true) (older : date < c.epoch) :
    update c now date ids ok = c := by simp [update, shape, older]

theorem replacement (c : Cache) (now date : Nat) (ids : Audience)
    (shape : distinct ids = true) (newer : c.epoch < date) (future : now < date) :
    update c now date ids true = ⟨date, ids, true⟩ := by
  have len := (by simpa [distinct] using shape : (ids ≠ [] ∧ ids.length ≤ 4096) ∧ ids.Nodup)
  simp [update, shape, Nat.not_lt_of_ge (Nat.le_of_lt newer), Nat.not_le_of_lt future,
        Nat.ne_of_gt newer, Nat.not_lt_of_ge len.1.2]

theorem failed_verification (c : Cache) (now date : Nat) (ids audience : Audience)
    (fresh : c.epoch ≤ date) :
    covered (update c now date ids false) now audience = false := by
  unfold update
  split <;> simp [covered, Nat.not_lt_of_ge fresh]

theorem expiry (s : State) (ids : Audience) (due : s.cache.epoch ≤ s.now) :
    route s true ids ≠ .grouped := by
  intro yes
  exact Nat.not_lt_of_ge due ((exact_group ..).mp yes).2.2.2.2.2.1

theorem removal (s : State) (held new : Audience) (a : Nat)
    (captured : s.held = some held) (target : a ∈ held) (absent : a ∉ new) :
    (step s (.roster new)).held = none := by
  simp [step, captured, Option.filter]
  exact ⟨a, target, absent⟩

def noCapture : Event → Bool | .hold _ => false | _ => true

theorem no_revival (s : State) (es : List Event) (retired : s.held = none)
    (later : es.all noCapture = true) : (es.foldl step s).held = none := by
  induction es generalizing s with
  | nil => exact retired
  | cons e es ih =>
    simp only [List.all_cons, Bool.and_eq_true] at later
    exact ih _ (by cases e <;> simp_all [step, noCapture]) later.2

theorem leave_clears (s : State) :
    (step s .leave).cache = {} ∧ (step s .leave).held = none ∧ (step s .leave).roster = [] := by
  simp [step]

theorem incremental (c : Cache) (now : Nat) (ids : Audience) (shape : distinct ids = true)
    (future : now < c.epoch) (fits : (ids ++ c.members).eraseDups.length ≤ 4096) (a : Nat) :
    a ∈ (update c now c.epoch ids true).members ↔ a ∈ ids ∨ a ∈ c.members := by
  simp [update, shape, Nat.not_le_of_lt future, Nat.not_lt_of_ge fits, List.mem_eraseDups]

def stored (c : Cache) (date a : Nat) : Prop := c.epoch = date ∧ a ∈ c.members

theorem update_origin (c : Cache) (now expiry : Nat) (ids : Audience) (ok : Bool) (date a : Nat)
    (mem : stored (update c now expiry ids ok) date a) :
    stored c date a ∨ (ok = true ∧ expiry = date ∧ a ∈ ids ∧ now < expiry) := by
  simp only [stored, update] at mem
  repeat' split at mem
  all_goals simp [stored, List.mem_eraseDups] at * <;> grind

def supplied (e : Event) (date a : Nat) : Prop :=
  ∃ ids, e = .issue date ids true ∧ a ∈ ids

theorem step_origin (s : State) (e : Event) (date a : Nat)
    (mem : stored (step s e).cache date a) :
    stored s.cache date a ∨ supplied e date a := by
  cases e with
  | issue d users ok =>
    rcases update_origin s.cache s.now d users ok date a mem with h | ⟨rfl,rfl,ha,_⟩
    · exact .inl h
    · exact .inr ⟨users, rfl, ha⟩
  | _ => simp [step, stored] at mem ⊢ <;> exact .inl mem

theorem history (s : State) (es : List Event) (date a : Nat)
    (mem : stored (es.foldl step s).cache date a) :
    stored s.cache date a ∨ ∃ e ∈ es, supplied e date a := by
  induction es generalizing s with
  | nil => exact .inl mem
  | cons e es ih =>
    rcases ih (step s e) mem with h | ⟨x,hx,p⟩
    · rcases step_origin _ _ _ _ h with old | new
      · exact .inl old
      · exact .inr ⟨e, by simp, new⟩
    · exact .inr ⟨x, List.mem_cons_of_mem _ hx, p⟩

theorem grouped_origin (es : List Event) (ids : Audience)
    (ok : route (es.foldl step {}) true ids = .grouped) :
    ∀ a ∈ ids, ∃ e ∈ es, supplied e (es.foldl step ({} : State)).cache.epoch a := by
  intro a ha
  have member := ((exact_group ..).mp ok).2.2.2.2.2.2 a ha
  rcases history {} es _ a ⟨rfl, member⟩ with bad | good
  · simp [stored] at bad
  · exact good

/-! A specification for one approval-required conference. Each modeled
guest has one device. The client does not infer a confirmation from an
outgoing admin request. The SFU supplies the next roster separately. -/
namespace Lobby

inductive Status | pending | joined | denied | removed | blocked
  deriving Repr, DecidableEq

def confirm : Status → Decision → Status
  | .pending, .approve => .joined
  | .pending, .deny => .denied
  | .joined, .remove => .removed
  | .joined, .block => .blocked
  | prior, _ => prior

abbrev Guests := Nat → Status

def change (guests : Guests) (who : Nat) (d : Decision) : Guests :=
  fun a => if a = who then confirm (guests a) d else guests a

def roster (guests : Guests) (clients : Audience) :=
  clients.filter fun a => guests a == .joined

def canIssue (guests : Guests) (ids : Audience) :=
  distinct ids && ids.all (fun a => guests a == .joined)

theorem request_alone (s : State) (d : Decision) (a : Nat) :
    step s (.request d a) = s := rfl

theorem approval_required (prior : Status) (d : Decision) (waiting : prior ≠ .joined)
    (nowJoined : confirm prior d = .joined) : prior = .pending ∧ d = .approve := by
  cases prior <;> cases d <;> simp_all [confirm]

theorem issued_to_joined (g : Guests) (ids : Audience) (yes : canIssue g ids = true) :
    ∀ a ∈ ids, g a = .joined := by simp [canIssue] at yes; exact yes.2

theorem withdrawal (s : State) (g : Guests) (clients ids : Audience) (a : Nat)
    (target : a ∈ ids) (out : g a ≠ .joined) :
    route (step s (.roster (roster g clients))) true ids = .refuse := by
  apply outside_roster _ _ a target
  simp [step, roster, out]

theorem blocked_stays_out (later : List Decision) :
    later.foldl confirm .blocked = .blocked := by
  induction later with
  | nil => rfl
  | cons d _ ih => cases d <;> exact ih

end Lobby
end CallBoundary.Admission
