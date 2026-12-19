import Send.Submission

/-!
The non-self, outgoing part of LibSignalClient.IdentityKeyStore. This describes the
host callbacks on well-formed rows. The vendor implementation and ABI are external.
-/
namespace Send.Submission

def storedKey (s : Identity.S) (peer : Nat) : Option Nat :=
  (s.rows peer).map (·.key)

/-- isTrustedIdentity(direction: .sending) permits initial establishment. -/
def trustedForSending (s : Identity.S) (peer key : Nat) : Bool :=
  match s.rows peer with
  | none => true
  | some r => r.key == key && !r.needsReview

theorem first_contact (s : Identity.S) (h : Held) (missing : s.rows h.peer = none) :
    trustedForSending s h.peer h.key = true ∧ sameIdentity s h = false ∧
    sameIdentity (Identity.saveKey h.peer h.key s) h = true := by
  simp [trustedForSending, sameIdentity, missing, Identity.saveKey, Identity.Row.trusted,
    Identity.Row.needsApproval]

/-- A callback allowing establishment doesn't by itself authorize a held request. -/
theorem persisted_and_trusted (s : Identity.S) (h : Held) :
    sameIdentity s h = true ↔
      storedKey s h.peer = some h.key ∧ trustedForSending s h.peer h.key = true := by
  cases e : s.rows h.peer with
  | none => simp [sameIdentity, e, storedKey]
  | some r =>
    by_cases hk : r.key = h.key <;>
      simp [sameIdentity, e, storedKey, trustedForSending, Identity.Row.needsReview,
        Identity.Row.trusted, hk]

/-- The earlier key may be held across any number of changes. Equality here
means the key at submission still matches, without assuming an unchanged history. -/
theorem submission_preserves_key (c : Context) (before : Identity.S) (v : View) (h : Held)
    (captured : storedKey before h.peer = some h.key)
    (ok : permits c v h = true) :
    storedKey v.identity h.peer = storedKey before h.peer ∧
    trustedForSending v.identity h.peer h.key = true := by
  rw [captured]
  simp only [permits, Bool.and_eq_true] at ok
  exact (persisted_and_trusted v.identity h).mp ok.2

end Send.Submission
