import System.Swift

namespace SereinSystem.Decisions

def mayRequest (member pending approval : Bool) := !member && !pending && !approval
def promote (member invited : Bool) := !member && invited
def profileKey (self known : Bool) := self || !known
def edit (outgoing deleted sms poll body note recent : Bool) :=
  outgoing && !deleted && !sms && !poll && body && (note || recent)
def deletion (terminated admin isAdmin author : Bool) :=
  !terminated && (if admin then isAdmin else author)
def reaction (deleted single own same member blocked : Bool) :=
  !deleted && !single && (own || (same && member && !blocked))
def receipt (skipped later : Bool) := !skipped && later
def acceptsLinkedSync (sameDevice sameAccount : Bool) := !sameDevice && sameAccount

-- Compare opaque account identifiers only after authentication and decoding.
theorem linked_sync {A : Type} [DecidableEq A] (sender ours : A) (device localDevice : UInt32) :
    acceptsLinkedSync (device == localDevice) (decide (sender = ours)) ↔
      sender = ours ∧ device ≠ localDevice := by
  simp [acceptsLinkedSync,and_comm]

theorem member_rules (m p a : Bool) :
    (mayRequest m p a ↔ m = false ∧ p = false ∧ a = false) ∧
    (promote m p ↔ m = false ∧ p = true) ∧
    (profileKey m p ↔ m = true ∨ p = false) := by simp [mayRequest, promote, profileKey, and_assoc]

theorem edit_rule (o d s p b n r : Bool) :
    edit o d s p b n r ↔ o ∧ ¬d ∧ ¬s ∧ ¬p ∧ b ∧ (n ∨ r) := by simp [edit, and_assoc]

theorem delete_rule (t a m s : Bool) :
    deletion t a m s ↔ ¬t ∧ ((a ∧ m) ∨ (¬a ∧ s)) := by cases a <;> simp [deletion]

theorem reaction_rule (d v l c m b : Bool) :
    reaction d v l c m b ↔ ¬d ∧ ¬v ∧ (l ∨ (c ∧ m ∧ ¬b)) := by simp [reaction, and_assoc]

theorem receipt_rule (s : Bool) (old next : Nat) :
    receipt s (decide (next > old)) ↔ ¬s ∧ old < next := by simp [receipt]

def reviewIdentity (activeAccount activeKey reviewAccount reviewKey peerKey : Bool) :=
  activeAccount && activeKey && reviewAccount && reviewKey && peerKey

def submitIdentity (sameKey needsApproval blocked : Bool) :=
  sameKey && !needsApproval && !blocked

def senderGeneration (present matchesGeneration reset : Bool) :=
  present && matchesGeneration && !reset

def storyAudience (mine exclusions connection listed replies canReply : Bool) :=
  (!replies || canReply) && (if mine && exclusions then connection && !listed else listed)

def manifestBase (owner version sameKey : Bool) :=
  owner && version && sameKey

theorem review_rule (a b c d e : Bool) :
    reviewIdentity a b c d e ↔ a ∧ b ∧ c ∧ d ∧ e := by simp [reviewIdentity,and_assoc]

theorem submission_rule (a b c : Bool) :
    submitIdentity a b c ↔ a ∧ ¬b ∧ ¬c := by simp [submitIdentity,and_assoc]

theorem generation_rule (a b c : Bool) :
    senderGeneration a b c ↔ a ∧ b ∧ ¬c := by simp [senderGeneration,and_assoc]

theorem audience_rule (m e c l r p : Bool) :
    storyAudience m e c l r p ↔ (r → p) ∧ (if m ∧ e then c ∧ ¬l else l = true) := by
  cases r <;> simp [storyAudience] <;> split <;> simp

theorem manifest_rule (a b c : Bool) :
    manifestBase a b c ↔ a ∧ b ∧ c := by simp [manifestBase,and_assoc]

def extra : List Interleaving.Policy := [
  ⟨"reviewIdentity", ["activeAccount","activeKey","reviewAccount","reviewKey","peerKey"],
    fun a => reviewIdentity a[0]! a[1]! a[2]! a[3]! a[4]!⟩,
  ⟨"submitIdentity", ["sameKey","needsApproval","blocked"],
    fun a => submitIdentity a[0]! a[1]! a[2]!⟩,
  ⟨"senderGeneration", ["present","matchesGeneration","reset"],
    fun a => senderGeneration a[0]! a[1]! a[2]!⟩,
  ⟨"storyAudience", ["mine","exclusions","connection","listed","replies","canReply"],
    fun a => storyAudience a[0]! a[1]! a[2]! a[3]! a[4]! a[5]!⟩,
  ⟨"manifestBase", ["owner","version","sameKey"],
    fun a => manifestBase a[0]! a[1]! a[2]!⟩]

def registry : List Interleaving.Policy := extra ++ [
  ⟨"acceptsLinkedSync", ["sameDevice","sameAccount"], fun a => acceptsLinkedSync a[0]! a[1]!⟩,
  ⟨"mayRequest", ["member","pending","approval"], fun a => mayRequest a[0]! a[1]! a[2]!⟩,
  ⟨"promote", ["member","invited"], fun a => promote a[0]! a[1]!⟩,
  ⟨"profileKey", ["selfSource","known"], fun a => profileKey a[0]! a[1]!⟩,
  ⟨"edit", ["outgoing","deleted","sms","poll","body","note","recent"],
    fun a => edit a[0]! a[1]! a[2]! a[3]! a[4]! a[5]! a[6]!⟩,
  ⟨"deletion", ["terminated","admin","isAdmin","author"], fun a => deletion a[0]! a[1]! a[2]! a[3]!⟩,
  ⟨"reaction", ["deleted","single","local","same","member","blocked"],
    fun a => reaction a[0]! a[1]! a[2]! a[3]! a[4]! a[5]!⟩,
  ⟨"receipt", ["skipped","later"], fun a => receipt a[0]! a[1]!⟩]

def swift := "\nextension Transitions {\n" ++ String.intercalate "\n" (registry.map Interleaving.emit) ++ "}\n"

-- The very same arity and label order drive Swift, native inputs and
-- kernel reductions of both emitted entry points. The expected answer
-- always calls the named Lean definition, independently of the optimizer.
def linkedCases : String := String.join <| extra.flatMap fun p =>
  let vars := (List.range p.labels.length).map (fun n => "arg" ++ toString n)
  let names := String.intercalate " " vars
  let regs := String.intercalate " " ((vars.map fun v => "(bit " ++ v ++ ")") ++
    List.replicate (7 - vars.length) "0")
  let splitInputs := String.intercalate " <;> " (vars.map fun v => "cases " ++ v)
  [p.name,p.name ++ "Body"].map fun entry =>
    "theorem " ++ entry ++ "_ok (" ++ names ++ " : Bool) :\n" ++
    "    returned (run [" ++ p.name ++ ", " ++ p.name ++ "Body] 64\n" ++
    "      (boot (BitVec.ofNat 64 " ++ entry ++ ".1) " ++ regs ++ "))\n" ++
    "      (bit (Decisions." ++ p.name ++ " " ++ names ++ ")) := by\n" ++
    "  " ++ splitInputs ++ " <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩\n" ++
    "#print axioms " ++ entry ++ "_ok\n\n"

end SereinSystem.Decisions
