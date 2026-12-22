import System.Transitions

namespace SereinSystem.Transitions

/-- Evaluation rules for the closed, parenthesized Swift expression language.
Each judgment indexes the concrete source text, its type and its result.
Swift syntax outside the generated expressions is outside this relation. -/
inductive SwiftValue (i : Inputs) : {α : Type} → String → α → Prop where
  | slot (s : Slot α) : SwiftValue i s.name (s.read i)
  | word (n : UInt32) : SwiftValue i ("UInt32(" ++ toString n ++ ")") n
  | flag (b : Bool) : SwiftValue i (toString b) b
  | accept : SwiftValue i ".accept" Request.accept
  | delete : SwiftValue i ".delete" Request.delete
  | block : SwiftValue i ".block" Request.block
  | blockAndDelete : SwiftValue i ".blockAndDelete" Request.blockAndDelete
  | spam : SwiftValue i ".spam" Request.spam
  | blockAndSpam : SwiftValue i ".blockAndSpam" Request.blockAndSpam
  | install : SwiftValue i "IdentityAction.install" Decision.install
  | keep : SwiftValue i "IdentityAction.keep" Decision.keep
  | refresh : SwiftValue i "IdentityAction.refresh" Decision.refresh
  | eq [DecidableEq α] {x y : α} : SwiftValue i a x → SwiftValue i b y →
      SwiftValue i ("(" ++ a ++ " == " ++ b ++ ")") (decide (x = y))
  | lt {x y : UInt32} : SwiftValue i a x → SwiftValue i b y →
      SwiftValue i ("(" ++ a ++ " < " ++ b ++ ")") (decide (x < y))
  | neg {x : Bool} : SwiftValue i a x → SwiftValue i ("!(" ++ a ++ ")") (!x)
  | or {x y : Bool} : SwiftValue i a x → SwiftValue i b y →
      SwiftValue i ("(" ++ a ++ " || " ++ b ++ ")") (x || y)
  | and {x y : Bool} : SwiftValue i a x → SwiftValue i b y →
      SwiftValue i ("(" ++ a ++ " && " ++ b ++ ")") (x && y)
  | cond {c : Bool} {x y : α} : SwiftValue i s c → SwiftValue i a x → SwiftValue i b y →
      SwiftValue i ("(" ++ s ++ " ? " ++ a ++ " : " ++ b ++ ")") (if c then x else y)
  | inc {x : UInt32} : SwiftValue i a x →
      SwiftValue i ("(" ++ a ++ " == UInt32.max ? UInt32.max : " ++ a ++ " + 1)")
        (if x = 4294967295 then (4294967295 : UInt32) else x + 1)
  | some {x : α} : SwiftValue i a x → SwiftValue i ("Optional.some(" ++ a ++ ")") (Option.some x)
  | nil (α : Type) : SwiftValue i "nil" (none : Option α)
  | value {x : Option UInt32} : SwiftValue i a x → SwiftValue i ("(" ++ a ++ " ?? 0)") (x.getD 0)
  | timer {p c : Bool} : SwiftValue i a p → SwiftValue i b c →
      SwiftValue i ("VerifiedPolicy.acceptsTimer(present: " ++ a ++ ", current: " ++ b ++ ")") (p && c)

theorem render_correct (i : Inputs) (t : Term α) : SwiftValue i (render t) (eval i t) := by
  induction t with
  | field s => exact .slot s
  | word n => exact .word n
  | flag b => exact .flag b
  | action r =>
    cases r
    · exact .accept
    · exact .delete
    · exact .block
    · exact .blockAndDelete
    · exact .spam
    · exact .blockAndSpam
  | outcome d =>
    cases d
    · exact .keep
    · exact .install
    · exact .refresh
  | sameWord _ _ a b => exact .eq a b
  | sameRequest _ _ a b => exact .eq a b
  | lt _ _ a b => exact .lt a b
  | neg _ a => exact .neg a
  | either _ _ a b => exact .or a b
  | both _ _ a b => exact .and a b
  | choose _ _ _ c a b => exact .cond c a b
  | next n a =>
    have h := SwiftValue.inc a
    rw [render, eval]
    by_cases top : eval i n = 4294967295 <;> simp only [top, ↓reduceIte] at h ⊢ <;> exact h
  | present _ a => exact .some a
  | absent => exact .nil _
  | value _ a => exact .value a
  | advance _ _ a b => exact .timer a b

theorem generated_correct (i : Inputs) (t : Term α) :
    SwiftValue i (render (lower t)) (eval i t) := by
  simpa only [lower_correct] using render_correct i (lower t)

end SereinSystem.Transitions
