import System.BoundarySyntax
import System.Membership

namespace SereinSystem.BoundaryChecks
open BoundarySyntax

-- The Swift fragment uses signed machine integers. Establish that every
-- subtraction on the guarded path stays in range before using Int arithmetic.
theorem subtraction (s l n : Int) (guarded : rangeGuard s l n) (hi : n ≤ 9223372036854775807) :
    0 ≤ n - s ∧ n - s ≤ 9223372036854775807 := by
  unfold rangeGuard at guarded
  omega

theorem span (s l n : Int) : fits s l n ↔ 0 ≤ s ∧ 0 < l ∧ s + l ≤ n := by
  unfold fits
  split <;> simp <;> omega

theorem flag_roundtrip (b : Option Bool) : fromOptionalBool (toOptionalBool b) = b := by
  cases b with
  | none => rfl
  | some b => cases b <;> rfl

theorem unknown (raw : Int) : fromOptionalBool (.unknown raw) = none := by rfl

theorem mute (v : Int) :
    (muteToProto (some v) = 0 ↔ v ≤ 0) ∧
    (muteToProto (some v) = 9223372036854775807 ↔ v ≥ 8640000000000000) ∧
    (0 < v → v < 8640000000000000 → muteToProto (some v) = v.toNat) := by
  simp only [muteToProto]
  split <;> (try split) <;> omega

-- Tree shape and total reply budgets are independent of typed decoding.
structure Parser where
  source : Option Nat := none
  epoch : Nat := 0

def select (s : Parser) (source : Nat) : Parser :=
  if s.source = some source then s else ⟨some source,s.epoch+1⟩

theorem session (s : Parser) (p : Nat) :
    (select s p).source = some p ∧ s.epoch ≤ (select s p).epoch ∧
    ((select s p).epoch = s.epoch ↔ s.source = some p) := by
  unfold select; split <;> simp_all

theorem isolation (s : Parser) (p q : Nat) (diff : p ≠ q) (xs : List Nat) :
    (select s p).epoch < (xs.foldl select (select (select s p) q)).epoch := by
  have mono (t : Parser) (events : List Nat) : t.epoch ≤ (events.foldl select t).epoch := by
    induction events generalizing t with
    | nil => simp
    | cons e es ih => exact Nat.le_trans (session t e).2.1 (ih _)
  apply Nat.lt_of_lt_of_le _ (mono _ _)
  have h := session (select s p) q
  rw [(session s p).1] at h
  simp [diff] at h
  omega

def reply (trees : Nat) (shapeOK unique typed : Bool) :=
  trees == 1 && shapeOK && unique && typed

theorem single (n : Nat) (a b c : Bool) :
    reply n a b c ↔ n = 1 ∧ a ∧ b ∧ c := by simp [reply,and_assoc]

structure Node where
  kind : Nat
  field : Nat
  parent : Nat
  bits : Nat
  bytes : Nat

def payload (v : Node) : Bool :=
  match v.kind with
  | 0 => v.bits == 0 && v.bytes == 0
  | 1 | 3 => v.bytes == 0
  | 2 => v.bytes == 0 && decide (v.bits < 2^32)
  | 4 => v.bits == 0
  | _ => false

def child (v : Node) (index parentKind depth : Nat) :=
  decide (v.parent < index) && parentKind == 0 &&
  decide (0 < v.field ∧ v.field < 2^29 ∧ (v.field < 19000 ∨ 19999 < v.field)) &&
  payload v && decide (depth + 1 ≤ 64)

theorem shape (v : Node) (i k d : Nat) (ok : child v i k d) :
    v.parent < i ∧ k = 0 ∧ v.field ≠ 0 ∧ v.field < 2^29 ∧
    (v.field < 19000 ∨ v.field > 19999) ∧ d < 64 := by
  simp [child] at ok
  omega

theorem kind (v : Node) (ok : payload v) :
    v.kind ≤ 4 ∧ (v.bytes ≠ 0 → v.kind = 4) ∧ (v.kind = 2 → v.bits < 2^32) := by
  unfold payload at ok
  split at ok <;> simp_all <;> omega

-- A nonempty list of child edges can never lead back to its start.
inductive Ancestor : Nat → Nat → Prop where
  | edge (v : Node) (i k d : Nat) (ok : child v i k d) : Ancestor v.parent i
  | trans {a b c} : Ancestor a b → Ancestor b c → Ancestor a c

theorem backward {a b : Nat} (h : Ancestor a b) : a < b := by
  induction h with
  | edge v i k d ok => exact (shape _ _ _ _ ok).1
  | trans _ _ ab bc => exact Nat.lt_trans ab bc

def consume (remaining : Nat) : List Nat → Bool
  | [] => true
  | n::ns => decide (n ≤ remaining) && consume (remaining - n) ns

theorem budget (n : Nat) (parts : List Nat) : consume n parts ↔ parts.sum ≤ n := by
  induction parts generalizing n with
  | nil => simp [consume]
  | cons a rest ih => simp [consume,ih]; omega

theorem partition (n : Nat) (xs ys : List Nat) :
    consume n (xs ++ ys) ↔ xs.sum + ys.sum ≤ n := by simp [budget]

-- One nested data message: singular presence, ordered repeated ranges,
-- and opaque extension fields. Only known fields enter a helper reply.
inductive Field where
  | stamp (n : Nat)
  | quote (stamp : Option Nat)
  | style (offset : Nat)
  | extra (value : Nat)

structure Known where
  stamp : Option Nat := none
  quote : Option (Option Nat) := none
  offsets : List Nat := []
  deriving DecidableEq

def project (s : Known) : Field → Known
  | .stamp n => {s with stamp := some n}
  | .quote ts => {s with quote := some ts}
  | .style i => {s with offsets := s.offsets ++ [i]}
  | .extra _ => s

theorem drop_extra (s : Known) (a b : List Field) (v : Nat) :
    (a ++ .extra v :: b).foldl project s = (a ++ b).foldl project s := by
  simp [project]

theorem repeated (s : Known) (xs : List Nat) :
    (xs.map Field.style).foldl project s = {s with offsets := s.offsets ++ xs} := by
  induction xs generalizing s with
  | nil => simp
  | cons n ns ih => simp [ih,project]

theorem present_zero (s : Known) :
    (project s (.stamp 0)).stamp ≠ none ∧
    (project s (.quote none)).quote ≠ none ∧
    (project s (.quote (some 0))).quote ≠ some none := by simp [project]

-- Positions are UTF-16 code units. Flags compose by union even if two
-- overlapping ranges enable the same style.
def covers (s l i : Nat) := decide (s ≤ i ∧ i < s+l)

theorem shift (s l i : Nat) (within : covers s l i) :
    i - s < l ∧ s + (i-s) = i := by simp [covers] at within; omega

theorem bounded (s l n i : Nat) (ok : fits s l n) (inside : covers s l i) : i < n := by
  rw [span] at ok
  simp [covers] at inside
  omega

def rich (n i : Nat) :=
  let bit := n.testBit
  let bold := bit 0 && covers 0 6 i || bit 2 && covers 3 8 i
  let italic := bit 1 && covers 1 9 i
  let spoiler := bit 3 && covers 1 9 i || bit 7 && covers 10 1 i
  let strike := bit 5 && covers 5 6 i
  let mono := bit 6 && covers 0 5 i
  let mention := bit 4 && i == 5
  bold.toNat + 2*italic.toNat + 4*spoiler.toNat + 8*strike.toNat + 16*mono.toNat + 32*mention.toNat

-- Received previews need an exact body match except for the story route.
def associate (eligible story listed : Bool) := eligible && (story || listed)

theorem association (e s l : Bool) : associate e s l ↔ e ∧ (s ∨ l) := by simp [associate]

structure Hop where
  url : Nat
  eligible : Bool
  port : Bool
  resolved : List Bool
  reached : List Bool
  status : Nat
  location : Option Nat

def publicSet (xs : List Bool) := !xs.isEmpty && xs.all id
def allowed (h : Hop) := h.eligible && h.port && publicSet h.resolved && publicSet h.reached
def redirects (h : Hop) := [301,302,303,307,308].contains h.status

def fetch (fuel : Nat) (seen : List Nat) (next : Nat) : List Hop → Bool
  | [] => false
  | h::hs =>
    fuel != 0 && h.url == next && !(seen.contains h.url) && allowed h &&
      if redirects h then h.location.any (fun url => fetch (fuel-1) (h.url::seen) url hs)
      else hs.isEmpty

theorem destinations (h : Hop) (ok : allowed h) :
    h.eligible ∧ h.port ∧ h.resolved ≠ [] ∧ h.reached ≠ [] ∧
    (∀ addr ∈ h.resolved, addr = true) ∧ (∀ addr ∈ h.reached, addr = true) := by
  simp [allowed,publicSet] at ok
  grind

theorem chain (fuel : Nat) (seen : List Nat) (next : Nat) (hops : List Hop)
    (ok : fetch fuel seen next hops) :
    hops.length ≤ fuel ∧ (hops.map Hop.url).Nodup ∧
    ∀ h ∈ hops, allowed h ∧ h.url ∉ seen := by
  induction hops generalizing fuel seen next with
  | nil => simp [fetch] at ok
  | cons h hs ih =>
    simp only [fetch,Bool.and_eq_true,Bool.not_eq_true'] at ok
    obtain ⟨⟨⟨⟨count,_⟩,fresh⟩,safe⟩,rest⟩ := ok
    simp at count fresh
    split at rest
    · simp [Option.any_eq_true] at rest
      obtain ⟨url,_,passed⟩ := rest
      obtain ⟨len,distinct,all⟩ := ih _ _ _ passed
      simp only [List.length_cons,List.map_cons,List.nodup_cons,List.mem_map,List.forall_mem_cons]
      simp at all
      refine ⟨by omega, ⟨?_,distinct⟩, ⟨safe,fresh⟩,?_⟩
      · rintro ⟨x,hx,e⟩
        exact (all x hx).2.1 e
      · intro x hx
        exact ⟨(all x hx).1,(all x hx).2.2⟩
    · simp at rest
      subst hs
      simp [safe,fresh]
      all_goals omega

-- Invitations never by themselves confer an administrator role.
def advance (s : Membership.State) (rev mask : Nat) := Membership.advance s (.delta rev mask)

theorem invitation (s : Membership.State) (absent : s.role = 0) :
    (advance s (s.rev+1) 17).role = 0 ∧ ¬Membership.canPost (advance s (s.rev+1) 17) := by
  by_cases inv : s.invitation = 0 <;>
    simp +ground [advance,Membership.advance,Membership.step,Membership.actions,Membership.canPost,
                  Interleaving.mayPost,absent,inv,show ¬s.rev+1 ≤ s.rev by omega]

theorem remove_admin (s : Membership.State) :
    let t := advance s (s.rev+1) 16388
    t.role = 0 ∧ t.banned ∧ ¬Membership.canPost t := by
  simp +ground [advance,Membership.advance,Membership.step,Membership.actions,Membership.canPost,Interleaving.mayPost,
                show ¬s.rev+1 ≤ s.rev by omega]

theorem competing (s : Membership.State) (a b : Nat) :
    let t := advance s (s.rev+1) a
    advance t (s.rev+1) b = t ∧ advance t (s.rev+3) b = t := by
  simp [advance,Membership.advance,Membership.step,show ¬s.rev+1 ≤ s.rev by omega,
        show ¬s.rev+3 ≤ s.rev+1 by omega]

-- Acknowledging a snapshot never overwrites newer local values. The
-- optional ID lookup is per row. A missing upload leaves its mark alone.
structure Record where
  value : Nat
  dirty : Bool
  deriving DecidableEq

def acknowledge (s : Record) (held : Option Nat) : Record :=
  match held with
  | none => s
  | some v => {s with dirty := s.value != v}

theorem writeback (s : Record) (h : Option Nat) :
    (acknowledge s h).value = s.value ∧
    ((acknowledge s h).dirty ↔ h.elim s.dirty (fun v => s.value != v)) := by
  cases h <;> simp [acknowledge]

theorem retry (s : Record) (sent : Nat) :
    acknowledge (acknowledge s (some sent)) (some s.value) = ⟨s.value,false⟩ := by
  simp [acknowledge]

theorem concurrent (rows : Nat → Record) (uploads : Nat → Option Nat) (p q : Nat)
    (different : p ≠ q) (other : Option Nat) :
    acknowledge (rows p) (if p = q then other else uploads p) = acknowledge (rows p) (uploads p) := by
  simp [different]

-- The durable tuple and session registration define a completion. A restart
-- loses backoff and attempts, while retaining the original database row.
structure Job where
  owner : Nat
  id : Nat
  queue : Nat
  timestamp : Nat
  data : Nat
  deriving DecidableEq

inductive Outcome where | success | permanent | retry | stopped deriving DecidableEq

def settle (held live : Job) (outcome : Outcome) (attempt limit : Nat) : Option Job :=
  if held = live ∧ (outcome = .success ∨ outcome = .permanent ∨
    (outcome = .retry ∧ attempt+1 ≥ limit)) then none else some live

theorem retirement (held live : Job) (o : Outcome) (n max : Nat)
    (done : settle held live o n max = none) :
    held.owner = live.owner ∧ held.id = live.id ∧ held.queue = live.queue ∧
    held.timestamp = live.timestamp ∧ held.data = live.data := by
  simp [settle] at done
  simp [done.1]

theorem keep (h l : Job) (o : Outcome) (n max : Nat) (stale : h ≠ l) :
    settle h l o n max = some l := by simp [settle,stale]

theorem cancelled (h l : Job) (n m : Nat) : settle h l .stopped n m = some l := by simp [settle]

theorem backoff (h : Job) (n m : Nat) :
    settle h h .retry n m = none ↔ n+1 ≥ m := by simp [settle]

-- Exhaustive fixture families consumed by the Swift conformance runners.
def twoHops (n : Nat) : List Hop :=
  let f := n.testBit
  let first : Hop := ⟨0,!(f 0),!(f 1),[true,!(f 2)],[!(f 3)],302,some 1⟩
  let second : Hop := ⟨1,!(f 4),true,[!(f 5)],[true,!(f 6)],if f 7 then 307 else 200,some 0⟩
  [first,second]

def longRoute (length : Nat) : List Hop :=
  (List.range length).map fun i =>
    ⟨i,true,true,[true],[true],if i+1 < length then 301 else 200,some (i+1)⟩

def builder (s : Membership.State) (op : Nat) : Nat :=
  match op with
  | 0 => 4096 -- approve request
  | 1 => 18432 -- deny and ban
  | 2 => 9 -- administrator
  | 3 => 8 -- ordinary member
  | 4 => 16388 -- remove and ban
  | 5 => 32768 -- unban
  | 6 => 32784 -- invite and lift an existing ban
  | 7 => 32 -- revoke invitation
  | _ => 16384 + (if s.request then 2048 else if s.invitation != 0 then 32 else 0)

def groupCase (events : List Nat) : String := Id.run do
  let mut s : Membership.State := {rev:=7,request:=true}
  let mut out := []
  for event in events do
    let version := if event / 10 = 1 then s.rev else if event / 10 = 2 then s.rev+2 else s.rev+1
    s := advance s version (builder s (event%10))
    out := s!"{s.rev},{s.role},{s.invitation},{s.request},{s.banned}" :: out
  return String.intercalate "/" out.reverse

def recordCase (n : Nat) :=
  let value := fun p => (n.testBit p).toNat
  let mark := fun (i : Nat) =>
    let sent := if n.testBit (i+2) then some 0 else none
    (acknowledge ⟨value i,n.testBit (i+4)⟩ sent).dirty
  let queue := (n.testBit 2 && mark 0) || (n.testBit 3 && mark 1)
  s!"{mark 0} {mark 1} {queue}"

def jobCase (n : Nat) :=
  let f := n.testBit
  let held : Job := ⟨0,0,0,0,0⟩
  let live : Job := ⟨(f 0).toNat,(f 1).toNat,(f 2).toNat,(f 3).toNat,(f 4).toNat⟩
  let o := ([Outcome.success,.permanent,.retry,.stopped][n/32%4]?).getD .success
  let next := settle held live o 0 (if f 7 then 1 else 2)
  toString next.isSome

def treeCase (n field depth : Nat) :=
  let f := n.testBit
  let index := depth+1
  let node : Node := ⟨n%8,field,if f 3 then index else depth,
    if f 4 then 4294967296 else 0,(f 5).toNat⟩
  child node index (if f 6 then 4 else 0) depth

def nestedCase (n : Nat) :=
  let f := n.testBit
  let fields := (if f 0 then [Field.stamp 0] else []) ++
    (if f 1 then [.quote (if f 2 then some 0 else none)] else []) ++
    (if f 3 then [.extra 91] else []) ++
    (if f 4 then [.style 4,.style 1,.style 4] else [])
  let r := fields.foldl project {}
  s!"{r.stamp.isSome} {r.quote.isSome} {r.quote.join.isSome} " ++
    String.intercalate "," (r.offsets.map toString) ++ "."

def scenario (line : String) : Option String := do
  let name :: rest := line.splitOn " " | none
  match name, ← rest.mapM String.toNat? with
  | "source",events =>
    let mut session : Parser := {}
    let mut results := []
    for e in events do
      session := select session e
      results := toString session.epoch :: results
    return String.intercalate "," results.reverse
  | "reply",[n] =>
    return toString (reply (n/8) (!(n.testBit 0)) (!(n.testBit 1)) (!(n.testBit 2)))
  | "tree",[n,f,d] => return toString (treeCase n f d)
  | "nested",[n] => return nestedCase n
  | "budget",[nodes,bytes,a,b] =>
    return toString (consume nodes [2,2] && consume bytes [a,b])
  | "rich",[n] => return String.intercalate "," ((List.range 11).map fun i => toString (rich n i))
  | "hop",[n] => return toString (fetch 20 [] 0 (twoHops n))
  | "long",[n] => return toString (fetch 20 [] 0 (longRoute n))
  | "preview",[n] => return toString (associate (n.testBit 0) (n.testBit 1) (n.testBit 2))
  | "group",events => return groupCase events
  | "storage",[n] => return recordCase n
  | "job",[n] => return jobCase n
  | _,_ => none

end SereinSystem.BoundaryChecks
