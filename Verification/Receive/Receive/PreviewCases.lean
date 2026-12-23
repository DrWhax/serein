import Receive.Submission

/-! The oracle specifies the title and body recipe. Only flags and branch
names cross the process boundary. Swift supplies localized strings and literals. -/
namespace Receive.Preview

private def parseMode : String → Option Mode
  | "off" => some .off
  | "count" => some .count
  | "name" => some .name
  | "message" => some .message
  | _ => none

private def parseContent : String → Option Content
  | "text" => some .text
  | "photo" => some (.media .photo)
  | "gif" => some (.media .gif)
  | "video" => some (.media .video)
  | "voice" => some (.media .voice)
  | "audio" => some (.media .audio)
  | "file" => some (.media .file)
  | "sticker" => some (.sticker none)
  | "emoji" => some (.sticker (some "star"))
  | _ => none

private def bit : String → Option Bool
  | "1" => some true
  | "0" => some false
  | _ => none

private def titleCode : Title → String
  | .app => "app"
  | .named n => (if n.sender.isSome then "sender" else "unknown") ++
      (if n.group.isSome then "-group" else "")

private def mediaCode : Media → String
  | .gif => "gif" | .photo => "photo" | .video => "video" | .voice => "voice"
  | .audio => "audio" | .file => "file"

private def bodyCode : Body → String
  | .generic => "generic"
  | .notice _ => "notice"
  | .literal _ => "body"
  | .reaction _ _ _ => "reaction"
  | .media kind caption => mediaCode kind ++ (if caption.isSome then "-caption" else "")
  | .sticker emoji => if emoji.isSome then "emoji" else "sticker"

def answer (fields : List String) : Option String := do
  let [setting, content, sender, group, notice, story, reaction, caption, expiring, hide] := fields | none
  let names : Names := ⟨if ← bit sender then some "sender" else none,
    if ← bit group then some "group" else none⟩
  let p : Pending := ⟨names, "body", if ← bit caption then "caption" else "", ← parseContent content,
    if ← bit notice then some "notice" else none, ← bit story,
    if ← bit reaction then some "reaction" else none, ← bit expiring⟩
  let display := render (← parseMode setting) (← bit hide) p
  match (Submission.prepare 0 0 false display).map Submission.shown with
  | none => return "off"
  | some d => return titleCode d.title ++ " " ++ bodyCode d.body

private def text : Pending := ⟨⟨some "A", none⟩, "body", "", .text, none, false, none, false⟩
private def photo := { text with content := .media .photo, text := "caption" }

example : render .message false text = some ⟨.named text.names, .literal "body"⟩ := by decide
example : render .message false photo = some ⟨.named text.names, .media .photo (some "caption")⟩ := by decide
example : render .message false photo ≠ render .message false text := by decide
example : render .name false photo = render .name false text := by decide
example : answer ["message","photo","1","1","1","1","1","1","0","0"] =
    some "sender-group notice" := by decide
example : answer ["message","emoji","0","0","0","1","1","1","0","0"] =
    some "unknown body" := by decide
example : answer ["message","audio","0","1","0","0","1","1","1","1"] =
    some "unknown-group generic" := by decide
example : answer ["count","emoji","1","1","0","0","1","1","1","0"] =
    some "app generic" := by decide
example : answer ["off","text","1","1","0","0","0","0","0","0"] = some "off" := by decide
example : trace none [.add ⟨.message, text⟩, .add ⟨.count, photo⟩, .flush false true,
    .flush false true] = [none, none, some ⟨.app, .generic⟩, none] := by decide

end Receive.Preview
