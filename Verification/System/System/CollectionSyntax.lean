-- Generated from Swift by Tools/extract-decisions.sh.
namespace SereinSystem.CollectionSyntax

structure Profile where
  calls : Bool
  mentions : Bool
  members : List Nat

def permits (call mention : Bool) (chat : Nat) : Option Profile → Bool
  | none => true
  | some p => if (call && p.calls) then true else if (mention && p.mentions) then true else (p.members.contains chat)

def fits (left : Int) : List Int → Bool
  | [] => (decide (left >= 0))
  | cost :: rest =>
    if (decide (cost >= 0)) && (decide (cost <= left)) then fits (left - cost) rest else false

def transcript (update present : Bool) := (update == present)
def visible (erased deleted expired : Bool) := (((!erased) && (!deleted)) && (!expired))
def mirror (edited latest original : Bool) := (latest || ((!edited) && original))
def accept (owner occurrence revision peer : Bool) := (((owner && occurrence) && revision) && peer)
def retry (planned current sent : Bool) := ((planned && current) && (!sent))
def publish (same live cancelled : Bool) := (((!cancelled) && same) && live)
def ordered (long : Option Nat) (files : List Nat) := (([long].filterMap id) ++ files)
def matchesWire (stored wire : List Nat) := (stored == wire)

end SereinSystem.CollectionSyntax
