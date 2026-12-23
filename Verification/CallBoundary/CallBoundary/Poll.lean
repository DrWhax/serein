namespace CallBoundary.Poll

-- The endpoint instance scopes ids. The room task owns the waiting stream.
structure Slot where
  endpoint : Nat
  room : Nat
  id : Nat
  deriving DecidableEq

def canStart (closed : Bool) (pending : List Slot) (s : Slot) :=
  !closed && pending.length < 64 && 2147483648 ≤ s.id && s.id < 4294967296 &&
    !pending.any (fun p => p.id == s.id)

def take (pending : List Slot) (endpoint id : Nat) :=
  pending.filter fun s => !(s.endpoint == endpoint && s.id == id)

theorem once (xs : List Slot) (e id : Nat) (s : Slot)
    (h : s ∈ take xs e id) : s.endpoint ≠ e ∨ s.id ≠ id := by
  simp [take] at h
  grind

theorem other_room (xs : List Slot) (s t : Slot)
    (live : s ∈ xs) (other : s.id ≠ t.id ∨ s.endpoint ≠ t.endpoint) :
    s ∈ take xs t.endpoint t.id := by
  simp [take,live]
  grind

theorem disjoint (xs : List Slot) (s : Slot) (c : Bool) (h : canStart c xs s)
    (p : Slot) (pending : p ∈ xs) : p.id ≠ s.id := by
  simp [canStart] at h
  grind

theorem limit (xs : List Slot) (s : Slot) (c : Bool) (h : c ∨ 64 ≤ xs.length) :
    canStart c xs s = false := by
  rcases h with h|h
  · simp [canStart,h]
  · simp [canStart, Nat.not_lt.mpr h]

inductive End | reply (status bytes : Nat) | timeout | cancel | close | invalid

def result : End → Nat
  | .reply code bytes => if bytes ≤ 1048576 then code else 602
  | _ => 602

theorem accepted (e : End) (ok : result e ≠ 602) :
    ∃ status bytes, e = .reply status bytes ∧ bytes ≤ 1048576 := by
  cases e <;> simp [result] at *
  exact ⟨_,_,⟨rfl,rfl⟩,ok.1⟩

def observation (n : Nat) :=
  let a := Slot.mk 0 0 2147483649
  let b := Slot.mk 0 1 2147483650
  let rest := take [a,b] 0 a.id
  let e := [End.reply 200 1048576,.reply 200 1048577,.invalid,.cancel,.close,.timeout][n]?.getD .invalid
  let second := if n == 4 then End.close else End.reply 203 1
  s!"{result e} {result second} {decide (b ∈ rest)} {canStart true [] b}"

end CallBoundary.Poll
