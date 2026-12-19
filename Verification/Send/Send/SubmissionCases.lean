import Send.LibsignalContract
import Send.Trace

/-! Coordinates for the Swift database matrix. Peer 0, group 0, one named message,
key 0 at encryption. Each scenario describes the final read after holding the request. -/
namespace Send.Submission

private def identityCase : String → Option (Option Identity.Row)
  | "same" => some (some ⟨0, true, true, .dflt, false⟩)
  | "replaced" => some (some ⟨1, false, true, .dflt, true⟩)
  | "unverified" => some (some ⟨0, false, true, .unverified, true⟩)
  | "missing" => some none
  | _ => none

private def sourceCase (body : Body) (mode : String) : Option (Source × Resend.S) :=
  let sent := Resend.record .init 1 0 0 [1]
  let held := Source.retry 1 ⟨1, 1, 0⟩
  match mode with
  | "fresh" => some (.fresh body, .init)
  | "retry" => some (held, sent)
  | "receipt" => some (held, Resend.receipt sent 0 1 1)
  -- A new record with the same numeric row ID and a different immutable context.
  | "reused" => some (held, Resend.record .init 1 1 0 [1])
  | _ => none

def decisions : List String → Option (Bool × Bool × Bool)
  | [group, retract, mode, contactBlock, groupBlock, present, erased, key] => do
    let body : Body := ⟨if ← p01 group then some 0 else none,
      if ← p01 retract then .data ⟨true, false⟩ else .content, [0]⟩
    let (source, log) ← sourceCase body mode
    let ids := if ← p01 contactBlock then [0] else []
    let groups := if ← p01 groupBlock then [0] else []
    let members := if ← p01 present then [0] else []
    let msg := if ← p01 erased then Msg.erased else .live
    let row ← identityCase key
    let send : Send.S := ⟨ids, [], groups, fun _ => msg, fun _ => members⟩
    let v : View := ⟨send, { Identity.S.init with rows := fun _ => row }, log⟩
    return (permits ⟨fun _ => body, ⟨[]⟩⟩ v ⟨0, 0, source⟩,
      storedKey v.identity 0 == some 0, trustedForSending v.identity 0 0)
  | _ => none

private def parseCase (fields : List String) : Option Bool := (decisions fields).map (·.1)

-- Independent expectations for both granting and refusing requests.
example : decisions ["0","0","fresh","0","0","0","0","missing"] = some (false, false, true) := by decide
example : decisions ["0","0","fresh","0","0","0","0","unverified"] = some (false, true, false) := by decide
example : parseCase ["0","0","fresh","0","0","0","0","same"] = some true := by decide
example : parseCase ["1","0","retry","0","0","1","0","same"] = some true := by decide
example : parseCase ["1","1","retry","0","0","1","1","same"] = some true := by decide
example : parseCase ["1","0","fresh","1","0","1","0","same"] = some true := by decide
example : parseCase ["1","0","retry","1","0","1","0","same"] = some false := by decide
example : parseCase ["1","0","retry","0","0","0","0","same"] = some false := by decide
example : parseCase ["0","0","retry","0","0","0","0","replaced"] = some false := by decide
example : parseCase ["0","0","receipt","0","0","0","0","same"] = some false := by decide
example : parseCase ["0","0","reused","0","0","0","0","same"] = some false := by decide

end Send.Submission
