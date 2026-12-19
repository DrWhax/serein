namespace Codecs

def capacity (frames bytes canvas : Nat) : Nat :=
  if canvas = 0 then 0 else min frames (bytes / canvas)

theorem capacity_budget (frames bytes canvas : Nat) :
    capacity frames bytes canvas ≤ frames ∧ capacity frames bytes canvas * canvas ≤ bytes := by
  unfold capacity
  split
  · simp
  · rename_i h
    exact ⟨Nat.min_le_left _ _, (Nat.le_div_iff_mul_le (Nat.pos_of_ne_zero h)).mp (Nat.min_le_right _ _)⟩

theorem capacity_exact (frames bytes canvas n : Nat) (positive : 0 < canvas) :
    n ≤ capacity frames bytes canvas ↔ n ≤ frames ∧ n * canvas ≤ bytes := by
  rw [← Nat.le_div_iff_mul_le positive]
  simp only [capacity, if_neg (Nat.ne_of_gt positive)]
  omega

def capacityCase (line : String) : Option String := do
  let [f,b,c] := line.splitOn " " | none
  return toString (capacity (← f.toNat?) (← b.toNat?) (← c.toNat?))

namespace Arm64

/-- The compiler's leaf, in instruction order. The QA reader compares the
actual little-endian Mach-O text with this list, including both returns. -/
def words : List Nat :=
  [0xb40000a2, 0x9ac20828, 0xeb00011f, 0x9a803100, 0xd65f03c0, 0xd2800000, 0xd65f03c0]

/-- A small instruction semantics for exactly the encodings used here.
Arguments and the temporary are unsigned. The comparison records the LO
condition. Unknown instructions and running out of code reject. -/
def execute (x0 x1 x2 x8 : Nat) (lo : Bool) : List Nat → Option Nat
  | [] => none
  | w :: rest =>
    match w with
    | 0xb40000a2 => -- cbz x2, pc + 20
      if x2 = 0 then execute x0 x1 x2 x8 lo (rest.drop 4)
      else execute x0 x1 x2 x8 lo rest
    | 0x9ac20828 => execute x0 x1 x2 (x1 / x2) lo rest -- udiv x8,x1,x2
    | 0xeb00011f => execute x0 x1 x2 x8 (decide (x8 < x0)) rest -- cmp x8,x0
    | 0x9a803100 => execute (if lo then x8 else x0) x1 x2 x8 lo rest -- csel x0,x8,x0,lo
    | 0xd2800000 => execute 0 x1 x2 x8 lo rest -- mov x0,#0
    | 0xd65f03c0 => some x0 -- ret
    | _ => none
termination_by code => code.length
decreasing_by all_goals simp <;> omega

/-- No register arithmetic here can grow past the input word width. -/
theorem leaf_correct (frames bytes canvas : BitVec 64) (temporary : Nat) (lo : Bool) :
    execute frames.toNat bytes.toNat canvas.toNat temporary lo words =
      some (capacity frames.toNat bytes.toNat canvas.toNat) := by
  by_cases zero : canvas.toNat = 0
  · simp [words, execute, capacity, zero]
  · simp [words, execute, capacity, zero]
    split <;> omega

end Arm64
end Codecs
