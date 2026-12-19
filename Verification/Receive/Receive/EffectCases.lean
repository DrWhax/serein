import Receive.Effects
import Receive.Trace

namespace Receive.Effects

/-- Chat number for the stored row and event, then counts of delivery receipts,
notification candidates, pointers, pending pointers and automatic downloads. -/
def observation : Option Output → String
  | none => "- - 0 0 0 0 0"
  | some o =>
    let chat := convCode o.chat
    let n := o.downloads.length
    s!"{chat} {chat} {b01 o.receipt} {b01 o.notify} {o.files.length} {n} {n}"

/-- The caller supplies one ordinary message and small files of distinct signatures. -/
def answer (line : String) : Option String := do
  let [perms, msg, options] := line.splitOn " | " | none
  let p ← parsePerms (words perms)
  let m ← parseMsg (words msg)
  guard (ordinary m)
  let [refreshed, photos, documents, muted, files] := words options | none
  let pointers ← match files with
    | "text" => some []
    | "photos" => some [FileKind.photo, .photo]
    | "document" => some [FileKind.document]
    | _ => none
  let r := refreshed == "1"
  let i : Input := ⟨pointers, photos == "1", documents == "1", muted == "1"⟩
  let v := judge p m r
  return s!"{verdictCode v} {observation (project i ⟨m, p, r, v⟩)}"

/-- Same photo message observed while paused, after a refresh (or a failed
refresh followed by restart), and on a final cache drain after completion. -/
def delayed (line : String) : Option String := do
  let [initial, final, msg, options] := line.splitOn " | " | none
  let p ← parsePerms (words initial)
  let q ← parsePerms (words final)
  let m ← parseMsg (words msg)
  let [restart, muted, photos] := words options | none
  let i : Input := ⟨[.photo, .photo], photos == "1", false, muted == "1"⟩
  let before := step (S.init p) (.arrive m)
  let wait := step before (.process 0)
  let some (0, g) := wait.waiting | none
  let next := if restart == "1" then
      run wait [.refreshed none, .perms q, .restart]
    else run wait [.perms q, .refreshed (some (q.group g))]
  let settled := step next (.process 0)
  let [d] := settled.done | none
  let paused := observation (delta (fun _ => i) before (.process 0)).head?
  let committed := observation (delta (fun _ => i) next (.process 0)).head?
  let again := delta (fun _ => i) (step settled .restart) (.process 0)
  return s!"refresh:{g} {paused} / {verdictCode d.verdict} {committed} / {again.length}"

private def input : Input := ⟨[.photo, .photo], true, false, false⟩
private def contact : Msg := ⟨0, 1, true, true, false, .message, none, false, false, false⟩
private def accepted : Perms := ⟨[], [], [], false, [], [.direct 1], []⟩
private def incoming := step (S.init accepted) (.arrive contact)

private def effects (s : S) := delta (fun _ => input) s (.process 0)
example : effects incoming =
    [⟨0, 1, .direct 1, true, true, [.photo, .photo], [.photo, .photo]⟩] := by decide
example : effects (step incoming (.perms { accepted with accepted := [] })) =
    [⟨0, 1, .direct 1, false, true, [.photo, .photo], []⟩] := by decide
example : effects (step (step incoming (.perms { accepted with blockedNumbers := [1] })) .restart) =
    [] := by decide
example : effects (step (step incoming (.process 0)) .restart) = [] := by decide
example : delta (fun _ => { input with muted := true }) incoming (.process 0) =
    [⟨0, 1, .direct 1, true, false, [.photo, .photo], [.photo, .photo]⟩] := by decide

private def groupMsg := { contact with group := some (10, 2) }
private def cached := step (S.init accepted) (.arrive groupMsg)
private def paused := step cached (.process 0)
private def joined : Grp := ⟨2, [0, 1], [], false, false⟩
example : effects cached = [] := by decide
example : effects paused = [] := by decide
example : effects (step paused (.refreshed (some (some joined)))) =
    [⟨0, 1, .group 10, false, true, [.photo, .photo], []⟩] := by decide
example : effects (step paused (.refreshed (some (some { joined with members := [0] })))) =
    [] := by decide

end Receive.Effects
