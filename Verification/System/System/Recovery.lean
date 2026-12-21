namespace SereinSystem.Recovery

/-- Owner abstracts linked credentials, not the visible phone number. The transfer
identifier includes both the provisioned key and the archive checkpoint. -/
structure Disk where
  owner : Nat
  pending : Option Nat
  history : List Nat
  acknowledged : List Nat
  deriving DecidableEq

structure Attempt where
  owner : Nat
  transfer : Nat
  frames : List Nat
  authenticated : Bool
  hasAccount : Bool
  cancelled : Bool
  committed : Bool

def canFinish (d : Disk) (a : Attempt) : Bool :=
  d.owner == a.owner && d.pending == some a.transfer && a.authenticated &&
    a.hasAccount && !a.cancelled && a.committed

/-- Only accepted frames are staged. A fatal stream error aborts the transaction. -/
def restore (d : Disk) (a : Attempt) : Disk :=
  if canFinish d a then { d with pending := none, history := d.history ++ a.frames } else d

theorem atomic (d : Disk) (a : Attempt) :
    restore d a = d ∨ (restore d a).history = d.history ++ a.frames ∧
      (restore d a).pending = none ∧ (restore d a).acknowledged = d.acknowledged := by
  unfold restore
  split <;> simp

theorem rollback (d : Disk) (a : Attempt)
    (h : d.owner ≠ a.owner ∨ d.pending ≠ some a.transfer ∨ a.authenticated = false ∨
      a.hasAccount = false ∨ a.cancelled = true ∨ a.committed = false) :
    restore d a = d := by
  unfold restore canFinish
  split <;> simp_all <;> grind

theorem once (d : Disk) (a : Attempt) : restore (restore d a) a = restore d a := by
  by_cases h : canFinish d a = true
  · simp [restore, h]
    simp [canFinish]
  · simp [restore, h]

/-- A held delivery stays at the server. Receipts here denote a durable enqueue. -/
def deliver (d : Disk) (owner id : Nat) : Disk :=
  if d.owner == owner && d.pending.isNone && !d.acknowledged.contains id then
    { d with history := d.history ++ [id], acknowledged := d.acknowledged ++ [id] }
  else d

theorem held (d : Disk) (owner id t : Nat) (h : d.pending = some t) :
    deliver d owner id = d := by simp [deliver, h]

theorem ordered (d : Disk) (a : Attempt) (id : Nat)
    (h : canFinish d a = true) (fresh : id ∉ d.acknowledged) :
    let r := deliver (restore d a) d.owner id
    r.history = d.history ++ a.frames ++ [id] ∧ r.acknowledged = d.acknowledged ++ [id] ∧
    deliver r d.owner id = r := by
  simp [deliver, restore, h, fresh]

/-- A response can finalize only the local manifest it read. -/
def current (owner key base liveOwner liveKey version : Nat) : Bool :=
  owner == liveOwner && key == liveKey && base == version

theorem stale (o k b o' k' v : Nat) (h : o ≠ o' ∨ k ≠ k' ∨ b ≠ v) :
    current o k b o' k' v = false := by simp [current]; grind

structure Contact where
  blocked : Bool
  sharing : Bool
  trusted : Bool
  deriving DecidableEq

/-- Project the upstream BLOCK / ACCEPT / unblock branches. -/
def storageSharing (blocked whitelisted : Bool) := !blocked && whitelisted

def reconcile (sameKey : Bool) (localState remote : Contact) : Contact :=
  ⟨remote.blocked, storageSharing remote.blocked remote.sharing,
   if sameKey then remote.trusted else localState.trusted⟩

theorem privacy_from_record (l r : Contact) (p : Bool) :
    (reconcile p l r).blocked = r.blocked ∧
    ((reconcile p l r).sharing = true ↔ r.blocked = false ∧ r.sharing = true) ∧
    (reconcile true l r).trusted = r.trusted ∧ (reconcile false l r).trusted = l.trusted := by
  simp [reconcile, storageSharing]

end SereinSystem.Recovery
