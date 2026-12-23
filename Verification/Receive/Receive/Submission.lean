import Receive.PreviewQueue

namespace Receive.Submission
open Preview

structure Request where
  token : Nat
  thread : Nat
  title : Title
  body : Body
  sound : Bool

def prepare (token thread : Nat) (sound : Bool) (display : Option Display) :=
  display.map fun d => Request.mk token thread d.title d.body sound

def shown (r : Request) : Display := ⟨r.title,r.body⟩

theorem exact_display (i t : Nat) (s : Bool) (d : Option Display) :
    (prepare i t s d).map shown = d := by cases d <;> rfl

theorem routing (i t : Nat) (s : Bool) (d : Option Display) (r : Request)
    (ok : prepare i t s d = some r) :
    r.token = i ∧ r.thread = t ∧ r.sound = s ∧ d = some (shown r) := by
  cases d with
  | none => contradiction
  | some v => simp [prepare] at ok; subst r; exact ⟨rfl,rfl,rfl,rfl⟩

theorem redacted (m : Mode) (p q : Pending) (f g : Bool)
    (a : hidden m f p) (b : hidden m g q) (same : agrees m p q)
    (i j x y : Nat) (s t : Bool) :
    (prepare i x s (render m f p)).map shown =
    (prepare j y t (render m g q)).map shown := by
  rw [exact_display,exact_display,noninterference m f g p q a b same]

end Receive.Submission
