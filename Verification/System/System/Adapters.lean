-- Generated from handwritten Swift by Tools/extract-decisions.sh.
import System.Extracted
import System.Disclosure

namespace SereinSystem.Adapters

inductive Privacy where | off | count | name | message deriving DecidableEq

def deletion (x0 : Option Bool) (x1 : Bool) (x2 : Option Bool) (x3 : Bool) : Bool :=
  Extracted.deletion (x0 == some true) x1 (x2 == some true) x3

def reaction (x0 : Bool) (x1 : Option Bool) (x2 : Bool) (x3 : Bool) (x4 : Bool) (x5 : Bool) : Bool :=
  Extracted.reaction x0 (Option.getD x1 false) x2 x3 x4 x5

def receipt (x0 : Bool) (x1 : UInt8) (x2 : UInt8) : Bool :=
  Extracted.receipt x0 (decide (x2 > x1))

def profile (x0 : Bool) (x1 : Bool) (x2 : Option Bool) (x3 : Bool) (x4 : Bool) : Bool :=
  Disclosure.profile x0 x1 (x2 == some true) x3 x4

def showsBody (x0 : Privacy) (x1 : Bool) (x2 : Bool) : Bool :=
  (if (x0 == Privacy.message) then (!(x1 && x2)) else false)

end SereinSystem.Adapters
