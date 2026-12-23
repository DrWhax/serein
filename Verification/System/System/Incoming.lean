import System.Adapters
import System.Dispatch
import System.Recovery

namespace SereinSystem.Incoming
open Adapters

-- Compare the extracted Swift bodies with the independent rules. The
-- receipt argument order is significant even when both status bytes agree.
theorem deletion (t : Option Bool) (admin : Bool) (isAdmin : Option Bool) (author : Bool) :
    Adapters.deletion t admin isAdmin author =
      Decisions.deletion (t.getD false) admin (isAdmin.getD false) author := by
  cases t <;> cases isAdmin <;> simp [Adapters.deletion, Extracted.deletion_eq]

theorem reaction (deleted : Bool) (single : Option Bool) (own same member blocked : Bool) :
    Adapters.reaction deleted single own same member blocked =
      Decisions.reaction deleted (single.getD false) own same member blocked := by
  exact Extracted.reaction_eq ..

theorem receipt (skipped : Bool) (current incoming : UInt8) :
    Adapters.receipt skipped current incoming ↔ ¬skipped ∧ current < incoming := by
  simp [Adapters.receipt, Extracted.receipt_eq, Decisions.receipt]

theorem profile (o k : Bool) (sharing : Option Bool) (blocked hidden : Bool) :
    Adapters.profile o k sharing blocked hidden ↔
      o ∧ k ∧ sharing = some true ∧ ¬blocked ∧ ¬hidden := by
  simp [Adapters.profile, Disclosure.profile, and_assoc]

theorem preview (s : Privacy) (expiring hide : Bool) :
    showsBody s expiring hide ↔ s = .message ∧ ¬(expiring ∧ hide) := by
  cases s <;> cases expiring <;> simp [showsBody]

-- Canonical protobuf target-only messages. Preserve the *presence* of a
-- zero timestamp. The signed-storage check happens after protobuf decoding.
def varint : Nat → Nat → List Nat
  | 0, n => [n]
  | fuel+1, n => if n < 128 then [n] else (128 + n%128) :: varint fuel (n/128)

def readVar : List Nat → Nat
  | [] => 0
  | b :: bs => if b < 128 then b else (b-128) + 128 * readVar bs

theorem roundtrip (fuel n : Nat) (fits : n < 128^(fuel+1)) : readVar (varint fuel n) = n := by
  induction fuel generalizing n with
  | zero => simp at fits; rw [varint,readVar]; split <;> omega
  | succ fuel ih =>
    simp only [varint]
    split
    · rw [readVar]; split <;> omega
    · rw [Nat.pow_succ] at fits
      rw [readVar,ih _ (by omega)]
      split <;> omega

theorem byte_range (fuel n : Nat) (fits : n < 128^(fuel+1)) :
    ∀ b ∈ varint fuel n, b < 256 := by
  induction fuel generalizing n with
  | zero => simp [varint]; simp at fits; omega
  | succ fuel ih =>
    rw [Nat.pow_succ] at fits
    simp only [varint]
    split
    · simp; omega
    · simp; exact ⟨by omega, ih _ (by omega)⟩

theorem varint_bound (fuel n : Nat) : (varint fuel n).length ≤ fuel + 1 := by
  induction fuel generalizing n with
  | zero => simp [varint]
  | succ fuel ih =>
    rw [varint]
    split
    · simp
    · simp [ih]

inductive Kind where | edit | reaction | deletion | quote deriving DecidableEq

def frame (k : Kind) (ts : List Nat) : List Nat :=
  let n := ts.length
  match k with
  | .edit => [90,n+1,8] ++ ts
  | .reaction => [10,n+4,130,1,n+1,40] ++ ts
  | .deletion => [10,n+4,138,1,n+1,8] ++ ts
  | .quote => [10,n+3,66,n+1,8] ++ ts

def readFrame : List Nat → Option (Kind × Nat)
  | 90 :: n :: 8 :: xs =>
    if n = xs.length+1 then some (.edit,readVar xs) else none
  | 10 :: n :: 130 :: 1 :: m :: 40 :: xs =>
    if n = xs.length+4 ∧ m = xs.length+1 then some (.reaction,readVar xs) else none
  | 10 :: n :: 138 :: 1 :: m :: 8 :: xs =>
    if n = xs.length+4 ∧ m = xs.length+1 then some (.deletion,readVar xs) else none
  | 10 :: n :: 66 :: m :: 8 :: xs =>
    if n = xs.length+3 ∧ m = xs.length+1 then some (.quote,readVar xs) else none
  | _ => none

theorem target_frame (k : Kind) (n : UInt64) :
    readFrame (frame k (varint 9 n.toNat)) = some (k,n.toNat) ∧
      ∀ b ∈ varint 9 n.toNat, b < 256 := by
  have fits : n.toNat < 128^(9+1) := by
    have := n.toBitVec.isLt
    change n.toNat < 2 ^ 64 at this
    omega
  refine ⟨?_, byte_range _ _ fits⟩
  cases k <;> simp [frame,readFrame,roundtrip 9 n.toNat fits]

theorem canonical_bytes (k : Kind) (n : UInt64) :
    ∀ b ∈ frame k (varint 9 n.toNat), b < 256 := by
  have bound := varint_bound 9 n.toNat
  have bytes := (target_frame k n).2
  intro b hb
  cases k <;> simp [frame] at hb <;> grind

def storable (n : Nat) := decide (n ≤ 4611686018427387903)

theorem interval (n seconds : Nat) (ok : storable n) (bound : seconds < 2^32) :
    n + 1000*seconds < 2^63 := by simp [storable] at ok; omega

structure Row where
  id : Nat
  chat : Nat
  author : Nat
  original : Nat
  edits : List Nat
  deleted : Bool
  deriving DecidableEq

def names (r : Row) (author ts : Nat) :=
  r.author == author && (r.original == ts || r.edits.contains ts)

def accepts (r : Row) (chat author ts : Nat) :=
  names r author ts && r.chat == chat && !r.deleted

theorem occurrence (r : Row) (c a t : Nat) :
    accepts r c a t ↔ r.author = a ∧ (r.original = t ∨ t ∈ r.edits) ∧ r.chat = c ∧ ¬r.deleted := by
  simp [accepts,names,and_assoc]

-- For a uniquely resolved incoming target, a modifier naming a revision
-- and a quote by row ID project back to the same original occurrence.
def quote (r : Row) := if r.deleted then none else some (r.id,r.author,r.original)

def erase (r : Row) := {r with edits := [], deleted := true}

theorem erased (r : Row) (c a t : Nat) :
    (names (erase r) a t ↔ r.author = a ∧ r.original = t) ∧
    accepts (erase r) c a t = false ∧ quote (erase r) = none := by
  simp [names,erase,accepts,quote]

theorem same_original (rows : List Row) (r s : Row) (c a t : Nat)
    (hr : r ∈ rows) (hs : s ∈ rows) (ok : accepts r c a t) (same : s.id = r.id)
    (unique : ∀ x ∈ rows, ∀ y ∈ rows, x.id = y.id → x = y) :
    quote s = some (r.id,a,r.original) := by
  obtain ⟨author,_,_,live⟩ := (occurrence ..).mp ok
  simp [unique _ hs _ hr same,quote,live,author]

theorem alias (r : Row) (t c a u : Nat) (ok : accepts r c a t) :
    accepts {r with edits := u :: r.edits} c a t ∧ accepts {r with edits := u :: r.edits} c a u := by
  simp only [occurrence] at *
  simp_all
  grind

-- Phone address-book sync owns presentation fields. Storage owns permissions.
structure Person where
  label : Nat
  timer : Nat
  permissions : Recovery.Contact
  deriving DecidableEq

def phone (p : Person) (name : Option Nat) := {p with label := name.getD p.label}
def storage (p : Person) (same : Bool) (record : Recovery.Contact) :=
  {p with permissions := Recovery.reconcile same p.permissions record}

theorem independent (p : Person) (label : Option Nat) (same : Bool) (r : Recovery.Contact) :
    phone (storage p same r) label = storage (phone p label) same r ∧
    (phone p label).permissions = p.permissions ∧ (phone p label).timer = p.timer := by
  exact ⟨rfl,rfl,rfl⟩

theorem conflicting (p : Person) (label : Option Nat) (first second : Recovery.Contact) :
    let last := storage (phone (storage p true first) label) false second
    last.permissions.trusted = first.trusted ∧ last.permissions.blocked = second.blocked ∧
      last.permissions.sharing = (!second.blocked && second.sharing) ∧ last.timer = p.timer := by
  exact ⟨rfl,rfl,rfl,rfl⟩

structure Notice where
  request : Nat
  chat : Nat
  message : Nat
  story : Option Nat
  deriving DecidableEq

def click (live : Option Notice) (request : Nat) (valid : Bool) : Option Notice × Option Notice :=
  if live.any (·.request == request) then (if valid then live else none,none) else (none,live)

theorem click_once (s : Option Notice) (id : Nat) (ok : Bool) (result : Notice)
    (opened : (click s id ok).1 = some result) :
    s = some result ∧ id = result.request ∧ ok ∧ (click s id ok).2 = none := by
  cases s <;> simp [click] at * <;> grind

theorem replaced (live : Notice) (id : Nat) (ok : Bool) (old : live.request ≠ id) :
    click (some live) id ok = (none,some live) := by simp [click,old]

structure Checkpoint where
  owner : Nat
  key : Nat
  archive : Nat
  deriving DecidableEq

structure Restore where
  pending : Option Checkpoint
  rows : List Nat
  deriving DecidableEq

def finish (s : Restore) (held : Checkpoint) (records : List Nat) (complete cancelled : Bool) :=
  if s.pending == some held && complete && !cancelled then
    Restore.mk none (s.rows ++ records)
  else s

theorem atomic (s : Restore) (held : Checkpoint) (records : List Nat) (done cancel : Bool) :
    finish s held records done cancel =
      if s.pending = some held ∧ done ∧ ¬cancel then ⟨none,s.rows ++ records⟩ else s := by
  simp [finish,and_assoc]

theorem restart (s : Restore) (held : Checkpoint) (a b : List Nat) (ok : s.pending = some held) :
    finish (finish s held a false false) held b true false = ⟨none,s.rows ++ b⟩ ∧
    finish (finish s held a true true) held b true false = ⟨none,s.rows ++ b⟩ ∧
    finish (finish s held a true false) held b true false = ⟨none,s.rows ++ a⟩ := by
  simp [finish,ok]

theorem restored_marker (s : Restore) (held : Checkpoint) (staged : List Nat)
    (pending : s.pending = some held) (item : Authority.Item) (deleted : item ≠ .body)
    (now : Nat) (expiry : Option Nat) :
    let visible := decide (Authority.restore item now expiry = .text)
    let interrupted := finish s held staged true true
    (finish interrupted held [visible.toNat] true false).rows = s.rows ++ [0] := by
  simp [finish,pending,Authority.erased item now expiry deleted]

-- Device results are ordered by authenticated peer, never by media demux ID.
def plan (peers : List Nat) (devices : Nat → List Nat) : Dispatch.Audience :=
  peers.map fun id => (id,devices id)

theorem exact_devices (peers : List Nat) (devices : Nat → List Nat) (p d : Nat) :
    (p,d) ∈ Dispatch.addresses (plan peers devices) ↔ p ∈ peers ∧ d ∈ devices p := by
  simp [Dispatch.members,plan]
  grind

def ready (peers : List Nat) (devices : Nat → List Nat) :=
  !peers.isEmpty && peers.all (fun p => !(devices p).isEmpty)

theorem complete_distribution (peers : List Nat) (devices : Nat → List Nat) (ok : ready peers devices) :
    ∀ p ∈ peers, ∃ d, (p,d) ∈ Dispatch.addresses (plan peers devices) := by
  simp [ready] at ok
  intro p hp
  have h := ok.2 p hp
  simp [exact_devices,hp]
  cases h' : devices p <;> simp_all

-- A room credential and a Signal delivery device are different identifiers.
-- A live scope is required for each peer in the final address expansion.
theorem scoped_devices (peers : List Nat) (devices : Nat → List Nat)
    (held live : Nat → Dispatch.Session) (start now : Nat)
    (valid : ∀ p ∈ peers, Dispatch.scope (held p) (live p) start now)
    (p d : Nat) (sent : (p,d) ∈ Dispatch.addresses (plan peers devices)) :
    d ∈ devices p ∧ (held p).room = (live p).room ∧
    (held p).epoch = (live p).epoch ∧ now < start + 15 := by
  obtain ⟨peer,device⟩ := (exact_devices ..).mp sent
  obtain ⟨room,_,_,epoch,_,fresh⟩ := Dispatch.scope_bound _ _ _ _ (valid p peer)
  exact ⟨device,room,epoch,fresh⟩

-- Each writer observes the committed counters. Different arrival orders can
-- accept different work. Even a full reservation cannot overrun the limit.
def charge (cap total cost : Nat) := if total + cost ≤ cap then total + cost else total

theorem bounded (cap total : Nat) (costs : List Nat) (initial : total ≤ cap) :
    costs.foldl (charge cap) total ≤ cap := by
  induction costs generalizing total with
  | nil => exact initial
  | cons c cs ih => apply ih; unfold charge; split <;> omega

theorem conserved (cap total cost : Nat) (h : total ≤ cap) :
    charge cap total cost - total ≤ cap - total ∧
    (charge cap total cost = total + cost ↔ total + cost ≤ cap) := by
  unfold charge; split <;> omega

def count (used adding : Nat) :=
  if used ≤ 67108864 ∧ adding ≤ 67108864 - used then some (used + adding) else none

theorem counted (used adding n : Nat) :
    count used adding = some n ↔ used + adding ≤ 67108864 ∧ n = used + adding := by
  simp [count]; omega

def contactCase (n : Nat) :=
  let f := n.testBit
  let p : Person := ⟨0,77,⟨f 0,f 1,f 2⟩⟩
  let sync := fun person => phone person (some 1)
  let update := fun person => storage person (f 3) ⟨f 4,f 5,f 6⟩
  let result := if f 7 then sync (update p) else update (sync p)
  let a := result.permissions
  s!"{a.blocked} {a.sharing} {a.trusted} {result.label} {result.timer}"

def showNotice (n : Nat) :=
  let f := n.testBit
  let privacy := ([Privacy.off,.count,.name,.message][n%4]?).getD .off
  let item : Notice := ⟨1,1,1,if f 4 then some 1 else none⟩
  let shown := if privacy = .off then none else some item
  let old := if f 5 then 0 else 1
  let (opened,remaining) := click shown old (!(f 6))
  let next := click remaining 1 (!(f 6))
  let title := decide (privacy = Privacy.name ∨ privacy = Privacy.message)
  s!"{shown.isSome} {title} {showsBody privacy (f 2) (f 3)} {opened.isSome} {next.1.isSome}"

def scenario (line : String) : Option String := do
  let name :: rest := line.splitOn " " | none
  match name, ← rest.mapM String.toNat? with
  | "wire",[k,n] =>
    let kind ← [Kind.edit,.reaction,.deletion,.quote][k]?
    let bytes := frame kind (varint 9 n)
    return s!"{storable n} " ++ String.intercalate "," (bytes.map toString)
  | "target",[n] =>
    let f := n.testBit
    let original : Row := ⟨0,0,0,100,[200,300],false⟩
    let r := if f 3 then erase original else original
    let ts := [100,200,300,400][n%4]!
    return s!"{names r 0 ts} {accepts r (f 2).toNat 0 ts} {(quote r).isSome}"
  | "contact",[n] => return contactCase n
  | "notice",[n] => return showNotice n
  | "resume",[n] =>
    let f := n.testBit
    let held : Checkpoint := ⟨0,0,0⟩
    let pending : Checkpoint := ⟨(f 0).toNat,(f 1).toNat,(f 2).toNat⟩
    let t := finish ⟨some pending,[]⟩ held (List.range 6) (!(f 3)) (f 4)
    return s!"{t.pending.isSome} {t.rows.length}"
  | "link",[n] =>
    let devices := fun p => [1,2,3].filter fun d => n.testBit (3*p+d-1)
    let peers := if n.testBit 6 then [1,0] else [0,1]
    if !ready peers devices then return "none"
    return String.intercalate "," ((Dispatch.addresses (plan peers devices)).map fun (p,d) => toString (10*p+d))
  | "count",[a,b] => return ((count a b).map toString).getD "none"
  | "charge",[cap,total,cost] => return toString (charge cap total cost)
  | _,_ => none

end SereinSystem.Incoming
