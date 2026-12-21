import System.Swift

namespace SereinSystem.Interleaving.Arm64

/-- Only bit zero of W0–W4, W8, W9 and the Z flag can affect these leaves.
Each accepted program must end in AND W0,W8,#1 followed by RET. None of
the modeled instructions reads memory or shifts a high bit into bit zero. -/
structure Input where
  a : Bool
  b : Bool
  c : Bool
  d : Bool
  e : Bool

def run (i : Input) (r8 r9 z : Bool) : List Nat → Option Bool
  | [0x12000100, 0xd65f03c0] => some r8
  | 0x0a010008 :: xs => run i (i.a && i.b) r9 z xs      -- AND W8,W0,W1
  | 0x0a020108 :: xs => run i (r8 && i.c) r9 z xs       -- AND W8,W8,W2
  | 0x0a020028 :: xs => run i (i.b && i.c) r9 z xs      -- AND W8,W1,W2
  | 0x0a030108 :: xs => run i (r8 && i.d) r9 z xs       -- AND W8,W8,W3
  | 0x0a080128 :: xs => run i (r9 && r8) r9 z xs        -- AND W8,W9,W8
  | 0x0a200028 :: xs => run i (i.b && !i.a) r9 z xs     -- BIC W8,W1,W0
  | 0x0a290108 :: xs => run i (r8 && !r9) r9 z xs       -- BIC W8,W8,W9
  | 0x0a210009 :: xs => run i r8 (i.a && !i.b) z xs     -- BIC W9,W0,W1
  | 0x0a280128 :: xs => run i (r9 && !r8) r9 z xs       -- BIC W8,W9,W8
  | 0x2a040069 :: xs => run i r8 (i.d || i.e) z xs      -- ORR W9,W3,W4
  | 0x2a030048 :: xs => run i (i.c || i.d) r9 z xs      -- ORR W8,W2,W3
  | 0x2a040108 :: xs => run i (r8 || i.e) r9 z xs       -- ORR W8,W8,W4
  | 0x52000068 :: xs => run i (!i.d) r9 z xs            -- EOR W8,W3,#1
  | 0x52000049 :: xs => run i r8 (!i.c) z xs            -- EOR W9,W2,#1
  | 0x7200003f :: xs => run i r8 r9 (!i.b) xs           -- TST W1,#1
  | 0x7200001f :: xs => run i r8 r9 (!i.a) xs           -- TST W0,#1
  | 0x1a8803e8 :: xs => run i (if z then false else r8) r9 z xs -- CSEL W8,WZR,W8,EQ
  | 0x1a8813e8 :: xs => run i (if !z then false else r8) r9 z xs -- CSEL W8,WZR,W8,NE
  | _ => none

def timerCode := [0x0a010008, 0x12000100, 0xd65f03c0]
def storageCode := [0x0a200028, 0x12000100, 0xd65f03c0]
def profileCode := [0x0a010008, 0x0a020108, 0x2a040069, 0x0a290108, 0x12000100, 0xd65f03c0]
def postCode := [0x52000068, 0x2a040108, 0x52000049, 0x0a080128, 0x7200003f, 0x1a8803e8,
  0x7200001f, 0x1a8803e8, 0x12000100, 0xd65f03c0]
def resendCode := [0x0a020028, 0x0a030108, 0x7200001f, 0x1a8813e8, 0x12000100, 0xd65f03c0]
def viewCode := [0x2a030048, 0x0a210009, 0x0a280128, 0x12000100, 0xd65f03c0]
def attachmentCode := [0x0a020028, 0x0a030108, 0x7200001f, 0x1a8803e8, 0x12000100, 0xd65f03c0]

def programs : List (String × List Nat) :=
  [("acceptsTimer",timerCode), ("storageSharing",storageCode), ("profile",profileCode),
   ("mayPost",postCode), ("resend",resendCode), ("viewOnce",viewCode), ("attachment",attachmentCode)]

theorem leaves (i : Input) (x y z : Bool) :
    programs.map (fun (name, code) => (name, run i x y z code)) =
    policies.map (fun p => (p.name, some (p.run ([i.a,i.b,i.c,i.d,i.e].take p.labels.length)))) := by
  rcases i with ⟨a,b,c,d,e⟩
  cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> rfl

end SereinSystem.Interleaving.Arm64
