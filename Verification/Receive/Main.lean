import Receive.Model
import Receive.Props
import Receive.Trace
import Receive.EffectCases
import Receive.PreviewCases

/-!
# The oracle executable

* `oracle judge | run`: cases on stdin (see `Trace.lean`), one answer per line.
* `oracle effects`: ordinary message outcomes and their dependent work.
* `oracle delayed`: effects across a paused group refresh and restart.
* `oracle preview`: title and body selection under the notification privacy settings.
* `oracle explore <seed> <traces> <length>`: random runs (envelopes of every kind arriving, processed
  in any order, waiting for their groups, refreshes answered or failing, restarts, and permissions
  of every sort changing in between), every property after every step.
-/

open Receive

structure Rng where
  s : UInt64

def Rng.next (r : Rng) : UInt64 × Rng :=
  let s := r.s + 0x9E3779B97F4A7C15
  let z := (s ^^^ (s >>> 30)) * 0xBF58476D1CE4E5B9
  let z := (z ^^^ (z >>> 27)) * 0x94D049BB133111EB
  (z ^^^ (z >>> 31), ⟨s⟩)

def Rng.below (r : Rng) (n : Nat) : Nat × Rng :=
  let (x, r) := r.next
  (if n == 0 then 0 else x.toNat % n, r)

def Rng.subset (r : Rng) (xs : List Nat) (p : Nat) : List Nat × Rng := Id.run do
  let mut r := r
  let mut out := []
  for x in xs do
    let (k, r') := r.below p
    r := r'
    if k == 0 then out := out ++ [x]
  (out, r)

def randomGrp (r : Rng) : Grp × Rng := Id.run do
  let (rev, r) := r.below 4
  let (out, r) := r.subset [0, 1, 2, 3] 4
  let members := [0, 1, 2, 3].filter (!out.contains ·)
  let (admins, r) := r.subset members 2
  let (an, r) := r.below 3
  let (t, r) := r.below 6
  (⟨rev, members, admins, an == 0, t == 0⟩, r)

def randomPerms (r : Rng) : Perms × Rng := Id.run do
  let (bl, r) := r.subset [1, 2, 3] 5
  let (bn, r) := r.subset [1, 2, 3] 8
  let (bg, r) := r.subset [10, 11] 5
  let (so, r) := r.below 5
  let (sh, r) := r.subset [0, 1, 2, 3] 2
  let (ac, r) := r.subset [1, 2, 3, 10, 11] 2
  let mut r := r
  let mut gs := []
  for g in [10, 11] do
    let (k, r1) := r.below 4
    let (st, r2) := randomGrp r1
    r := r2
    if k != 0 then gs := gs ++ [(g, st)]
  ({ blocked := bl, blockedNumbers := bn, blockedGroups := bg, storiesOff := so == 0, shares := sh, accepted := ac.map convOf, groups := gs }, r)

/-- One permission changed, the rest kept. -/
def changePerms (p : Perms) (r : Rng) : Perms × Rng := Id.run do
  let (q, r) := randomPerms r
  let (k, r) := r.below 7
  (match k with
    | 0 => { p with blocked := q.blocked }
    | 1 => { p with blockedNumbers := q.blockedNumbers }
    | 2 => { p with blockedGroups := q.blockedGroups }
    | 3 => { p with storiesOff := q.storiesOff }
    | 4 => { p with shares := q.shares, accepted := q.accepted }
    | _ => { p with groups := q.groups }, r)

def randomMsg (r : Rng) : Msg × Rng := Id.run do
  let (src, r) := r.below 8
  let (k, r) := r.below 16
  let (g, r) := r.below 5
  let (rev, r) := r.below 4
  let (f, r) := r.below 64
  let (enc, r) := r.below 10
  let (kl, r) := r.below 12
  let group := if g == 0 then some (11, rev) else if g < 4 then some (10, rev) else none
  (⟨0, if src == 7 then 0 else src % 3 + 1, enc != 0, f % 2 == 0, f / 2 % 8 == 0, kinds[k]?.getD .message, group, f / 16 == 0, f / 16 == 1, kl == 0 && group.isNone⟩, r)

def randomEv (s : S) (r : Rng) : Ev × Rng := Id.run do
  let (k, r) := r.below 12
  if s.waiting.isSome && k < 4 then
    let (a, r) := r.below 4
    let (st, r) := randomGrp r
    return (.refreshed (if a == 0 then none else if a == 1 then some none else some (some st)), r)
  match k with
  | 0 | 1 | 2 | 3 => let (m, r) := randomMsg r; (.arrive m, r)
  | 4 | 5 | 6 | 7 =>
    let (i, r) := r.below (max 1 s.queue.length)
    (.process ((s.queue[i]?.map (·.msg.id)).getD 0), r)
  | 8 | 9 =>
    let (x, r) := r.below 8
    let (i, r) := r.below (max 1 s.deferred.length)
    (if x == 0 then .restart else .wake ((s.deferred[i]?).getD 0), r)
  | _ => let (p, r) := changePerms s.perms r; (.perms p, r)

def explore (seed count len : Nat) : IO Unit := do
  let mut r : Rng := ⟨UInt64.ofNat seed⟩
  let mut found : List String := []
  for _ in [0:count] do
    let (p, r0) := randomPerms r
    r := r0
    let mut s := S.init p
    for _ in [0:len] do
      let (e, r') := randomEv s r
      r := r'
      let s' := step s e
      for (name, check) in stepChecks do
        if !found.contains name && !check s e s' then found := found ++ [name]
      s := s'
  for (name, _) in stepChecks do
    IO.println (if found.contains name then s!"FAIL {name}" else s!"OK {name}: no violation in {count} traces of {len} events")

def forLines (f : String → Option String) : IO UInt32 := do
  let stdin ← IO.getStdin
  repeat
    let line ← stdin.getLine
    if line.isEmpty then break
    let line := line.trimAsciiEnd.toString
    if line.isEmpty || line.startsWith "#" then continue
    match f line with
    | some a => IO.println a
    | none => IO.eprintln s!"bad case: {line}"; return 1
  return 0

def main (args : List String) : IO UInt32 := do
  match args with
  | ["judge"] => forLines judgeAnswer
  | ["effects"] => forLines Effects.answer
  | ["delayed"] => forLines Effects.delayed
  | ["preview"] => forLines fun line => Preview.answer (words line)
  | ["run"] => forLines runAnswer
  | ["explore", seed, count, len] => explore seed.toNat! count.toNat! len.toNat!; return 0
  | _ => IO.eprintln "usage: oracle judge | effects | delayed | preview | run | explore <seed> <traces> <length>"; return 2
