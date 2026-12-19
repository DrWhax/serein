import Send.Fanout
import Send.Trace

/-! A group of three, with a multi-recipient request held for accounts 0 and 1.
A concurrent send can reserve or deliver to 2, or rotate by dropping 0 from its plan.
The final membership, blocks, source row and individual peer check vary independently. -/
namespace Send.Fanout

private def prepared (update : Bool) : Group.S :=
  let initial := Group.S.init [0, 1, 2] (fun _ => [1])
  [Group.Ev.queue [0, 1] update, .plan 0, .distribute 0, .distribute 0].foldl Group.step initial

private def concurrent (g : Group.S) (mode : String) (update : Bool) : Option (Group.S × Nat × List Nat) := do
  let expand := [Group.Ev.queue [0, 1, 2] false, .plan 1].foldl Group.step g
  let rotate := [Group.Ev.queue [1, 2] update, .plan 1, .distribute 1, .distribute 1].foldl Group.step g
  match mode with
  | "steady" => return (g, g.epoch, [0, 1])
  | "reserved" => return (expand, g.epoch, [0, 1])
  | "delivered" => return (Group.step expand (.distribute 1), g.epoch, [0, 1])
  | "stale" => return (Group.step g .expire, g.epoch, [0, 1])
  | "rotated" => return (rotate, g.epoch, [0, 1])
  | "fresh" => return (rotate, rotate.epoch, [1, 2])
  | _ => none

private def bits (xs : List Nat) : String :=
  String.join ([0, 1, 2].map fun x => b01 (xs.contains x))

/-- The single-peer observations are final checks for address 2. They are
independent of the plan observations, just like the held multi-recipient check. -/
def scenario : List String → Option String
  | [mode, payload, mask, blocked, groupBlocked, state, matching] => do
    let kind ← match payload with
      | "message" => some Kind.message
      | "retract" => some Kind.retract
      | "update" => some Kind.update
      | _ => none
    let msg ← match state with
      | "live" => some Msg.live
      | "erased" => some Msg.erased
      | "gone" => some Msg.gone
      | _ => none
    let m ← ["0","1","2","3","4","5","6","7"].idxOf? mask
    let update := kind == .update
    let (prior, gen, targets) ← concurrent (prepared update) mode update
    let g := [0, 1, 2].foldl (fun g a => if m.testBit a then g else Group.step g (.remove a)) prior
    let ids := if ← p01 blocked then [2] else []
    let groups := if ← p01 groupBlocked then [0] else []
    let send : Send.S := ⟨ids, [], groups, fun _ => msg, fun _ => g.members⟩
    let identity := Identity.saveKey 2 0 Identity.S.init
    let key := if ← p01 matching then 0 else 1
    let packet : Packet := ⟨0, kind, [0]⟩
    let (inside, outside) := plan send g kind [0, 1, 2, 2]
    let checks := [gen == g.epoch, keyOK g gen, multi send g packet gen targets,
      individual send g identity packet 2 key, individual send g identity ⟨0, .distribution, []⟩ 2 key]
    return " ".intercalate ([String.join (checks.map b01), bits inside, bits outside,
      bits (g.distributed.map Prod.fst), bits (g.delivered.map Prod.fst)])
  | _ => none

-- Nonvacuity controls. An additional reservation is enough to require re-planning,
-- even when its delivery has not completed. A newly rotated send can make progress.
example : scenario ["steady","message","7","0","0","live","1"] =
    some "11111 111 000 110 110" := by decide
example : scenario ["reserved","message","3","0","0","live","1"] =
    some "10000 110 000 111 110" := by decide
example : scenario ["rotated","message","7","0","0","live","1"] =
    some "00011 111 000 011 011" := by decide
example : scenario ["fresh","message","6","0","0","live","1"] =
    some "11111 011 000 011 011" := by decide
example : scenario ["steady","update","3","0","0","live","1"] =
    some "11110 110 001 110 110" := by decide
example : scenario ["steady","retract","7","0","0","gone","1"] =
    some "11111 111 000 110 110" := by decide
example : scenario ["steady","message","7","0","0","gone","1"] =
    some "11001 111 000 110 110" := by decide

/-! Run the gated transitions themselves, in addition to the database decisions above. -/
private def openGroup : Send.S := ⟨[], [], [], fun _ => .live, fun _ => [0, 1, 2]⟩
private def peers := Identity.saveKey 2 0 (Identity.saveKey 1 0 (Identity.saveKey 0 0 Identity.S.init))
private def queued : Group.S :=
  [Group.Ev.queue [0, 1] false, .plan 0].foldl Group.step (Group.S.init [0, 1, 2] (fun _ => [1]))
private def first := distribute openGroup queued peers 0 0 0
private def ready := distribute openGroup first peers 0 0 0
private def emit (s : Send.S) (g : Group.S) (k : Nat) :=
  Group.newOut g (submit s g ⟨0, .message, [0]⟩ k)

example : Group.newOut queued first = [(0, "key")] := by decide
example : Group.newOut queued (distribute openGroup queued peers 0 0 1) = [] := by decide
example : emit openGroup first 0 = [] := by decide
example : emit openGroup ready 0 = [(0, "content"), (1, "content")] := by decide
example : emit { openGroup with blockedGroups := [0] } ready 0 = [] := by decide
example : emit { openGroup with msgs := fun _ => .erased } ready 0 = [] := by decide

-- A concurrent plan reserves a device for 2, then 2 leaves. The original targets
-- are both still members. Replanning for them rotates and requires fresh deliveries.
private def removed : Group.S :=
  [Group.Ev.queue [0, 1, 2] false, .plan 1, .remove 2].foldl Group.step ready
private def replanned := Group.step removed (.plan 0)
private def delivered := distribute openGroup (distribute openGroup replanned peers 0 0 0) peers 0 0 0
example : emit openGroup removed 0 = [] := by decide
example : replanned.epoch = ready.epoch + 1 := by decide
example : emit openGroup replanned 0 = [] := by decide
example : emit openGroup delivered 0 = [(0, "content"), (1, "content")] := by decide

end Send.Fanout
