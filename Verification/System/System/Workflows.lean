import System.Lifecycle
import System.Decisions
import System.Migration
import System.Submission
import Resend.Batch

namespace SereinSystem.Workflows
open Interleaving

/-! A terminal deletion or expiry covers one logical message in one account
generation. A restore must carry the terminal marker. Installing a historical
backup that has lost the marker is deliberately a separate operation. -/
structure Item where
  lifecycle : Lifecycle.State
  copies : Copies
  terminal : Bool

def retire (s : Item) : Item :=
  ⟨Lifecycle.erase s.lifecycle, erase s.copies, true⟩

inductive Effect where
  | delete
  | expire
  | edit (replacement : Copies)
  | retry
  | restore (old : Item)
  | callback (e : Lifecycle.Event)

def applyEffect (s : Item) : Effect → Item
  | .delete | .expire => retire s
  | .edit c => if s.terminal then s else {s with copies := c}
  | .retry => s
  | .restore old => if s.terminal then s else if old.terminal then retire old else old
  | .callback e => {s with lifecycle := Lifecycle.step s.lifecycle e}

def dead (s : Item) :=
  s.terminal ∧ Lifecycle.revoked s.lifecycle ∧ visible s.copies = false

theorem retired (s : Item) : dead (retire s) :=
  ⟨rfl, Lifecycle.erased _, (purge _).1⟩

theorem closed (s : Item) (h : dead s) (xs : List Effect) :
    dead (xs.foldl applyEffect s) := by
  induction xs generalizing s with
  | nil => exact h
  | cons e es ih =>
    apply ih
    cases e with
    | delete | expire => exact retired _
    | retry => exact h
    | callback e => exact ⟨h.1,Lifecycle.closed _ h.2.1 [e],h.2.2⟩
    | _ => simpa only [applyEffect,h.1,↓reduceIte] using h

theorem after_terminal (s : Item) (events : List Effect) :
    let t := events.foldl applyEffect (retire s)
    Lifecycle.eligible t.lifecycle = false ∧ Lifecycle.display t.lifecycle = false ∧
    t.lifecycle.file.lease = none ∧ visible t.copies = false := by
  have h := closed _ (retired s) events
  exact ⟨(Lifecycle.withdrawn _ h.2.1).1,(Lifecycle.withdrawn _ h.2.1).2,h.2.1.2.1,h.2.2⟩

theorem due (s : Item) (id : s.lifecycle.file.message = 0)
    (row : s.lifecycle.file.row = some ⟨false,some 3000⟩)
    (time : 3000 ≤ s.lifecycle.file.now) (events : List Effect) :
    Lifecycle.revoked (Lifecycle.step s.lifecycle .sweep) ∧
    dead (events.foldl applyEffect (applyEffect s .expire)) :=
  ⟨(Lifecycle.expired _ id row time).2.2,closed _ (retired s) _⟩

-- Profile-bearing message variants in OutgoingPayload. The key is opaque.
inductive Carrier where
  | data | reaction | edit | story | update | replay
  deriving DecidableEq, Repr

inductive Route where
  | direct | group | outside | noteToSelf
  deriving DecidableEq

structure Grant where
  owns : Bool
  current : Bool
  sharing : Bool
  blocked : Bool
  hidden : Bool
  joined : Bool
  recipient : Bool

def prepareGrant (g : Grant) : Route → Bool
  | .direct => Disclosure.profile g.owns g.current g.sharing g.blocked g.hidden
  | .group | .outside => g.owns && g.current && g.sharing && g.joined
  | .noteToSelf => true

inductive Plan where
  | reject | omit | includeKey
  deriving DecidableEq

def prepare (k : Carrier) (r : Route) (g : Grant) : Plan :=
  if prepareGrant g r then
    if r = .outside then .omit else .includeKey
  else if k = .update ∨ k = .replay then .reject else .omit

def dispatch (r : Route) (p : Plan) (g : Grant) : Bool :=
  decide (p = .includeKey) && prepareGrant g r &&
    match r with
    | .group => !g.blocked && g.recipient
    | .outside => false
    | _ => true

theorem disclosure (k : Carrier) (r : Route) (before now : Grant)
    (remote : r ≠ .noteToSelf) (sent : dispatch r (prepare k r before) now) :
    now.owns ∧ now.current ∧ now.sharing ∧ ¬now.blocked ∧
    ((r = .direct ∧ ¬now.hidden) ∨ (r = .group ∧ now.joined ∧ now.recipient)) := by
  cases r <;> simp [dispatch,prepareGrant,Disclosure.profile] at * <;> grind

theorem mandatory (k : Carrier) (r : Route) (g : Grant)
    (hard : k = .update ∨ k = .replay) (lost : prepareGrant g r = false) :
    prepare k r g = .reject := by simp [prepare, lost, hard]

theorem no_widening (k : Carrier) (g now : Grant) :
    dispatch .outside (prepare k .outside g) now = false ∧
    (∀ r, dispatch r .omit now = false) := by simp [dispatch]

-- Durable authority is re-read for every retry. In-memory rate counters
-- reset on process restart. They are not used as delivery evidence.
inductive LogEvent where
  | restart
  | receipt (who device time : Nat)
  | commit (ts content : Nat) (targets : Resend.Batch.Fanout)
  | advance (now : Nat)

def logStep (s : Resend.S) : LogEvent → Resend.S
  | .restart => Resend.Batch.restart s
  | .receipt a d t => Resend.receipt s a d t
  | .commit t c targets => Resend.Batch.recordBatch s t c targets
  | .advance n => {s with now := max n s.now}

theorem journal (s : Resend.S) (h : Resend.Inv s) (xs : List LogEvent) :
    Resend.Inv (xs.foldl logStep s) := by
  induction xs generalizing s with
  | nil => exact h
  | cons e es ih =>
    apply ih
    cases e with
    | receipt a d t => exact Resend.receipt_inv s a d t h
    | commit t c targets => exact Resend.Batch.records_safe s h t c targets
    | advance n => exact ⟨h.nodup,h.lt,h.logged,h.out,h.bound⟩
    | restart =>
      exact ⟨h.nodup,h.lt,h.logged,by simp [logStep,Resend.Batch.restart,Resend.ResentDelivered],
        by simp [logStep,Resend.Batch.restart,Resend.outCount]⟩

def allowed (w : Resend.World) (s : Resend.S) (t : Resend.Batch.Ticket) (peer : Nat)
    (member blocked live : Bool) (targets : List Nat) :=
  member && live && peer == t.who && resend blocked
    (Resend.answer w s t.who t.device t.payload.ts 0 == .resend t.payload)
    (targets.contains t.device)
    (targets.all fun d => s.rows.contains ⟨t.payload.id,t.who,d⟩)

theorem delivery (w : Resend.World) (s : Resend.S) (h : Resend.Reach w s) (xs : List LogEvent)
    (t : Resend.Batch.Ticket) (peer : Nat) (member blocked live : Bool) (targets : List Nat)
    (ok : allowed w (xs.foldl logStep s) t peer member blocked live targets) :
    let final := xs.foldl logStep s
    member ∧ ¬blocked ∧ live ∧ peer = t.who ∧ t.device ∈ targets ∧
      ∀ d ∈ targets, (t.payload.ts,t.payload.content,peer,d) ∈ final.delivered := by
  have inv := journal s (Resend.reach_inv w h) xs
  have yes : Resend.Batch.allow w (xs.foldl logStep s) t peer member targets := by
    simp only [allowed,resend,Resend.Batch.allow,Bool.and_eq_true] at *
    grind
  obtain ⟨m,r,a,d⟩ := Resend.Batch.every_device _ _ inv _ _ _ _ yes
  simp only [allowed,resend,Bool.and_eq_true,Bool.not_eq_true'] at ok
  exact ⟨m,by simp [ok.2.1.1.1],ok.1.1.2,r,a,d⟩

-- Equal-version updates are ordered by arrival. A common dominating
-- nonzero update establishes convergence, including after conflicting edits.
def replay (t : Timer) (es : List Update) := es.foldl tick t

theorem settle (a b : Timer) (left right : List Update) (u : Timer)
    (pos : u.version > 0) (ha : (replay a left).version ≤ u.version)
    (hb : (replay b right).version ≤ u.version) :
    replay a (left ++ [.direct u]) = replay b (right ++ [.direct u]) := by
  simp [replay] at ha hb ⊢
  simp [tick,acceptsTimer,pos,ha,hb]

theorem conflict (t a b : Timer) (pos : a.version > 0) (ha : t.version ≤ a.version)
    (same : a.version = b.version) :
    replay t [.direct a,.direct b] = b ∧ replay t [.direct b,.direct a] = a := by
  simp [replay,tick,acceptsTimer,← same,pos,ha]

theorem group_convergence (a b : GroupRecord × Bool) (server : GroupRecord) :
    mergeGroup a (some server) = mergeGroup b (some server) ∧
    mergeGroup a none = a ∧ mergeGroup b none = b :=
  ⟨(record_boundary a b server).2.1,rfl,rfl⟩

-- A migration transaction publishes the whole schema step or rolls it
-- back. Reopening at every cut must preserve all protected rows together.
open Migration

def upgrade (changes : List Change) (rows : List Store) :=
  rows.map fun s => changes.foldl migrate s

theorem protected_rows (xs : List Change) (rows : List Store) :
    (upgrade xs rows).map (fun s => (s.row,s.legacyLog)) = rows.map (fun s => (s.row,s.legacyLog)) := by
  simp [upgrade, List.map_map, Function.comp_def]
  exact fun a _ => Migration.unchanged a xs

theorem restart_at_cut (s : Store) (xs ys : List Change) (c : Change) :
    (xs ++ c :: c :: ys).foldl migrate s = (xs ++ c :: ys).foldl migrate s ∧
    ((xs ++ c :: ys).foldl migrate s).row = s.row := by
  exact ⟨by simp only [List.foldl_append,List.foldl_cons,(Migration.retry _ c).1], (Migration.unchanged _ _).1⟩

private def directGrant (share : Bool) : Grant := ⟨true,true,share,false,false,true,true⟩

def scenario (line : String) : Option String := do
  let args ← (line.splitOn " ").mapM String.toNat?
  match args with
  | [0,who,device,ours,localDevice] =>
    let ok := Decisions.acceptsLinkedSync (device == localDevice) (who == ours)
    return toString ok
  | [1,k,initial,final] =>
    let kind ← [Carrier.data,.reaction,.edit,.story,.update,.replay][k]?
    let plan := prepare kind .direct (directGrant (initial == 1))
    let answer := dispatch .direct plan (directGrant (final == 1))
    let result := match plan with
      | .reject => "reject"
      | .omit => "omit"
      | .includeKey => if answer then "key" else "revoked"
    return result
  | [2,v,w,x,y] =>
    let a : Timer := ⟨v,60⟩
    let b : Timer := ⟨w,90⟩
    let first := replay ⟨1,0⟩ [.direct a,.direct b]
    let second := replay ⟨1,0⟩ [.direct b,.direct a]
    let last := Update.direct ⟨x,y⟩
    let showTimer := fun (t : Timer) => s!"{t.version} {t.seconds}"
    return String.intercalate " " ([first,second,tick first last,tick second last].map showTimer)
  | [3,i] =>
    let w : Resend.World := ⟨[]⟩
    let ticket : Resend.Batch.Ticket := ⟨1,1,⟨1,0,0⟩⟩
    let s := logStep Resend.S.init (.commit 0 0 [(1,[1,2])])
    let writes := (if i.testBit 0 then [LogEvent.receipt 1 2 0] else []) ++
                  (if i.testBit 1 then [LogEvent.receipt 1 1 0] else [])
    let state := ([LogEvent.restart] ++ writes ++ [LogEvent.restart]).foldl logStep s
    let targets := if i.testBit 2 then [1] else [1,2]
    return toString (allowed w state ticket 1 true (i.testBit 3) true targets)
  | _ => none

end SereinSystem.Workflows
