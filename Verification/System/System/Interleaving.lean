import System.Continuity

namespace SereinSystem.Interleaving

structure Timer where
  version : Nat
  seconds : Nat
  deriving DecidableEq

inductive Update where
  | contact
  | group
  | direct (incoming : Timer)
  | explicitUpdate (incoming : Timer)
  | restore (incoming : Timer)
  | localEdit (seconds : Nat)

def acceptsTimer (present current : Bool) := present && current

/-- A wire update can resolve a same-version conflict in arrival order. -/
def tick (t : Timer) : Update → Timer
  | .contact | .group => t
  | .direct u => if acceptsTimer (decide (0 < u.version)) (decide (t.version ≤ u.version)) then u else t
  | .explicitUpdate u => ⟨max t.version u.version, u.seconds⟩
  | .restore u => if u.version > t.version then u else t
  | .localEdit s => if s = t.seconds then t else ⟨if t.version < 4294967295 then t.version + 1 else t.version, s⟩

theorem monotone (t : Timer) (e : Update) : t.version ≤ (tick t e).version := by
  cases e <;> simp [tick, acceptsTimer] <;> (repeat' split) <;> (try simp_all) <;> omega

theorem no_regression (t : Timer) (xs : List Update) :
    t.version ≤ (xs.foldl tick t).version := by
  induction xs generalizing t with
  | nil => exact Nat.le_refl _
  | cons e xs ih => exact Nat.le_trans (monotone t e) (ih _)

def stale (t : Timer) : Update → Prop
  | .direct u => u.version < t.version
  | .explicitUpdate _ => False
  | .restore u => u.version ≤ t.version
  | .localEdit _ => False
  | _ => True

theorem unchanged (t : Timer) (xs : List Update)
    (h : ∀ e ∈ xs, stale t e) : xs.foldl tick t = t := by
  induction xs with
  | nil => rfl
  | cons e xs ih =>
    have he := h e (by simp)
    have fixed : tick t e = t := by
      cases e <;> simp [stale, tick, acceptsTimer] at * <;> omega
    simp only [List.foldl_cons, fixed]
    exact ih (fun x hx => h x (by simp [hx]))

theorem converge (a b newest : Timer) (x y : List Update)
    (ha : a.version < newest.version) (hb : b.version < newest.version)
    (hx : ∀ e ∈ x, stale newest e) (hy : ∀ e ∈ y, stale newest e) :
    (Update.direct newest :: x).foldl tick a = (Update.direct newest :: y).foldl tick b := by
  have pos : 0 < newest.version := by omega
  simp [tick, acceptsTimer, pos, Nat.le_of_lt ha, Nat.le_of_lt hb, unchanged newest x hx, unchanged newest y hy]

theorem equal_version (v old new : Nat) (pos : 0 < v) :
    tick ⟨v,old⟩ (.direct ⟨v,new⟩) = ⟨v,new⟩ := by
  simp [tick, acceptsTimer, pos]

theorem explicit_duration (t u : Timer) :
    (tick t (.explicitUpdate u)).seconds = u.seconds ∧
    (tick t (.explicitUpdate u)).version = max t.version u.version := by simp [tick]

/-- Legacy snapshots can omit the ACI field. A supplied list replaces it. -/
def block (prior supplied remote : Bool) := if supplied then remote else prior

theorem snapshot (prior supplied remote : Bool) :
    block (block prior supplied remote) supplied remote = block prior supplied remote ∧
    block prior true remote = remote ∧ block prior false remote = prior := by
  cases supplied <;> simp [block]

structure GroupRecord where
  blocked : Bool
  sharing : Bool
  archived : Bool
  mute : Nat
  deriving DecidableEq

/-- After a manifest conflict only changed storage IDs supply a new record.
An unchanged group keeps the local edit for the next upload. -/
def mergeGroup (localState : GroupRecord × Bool) (incoming : Option GroupRecord) : GroupRecord × Bool :=
  match incoming with
  | none => localState
  | some r => ({ r with sharing := Recovery.storageSharing r.blocked r.sharing }, false)

theorem record_boundary (a b : GroupRecord × Bool) (r : GroupRecord) :
    mergeGroup a none = a ∧ mergeGroup a (some r) = mergeGroup b (some r) ∧
    (mergeGroup a (some r)).2 = false ∧
    mergeGroup (mergeGroup a (some r)) (some r) = mergeGroup a (some r) := by
  simp [mergeGroup]

structure Permit where
  owner : Bool
  key : Bool
  sharing : Bool
  blocked : Bool
  hidden : Bool
  identity : Bool
  member : Bool
  live : Bool

def submit (p : Permit) : Bool :=
  Disclosure.profile p.owner p.key p.sharing p.blocked p.hidden && p.identity && p.member && p.live

theorem current_only (p : Permit) (h : submit p = true) :
    p.owner ∧ p.key ∧ p.sharing ∧ !p.blocked ∧ !p.hidden ∧ p.identity ∧ p.member ∧ p.live := by
  simp [submit, Disclosure.profile] at *
  grind

inductive Loss where
  | blockPeer | changeIdentity | leave | erase | rotate | hide

def revoke (p : Permit) : Loss → Permit
  | .blockPeer => {p with blocked := true}
  | .changeIdentity => {p with identity := false}
  | .leave => {p with member := false}
  | .erase => {p with live := false}
  | .rotate => {p with key := false}
  | .hide => {p with hidden := true}

theorem revoked (p : Permit) (e : Loss) (es : List Loss) :
    submit ((e :: es).foldl revoke p) = false := by
  have step (q : Permit) (a : Loss) : submit (revoke q a) = false := by
    cases a <;> simp [revoke, submit, Disclosure.profile]
  induction es generalizing p e with
  | nil => exact step _ _
  | cons a es ih => exact ih _ _

/-- A call-link disclosure requires an independent Signal witness as well as
agreement on the current target between both SFU observations. -/
def call (helper https witness sameEpoch fresh permission : Bool) :=
  helper && https && witness && sameEpoch && fresh && permission

theorem disagreement (a b w e f p : Bool)
    (h : a ≠ b ∨ w = false ∨ e = false ∨ f = false ∨ p = false) :
    call a b w e f p = false := by simp [call]; grind

structure Copies where
  body : Bool
  search : Bool
  attachment : Bool
  draft : Bool
  quote : Bool
  retry : Bool
  pendingFile : Bool
  deriving DecidableEq

def erase (s : Copies) : Copies :=
  ⟨false, false, false, false, false, false, s.pendingFile || s.attachment⟩

def visible (s : Copies) := s.body || s.search || s.attachment || s.draft || s.quote || s.retry

theorem purge (s : Copies) : visible (erase s) = false ∧ erase (erase s) = erase s ∧
    (s.attachment = true → (erase s).pendingFile = true) := by simp [erase, visible]; grind

inductive Stage where
  | registered | writing | published | foreign | absent
  deriving DecidableEq

def recover (live sameDirectory : Bool) (s : Stage) : Stage :=
  match s with
  | .writing => if !live && sameDirectory then .absent else s
  | _ => s

theorem recovery (s : Stage) (live same : Bool) :
    recover live same (recover live same s) = recover live same s ∧
    (recover live same s ≠ s → live = false ∧ same = true ∧ s = .writing) := by
  cases s <;> cases live <;> cases same <;> decide

structure Usage where
  queued : Nat
  retained : Nat
  cache : Nat
  temporary : Nat

def total (u : Usage) := u.queued + u.retained + u.cache + u.temporary

def fits (cap : Nat) (u : Usage) (cost : Nat) := decide (total u + cost ≤ cap)

theorem combined (cap : Nat) (u : Usage) (n : Nat) (h : fits cap u n = true) :
    total {u with temporary := u.temporary + n} ≤ cap ∧
    total {u with queued := u.queued + n} ≤ cap := by
  have bound : total u + n ≤ cap := of_decide_eq_true h
  cases u
  simp only [total] at bound ⊢
  omega

theorem transfer (u : Usage) (n : Nat) (h : n ≤ u.queued) :
    total {u with queued := u.queued - n, retained := u.retained + n} = total u := by
  cases u
  simp only [total] at *
  omega

private def bit (b : Bool) := if b then "1" else "0"

def scenario (line : String) : Option String := do
  let name :: cols := line.splitOn " " | none
  let ns ← cols.mapM String.toNat?
  let f := fun (x : Nat) => x == 1
  match name, ns with
  | "accept", [a,b] => return bit (acceptsTimer (f a) (f b))
  | "timer", [v,s,k,w,d] =>
    let e := match k with
      | 0 => Update.direct ⟨w,d⟩
      | 1 => .restore ⟨w,d⟩
      | 2 => .localEdit d
      | 3 => .group
      | 4 => .explicitUpdate ⟨w,d⟩
      | _ => .contact
    let t := tick ⟨v,s⟩ e
    return s!"{t.version} {t.seconds}"
  | "block", [l,p,r] => return bit (block (f l) (f p) (f r))
  | "storage", [b,w] => return bit (Recovery.storageSharing (f b) (f w))
  | "merge", [pending,lb,ls,la,lm,b,w,a,m] =>
    let (g,dirty) := mergeGroup (⟨f lb,f ls,f la,lm⟩, f pending) (some ⟨f b,f w,f a,m⟩)
    return s!"{bit g.blocked} {bit g.sharing} {bit g.archived} {g.mute} {bit dirty}"
  | "send", [o,k,s,b,h,i,m,l] => return bit (submit ⟨f o,f k,f s,f b,f h,f i,f m,f l⟩)
  | "call", [a,b,w,e,t,p] => return bit (call (f a) (f b) (f w) (f e) (f t) (f p))
  | "erase", [a] =>
    let c := erase ⟨true,true,f a,true,true,true,false⟩
    return bit (visible c) ++ bit c.pendingFile
  | "reap", [live,same] => return bit (recover (f live) (f same) .writing == .absent)
  | "budget", [c,q,r,b,t,n] => return bit (fits c ⟨q,r,b,t⟩ n)
  | _, _ => none

example : tick ⟨1,60⟩ (.direct ⟨1,0⟩) = ⟨1,0⟩ := by decide
example : submit ⟨true,true,true,false,false,true,true,true⟩ = true := by decide
example : call true true false true true true = false := by decide

end SereinSystem.Interleaving
