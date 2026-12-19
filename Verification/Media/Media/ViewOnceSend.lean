import Media.Model

/-! Sender-side projections of Messenger.viewOnceDraft, the attachment list
in a Sent transcript, and eraseSentViewOnce's check of the stored statuses. -/
namespace Media.ViewOnceSend

inductive FileKind | image | video | other
  deriving DecidableEq, Repr

structure Draft where
  body : String
  ranges : List Nat
  preview : Option String
  deriving DecidableEq, Repr

def blank : Draft := ⟨"", [], none⟩

def prepare (once quoted : Bool) (files : List FileKind) (draft : Draft) : Option Draft :=
  if once then
    match files with
    | [.image] | [.video] => if quoted then none else some blank
    | _ => none
  else some draft

theorem eligible_iff (quoted : Bool) (files : List FileKind) (draft out : Draft) :
    prepare true quoted files draft = some out ↔
      quoted = false ∧ (files = [.image] ∨ files = [.video]) ∧ out = blank := by
  cases files with
  | nil => simp [prepare]
  | cons file rest =>
    cases file <;> cases rest <;> cases quoted <;> simp [prepare, eq_comm]

theorem draft_private (quoted : Bool) (files : List FileKind) (left right : Draft) :
    prepare true quoted files left = prepare true quoted files right := rfl

theorem ordinary_unchanged (quoted : Bool) (files : List FileKind) (draft : Draft) :
    prepare false quoted files draft = some draft := rfl

/-- Only the attachment field of sent.message. Other transcript metadata is out of scope. -/
def transcript (once : Bool) (pointers : List Nat) : List Nat :=
  if once then [] else pointers

theorem sent_projection (quoted : Bool) (files : List FileKind) (draft out : Draft)
    (accepted : prepare true quoted files draft = some out) (pointers : List Nat) :
    out.body = "" ∧ out.ranges = [] ∧ out.preview = none ∧ transcript true pointers = [] := by
  rw [((eligible_iff ..).mp accepted).2.2]
  exact ⟨rfl, rfl, rfl, rfl⟩

inductive Status | pending | failed | sent | delivered | read | viewed
  deriving DecidableEq, Repr

def retryable (x : Status) : Bool := x == .pending || x == .failed

/-- A row that already lost its payload never regains it. -/
def erased (once already : Bool) (states : List Status) : Bool :=
  if once && !already then !(states.any retryable) else already

theorem erase_iff (once : Bool) (states : List Status) :
    erased once false states = true ↔ once = true ∧
      ∀ x ∈ states, x ≠ .pending ∧ x ≠ .failed := by
  cases once <;> simp [erased, retryable] <;> grind

theorem retry_keeps_copy (states : List Status) (h : .pending ∈ states ∨ .failed ∈ states) :
    erased true false states = false := by
  apply Bool.eq_false_iff.mpr
  intro allowed
  have done := ((erase_iff ..).mp allowed).2
  rcases h with pending | failed
  · exact (done _ pending).1 rfl
  · exact (done _ failed).2 rfl

theorem erase_final (once : Bool) (states : List Status) : erased once true states = true := by
  simp [erased]

theorem no_restore (once : Bool) (history : List (List Status)) :
    history.foldl (erased once) true = true := by
  induction history with
  | nil => rfl
  | cons x xs ih => simp [erase_final, ih]

private def fileKind : String → Option FileKind
  | "image" => some .image | "video" => some .video | "other" => some .other | _ => none

private def status : String → Option Status
  | "Pending" => some .pending | "Failed" => some .failed | "Sent" => some .sent
  | "Delivered" => some .delivered | "Read" => some .read | "Viewed" => some .viewed
  | _ => none

private def bit : String → Option Bool
  | "1" => some true | "0" => some false | _ => none

def answer (line : String) : Option String := do
  match line.splitOn " " with
  | "draft" :: once :: quoted :: files =>
    let original : Draft := ⟨"caption", [0], some "link"⟩
    match prepare (← bit once) (← bit quoted) (← files.mapM fileKind) original with
    | none => return "refuse"
    | some draft => return if draft == blank then "blank" else "keep"
  | "erase" :: once :: already :: states =>
    return if erased (← bit once) (← bit already) (← states.mapM status) then "erased" else "kept"
  | _ => none

example : prepare true false [.image] ⟨"caption", [0], some "link"⟩ = some blank := by decide
example : erased true false [.read, .failed] = false := by decide
example : erased true false [.sent, .delivered] = true := by decide
example : erased false false [.viewed] = false := by decide

end Media.ViewOnceSend
