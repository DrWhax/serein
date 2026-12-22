import System.Decisions

namespace SereinSystem.Membership

/-- Projection of an authenticated group state onto one ACI. Role tags
are absent, ordinary, administrator. Pending and banned are separate lists. -/
structure State where
  rev : Nat := 0
  role : Nat := 0
  invitation : Nat := 0
  request : Bool := false
  banned : Bool := false
  terminated : Bool := false
  announce : Bool := false
  pniInvite : Nat := 0
  deriving DecidableEq, Repr

def role (admin : Bool) : Nat := if admin then 2 else 1

/-- GroupChangeApply order within one signed delta. A ban and a removal
are distinct actions. A PNI promotion can add a previously unseen ACI. -/
def actions (s : State) (mask : Nat) : State :=
  let f := mask.testBit
  let r := role (f 0)
  let a := if f 1 && s.role == 0 then {s with role := r, invitation := 0, request := false} else s
  let a := if f 2 then {a with role := 0} else a
  let a := if f 3 && a.role != 0 then {a with role := r} else a
  let a := if f 4 && a.role == 0 && a.invitation == 0 then {a with invitation := r} else a
  let a := if f 5 then {a with invitation := 0} else a
  let a := if f 6 then {a with role := if a.role == 0 then a.invitation else a.role, invitation := 0} else a
  let a := if f 7 && a.pniInvite == 0 then {a with pniInvite := r} else a
  let a := if f 8 then {a with pniInvite := 0} else a
  let a := if f 9 then {a with pniInvite := 0, role := if a.role == 0 then max 1 a.pniInvite else a.role} else a
  let a := if f 10 && Decisions.mayRequest (a.role != 0) (a.invitation != 0) a.request then
      {a with request := true} else a
  let a := if f 11 then {a with request := false} else a
  let a := if f 12 then
      {a with request := false, role := if Decisions.promote (a.role != 0) a.request then r else a.role} else a
  {a with terminated := s.terminated || f 13, banned := (s.banned || f 14) && !f 15,
          announce := if f 16 then f 17 else s.announce}

inductive Update where
  | delta (revision mask : Nat)
  | snapshot (replacement : State)

def step (s : State) : Update → State × Bool
  | .snapshot u => (if u.rev < s.rev then s else u, false)
  | .delta v m =>
    if v ≤ s.rev then (s,false)
    else if v = s.rev + 1 then ({actions s m with rev := v},false)
    else (s,true)

def advance (s : State) (u : Update) := (step s u).1

theorem monotone (s : State) (u : Update) : s.rev ≤ (advance s u).rev := by
  cases u <;> simp [advance, step] <;> (repeat' split) <;> simp_all <;> omega

theorem history (s : State) (us : List Update) : s.rev ≤ (us.foldl advance s).rev := by
  induction us generalizing s with
  | nil => exact Nat.le_refl _
  | cons u us ih => exact Nat.le_trans (monotone s u) (ih _)

theorem gap (s : State) (v m : Nat) (h : s.rev + 1 < v) : step s (.delta v m) = (s,true) := by
  simp [step, show ¬v ≤ s.rev by omega, show v ≠ s.rev + 1 by omega]

theorem equal_revision (s u : State) (mask : Nat) (h : u.rev = s.rev) :
    advance s (.snapshot u) = u ∧ advance s (.delta u.rev mask) = s := by
  simp [advance, step, h]

def canPost (s : State) := Interleaving.mayPost true (s.role != 0) s.terminated s.announce (s.role == 2)

theorem no_post (s : State) (h : s.terminated ∨ s.role = 0 ∨ (s.announce ∧ s.role ≠ 2)) :
    canPost s = false := by
  rcases h with h | h | ⟨h,k⟩ <;> simp_all [canPost, Interleaving.mayPost]

theorem termination (s : State) (v m : Nat) (h : s.terminated) :
    (advance s (.delta v m)).terminated := by
  rw [advance, step]
  split
  · exact h
  · split
    · change (s.terminated || m.testBit 13) = true
      simp [h]
    · exact h

theorem invite (s : State) (h : s.role = 0) :
    (actions s 16).role = 0 ∧ (actions (actions s 16) 64).role ≠ 0 := by
  rcases s with ⟨v,r,p,a,b,t,n,q⟩
  simp only at h
  subst r
  cases p with
  | zero => exact ⟨rfl, Nat.succ_ne_zero 0⟩
  | succ p => exact ⟨rfl, Nat.succ_ne_zero p⟩

def observe (s : State) (gap : Bool) : String :=
  String.intercalate "," ([s.rev,s.role,s.invitation,s.request.toNat,s.banned.toNat,s.terminated.toNat,
    s.announce.toNat,s.pniInvite,(canPost s).toNat,gap.toNat].map toString)

def scenario (line : String) : Option String := do
  let tokens ← (line.splitOn " ").mapM String.toNat?
  let mut s : State := {}
  let mut out := []
  for n in tokens do
    let mode := n % 5
    let m := n / 5
    let v := if mode = 1 then s.rev else if mode = 2 then s.rev + 2 else
      if mode = 3 then (if m.testBit 18 then s.rev else s.rev - 1) else s.rev + 1
    let u := if mode = 4 || mode = 3 then Update.snapshot {actions {} m with rev := v}
      else Update.delta v m
    let (next,need) := step s u
    s := next
    out := observe next need :: out
  return String.intercalate ";" out.reverse

end SereinSystem.Membership
