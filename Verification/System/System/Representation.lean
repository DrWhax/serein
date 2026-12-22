import System.Transitions

namespace SereinSystem.Representation
open Transitions

abbrev Byte := BitVec 8
abbrev Word := BitVec 32

-- Little-endian fields. Padding bytes and the payload of a nil optional
-- are unconstrained. The probe checks the chosen ABI on the build host.
structure Bytes where
  b0 : Byte
  b1 : Byte
  b2 : Byte
  b3 : Byte

def emit (w : Word) : Bytes :=
  ⟨w.extractLsb' 0 8, w.extractLsb' 8 8, w.extractLsb' 16 8, w.extractLsb' 24 8⟩
def load (b : Bytes) : Word := b.b3 ++ b.b2 ++ b.b1 ++ b.b0

theorem little_endian (w : Word) : load (emit w) = w := by
  unfold load emit
  dsimp only
  repeat' rw [BitVec.extractLsb'_append_extractLsb'_eq_extractLsb' (by rfl)]
  change w.extractLsb' 0 32 = w
  simp

def optBool : Option Bool → Byte
  | none => 2 | some false => 0 | some true => 1
def requestCode : Request → Byte
  | .accept => 0 | .delete => 1 | .block => 2 | .blockAndDelete => 3 | .spam => 4 | .blockAndSpam => 5
def decisionCode : Decision → Byte
  | .keep => 0 | .install => 1 | .refresh => 2

theorem discriminators (b c : Option Bool) (r s : Request) (i j : Decision) :
    (optBool b = optBool c ↔ b = c) ∧ (requestCode r = requestCode s ↔ r = s) ∧
    (decisionCode i = decisionCode j ↔ i = j) := by
  refine ⟨?_,?_,?_⟩
  · rcases b with _|(_|_) <;> rcases c with _|(_|_) <;> decide
  · cases r <;> cases s <;> decide
  · cases i <;> cases j <;> decide

def tag (s : Option Word) : Byte := if s.isSome then 0 else 1
def decode (b : Bytes) (t : Byte) := if t = 0 then some (load b) else none

-- ConversationState.Timer: seconds[0..3], tag[4], padding[5..7], version[8..11].
structure Stored where
  seconds : Bytes
  flag : Byte
  padding : BitVec 24
  version : Bytes

def stored (v : Word) (s : Option Word) (junk : Word) (pad : BitVec 24) : Stored :=
  ⟨emit (s.getD junk),tag s,pad,emit v⟩

-- The local and remote Swift tuples put the version first, then the
-- optional seconds, then the Boolean. Their stride includes two pad bytes.
structure Returned where
  version : Bytes
  seconds : Bytes
  flag : Byte
  notice : Byte
  padding : BitVec 16

def registers (t : Returned) : BitVec 64 × BitVec 64 :=
  (load t.seconds ++ load t.version, ((t.notice ++ t.flag).zeroExtend 64))

def fields (lo hi : BitVec 64) : Word × Option Word × Bool :=
  (lo.setWidth 32, if hi &&& 1 = 0 then some ((lo >>> 32).setWidth 32) else none, hi &&& 256 == 256)

theorem layout (v : Word) (s : Option Word) (notice : Bool) (junk : Word) (pad : BitVec 24) (tailPad : BitVec 16) :
    let x := stored v s junk pad
    let t : Returned := ⟨x.version,x.seconds,x.flag,optBool (some notice),tailPad⟩
    let (lo,hi) := registers t
    (load x.version,decode x.seconds x.flag) = (v,s) ∧ fields lo hi = (v,s,notice) := by
  have unpack (a b : Word) :
      (a ++ b).setWidth 32 = b ∧ ((a ++ b) >>> 32).setWidth 32 = a := by
    exact ⟨BitVec.setWidth_append_eq_right, BitVec.extractLsb'_append_eq_left⟩
  dsimp only [stored,registers,decode,fields]
  simp only [little_endian,(unpack _ _).1,(unpack _ _).2]
  cases s <;> cases notice <;> simp [optBool, tag]

end SereinSystem.Representation
