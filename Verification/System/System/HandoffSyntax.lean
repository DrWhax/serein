-- Generated from Swift by Tools/extract-decisions.sh.
namespace SereinSystem.HandoffSyntax

def groupRemote (syncOnly : Bool) := !syncOnly
def groupRecipient (current previous invited pni requesting owner : Bool) := ((((current || previous) || (invited && !pni)) || requesting) && !owner)
def groupEmbed (bytes : Nat) := decide (bytes ≤ 2048)
def groupProfile (sharing key : Bool) (recipients members invited : List Nat) :=
  sharing && key && recipients.all (fun p => members.contains p || invited.contains p)
def queuedRoute (same empty eligible files edited : Bool) := same && (!empty) && eligible && (files == edited)
def syncRoute (localOnly direct same : Bool) := localOnly && direct && same
def expired (start seconds now : Int) := ((decide (seconds > 0)) && (decide (start <= (now - (seconds * 1000)))))
def reconcile (keys stable : Bool) (stored live accepted : Nat) : Option Nat :=
  let keep := (accepted == stored)
  if keys && stable && (keep || live == stored) then some (if keep then live else accepted) else none

end SereinSystem.HandoffSyntax
