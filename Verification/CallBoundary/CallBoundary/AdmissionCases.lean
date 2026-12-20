import CallBoundary.Admission

namespace CallBoundary.Admission

/-- Probe a normal audience, both singletons, a third participant, a
duplicate, an empty audience, self, and a message naming a different room. -/
def probes : List (Audience × Bool) :=
  [([1,2],true), ([1],true), ([2],true), ([3],true), ([2,1],true),
   ([1,1],true), ([],true), ([0],true), ([1,2],false)]

def routeCode : Route → String | .grouped => "G" | .individual => "I" | .refuse => "-"

def observe (s : State) : String :=
  let cache := String.join ([1,2,3].map fun a => if covered s.cache s.now [a] then toString a else "-")
  let routes := String.join (probes.map fun (ids, room) => routeCode (route s room ids))
  s!"{s.cache.epoch}:{cache}:{routes}:{if s.held.isSome then "1" else "0"}"

def code : Event → String
  | .roster ids => "roster." ++ (if ids.isEmpty then "-" else String.join (ids.map toString))
  | .request .approve a => s!"approve.{a}"
  | .request .deny a => s!"deny.{a}"
  | .request .remove a => s!"remove.{a}"
  | .request .block a => s!"block.{a}"
  | .joined => "join"
  | .hold ids => "hold." ++ String.join (ids.map toString)
  | .advance n => s!"advance.{n}"
  | .issue date ids ok => s!"issue.{date}.{String.join (ids.map toString)}.{if ok then "ok" else "wrong"}"
  | .malformed => "malformed"
  | .clear => "clear"
  | .leave => "leave"

/-- Server confirmation and proof issuance can arrive in either order.
A third user's proof must never grant roster membership. -/
def schedule (seed : Nat) : List Event :=
  let first : List Event := [.roster [1], .issue 2 [1] true]
  let confirmed : List Event := [.roster [1,2]]
  let issue : List Event := [.issue 2 [2] true]
  let join : List Event := [.joined, .request .approve 2]
  (if seed.testBit 0 then first ++ join else join ++ first) ++
  (if seed.testBit 1 then issue ++ confirmed else confirmed ++ issue) ++
  [.hold [1,2], .issue 2 [3] true, .roster [1,2,3]] ++
  (if seed.testBit 2 then [.roster [1,3], .roster [1,2,3]] else [.roster [1,2]]) ++
  (match (seed / 8) % 4 with
    | 0 => [.issue 2 [2] false]
    | 1 => [.malformed]
    | 2 => [.issue 2 [1,1] true]
    | _ => [.clear]) ++
  [.issue 2 [2] true, .issue 3 [1] true, .issue 2 [2] true, .issue 3 [2] true] ++
  (if seed.testBit 5 then [.advance 3, .issue 3 [1] true] else [.advance 2]) ++
  [.leave, .joined, .roster [1,2]]

/-- Two approval orders, with issuance only for newly admitted guests.
After removal and blocking the proofs still exist but cannot grant a route. -/
def lobby (reverseOrder : Bool) : List Event := Id.run do
  let mut guests : Lobby.Guests := fun _ => .pending
  let mut events : List Event := [.joined]
  let approvals : List (Decision × Nat) := [(.approve,1), (.approve,2)]
  let actions := (if reverseOrder then approvals.reverse else approvals) ++
    [(.deny,3), (.remove,2), (.block,1)]
  for (decision, who) in actions do
    guests := Lobby.change guests who decision
    events := events ++ [.request decision who, .roster (Lobby.roster guests [1,2,3])]
    if decision == .approve && Lobby.canIssue guests [who] then
      events := events ++ [.issue 2 [who] true]
    if decision == .deny then events := events ++ [.hold [1,2]]
  return events

def scenario (events : List Event) : String := Id.run do
  let mut s : State := {}
  let mut answers := []
  for event in events do
    s := step s event
    answers := (code event ++ "=" ++ observe s) :: answers
  return " ".intercalate answers.reverse

end CallBoundary.Admission
