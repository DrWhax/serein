import System.Recipients
import System.Workflows

namespace SereinSystem.Dispatch

-- A projection of the decoded PUT request. The ciphertext and access header
-- values are opaque tokens. JSON, base64 and protobuf codecs are checked in Swift.
structure Device where
  kind : Nat
  index : Nat
  registration : Nat
  bytes : Nat
  deriving DecidableEq

structure Request where
  peer : Nat
  timestamp : Nat
  online : Bool
  urgent : Bool
  story : Bool
  access : Option Nat
  devices : List Device
  deriving DecidableEq

inductive Route where
  | authenticated
  | sealed (access : Nat)
  | story
  deriving DecidableEq

structure Wire where
  path : Nat × Bool
  route : Route
  body : Nat × Bool × Bool × List (Nat × Nat × Nat × Nat)

def encode (owner : Nat) (r : Request) : Wire :=
  let story := r.story && r.peer != owner
  let route := if story then Route.story else (r.access.map Route.sealed).getD .authenticated
  ⟨(r.peer,story), route, r.timestamp, r.online && r.peer != owner, r.urgent,
    r.devices.map fun d => (d.kind,d.index,d.registration,d.bytes)⟩

def unpack (w : Wire) : List Device :=
  w.body.2.2.2.map fun (t,i,r,b) => ⟨t,i,r,b⟩

theorem ordered (owner : Nat) (r : Request) :
    (encode owner r).path.1 = r.peer ∧ (encode owner r).body.1 = r.timestamp ∧
    (encode owner r).body.2.2.1 = r.urgent ∧ unpack (encode owner r) = r.devices := by
  simp [encode,unpack,List.map_map,Function.comp_def]

theorem route (owner : Nat) (r : Request) :
    ((encode owner r).route = .story ↔ r.story ∧ r.peer ≠ owner) ∧
    ((encode owner r).body.2.1 ↔ r.online ∧ r.peer ≠ owner) := by
  cases h : r.access <;> simp [encode,h] <;> split <;> simp_all

-- Compare the decoded wire against the already authorized recipients and
-- opaque ciphertexts in order. Registration and envelope type are checked
-- against the request itself because Authority does not model those fields.
def corresponds (r : Request) (a : Authority.Attempt) :=
  r.devices.map (fun d => (r.peer,d.index,d.bytes)) =
    a.targets.map (fun d => (d.account,d.device,d.bytes))

theorem authorized_wire (owner : Nat) (r : Request) (a sent : Authority.Attempt)
    (live : Authority.Live) (bound : corresponds r a)
    (ok : Authority.submit live a = some sent) :
    let w := encode owner r
    (unpack w).map (fun d => (w.path.1,d.index,d.bytes)) =
      sent.targets.map (fun d => (d.account,d.device,d.bytes)) ∧
    ∀ d ∈ unpack w, live.member w.path.1 ∧
      ∃ t ∈ sent.targets, t.account = w.path.1 ∧ t.device = d.index ∧
        t.bytes = d.bytes ∧ live.key w.path.1 = some t.identity := by
  obtain ⟨rfl,_,_,all⟩ := Authority.bound _ _ _ ok
  dsimp only
  rw [(ordered owner r).2.2.2, (ordered owner r).1]
  refine ⟨bound,?_⟩
  intro d hd
  have m := List.mem_map_of_mem (f := fun x : Device => (r.peer,x.index,x.bytes)) hd
  rw [show _ = _ from bound,List.mem_map] at m
  obtain ⟨t,ht,e⟩ := m
  simp only [Prod.mk.injEq] at e
  obtain ⟨member,key⟩ := all t ht
  exact ⟨e.1 ▸ member,t,ht,e.1,e.2.1,e.2.2,e.1 ▸ key⟩

abbrev Audience := List (Nat × List Nat)
def addresses (groups : Audience) := groups.flatMap fun (p,ds) => ds.map (p,·)
def accepted (groups : Audience) (gone : List Nat) : Audience :=
  groups.filter fun (p,ds) => !gone.contains p && !ds.isEmpty

theorem members (groups : Audience) (p d : Nat) :
    (p,d) ∈ addresses groups ↔ ∃ ds, (p,ds) ∈ groups ∧ d ∈ ds := by
  simp [addresses,List.mem_flatMap]
  grind

theorem logged (groups : Audience) (gone : List Nat) (p d : Nat) :
    (p,d) ∈ addresses (accepted groups gone) ↔ (p,d) ∈ addresses groups ∧ p ∉ gone := by
  simp only [members,accepted,List.mem_filter]
  simp
  grind

-- Sent transcripts have three independently optional slots, including mixed
-- transcripts. Remote payloads use the separate grant model in Workflows.
def transcript (owner : Nat) (recipient : Option Nat) (keys : List Nat) :=
  keys.isEmpty || recipient == some owner

theorem self_only (owner : Nat) (recipient : Option Nat) (keys : List Nat)
    (accepted : transcript owner recipient keys) (key : Nat) (present : key ∈ keys) :
    recipient = some owner := by
  cases keys <;> simp_all [transcript]

def profile (kind : Workflows.Carrier) (route : Workflows.Route)
    (before now : Workflows.Grant) (key : Nat) :=
  if Workflows.dispatch route (Workflows.prepare kind route before) now then some key else none

theorem remote_key (k : Workflows.Carrier) (r : Workflows.Route) (a b : Workflows.Grant)
    (key sent : Nat) (remote : r ≠ .noteToSelf) (ok : profile k r a b key = some sent) :
    sent = key ∧ b.owns ∧ b.current ∧ b.sharing ∧ ¬b.blocked ∧
      ((r = .direct ∧ ¬b.hidden) ∨ (r = .group ∧ b.joined ∧ b.recipient)) := by
  simp [profile] at ok
  exact ⟨ok.2.symm, Workflows.disclosure k r a b remote ok.1⟩

-- Submission has a cut at the final authorization read. A subsequent
-- revocation affects the next attempt and cannot retract an earlier handoff.
structure Socket where
  allowed : Bool
  sent : List Wire

inductive Event where
  | update (permitted : Bool)
  | attempt (request : Request) (cancelled : Bool)

def step (owner : Nat) (s : Socket) : Event → Socket
  | .update grant => {s with allowed := grant}
  | .attempt r cancelled =>
    if !cancelled && s.allowed then {s with sent := s.sent ++ [encode owner r]} else s

theorem cut (owner : Nat) (s : Socket) (r : Request) (cancelled : Bool) :
    (step owner s (.attempt r cancelled)).sent ≠ s.sent ↔ ¬cancelled ∧ s.allowed := by
  simp [step]; split <;> simp_all

theorem late (owner : Nat) (s : Socket) (r : Request) (allowed : s.allowed) :
    let t := step owner (step owner s (.attempt r false)) (.update false)
    t.sent = s.sent ++ [encode owner r] ∧ step owner t (.attempt r false) = t := by
  simp [step,allowed]

theorem history (owner : Nat) (s : Socket) (es : List Event) :
    ∃ more, (es.foldl (step owner) s).sent = s.sent ++ more ∧
      ∀ w ∈ more, ∃ r, Event.attempt r false ∈ es ∧ w = encode owner r := by
  induction es generalizing s with
  | nil => exact ⟨[],by simp⟩
  | cons e es ih =>
    obtain ⟨more,eq,all⟩ := ih (step owner s e)
    rw [List.foldl_cons,eq]
    cases e with
    | update => exact ⟨more,rfl,fun w h => by obtain ⟨r,m,rfl⟩ := all w h; exact ⟨r,by simp [m]⟩⟩
    | attempt r c =>
      by_cases h : !c && s.allowed
      · simp at h
        refine ⟨encode owner r :: more, by simp [step,h], ?_⟩
        intro w hw
        rcases List.mem_cons.mp hw with rfl|m
        · exact ⟨r, by simp [h]⟩
        · obtain ⟨x,mx,rfl⟩ := all w m
          exact ⟨x,by simp [mx]⟩
      · refine ⟨more,by simp [step,h],?_⟩
        intro w m
        obtain ⟨x,mx,rfl⟩ := all w m
        exact ⟨x,by simp [mx]⟩

-- A path may have several owners. File removal and the durable queue
-- acknowledgement commit separately, so replay handles an already absent file.
structure File where
  owners : List Nat
  queued : Bool
  existsOnDisk : Bool
  deriving DecidableEq

def unlink (s : File) : File :=
  if s.queued && s.owners.isEmpty then {s with existsOnDisk := false} else s

def sweep (s : File) : File := {unlink s with queued := false}

theorem protected_path (s : File) (p : Nat) (h : p ∈ s.owners) :
    (sweep s).existsOnDisk = s.existsOnDisk := by
  cases s with
  | mk owners => cases owners <;> simp_all [sweep,unlink]

theorem recovery (s : File) :
    sweep (unlink s) = sweep s ∧ sweep (sweep s) = sweep s := by
  simp [sweep,unlink]; split <;> simp_all

theorem last_owner (s : File) (last : s.owners = []) (pending : s.queued) :
    ¬(sweep s).existsOnDisk ∧ ¬(sweep s).queued := by simp [sweep,unlink,last,pending]

-- The writer transfers a nonempty reference set atomically. Neither
-- serial order with the sweeper permits an intermediate unowned file.
def transfer (s : File) (owner : Nat) : File := {s with owners := [owner]}

theorem transfer_order (s : File) (old next : Nat) (h : old ∈ s.owners) :
    transfer (sweep s) next = sweep (transfer s next) ∧
    (sweep (transfer s next)).existsOnDisk = s.existsOnDisk := by
  cases s with
  | mk owners => cases owners <;> simp_all [transfer,sweep,unlink]

-- A call-link scope combines the room's confirmation and the targeted
-- participant's membership epoch. Tokens are fresh even on an identical rejoin.
structure Session where
  room : Nat
  era : Nat
  participant : Nat
  epoch : Nat
  flight : Nat
  deriving DecidableEq

def scope (held current : Session) (start now : Nat) :=
  held == current && decide (now < start + 15)

theorem scope_bound (a b : Session) (start now : Nat) (ok : scope a b start now) :
    a.room = b.room ∧ a.era = b.era ∧ a.participant = b.participant ∧
    a.epoch = b.epoch ∧ a.flight = b.flight ∧ now < start + 15 := by
  simp [scope] at ok
  simp [ok.1,ok.2]

def rotate (s : Session) (changed : Bool) : Session :=
  if changed then {s with epoch := s.epoch+1} else s

theorem retirement (s : Session) (xs : List Bool) :
    (xs.foldl rotate s).epoch = s.epoch + (xs.filter id).length := by
  induction xs generalizing s with
  | nil => simp
  | cons x xs ih => cases x <;> simp [rotate,ih] <;> omega

theorem reconnect (s : Session) (xs : List Bool) (changed : true ∈ xs) (start now : Nat) :
    scope s (xs.foldl rotate s) start now = false := by
  have pos : 0 < (xs.filter id).length := List.length_pos_of_mem (a := true) (by simp [changed])
  cases h : scope s (xs.foldl rotate s) start now with
  | false => rfl
  | true => have := (scope_bound _ _ _ _ h).2.2.2.1; rw [retirement] at this; omega

def request (n count : Nat) : Request :=
  let f := n.testBit
  ⟨(f 0).toNat, 4000000000+n, f 1, f 2, f 3, if f 4 then some 9 else none,
   (List.range count).map fun i => ⟨i%3+1,i%4+1,700+i,200+i⟩⟩

def showWire (w : Wire) : String :=
  let header := match w.route with | .authenticated => 0 | .sealed key => key | .story => 1
  let ds := w.body.2.2.2.map fun (t,i,r,b) => s!"{t},{i},{r},{b}"
  String.intercalate " " ([s!"{w.path.1} {w.path.2} {header} {w.body.1} {w.body.2.1} {w.body.2.2.1}"] ++ ds)

def showFile (s : File) := s!"{!s.owners.isEmpty} {s.queued} {s.existsOnDisk}"

def scenario (line : String) : Option String := do
  match ← (line.splitOn " ").mapM String.toNat? with
  | [0,n,count] => return showWire (encode 0 (request n count))
  | [1,n] =>
    let groups := (List.range 3).map fun p => (p, [1,2].filter fun d => n.testBit (p*2+d-1))
    let gone := (List.range 3).filter fun p => n.testBit (6+p)
    let render := fun a => String.intercalate "," ((addresses a).map fun (p,d) => toString (10*p+d))
    return render groups ++ "/" ++ render (accepted groups gone)
  | [2,n] =>
    let keys := (List.range 3).filter n.testBit
    return toString (transcript 0 [some 0,some 1,none][n/8]! keys)
  | [3,n] =>
    let send := Event.attempt (request 1 1) false
    let history := (List.range 4).flatMap fun i => [Event.update (n.testBit i),send]
    return toString ((history.foldl (step 0) ⟨false,[]⟩).sent.length)
  | [4,n] =>
    let held := (List.range 8).filter n.testBit
    return showFile (sweep ⟨held,true,true⟩)
  | [5,n] =>
    let pending : File := ⟨[],true,true⟩
    let f := if n = 0 then File.mk [0] false true else if n = 1 then pending
             else if n = 2 then unlink pending else sweep pending
    return String.intercalate "/" [showFile f,showFile (sweep f),showFile (sweep (sweep f))]
  | [6,n] =>
    let session : Session := ⟨1,1,1,1,1⟩
    let changed := (n % 8) != 0
    let current := rotate session changed
    let live := if n.testBit 3 then {current with flight := 2} else current
    return toString (scope session live 0 (if n.testBit 4 then 15 else 14))
  | _ => none

end SereinSystem.Dispatch
