import Receive.Model

/-! # Notation for the Swift rig

Fields separated by spaces; lists comma-separated, `-` for none. Accounts 0–3 (we are 0), groups
10 and 11; a chat is `a` (the 1:1 with account `a`) or the group's number.

* Permissions (9): blocked, blocked by number, blocked groups, stories off, shares, accepted
  chats, group 10, group 11. A group is `-` (unknown) or `rev/members/admins/announce/terminated`.
* Message (10): src encrypted sealed storyFlag kind group rev reply delete keyless, with kind 0–9
  in the order of `Kind` and group `-` for none.
-/

namespace Receive

def nums (s : String) : List Nat := (s.splitOn ",").filterMap (·.toNat?)
def b01 (b : Bool) : String := if b then "1" else "0"
def words (s : String) : List String := (s.splitOn " ").filter (!·.isEmpty)
def convOf (n : Nat) : Conv := if n ≥ 10 then .group n else .direct n
def convCode : Conv → String
  | .direct a => toString a
  | .group g => toString g

def kinds : List Kind := [.message, .update, .edit, .story, .typing, .receipt, .call, .retry, .sync, .none]

def parseGrp (s : String) : Option (Option Grp) :=
  if s == "-" then some none
  else match s.splitOn "/" with
    | [r, m, a, an, t] => do pure (some ⟨← r.toNat?, nums m, nums a, an == "1", t == "1"⟩)
    | _ => none

def parsePerms (xs : List String) : Option Perms :=
  match xs with
  | [b, bn, bg, so, sh, ac, g10, g11] => do
    let a ← parseGrp g10
    let c ← parseGrp g11
    pure { blocked := nums b, blockedNumbers := nums bn, blockedGroups := nums bg, storiesOff := so == "1", shares := nums sh,
           accepted := (nums ac).map convOf, groups := (a.toList.map (10, ·)) ++ c.toList.map (11, ·) }
  | _ => none

def parseMsg (xs : List String) : Option Msg :=
  match xs with
  | [src, enc, sealed, flag, kind, g, rev, reply, del, kl] => do
    let k ← kinds[(← kind.toNat?)]?
    let group := match g.toNat? with
      | some g => some (g, rev.toNat?.getD 0)
      | none => none
    pure ⟨0, ← src.toNat?, enc == "1", sealed == "1", flag == "1", k, group, reply == "1", del == "1", kl == "1"⟩
  | _ => none

def verdictCode : Verdict → String
  | .invalid => "invalid"
  | .drop => "drop"
  | .refresh g => s!"refresh:{g}"
  | .accept c r => s!"accept:{convCode c}:{b01 r}"

/-- `permissions | message | refreshed` → the verdict. -/
def judgeAnswer (line : String) : Option String :=
  match line.splitOn " | " with
  | [p, m, r] => do pure (verdictCode (judge (← parsePerms (words p)) (← parseMsg (words m)) (r == "1")))
  | _ => none

/-- The cached envelopes in the order they came, until one waits for its group
(`processCachedNow`). -/
def drain (s : S) : S :=
  let s := (s.queue.map (·.msg.id)).foldl (fun s id => step s (.process id)) s
  if s.waiting.isSome then s else { s with fresh := none }

/-- What production does at each event: an envelope that arrives is processed at once, unless a
refresh is running; the end of a refresh, of a wait, and a start go through the cache. A
permission change alone processes nothing. -/
inductive Cmd
  | arrive (m : Msg) | answered (st : Option Grp) | failed | wake (id : Nat) | restart | perms (p : Perms)

def exec (s : S) : Cmd → S
  | .arrive m => step (step s (.arrive m)) (.process s.next)
  | .answered st => if s.waiting.isSome then drain (step s (.refreshed (some st))) else s
  | .failed => if s.waiting.isSome then drain (step s (.refreshed none)) else s
  | .wake id => drain (step s (.wake id))
  | .restart => drain (step s .restart)
  | .perms p => step s (.perms p)

/-- `a <message>`, `r <group>` (the server's answer), `x` (it could not be asked),
`w <id>` (a deferred envelope's wait is over), `s` (a restart), `p <permissions>`. -/
def parseCmd (s : String) : Option Cmd :=
  match words s with
  | "a" :: m => (parseMsg m).map .arrive
  | ["r", g] => (parseGrp g).map .answered
  | ["x"] => some .failed
  | ["w", id] => id.toNat?.map .wake
  | ["s"] => some .restart
  | "p" :: p => (parsePerms p).map .perms
  | _ => none

/-- `permissions | command ; command ; …` → after each command, what is still cached (with its
attempts) and the refresh that is running (`!` and its group); then what became of each
envelope, by number; then the order in which those let in were (but edits, which wait for a
target that never comes and report nothing). -/
def runAnswer (line : String) : Option String :=
  match line.splitOn " | " with
  | [p, cs] => do
    let cs ← ((cs.splitOn " ; ").filter (!·.isEmpty)).mapM parseCmd
    let code (xs : List String) := if xs.isEmpty then "-" else ",".intercalate xs
    let (s, trail) := cs.foldl (init := (S.init (← parsePerms (words p)), [])) fun (s, out) c =>
      let s := exec s c
      (s, (code (s.queue.map fun e => s!"{e.msg.id}:{e.attempts}") ++ (match s.waiting with | some (_, g) => s!"!{g}" | none => "")) :: out)
    let done := (List.range s.next).filterMap fun i => (s.done.find? (·.msg.id == i)).map fun d => s!"{i}={verdictCode d.verdict}"
    let order := s.done.reverse.filterMap fun d => match d.verdict with
      | .accept _ _ => if d.msg.kind == .edit then none else some (toString d.msg.id)
      | _ => none
    pure s!"{" ".intercalate trail.reverse} | {code done} | {code order}"
  | _ => none

end Receive
