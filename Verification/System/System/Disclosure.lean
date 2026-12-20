namespace SereinSystem.Disclosure

/-- One ACI projected from an authenticated group change. An invitation
is not membership. Operations are invite, accept, promote, demote, remove. -/
inductive Role where
  | absent | invited | member | admin
  deriving DecidableEq, Repr

def change (r : Role) (op : Nat) : Role :=
  match r, op with
  | .absent, 0 => .invited
  | .invited, 1 => .member
  | .member, 2 => .admin
  | .admin, 3 => .member
  | .member, 4 | .admin, 4 => .absent
  | _, _ => r

def applyDelta (r : Role) (rev next op : Nat) : Role × Nat :=
  if next = rev + 1 then (change r op, next) else (r, rev)

theorem consecutive (r : Role) (v n op : Nat) (h : n ≠ v + 1) :
    applyDelta r v n op = (r, v) := by simp [applyDelta, h]

theorem promotion (r : Role) (v n op : Nat)
    (was : r ≠ .admin) (h : (applyDelta r v n op).1 = .admin) :
    n = v + 1 ∧ r = .member ∧ op = 2 := by
  unfold applyDelta at h
  split at h
  · simp only [change] at h
    split at h <;> grind
  · simp_all

theorem removed (v : Nat) :
    applyDelta .admin v (v+1) 4 = (.absent, v+1) ∧
    applyDelta .absent v (v+1) 0 = (.invited, v+1) ∧
    applyDelta .invited v (v+1) 2 = (.invited, v+1) := by simp [applyDelta, change]

/-- The sealed audience must equal the transport audience. Issuance and
recipient verification are supplied by libsignal. Time is in seconds. -/
def token (revision live now expiration : Nat) (roster sealed sent : List Nat) : Bool :=
  revision == live && now + 7200 < expiration && expiration < now + 172800 &&
    !sent.isEmpty && sealed == sent && sent.all (fun p => roster.contains p)

theorem audience (v l t e : Nat) (r a s : List Nat) (ok : token v l t e r a s = true) :
    v = l ∧ t + 7200 < e ∧ e < t + 172800 ∧ a = s ∧ s ≠ [] ∧ ∀ p ∈ s, p ∈ r := by
  simp [token] at ok
  grind

/-- The key is the capability for the encrypted avatar and profile fields. -/
def profile (owner key allowed blocked hidden : Bool) : Bool :=
  owner && key && allowed && !blocked && !hidden

theorem permission (o k a b h : Bool) (ok : profile o k a b h = true) :
    o = true ∧ k = true ∧ a = true ∧ b = false ∧ h = false := by
  simp [profile] at ok
  grind

structure ListGrant where
  active : Bool
  exclusions : Bool
  listed : Bool
  connected : Bool
  replies : Bool

def eligible (g : ListGrant) : Bool :=
  g.active && (if g.exclusions then g.connected && !g.listed else g.listed)

def story (blocked deleted reply : Bool) (start now : Nat) (plans : List ListGrant) : Bool :=
  !blocked && !deleted && now < start + 86400000 &&
    plans.any (fun g => eligible g && (!reply || g.replies))

theorem live_grant (b d reply : Bool) (s t : Nat) (xs : List ListGrant)
    (ok : story b d reply s t xs = true) :
    b = false ∧ d = false ∧ t < s + 86400000 ∧
    ∃ g ∈ xs, eligible g = true ∧ (reply = true → g.replies = true) := by
  simp [story] at ok
  obtain ⟨⟨⟨hb, hd⟩, ht⟩, g, hg, he, hr⟩ := ok
  exact ⟨hb, hd, ht, g, hg, he, by grind⟩

theorem excluded (a c r : Bool) : eligible ⟨a, true, true, c, r⟩ = false := by simp [eligible]

/-- A destination is exclusive. The model observes publication, not temporary files. -/
def publish (old : Option Nat) (owner cancelled : Bool) (built current : Nat) : Option Nat :=
  if old.isNone && owner && !cancelled && built == current then some built else old

theorem fresh_export (old : Option Nat) (o c : Bool) (b v : Nat) (h : publish old o c b v ≠ old) :
    old = none ∧ o = true ∧ c = false ∧ b = v ∧ publish old o c b v = some v := by
  unfold publish at *
  split <;> simp_all <;> grind

end SereinSystem.Disclosure
