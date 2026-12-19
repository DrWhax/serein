import Media.Lifetime
import Queue.Lifecycle

/-!
One stored incoming view-once message. Disk is a projection of the durable state.
All viewer stages, including permission to present decoded data, are volatile.
A monotonically fresh token distinguishes operations. It is not read from disk.
-/
namespace SereinSystem

abbrev Message := Media.Lifetime.State
abbrev Account := Queue.Lifecycle.Store

structure Disk where
  account : Account
  message : Message
  deriving DecidableEq, Repr

inductive Stage | idle | decoding | ready | granted | visible
  deriving DecidableEq, Repr

structure State where
  disk : Disk
  stage : Stage
  token : Nat
  /-- Ghost observation. No transition consults it. -/
  shown : Nat
  deriving DecidableEq, Repr

def initial (d : Disk) : State := ⟨d, .idle, 0, 0⟩

inductive Result | rollback | crashBefore | crashAfter | committed
  deriving DecidableEq, Repr

inductive Event
  | begin
  | decoded (token : Nat) (ok : Bool)
  | write (token : Nat) (result : Result)
  | present (token : Nat)
  | close
  | restart
  | unlink
  | relink (account : Nat)
  | syncOpen
  | remove
  | advance (ms : Nat)
  deriving DecidableEq, Repr

/-- Authorization at the storage writer. The message in this projection is
the one that supplied the decoded attachment. -/
def eligible (d : Disk) : Bool :=
  d.account.credentials && d.message.phase == .unopened &&
    Media.permits (Media.Lifetime.db d.message) 0 0

def consumed (d : Disk) : Disk :=
  { d with message := Media.Lifetime.step d.message (.openOnce .local) }

/-- The two durable outcomes of an atomic transaction. A crash or rollback
never returns a presentation grant, even when the data has already committed. -/
def write (s : State) (result : Result) : State :=
  if eligible s.disk then
    match result with
    | .rollback | .crashBefore => { s with stage := .idle }
    | .crashAfter => { s with disk := consumed s.disk, stage := .idle }
    | .committed => { s with disk := consumed s.disk, stage := .granted }
  else { s with stage := .idle }

def step (s : State) : Event → State
  | .begin =>
    if s.stage == .idle && eligible s.disk then
      { s with stage := .decoding, token := s.token + 1 }
    else s
  | .decoded t ok =>
    if s.stage == .decoding && t == s.token then
      { s with stage := if ok then .ready else .idle }
    else s
  | .write t r => if s.stage == .ready && t == s.token then write s r else s
  | .present t =>
    if s.stage == .granted && t == s.token then
      if s.disk.account.credentials && !Media.Lifetime.due s.disk.message then
        { s with stage := .visible, shown := s.shown + 1 }
      else { s with stage := .idle }
    else s
  | .close | .restart => { s with stage := .idle }
  | .unlink =>
    { s with stage := .idle, disk.account := Queue.Lifecycle.clear s.disk.account }
  | .relink a =>
    match Queue.Lifecycle.relink s.disk.account a with
    | none => s
    | some account => { s with stage := .idle, disk.account := account }
  | .syncOpen => { s with disk.message := Media.Lifetime.step s.disk.message (.openOnce .linked) }
  | .remove => { s with disk.message := Media.Lifetime.step s.disk.message .delete, stage := .idle }
  | .advance n => { s with disk.message := Media.Lifetime.step s.disk.message (.advance n) }

def run (s : State) (es : List Event) : State := es.foldl step s

inductive Reach : State → Prop
  | init (d : Disk) : Reach (initial d)
  | next {s} (e : Event) : Reach s → Reach (step s e)

end SereinSystem
