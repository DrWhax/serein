import System.Interleaving

namespace SereinSystem.Transitions

inductive Request where
  | accept | delete | block | blockAndDelete | spam | blockAndSpam
  deriving DecidableEq, Repr

inductive Decision where
  | keep | install | refresh
  deriving DecidableEq, Repr

structure Inputs where
  version : UInt32 := 0
  seconds : Option UInt32 := none
  incoming : UInt32 := 0
  duration : UInt32 := 0
  explicitUpdate : Bool := false
  request : Request := .accept
  first : Bool := false
  known : Bool := false
  supplied : Bool := false
  same : Bool := false
  aci : Bool := false

inductive Slot : Type → Type 1 where
  | version : Slot UInt32
  | seconds : Slot (Option UInt32)
  | incoming : Slot UInt32
  | duration : Slot UInt32
  | explicitUpdate : Slot Bool
  | request : Slot Request
  | first : Slot Bool
  | known : Slot Bool
  | supplied : Slot Bool
  | same : Slot Bool
  | aci : Slot Bool

def Slot.name : {α : Type} → Slot α → String
  | _, .version => "version"
  | _, .seconds => "seconds"
  | _, .incoming => "incoming"
  | _, .duration => "duration"
  | _, .explicitUpdate => "explicitUpdate"
  | _, .request => "request"
  | _, .first => "first"
  | _, .known => "known"
  | _, .supplied => "supplied"
  | _, .same => "same"
  | _, .aci => "aci"

@[simp] def Slot.read (i : Inputs) : {α : Type} → Slot α → α
  | _, .version => i.version
  | _, .seconds => i.seconds
  | _, .incoming => i.incoming
  | _, .duration => i.duration
  | _, .explicitUpdate => i.explicitUpdate
  | _, .request => i.request
  | _, .first => i.first
  | _, .known => i.known
  | _, .supplied => i.supplied
  | _, .same => i.same
  | _, .aci => i.aci

/-- A type-indexed language. Comparisons and increments take UInt32,
and both branches must produce the same type. -/
inductive Term : Type → Type 1 where
  | field {α : Type} (slot : Slot α) : Term α
  | word (n : UInt32) : Term UInt32
  | flag (b : Bool) : Term Bool
  | action (r : Request) : Term Request
  | outcome (d : Decision) : Term Decision
  | sameWord (l r : Term UInt32) : Term Bool
  | sameRequest (l r : Term Request) : Term Bool
  | lt (l r : Term UInt32) : Term Bool
  | neg (b : Term Bool) : Term Bool
  | either (l r : Term Bool) : Term Bool
  | both (l r : Term Bool) : Term Bool
  | choose {α : Type} (test : Term Bool) (yes no : Term α) : Term α
  | next (n : Term UInt32) : Term UInt32
  | present {α : Type} (a : Term α) : Term (Option α)
  | absent {α : Type} : Term (Option α)
  | value (a : Term (Option UInt32)) : Term UInt32
  | advance (p c : Term Bool) : Term Bool

open Term

def eval (i : Inputs) : {α : Type} → Term α → α
  | _, .field slot => slot.read i
  | _, .word n => n
  | _, .flag b => b
  | _, .action r => r
  | _, .outcome d => d
  | _, .sameWord l r => decide (eval i l = eval i r)
  | _, .sameRequest l r => decide (eval i l = eval i r)
  | _, .lt l r => decide (eval i l < eval i r)
  | _, .neg b => !(eval i b)
  | _, .either l r => eval i l || eval i r
  | _, .both l r => eval i l && eval i r
  | _, .choose c y n => if eval i c then eval i y else eval i n
  | _, .next n => if eval i n = 4294967295 then eval i n else eval i n + 1
  | _, .present a => some (eval i a)
  | _, .absent => none
  | _, .value a => (eval i a).getD 0
  | _, .advance p c => Interleaving.acceptsTimer (eval i p) (eval i c)

def selectTerm (c : Term Bool) (a b : Term α) : Term α :=
  match c with
  | .flag true => a
  | .flag false => b
  | .neg t => .choose t b a
  | other => .choose other a b

theorem select_correct (i : Inputs) (c : Term Bool) (a b : Term α) :
    eval i (selectTerm c a b) = eval i (.choose c a b) := by
  unfold selectTerm
  split <;> simp [eval] <;> split <;> simp_all

def lower : {α : Type} → Term α → Term α
  | _, .sameWord l r => .sameWord (lower l) (lower r)
  | _, .sameRequest l r => .sameRequest (lower l) (lower r)
  | _, .lt l r => .lt (lower l) (lower r)
  | _, .neg b => .neg (lower b)
  | _, .either l r => .either (lower l) (lower r)
  | _, .both l r => .both (lower l) (lower r)
  | _, .choose c y n => selectTerm (lower c) (lower y) (lower n)
  | _, .next n => .next (lower n)
  | _, .present a => .present (lower a)
  | _, .value a => .value (lower a)
  | _, .advance p c => .advance (lower p) (lower c)
  | _, other => other

theorem lower_correct (i : Inputs) (t : Term α) : eval i (lower t) = eval i t := by
  induction t <;> simp [lower, select_correct, eval, *]

private def requestTag : Request → String
  | .accept => ".accept"
  | .delete => ".delete"
  | .block => ".block"
  | .blockAndDelete => ".blockAndDelete"
  | .spam => ".spam"
  | .blockAndSpam => ".blockAndSpam"

private def decisionTag : Decision → String
  | .keep => "IdentityAction.keep"
  | .install => "IdentityAction.install"
  | .refresh => "IdentityAction.refresh"

def render : {α : Type} → Term α → String
  | _, .field slot => slot.name
  | _, .word n => "UInt32(" ++ toString n ++ ")"
  | _, .flag b => toString b
  | _, .action r => requestTag r
  | _, .outcome d => decisionTag d
  | _, .sameWord l r => "(" ++ render l ++ " == " ++ render r ++ ")"
  | _, .sameRequest l r => "(" ++ render l ++ " == " ++ render r ++ ")"
  | _, .lt l r => "(" ++ render l ++ " < " ++ render r ++ ")"
  | _, .neg b => "!(" ++ render b ++ ")"
  | _, .either l r => "(" ++ render l ++ " || " ++ render r ++ ")"
  | _, .both l r => "(" ++ render l ++ " && " ++ render r ++ ")"
  | _, .choose c y n => "(" ++ render c ++ " ? " ++ render y ++ " : " ++ render n ++ ")"
  | _, .next n => "(" ++ render n ++ " == UInt32.max ? UInt32.max : " ++ render n ++ " + 1)"
  | _, .present a => "Optional.some(" ++ render a ++ ")"
  | _, .absent => "nil"
  | _, .value a => "(" ++ render a ++ " ?? 0)"
  | _, .advance p c => "VerifiedPolicy.acceptsTimer(present: " ++ render p ++ ", current: " ++ render c ++ ")"

def version := field .version
def seconds := field .seconds
def incoming := field .incoming
def duration := field .duration
def explicitUpdate := field .explicitUpdate
def changed := neg (.sameWord (.value seconds) duration)
def normalized := choose (.sameWord duration (.word 0)) .absent (.present duration)
def advanceVersion := advance (.lt (.word 0) incoming) (.neg (.lt incoming version))
def acceptDuration := either explicitUpdate advanceVersion
def remoteVersion := choose advanceVersion incoming version
def remoteSeconds := choose acceptDuration normalized seconds
def notice := either explicitUpdate (.both advanceVersion changed)
def localVersion := choose changed (.next version) version

theorem no_wrap (i : Inputs) : i.version ≤ eval i (lower localVersion) := by
  rw [lower_correct]
  simp [localVersion, eval, version]
  have h := UInt32.toNat_lt i.version
  by_cases top : i.version = 4294967295
  · simp [top]
  · simp [top, UInt32.le_iff_toNat_le, apply_ite UInt32.toNat, UInt32.toNat_add]
    rw [← UInt32.toNat_inj] at top
    change i.version.toNat ≠ 4294967295 at top
    split <;> omega

theorem explicit_installs (i : Inputs) (h : i.explicitUpdate = true) :
    eval i (lower remoteSeconds) = eval i normalized ∧ eval i (lower notice) = true := by
  simp [lower_correct, remoteSeconds, notice, acceptDuration, explicitUpdate, eval, h]

theorem versions (i : Inputs) : eval i (lower remoteVersion) = max i.version i.incoming := by
  rw [lower_correct]
  simp [remoteVersion, advanceVersion, Interleaving.acceptsTimer, version, incoming, eval]
  rw [UInt32.max_def]
  (repeat' split) <;> simp [UInt32.le_iff_toNat_le, UInt32.lt_iff_toNat_lt, ← UInt32.toNat_inj] at * <;> omega

def isAction (r : Request) := Term.sameRequest (field .request) (action r)
def rejects := either (isAction .block) (either (isAction .blockAndDelete) (isAction .blockAndSpam))
def removes := either (isAction .delete) (isAction .blockAndDelete)
def reports := either (isAction .spam) (isAction .blockAndSpam)
def blocked := choose (isAction .accept) (.present (.flag false)) (choose rejects (.present (.flag true)) .absent)
def sharing := choose (isAction .spam) .absent (.present (isAction .accept))

theorem responses (i : Inputs) :
    (eval i (lower blocked), eval i (lower sharing), eval i (lower removes), eval i (lower reports)) =
    match i.request with
    | .accept => (some false, some true, false, false)
    | .delete => (none, some false, true, false)
    | .block => (some true, some false, false, false)
    | .blockAndDelete => (some true, some false, true, false)
    | .spam => (none, none, false, true)
    | .blockAndSpam => (some true, some false, false, true) := by
  cases h : i.request <;> simp [lower_correct, blocked, sharing, removes, reports, rejects, isAction, eval, h]

def identity : Term Decision :=
  let first := field .first
  let known := field .known
  let same := field .same
  choose (field .supplied)
    (choose (either first (either (.neg known) same)) (.outcome .install)
      (choose (field .aci) (.outcome .refresh) (.outcome .keep)))
    (.outcome .keep)

theorem install_iff (i : Inputs) :
    eval i (lower identity) = .install ↔
      i.supplied = true ∧ (i.first = true ∨ i.known = false ∨ i.same = true) := by
  simp [lower_correct, identity, eval]
  grind

private def code (x : Term α) := render (lower x)
def swift : String :=
  "// Generated by Tools/generate-policy.sh from System.Transitions. Do not edit.\n" ++
  "import PolicyCore\n\n" ++
  "public enum Transitions {\n" ++
  "    public enum Request: Int, Sendable { case accept = 1, delete, block, blockAndDelete, spam, blockAndSpam }\n" ++
  "    public enum IdentityAction: Sendable { case keep, install, refresh }\n\n" ++
  "    @inline(never) public static func remoteTimer(version: UInt32, seconds: UInt32?, incoming: UInt32, duration: UInt32, explicitUpdate: Bool)\n" ++
  "        -> (version: UInt32, seconds: UInt32?, notice: Bool) {\n" ++
  "        (" ++ code remoteVersion ++ ",\n         " ++ code remoteSeconds ++ ",\n         " ++ code notice ++ ")\n    }\n\n" ++
  "    @inline(never) public static func localTimer(version: UInt32, seconds: UInt32?, duration: UInt32) -> (version: UInt32, seconds: UInt32?, notice: Bool) {\n" ++
  "        (" ++ code localVersion ++ ", " ++ code normalized ++ ", " ++ code changed ++ ")\n    }\n\n" ++
  "    @inline(never) public static func response(_ request: Request) -> (blocked: Bool?, sharing: Bool?, remove: Bool, report: Bool) {\n" ++
  "        (" ++ code blocked ++ ",\n         " ++ code sharing ++ ", " ++ code removes ++ ", " ++ code reports ++ ")\n    }\n\n" ++
  "    @inline(never) public static func identity(first: Bool, known: Bool, supplied: Bool, same: Bool, aci: Bool) -> IdentityAction {\n" ++
  "        " ++ code identity ++ "\n    }\n}\n"

end SereinSystem.Transitions
