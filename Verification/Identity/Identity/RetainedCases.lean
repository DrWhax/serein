import Identity.Retained
import Identity.Trace

/-! A retained Messenger with ACI 0 and key 0. Two contacts are initially
unverified, so an accepted batch must leave an observable notice and sync for each. -/
namespace Identity.Retained

open Queue.Lifecycle (Store clear relink)

private def initial : S :=
  { S.init with rows := fun p =>
      if p < 2 then some ⟨p, false, true, .unverified, true⟩ else none }

private def accountCase (mode : String) : Option (Store × Nat) := do
  let disk : Store := ⟨0, 0, true, [], [], []⟩
  match mode with
  | "active" => return (disk, 0)
  | "unlink" => return (clear disk, 0)
  | "same" => return (← relink (clear disk) 0, 0)
  | "key" => return (← relink (clear disk) 0, 1)
  -- A different active account in the test store, independent of DeviceLinker's ACI check.
  | "owner" => return ({ disk with owner := 1 }, 0)
  | _ => none

private def peerCase (mode : String) : Option (S × Snap) := do
  let x : Snap := ⟨0, 0, 1, 1⟩
  match mode with
  | "same" => return (initial, x)
  | "key" => return (saveKey 1 2 initial, x)
  | "missing" => return ({ initial with rows := upd initial.rows 1 none }, x)
  | "otherOwner" => return (initial, { x with aci := 1 })
  | "otherKey" => return (initial, { x with ourKey := 1 })
  | _ => none

def scenario : List String → Option S
  | [account, peer, action] => do
    let (disk, key) ← accountCase account
    let (s, second) ← peerCase peer
    let first : Snap := ⟨0, 0, 0, 0⟩
    let op ← match action with
      | "approve" => some (Action.approveBatch [first, second])
      | "reverse" => some (Action.approveBatch [second, first])
      | "repeat" => some (Action.approveBatch [first, second, first])
      | "verify" => some (Action.toggle second true)
      | "unverify" => some (Action.toggle second false)
      | "empty" => some (Action.approveBatch [])
      | _ => none
    return commit disk key s op
  | _ => none

private def result (fields : List String) : Option (Res × List Sync) :=
  (scenario fields).map fun s => (s.last, s.jobs)

example : result ["active", "same", "approve"] =
    some (.ok, [⟨0, 0, false⟩, ⟨1, 1, false⟩]) := by decide
example : result ["same", "same", "verify"] = some (.ok, [⟨1, 1, true⟩]) := by decide
example : result ["active", "key", "approve"] = some (.stale, []) := by decide
example : result ["key", "otherKey", "verify"] = some (.stale, []) := by decide
example : result ["owner", "otherOwner", "unverify"] = some (.stale, []) := by decide
example : result ["unlink", "same", "verify"] = some (.stale, []) := by decide
example : result ["unlink", "same", "empty"] = some (.ok, []) := by decide

end Identity.Retained
