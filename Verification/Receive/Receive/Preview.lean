import Receive.Effects

/-!
The visible title and body chosen by NotificationContent.content. Model localized
messages as constructors with their arguments, so equality is preserved by any
fixed deterministic localization of those arguments. No routing metadata is shown.
-/
namespace Receive.Preview

inductive Mode | off | count | name | message
  deriving DecidableEq, Repr

inductive Media | gif | photo | video | voice | audio | file
  deriving DecidableEq, Repr

inductive Content | text | media (kind : Media) | sticker (emoji : Option String)
  deriving DecidableEq, Repr

structure Names where
  sender : Option String
  group : Option String
  deriving DecidableEq, Repr

structure Pending where
  names : Names
  body : String
  text : String
  content : Content
  notice : Option String
  story : Bool
  reaction : Option String
  expiring : Bool
  deriving DecidableEq, Repr

inductive Title | app | named (names : Names)
  deriving DecidableEq, Repr

inductive Body
  | generic
  | notice (key : String)
  | literal (text : String)
  | reaction (sender : Option String) (emoji text : String)
  | media (kind : Media) (caption : Option String)
  | sticker (emoji : Option String)
  deriving DecidableEq, Repr

structure Display where
  title : Title
  body : Body
  deriving DecidableEq, Repr

def fullBody (p : Pending) : Body :=
  if let some key := p.notice then .notice key
  else if p.story then .literal p.body
  else if let some emoji := p.reaction then .reaction p.names.sender emoji p.body
  else match p.content with
    | .text => .literal p.body
    | .media kind => .media kind (if p.text.isEmpty then none else some p.text)
    | .sticker emoji => .sticker emoji

def render (m : Mode) (hideExpiring : Bool) (p : Pending) : Option Display :=
  match m with
  | .off => none
  | .count => some ⟨.app, .generic⟩
  | .name | .message =>
    let hide := (p.expiring && hideExpiring) || m == .name
    some ⟨.named p.names, if hide then .generic else fullBody p⟩

/-- Which observations may depend on the input? Off and count reveal no
message fields. Name may reveal names, message may also reveal the body. -/
def hidden (m : Mode) (flag : Bool) (p : Pending) : Bool :=
  m != .message || (flag && p.expiring)

def agrees (m : Mode) (p q : Pending) : Prop :=
  m = .off ∨ m = .count ∨ p.names = q.names

theorem off_iff (m : Mode) (flag : Bool) (p : Pending) :
    render m flag p = none ↔ m = .off := by cases m <;> simp [render]

theorem count_constant (p : Pending) (flag : Bool) :
    render .count flag p = some ⟨.app, .generic⟩ := rfl

theorem name_only (p : Pending) (flag : Bool) :
    render .name flag p = some ⟨.named p.names, .generic⟩ := by simp [render]

theorem expiring_hidden (p : Pending) (he : p.expiring = true) :
    render .message true p = render .name true p := by simp [render, he]

theorem visible_body (p : Pending) (flag : Bool) (showBody : hidden .message flag p = false) :
    render .message flag p = some ⟨.named p.names, fullBody p⟩ := by
  simp [hidden] at showBody
  cases h : p.expiring <;> cases flag <;> simp_all [render]

/-- Every visible full-preview branch has its own constructor, even if a particular
translation happens to be the same as the localized generic text. -/
theorem full_not_generic (p : Pending) : fullBody p ≠ .generic := by
  unfold fullBody
  repeat' split
  all_goals simp

theorem generic_iff (p : Pending) (flag : Bool) (m : Mode) (d : Display)
    (visible : render m flag p = some d) : d.body = .generic ↔ hidden m flag p = true := by
  cases m with
  | off => contradiction
  | count => rw [count_constant] at visible; cases visible; simp [hidden]
  | name => rw [name_only] at visible; cases visible; simp [hidden]
  | message =>
    cases h : hidden .message flag p with
    | false =>
      rw [visible_body p flag h] at visible
      cases visible
      simp [full_not_generic]
    | true =>
      simp [hidden] at h
      simp [render, h.1, h.2] at visible
      subst d
      simp

/-- Compare two different pending notifications, including different kinds,
story flags, notice keys, expiry, reaction emoji, captions and message bodies.
The expiry flag may differ too, provided both outputs are redacted. -/
theorem noninterference (m : Mode) (f g : Bool) (p q : Pending)
    (hp : hidden m f p = true) (hq : hidden m g q = true) (same : agrees m p q) :
    render m f p = render m g q := by
  cases m with
  | off | count => rfl
  | name => simp [agrees] at same; rw [name_only, name_only, same]
  | message =>
    simp [hidden, agrees] at hp hq same
    simp [render, hp.1, hp.2, hq.1, hq.2, same]

theorem localized_equal (format : Display → String × String) (m : Mode)
    (f g : Bool) (p q : Pending) (hp : hidden m f p = true) (hq : hidden m g q = true)
    (same : agrees m p q) :
    (render m f p).map format = (render m g q).map format := by
  rw [noninterference m f g p q hp hq same]

/-- Compose with the ordinary incoming-message projection. The application
supplies a pending value for the same record. The macOS call uses flag=false. -/
def previews (input : Nat → Effects.Input) (pending : Effects.Output → Pending)
    (m : Mode) (s : S) (e : Ev) : List Display :=
  (Effects.delta input s e).filterMap fun o =>
    if o.notify then render m false (pending o) else none

theorem preview_authorized (input : Nat → Effects.Input) (pending : Effects.Output → Pending)
    (m : Mode) (s : S) (e : Ev) (d : Display) (shown : d ∈ previews input pending m s e) :
    m ≠ .off ∧ ∃ o ∈ Effects.delta input s e, o.notify = true ∧
      render m false (pending o) = some d ∧
      ∃ env ∈ s.queue, env.msg.id = o.id ∧ env.msg.src = o.sender ∧
        authorized s.perms env.msg o.chat o.receipt = true := by
  obtain ⟨o, ho, posted⟩ := List.mem_filterMap.mp shown
  split at posted
  · rename_i eligible
    obtain ⟨env, he, id, src, ok, _⟩ := Effects.effect_authorized input s e o ho
    exact ⟨by intro h; subst m; contradiction, o, ho, eligible, posted, env, he, id, src, ok⟩
  · contradiction

theorem rejected_no_preview (input : Nat → Effects.Input) (pending : Effects.Output → Pending)
    (m : Mode) (s : S) (e : Ev) (d : Done) (hd : (step s e).done = d :: s.done)
    (reject : d.verdict.accepted = false) : previews input pending m s e = [] := by
  simp [previews, Effects.rejected_step input s e d hd reject]

theorem preview_noninterference (input : Nat → Effects.Input) (p q : Effects.Output → Pending)
    (m : Mode) (s : S) (e : Ev) (redacted : m ≠ .message)
    (same : ∀ o, agrees m (p o) (q o)) : previews input p m s e = previews input q m s e := by
  have hide : ∀ x, hidden m false x = true := by simp [hidden, redacted]
  have equal : ∀ o, render m false (p o) = render m false (q o) :=
    fun o => noninterference _ _ _ _ _ (hide _) (hide _) (same o)
  simp [previews, equal]

end Receive.Preview
