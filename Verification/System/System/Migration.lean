namespace SereinSystem.Migration

/-- Observations of core columns before and after additive schema changes. -/
structure Protected where
  account : Nat
  device : Nat
  peerKey : Nat
  verified : Bool
  blocked : Bool
  sharing : Bool
  expiry : Option Nat
  erased : Bool
  removed : Bool
  deriving DecidableEq

structure Store where
  row : Protected
  schema : Nat
  legacyLog : Bool
  lease : Option Nat
  deriving DecidableEq

structure Change where
  version : Nat
  committed : Bool
  lease : Option Nat

/-- The additive migration leaves existing authorities alone. An old log
without an authorization record cannot be upgraded into an authorized one. -/
def migrate (s : Store) (c : Change) : Store :=
  if c.committed && c.version == s.schema + 1 then
    { s with schema := c.version, lease := s.lease.or c.lease }
  else s

def read (s : Store) (now : Nat) : Bool :=
  !s.row.erased && !s.row.removed && !(s.row.expiry.any (fun t => decide (t ≤ now)))

def permits (s : Store) (account device key : Nat) : Bool :=
  s.row.account == account && s.row.device == device && s.row.peerKey == key &&
    s.row.verified && s.row.sharing && !s.row.blocked

theorem unchanged (s : Store) (cs : List Change) :
    (cs.foldl migrate s).row = s.row ∧ (cs.foldl migrate s).legacyLog = s.legacyLog := by
  induction cs generalizing s with
  | nil => simp
  | cons c cs ih =>
    rw [List.foldl_cons]
    obtain ⟨a,b⟩ := ih (migrate s c)
    rw [a,b]
    unfold migrate
    split <;> simp

theorem access (s : Store) (cs : List Change) (a d k start finish : Nat) (time : start ≤ finish) :
    permits (cs.foldl migrate s) a d k = permits s a d k ∧
    (read (cs.foldl migrate s) finish → read s start) := by
  simp only [permits, read, (unchanged s cs).1]
  cases h : s.row.expiry <;> simp <;> grind

theorem retry (s : Store) (c : Change) :
    migrate (migrate s c) c = migrate s c ∧ (c.committed = false → migrate s c = s) := by
  unfold migrate
  split <;> simp_all

end SereinSystem.Migration
