import System.Composition

namespace SereinSystem.Composition
open Rows

def owner : Link := ⟨0,2,3,4,5⟩
def job : Job :=
  { inbound := ⟨0,1,true,false,false,.message,some (0,1),false,false,false⟩
    atReceive := ⟨[],[],[],false,[],[],[(0,⟨1,[0,1],[],false,false⟩)]⟩
    refreshed := false
    hold := ⟨owner,0,1,1,6,7⟩ }

def peer : Trust := ⟨7,true,10000,.verified,true⟩
def group : Membership.State := {rev := 1, role := 1}
def good : Store :=
  ⟨some owner, some 6, some true, some false, true, false, some group, some peer, some none, 10000⟩

def variant : Nat → Store
  | 1 => {good with blocked := true}
  | 2 => {good with shared := some false}
  | 3 | 4 => {good with shared := none}
  | 5 => {good with group := some {group with terminated := true}}
  | 6 => {good with group := some {group with role := 0}}
  | 7 => {good with ownMember := false, left := some true}
  | 8 => {good with identity := some {peer with key := 99}}
  | 9 => {good with identity := some {peer with verified := .unverified}}
  | 10 => {good with identity := none}
  | 11 => {good with message := some (some true)}
  | 12 => {good with message := none}
  | 13 | 14 => {good with message := some none}
  | 15 => {good with account := some {owner with device := 9}}
  | 16 => {good with account := some {owner with credential := 9}}
  | 17 => {good with account := some {owner with registration := 9}}
  | 18 => {good with account := some {owner with localKey := 9}}
  | 19 => {good with account := some {owner with aci := 9}}
  | 20 => {good with profile := none}
  | 21 => {good with profile := some 9}
  | 22 => {good with left := some true}
  | 23 => {good with account := none}
  | 24 => {good with message := some (some false)}
  | 25 => {good with group := none}
  | 26 | 27 => {good with left := none}
  | _ => good

def schedule (variantId cut : Nat) : List Event :=
  let begin := Event.writer (.stage (variant variantId))
  let commit := Event.writer .commit
  match cut with
  | 0 => [begin, commit, .resume, .authorize]
  | 1 => [begin, .writer .rollback, .resume, .authorize]
  | 2 => [begin, commit, .cancel, .resume, .authorize]
  | 3 => [begin, commit, .resume, .cancel, .authorize]
  | 4 => [.resume, .authorize, begin, commit]
  | 5 => [begin, .resume, .authorize, commit]
  | 6 => [.resume, begin, commit, .authorize]
  | _ => [.resume, begin, .writer .rollback, .authorize]

def result (variantId cut : Nat) : Bool :=
  match ((schedule variantId cut).foldl (step job) (start job good)).phase with
  | .submitted _ => true
  | _ => false

theorem witnesses :
    result 0 0 ∧ ¬result 6 0 ∧ result 6 1 ∧ ¬result 0 2 ∧ result 0 3 ∧
    ¬result 8 3 ∧ result 8 4 ∧ result 8 5 ∧ ¬result 8 6 ∧ result 8 7 := by decide

def scenario (line : String) : Option String := do
  let [v,c] ← (line.splitOn " ").mapM String.toNat? | none
  guard (v < 28 && c < 8)
  return if result v c then "1" else "0"

end SereinSystem.Composition
