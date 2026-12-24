-- Checked separately by Tools/check-independent-isa.py with an image generated
-- from the signed Mach-O. Only LinkedImage contains build-specific words.
import LinkedImage
import Arm64.Trusted.ISA.Decode
import Arm64.Trusted.ISA.Eval
import System.Swift
import System.Transitions
import System.Decisions
import System.Representation
import System.BoundarySyntax
import System.Adapters
import System.CollectionSyntax
import System.SessionPolicy

namespace SereinISA
open Arm64 SereinSystem LinkedImage

set_option maxHeartbeats 10000000
set_option maxRecDepth 12000

abbrev S := Arm64.CpuState Unit Unit
abbrev X := BitVec 64
abbrev W := BitVec 32

def boot (pc a b c d e : X) (f g : X := 0) : S :=
  { os := (), pc := pc, sp := 0x4000#64, regs := ⟨fun i =>
      match i.toNat with
      | 0 => a | 1 => b | 2 => c | 3 => d | 4 => e | 5 => f | 6 => g | 30 => 0x8000 | _ => 0⟩,
    mem := AsmCore.Mem.ofFn (fun _ => 0) (fun addr =>
      if 0x3fb0 ≤ addr.toNat && addr.toNat < 0x4000 then some AsmCore.Perm.rw else none) }

def inst (s : S) (word : W) : S :=
  match Arm64.decode word with
  | some op => Arm64.execInstPure op s
  | none => s.setStatus (.Exception "decode")

def out (s : S) := s.regs.read 0
def bit (a : Bool) : X := if a then 1 else 0

-- Code and stack are separate. The runner supplies actual linked byte addresses
-- and little-endian words. Failed fetch/decode cannot yield a successful return.
abbrev Code := List (Nat × List W)

def fetch (pc : Nat) : Code → Option W
  | [] => none
  | (base, ws) :: rest =>
    if base ≤ pc && pc < base + 4 * ws.length then
      if (pc - base) % 4 = 0 then ws[(pc-base)/4]? else none
    else fetch pc rest

def run (code : Code) : Nat → S → S
  | 0, s => s
  | n+1, s =>
    if s.pc = 0x8000 ∨ s.status ≠ .Running then s else
      match fetch s.pc.toNat code with
      | none => s.setStatus (.Exception "outside code")
      | some w => run code n (inst s w)

def good (s : S) : Prop :=
  s.status = .Running ∧ s.pc = 0x8000 ∧ s.sp = 0x4000

def returned (s : S) (expected : X) : Prop := good s ∧ out s = expected

def tag (d : Transitions.Decision) : X := (Representation.decisionCode d).zeroExtend 64

def opt (v : Option Bool) := (Representation.optBool v).toNat
def responseSpec (r : Transitions.Request) : X :=
  let i : Transitions.Inputs := {request := r}
  open Transitions in
    BitVec.ofNat 64 (opt (eval i blocked) + 256 * opt (eval i sharing) +
      65536 * (eval i removes).toNat + 16777216 * (eval i reports).toNat)

def requestTag (r : Transitions.Request) : X := (Representation.requestCode r).zeroExtend 64

def enc (v : UInt32) : X := BitVec.ofNat 64 v.toNat
def old (s : Option UInt32) (junk : UInt32) : X :=
  match s with
  | none => 0x100000000 ||| enc junk
  | some n => enc n

def timer (image : Code) (pc : Nat) (remote : Bool) (i : Transitions.Inputs) (junk : UInt32) : S :=
  let args := if remote then boot (BitVec.ofNat 64 pc) (enc i.version) (old i.seconds junk)
                (enc i.incoming) (enc i.duration) (bit i.explicitUpdate)
              else boot (BitVec.ofNat 64 pc) (enc i.version) (old i.seconds junk) (enc i.duration) 0 0
  run image 64 args

def agrees (s : S) (i : Transitions.Inputs) (remote : Bool) : Bool :=
  open Transitions in
    let v := eval i (if remote then remoteVersion else localVersion)
    let optSeconds := eval i (if remote then remoteSeconds else normalized)
    let notify := eval i (if remote then notice else changed)
    let x1 := s.regs.read 1
    s.status == .Running && s.pc == 0x8000 && s.sp == 0x4000 &&
      (out s).truncate 32 == v.toBitVec &&
      x1.truncate 8 == (if optSeconds.isNone then 1 else 0) &&
      (optSeconds.all fun n => (out s >>> 32) == enc n) &&
      x1.getLsbD 8 == notify

def testTimers (image : Code) (entry body : Nat) (remote : Bool) : IO Unit := do
  let words : List UInt32 := [0,1,2,60,65535,2147483647,2147483648,4294967294,4294967295]
  let mut tested := 0
  for pc in [entry,body] do
    for version in words do
      for seconds in none :: words.map some do
        for duration in words do
          for incoming in (if remote then words else [0]) do
            for explicitUpdate in (if remote then [true,false] else [false]) do
              for junk in (if seconds.isNone then [0,4294967295] else [0]) do
                let i : Transitions.Inputs := { version, seconds, duration, incoming, explicitUpdate }
                let s := timer image pc remote i junk
                unless agrees s i remote do
                  throw (IO.userError s!"Mismatch at {pc}: {version} {seconds} {duration} {incoming} {explicitUpdate} {junk}")
                if pc == entry && junk == 0 then
                  let oldText := (seconds.map toString).getD "-"
                  let fields := s!"{version} {oldText} {duration}"
                  let query := if remote then s!"remoteTimer {fields} {incoming} {explicitUpdate.toNat}" else s!"localTimer {fields}"
                  let high := s.regs.read 1
                  let next := if high.getLsbD 0 then "-" else toString ((out s >>> 32).toNat)
                  IO.println s!"native {query} = {((out s).truncate 32).toNat} {next} {(high.getLsbD 8).toNat}"
                tested := tested + 1
  IO.println s!"timer {remote} {tested}"

theorem acceptsTimer_ok (a b : Bool) :
    returned (run [acceptsTimer, acceptsTimerBody] 64 (boot (BitVec.ofNat 64 acceptsTimer.1) (bit a) (bit b) 0 0 0))
      (bit (Interleaving.acceptsTimer a b)) := by
  cases a <;> cases b <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms acceptsTimer_ok

theorem acceptsTimerBody_ok (a b : Bool) :
    returned (run [acceptsTimer, acceptsTimerBody] 64 (boot (BitVec.ofNat 64 acceptsTimerBody.1) (bit a) (bit b) 0 0 0))
      (bit (Interleaving.acceptsTimer a b)) := by
  cases a <;> cases b <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms acceptsTimerBody_ok

theorem storageSharing_ok (a b : Bool) :
    returned (run [storageSharing, storageSharingBody] 64 (boot (BitVec.ofNat 64 storageSharing.1) (bit a) (bit b) 0 0 0))
      (bit (Recovery.storageSharing a b)) := by
  cases a <;> cases b <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms storageSharing_ok

theorem storageSharingBody_ok (a b : Bool) :
    returned (run [storageSharing, storageSharingBody] 64 (boot (BitVec.ofNat 64 storageSharingBody.1) (bit a) (bit b) 0 0 0))
      (bit (Recovery.storageSharing a b)) := by
  cases a <;> cases b <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms storageSharingBody_ok

theorem profile_ok (a b c d e : Bool) :
    returned (run [profile, profileBody] 64 (boot (BitVec.ofNat 64 profile.1) (bit a) (bit b) (bit c) (bit d) (bit e)))
      (bit (Disclosure.profile a b c d e)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms profile_ok

theorem profileBody_ok (a b c d e : Bool) :
    returned (run [profile, profileBody] 64 (boot (BitVec.ofNat 64 profileBody.1) (bit a) (bit b) (bit c) (bit d) (bit e)))
      (bit (Disclosure.profile a b c d e)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms profileBody_ok

theorem mayPost_ok (a b c d e : Bool) :
    returned (run [mayPost, mayPostBody] 64 (boot (BitVec.ofNat 64 mayPost.1) (bit a) (bit b) (bit c) (bit d) (bit e)))
      (bit (Interleaving.mayPost a b c d e)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms mayPost_ok

theorem mayPostBody_ok (a b c d e : Bool) :
    returned (run [mayPost, mayPostBody] 64 (boot (BitVec.ofNat 64 mayPostBody.1) (bit a) (bit b) (bit c) (bit d) (bit e)))
      (bit (Interleaving.mayPost a b c d e)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms mayPostBody_ok

theorem resend_ok (a b c d : Bool) :
    returned (run [resend, resendBody] 64 (boot (BitVec.ofNat 64 resend.1) (bit a) (bit b) (bit c) (bit d) 0))
      (bit (Interleaving.resend a b c d)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms resend_ok

theorem resendBody_ok (a b c d : Bool) :
    returned (run [resend, resendBody] 64 (boot (BitVec.ofNat 64 resendBody.1) (bit a) (bit b) (bit c) (bit d) 0))
      (bit (Interleaving.resend a b c d)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms resendBody_ok

theorem viewOnce_ok (a b c d : Bool) :
    returned (run [viewOnce, viewOnceBody] 64 (boot (BitVec.ofNat 64 viewOnce.1) (bit a) (bit b) (bit c) (bit d) 0))
      (bit (Interleaving.viewOnce a b c d)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms viewOnce_ok

theorem viewOnceBody_ok (a b c d : Bool) :
    returned (run [viewOnce, viewOnceBody] 64 (boot (BitVec.ofNat 64 viewOnceBody.1) (bit a) (bit b) (bit c) (bit d) 0))
      (bit (Interleaving.viewOnce a b c d)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms viewOnceBody_ok

theorem attachment_ok (a b c d : Bool) :
    returned (run [attachment, attachmentBody] 64 (boot (BitVec.ofNat 64 attachment.1) (bit a) (bit b) (bit c) (bit d) 0))
      (bit (Interleaving.attachment a b c d)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms attachment_ok

theorem attachmentBody_ok (a b c d : Bool) :
    returned (run [attachment, attachmentBody] 64 (boot (BitVec.ofNat 64 attachmentBody.1) (bit a) (bit b) (bit c) (bit d) 0))
      (bit (Interleaving.attachment a b c d)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms attachmentBody_ok

theorem identity_ok (a b c d e : Bool) :
    returned (run [identity, identityBody] 64 (boot (BitVec.ofNat 64 identity.1) (bit a) (bit b) (bit c) (bit d) (bit e)))
      (tag (Transitions.eval { first:=a, known:=b, supplied:=c, same:=d, aci:=e } Transitions.identity)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms identity_ok

theorem identityBody_ok (a b c d e : Bool) :
    returned (run [identity, identityBody] 64 (boot (BitVec.ofNat 64 identityBody.1) (bit a) (bit b) (bit c) (bit d) (bit e)))
      (tag (Transitions.eval { first:=a, known:=b, supplied:=c, same:=d, aci:=e } Transitions.identity)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms identityBody_ok

-- Production caller returns four policy bytes plus the flag that clears
-- removalStage. The flag is derived from the sharing tag, including nil.
theorem responseCaller_ok (a : Transitions.Request) :
    returned (run [responseCaller, response, responseBody] 64
      (boot (BitVec.ofNat 64 responseCaller.1) (requestTag a) 0 0 0 0))
      (responseSpec a + (if Transitions.eval { request := a } Transitions.sharing == some true
        then 4294967296 else 0)) := by
  cases a <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms responseCaller_ok

theorem response_ok (a : Transitions.Request) :
    returned (run [response, responseBody] 64 (boot (BitVec.ofNat 64 response.1) (requestTag a) 0 0 0 0))
      (responseSpec a) := by
  cases a <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms response_ok

theorem responseBody_ok (a : Transitions.Request) :
    returned (run [response, responseBody] 64 (boot (BitVec.ofNat 64 responseBody.1) (requestTag a) 0 0 0 0))
      (responseSpec a) := by
  cases a <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms responseBody_ok

theorem mayRequest_ok (a b c : Bool) :
    returned (run [mayRequest, mayRequestBody] 64
      (boot (BitVec.ofNat 64 mayRequest.1) (bit a) (bit b) (bit c) 0 0 0 0))
      (bit (Decisions.mayRequest a b c)) := by
  cases a <;> cases b <;> cases c <;>
    exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms mayRequest_ok

theorem mayRequestBody_ok (a b c : Bool) :
    returned (run [mayRequest, mayRequestBody] 64
      (boot (BitVec.ofNat 64 mayRequestBody.1) (bit a) (bit b) (bit c) 0 0 0 0))
      (bit (Decisions.mayRequest a b c)) := by
  cases a <;> cases b <;> cases c <;>
    exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms mayRequestBody_ok

theorem promote_ok (a b : Bool) :
    returned (run [promote, promoteBody, receipt, receiptBody, acceptsLinkedSync, shared] 64
      (boot (BitVec.ofNat 64 promote.1) (bit a) (bit b) 0 0 0 0 0))
      (bit (Decisions.promote a b)) := by
  cases a <;> cases b <;>
    exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms promote_ok

theorem promoteBody_ok (a b : Bool) :
    returned (run [promote, promoteBody, receipt, receiptBody, acceptsLinkedSync, shared] 64
      (boot (BitVec.ofNat 64 promoteBody.1) (bit a) (bit b) 0 0 0 0 0))
      (bit (Decisions.promote a b)) := by
  cases a <;> cases b <;>
    exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms promoteBody_ok

theorem profileKey_ok (a b : Bool) :
    returned (run [profileKey, profileKeyBody] 64
      (boot (BitVec.ofNat 64 profileKey.1) (bit a) (bit b) 0 0 0 0 0))
      (bit (Decisions.profileKey a b)) := by
  cases a <;> cases b <;>
    exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms profileKey_ok

theorem profileKeyBody_ok (a b : Bool) :
    returned (run [profileKey, profileKeyBody] 64
      (boot (BitVec.ofNat 64 profileKeyBody.1) (bit a) (bit b) 0 0 0 0 0))
      (bit (Decisions.profileKey a b)) := by
  cases a <;> cases b <;>
    exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms profileKeyBody_ok

theorem edit_ok (a b c d e f g : Bool) :
    returned (run [edit, editBody, editCopy] 64
      (boot (BitVec.ofNat 64 edit.1) (bit a) (bit b) (bit c) (bit d) (bit e) (bit f) (bit g)))
      (bit (Decisions.edit a b c d e f g)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> cases f <;> cases g <;>
    exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms edit_ok

theorem editBody_ok (a b c d e f g : Bool) :
    returned (run [edit, editBody, editCopy] 64
      (boot (BitVec.ofNat 64 editBody.1) (bit a) (bit b) (bit c) (bit d) (bit e) (bit f) (bit g)))
      (bit (Decisions.edit a b c d e f g)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> cases f <;> cases g <;>
    exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms editBody_ok

theorem editCopy_ok (a b c d e f g : Bool) :
    returned (run [edit, editBody, editCopy] 64
      (boot (BitVec.ofNat 64 editCopy.1) (bit a) (bit b) (bit c) (bit d) (bit e) (bit f) (bit g)))
      (bit (Decisions.edit a b c d e f g)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> cases f <;> cases g <;>
    exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms editCopy_ok

theorem deletion_ok (a b c d : Bool) :
    returned (run [deletion, deletionBody] 64
      (boot (BitVec.ofNat 64 deletion.1) (bit a) (bit b) (bit c) (bit d) 0 0 0))
      (bit (Decisions.deletion a b c d)) := by
  cases a <;> cases b <;> cases c <;> cases d <;>
    exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms deletion_ok

theorem deletionBody_ok (a b c d : Bool) :
    returned (run [deletion, deletionBody] 64
      (boot (BitVec.ofNat 64 deletionBody.1) (bit a) (bit b) (bit c) (bit d) 0 0 0))
      (bit (Decisions.deletion a b c d)) := by
  cases a <;> cases b <;> cases c <;> cases d <;>
    exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms deletionBody_ok

theorem reaction_ok (a b c d e f : Bool) :
    returned (run [reaction, reactionBody] 64
      (boot (BitVec.ofNat 64 reaction.1) (bit a) (bit b) (bit c) (bit d) (bit e) (bit f) 0))
      (bit (Decisions.reaction a b c d e f)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> cases f <;>
    exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms reaction_ok

theorem reactionBody_ok (a b c d e f : Bool) :
    returned (run [reaction, reactionBody] 64
      (boot (BitVec.ofNat 64 reactionBody.1) (bit a) (bit b) (bit c) (bit d) (bit e) (bit f) 0))
      (bit (Decisions.reaction a b c d e f)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> cases f <;>
    exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms reactionBody_ok

theorem receipt_ok (a b : Bool) :
    returned (run [promote, promoteBody, receipt, receiptBody, acceptsLinkedSync, shared] 64
      (boot (BitVec.ofNat 64 receipt.1) (bit a) (bit b) 0 0 0 0 0))
      (bit (Decisions.receipt a b)) := by
  cases a <;> cases b <;>
    exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms receipt_ok

theorem receiptBody_ok (a b : Bool) :
    returned (run [promote, promoteBody, receipt, receiptBody, acceptsLinkedSync, shared] 64
      (boot (BitVec.ofNat 64 receiptBody.1) (bit a) (bit b) 0 0 0 0 0))
      (bit (Decisions.receipt a b)) := by
  cases a <;> cases b <;>
    exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms receiptBody_ok

theorem acceptsLinkedSync_ok (sameDevice sameAccount : Bool) :
    returned (run [acceptsLinkedSync, acceptsLinkedSyncBody, shared] 64
      (boot (BitVec.ofNat 64 acceptsLinkedSync.1) (bit sameDevice) (bit sameAccount) 0 0 0))
      (bit (Decisions.acceptsLinkedSync sameDevice sameAccount)) := by
  cases sameDevice <;> cases sameAccount <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms acceptsLinkedSync_ok

theorem acceptsLinkedSyncBody_ok (sameDevice sameAccount : Bool) :
    returned (run [acceptsLinkedSync, acceptsLinkedSyncBody, shared] 64
      (boot (BitVec.ofNat 64 acceptsLinkedSyncBody.1) (bit sameDevice) (bit sameAccount) 0 0 0))
      (bit (Decisions.acceptsLinkedSync sameDevice sameAccount)) := by
  cases sameDevice <;> cases sameAccount <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms acceptsLinkedSyncBody_ok

-- BEGIN GENERATED DECISIONS
theorem reviewIdentity_ok (arg0 arg1 arg2 arg3 arg4 : Bool) :
    returned (run [reviewIdentity, reviewIdentityBody] 64
      (boot (BitVec.ofNat 64 reviewIdentity.1) (bit arg0) (bit arg1) (bit arg2) (bit arg3) (bit arg4) 0 0))
      (bit (Decisions.reviewIdentity arg0 arg1 arg2 arg3 arg4)) := by
  cases arg0 <;> cases arg1 <;> cases arg2 <;> cases arg3 <;> cases arg4 <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms reviewIdentity_ok

theorem reviewIdentityBody_ok (arg0 arg1 arg2 arg3 arg4 : Bool) :
    returned (run [reviewIdentity, reviewIdentityBody] 64
      (boot (BitVec.ofNat 64 reviewIdentityBody.1) (bit arg0) (bit arg1) (bit arg2) (bit arg3) (bit arg4) 0 0))
      (bit (Decisions.reviewIdentity arg0 arg1 arg2 arg3 arg4)) := by
  cases arg0 <;> cases arg1 <;> cases arg2 <;> cases arg3 <;> cases arg4 <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms reviewIdentityBody_ok

theorem submitIdentity_ok (arg0 arg1 arg2 : Bool) :
    returned (run [submitIdentity, submitIdentityBody] 64
      (boot (BitVec.ofNat 64 submitIdentity.1) (bit arg0) (bit arg1) (bit arg2) 0 0 0 0))
      (bit (Decisions.submitIdentity arg0 arg1 arg2)) := by
  cases arg0 <;> cases arg1 <;> cases arg2 <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms submitIdentity_ok

theorem submitIdentityBody_ok (arg0 arg1 arg2 : Bool) :
    returned (run [submitIdentity, submitIdentityBody] 64
      (boot (BitVec.ofNat 64 submitIdentityBody.1) (bit arg0) (bit arg1) (bit arg2) 0 0 0 0))
      (bit (Decisions.submitIdentity arg0 arg1 arg2)) := by
  cases arg0 <;> cases arg1 <;> cases arg2 <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms submitIdentityBody_ok

theorem senderGeneration_ok (arg0 arg1 arg2 : Bool) :
    returned (run [senderGeneration, senderGenerationBody] 64
      (boot (BitVec.ofNat 64 senderGeneration.1) (bit arg0) (bit arg1) (bit arg2) 0 0 0 0))
      (bit (Decisions.senderGeneration arg0 arg1 arg2)) := by
  cases arg0 <;> cases arg1 <;> cases arg2 <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms senderGeneration_ok

theorem senderGenerationBody_ok (arg0 arg1 arg2 : Bool) :
    returned (run [senderGeneration, senderGenerationBody] 64
      (boot (BitVec.ofNat 64 senderGenerationBody.1) (bit arg0) (bit arg1) (bit arg2) 0 0 0 0))
      (bit (Decisions.senderGeneration arg0 arg1 arg2)) := by
  cases arg0 <;> cases arg1 <;> cases arg2 <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms senderGenerationBody_ok

theorem storyAudience_ok (arg0 arg1 arg2 arg3 arg4 arg5 : Bool) :
    returned (run [storyAudience, storyAudienceBody] 64
      (boot (BitVec.ofNat 64 storyAudience.1) (bit arg0) (bit arg1) (bit arg2) (bit arg3) (bit arg4) (bit arg5) 0))
      (bit (Decisions.storyAudience arg0 arg1 arg2 arg3 arg4 arg5)) := by
  cases arg0 <;> cases arg1 <;> cases arg2 <;> cases arg3 <;> cases arg4 <;> cases arg5 <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms storyAudience_ok

theorem storyAudienceBody_ok (arg0 arg1 arg2 arg3 arg4 arg5 : Bool) :
    returned (run [storyAudience, storyAudienceBody] 64
      (boot (BitVec.ofNat 64 storyAudienceBody.1) (bit arg0) (bit arg1) (bit arg2) (bit arg3) (bit arg4) (bit arg5) 0))
      (bit (Decisions.storyAudience arg0 arg1 arg2 arg3 arg4 arg5)) := by
  cases arg0 <;> cases arg1 <;> cases arg2 <;> cases arg3 <;> cases arg4 <;> cases arg5 <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms storyAudienceBody_ok

theorem manifestBase_ok (arg0 arg1 arg2 : Bool) :
    returned (run [manifestBase, manifestBaseBody] 64
      (boot (BitVec.ofNat 64 manifestBase.1) (bit arg0) (bit arg1) (bit arg2) 0 0 0 0))
      (bit (Decisions.manifestBase arg0 arg1 arg2)) := by
  cases arg0 <;> cases arg1 <;> cases arg2 <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms manifestBase_ok

theorem manifestBaseBody_ok (arg0 arg1 arg2 : Bool) :
    returned (run [manifestBase, manifestBaseBody] 64
      (boot (BitVec.ofNat 64 manifestBaseBody.1) (bit arg0) (bit arg1) (bit arg2) 0 0 0 0))
      (bit (Decisions.manifestBase arg0 arg1 arg2)) := by
  cases arg0 <;> cases arg1 <;> cases arg2 <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms manifestBaseBody_ok

-- END GENERATED DECISIONS

-- Swift encodes nil in the spare Bool tag. All three cases pass through
-- the actual adapter and its linked tail call.
def optionalBit (v : Option Bool) : X := (Representation.optBool v).zeroExtend 64

def adapter (entry : Nat × List W) (a b c : X) : S :=
  run [entry] 64 (boot (BitVec.ofNat 64 entry.1) a b c 0 0)

def okReturn (s : S) (v : X) :=
  s.status == .Running && s.pc == 0x8000 && s.sp == 0x4000 && out s == v

def encodeFlag : BoundarySyntax.Flag → X × X
  | .enabled => (1,1)
  | .disabled => (2,1)
  | .unset => (0,1)
  | .unknown n => (BitVec.ofInt 64 n,0)

-- Swift's imported protobuf enum has a payload word (or the empty-case
-- index) and a tag. The complete empty-case domain and representative
-- signed unknown payloads are run against the actual linked function.
def flagInputs : List BoundarySyntax.Flag :=
  [.enabled,.disabled,.unset,.unknown (-9223372036854775808),.unknown (-1),
   .unknown 0,.unknown 1,.unknown 2,.unknown 71,.unknown 9223372036854775807]

theorem fromFlagAdapter_ok : (flagInputs.all fun value =>
    let (v,t) := encodeFlag value
    okReturn (adapter fromFlagAdapter v t 0)
      (optionalBit (BoundarySyntax.fromOptionalBool value))) = true := by decide +kernel
#print axioms fromFlagAdapter_ok

theorem toFlagAdapter_ok (value : Option Bool) :
    let (v,t) := encodeFlag (BoundarySyntax.toOptionalBool value)
    let s := run [toFlagAdapter] 64 (boot (BitVec.ofNat 64 toFlagAdapter.1) (optionalBit value) 0 0 0 0)
    returned s v ∧ s.regs.read 1 = t := by
  rcases value with _|(_|_) <;> exact ⟨⟨⟨rfl,rfl,rfl⟩,rfl⟩,rfl⟩
#print axioms toFlagAdapter_ok

theorem transcriptAdapter_ok (a b : Bool) :
    returned (run [transcriptAdapter] 64
      (boot (BitVec.ofNat 64 transcriptAdapter.1) (bit a) (bit b) 0 0 0))
      (bit (CollectionSyntax.transcript a b)) := by
  cases a <;> cases b <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms transcriptAdapter_ok

theorem visibleAdapter_ok (a b c : Bool) :
    returned (run [visibleAdapter] 64
      (boot (BitVec.ofNat 64 visibleAdapter.1) (bit a) (bit b) (bit c) 0 0))
      (bit (CollectionSyntax.visible a b c)) := by
  cases a <;> cases b <;> cases c <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms visibleAdapter_ok

theorem acceptAdapter_ok (a b c d : Bool) :
    returned (run [acceptAdapter] 64
      (boot (BitVec.ofNat 64 acceptAdapter.1) (bit a) (bit b) (bit c) (bit d) 0))
      (bit (CollectionSyntax.accept a b c d)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms acceptAdapter_ok

theorem mirrorAdapter_ok (a b c : Bool) :
    returned (run [mirrorAdapter] 64
      (boot (BitVec.ofNat 64 mirrorAdapter.1) (bit a) (bit b) (bit c) 0 0))
      (bit (CollectionSyntax.mirror a b c)) := by
  cases a <;> cases b <;> cases c <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms mirrorAdapter_ok

theorem retryAdapter_ok (a b c : Bool) :
    returned (run [retryAdapter] 64
      (boot (BitVec.ofNat 64 retryAdapter.1) (bit a) (bit b) (bit c) 0 0))
      (bit (CollectionSyntax.retry a b c)) := by
  cases a <;> cases b <;> cases c <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms retryAdapter_ok

theorem publishAdapter_ok (a b c : Bool) :
    returned (run [publishAdapter] 64
      (boot (BitVec.ofNat 64 publishAdapter.1) (bit a) (bit b) (bit c) 0 0))
      (bit (CollectionSyntax.publish a b c)) := by
  cases a <;> cases b <;> cases c <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms publishAdapter_ok

def privacyTag : Adapters.Privacy → X
  | .off => 0
  | .count => 1
  | .name => 2
  | .message => 3

theorem noticeAdapter_ok (setting : Adapters.Privacy) (e h : Bool) :
    returned (run [noticeAdapter] 64
      (boot (BitVec.ofNat 64 noticeAdapter.1) (privacyTag setting) (bit e) (bit h) 0 0))
      (bit (Adapters.showsBody setting e h)) := by
  cases setting <;> cases e <;> cases h <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms noticeAdapter_ok

def bounds : List Int := [-9223372036854775808, -1, 0, 1, 6, 11, 9223372036854775807]
def signed (x : Int) : X := BitVec.ofInt 64 x

theorem fitsAdapter_ok : (bounds.all fun s => bounds.all fun l => bounds.all fun n =>
    okReturn (adapter fitsAdapter (signed s) (signed l) (signed n))
      (bit (BoundarySyntax.fits s l n))) = true := by decide +kernel
#print axioms fitsAdapter_ok

def muteCases : List Int := bounds ++ [8639999999999999,8640000000000000,8640000000000001]

theorem muteAdapter_ok : (muteCases.all fun v => [false,true].all fun absent =>
    okReturn (adapter muteAdapter (signed v) (bit absent) 0)
      (BitVec.ofNat 64 (BoundarySyntax.muteToProto (if absent then none else some v)))) = true := by
  decide +kernel
#print axioms muteAdapter_ok

theorem deletionCaller_ok (a c : Option Bool) (b d : Bool) :
    returned (run [deletionCaller, deletion, deletionBody] 64
      (boot (BitVec.ofNat 64 deletionCaller.1) (optionalBit a) (bit b) (optionalBit c) (bit d) 0))
      (bit (Decisions.deletion (a.getD false) b (c.getD false) d)) := by
  rcases a with _|(_|_) <;> rcases c with _|(_|_) <;> cases b <;> cases d <;>
    exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms deletionCaller_ok

theorem reactionCaller_ok (a c d e f : Bool) (b : Option Bool) :
    returned (run [reactionCaller, reaction, reactionBody] 64
      (boot (BitVec.ofNat 64 reactionCaller.1) (bit a) (optionalBit b) (bit c) (bit d) (bit e) (bit f)))
      (bit (Decisions.reaction a (b.getD false) c d e f)) := by
  rcases b with _|(_|_) <;> cases a <;> cases c <;> cases d <;> cases e <;> cases f <;>
    exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms reactionCaller_ok

-- The two authorization adapters return zero for allow, one for refusal.
-- Run the linked caller and both possible entry points of its callee.
theorem reviewIdentityCaller_ok (a b c d e : Bool) :
    returned (run [reviewIdentityCaller, reviewIdentity, reviewIdentityBody] 64
      (boot (BitVec.ofNat 64 reviewIdentityCaller.1) (bit a) (bit b) (bit c) (bit d) (bit e)))
      (bit (!Decisions.reviewIdentity a b c d e)) := by
  cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms reviewIdentityCaller_ok

theorem submitIdentityCaller_ok (a b c : Bool) :
    returned (run [submitIdentityCaller, submitIdentity, submitIdentityBody] 64
      (boot (BitVec.ofNat 64 submitIdentityCaller.1) (bit a) (bit b) (bit c) 0 0))
      (bit (!Decisions.submitIdentity a b c)) := by
  cases a <;> cases b <;> cases c <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms submitIdentityCaller_ok

theorem profileActionCaller_ok (permitted replay required : Bool) :
    returned (run [profileActionCaller] 64
      (boot (BitVec.ofNat 64 profileActionCaller.1) (bit permitted) (bit replay) (bit required) 0 0))
      (BitVec.ofNat 64 (SessionPolicy.action permitted replay required)) := by
  cases permitted <;> cases replay <;> cases required <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms profileActionCaller_ok

theorem profileCaller_ok (a b d e : Bool) (c : Option Bool) :
    returned (run [profileCaller, profile, profileBody] 64
      (boot (BitVec.ofNat 64 profileCaller.1) (bit a) (bit b) (optionalBit c) (bit d) (bit e)))
      (bit (Disclosure.profile a b (c.getD false) d e)) := by
  rcases c with _|(_|_) <;> cases a <;> cases b <;> cases d <;> cases e <;>
    exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms profileCaller_ok

-- Pass the actual X0 returned by the profile grant caller to the disposition
-- caller. Each entry is booted with its own ABI frame. The async read and
-- transport that connect them are covered separately by Swift conformance.
theorem profileComposition_ok (a b d e replay required : Bool) (c : Option Bool) :
    let gate := run [profileCaller, profile, profileBody] 64
      (boot (BitVec.ofNat 64 profileCaller.1) (bit a) (bit b) (optionalBit c) (bit d) (bit e))
    let permitted := Disclosure.profile a b (c.getD false) d e
    returned gate (bit permitted) ∧
    returned (run [profileActionCaller] 64
      (boot (BitVec.ofNat 64 profileActionCaller.1) (out gate) (bit replay) (bit required) 0 0))
      (BitVec.ofNat 64 (SessionPolicy.action permitted replay required)) := by
  have h := profileCaller_ok a b d e c
  refine ⟨h, ?_⟩
  rw [h.2]
  exact profileActionCaller_ok _ _ _
#print axioms profileComposition_ok

-- Ranks in MessageStore. Zero covers unrecognized and absent old states.
inductive Rank where | other | delivered | read | viewed
def rank : Rank → Nat
  | .other => 0 | .delivered => 1 | .read => 2 | .viewed => 3

theorem receiptCaller_ok (skip : Bool) (current incoming : Rank) :
    returned (run [receiptCaller, promote, promoteBody, receipt, receiptBody, acceptsLinkedSync, shared] 64
      (boot (BitVec.ofNat 64 receiptCaller.1) (bit skip) (BitVec.ofNat 64 (rank current))
        (BitVec.ofNat 64 (rank incoming)) 0 0))
      (bit (Decisions.receipt skip (decide (rank current < rank incoming)))) := by
  cases skip <;> cases current <;> cases incoming <;> exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms receiptCaller_ok

-- MessageEditPolicy.allowed computes its seventh argument from two signed
-- timestamps and tail calls Transitions.edit. Check all six Boolean fields
-- immediately below, at and above the 24-hour boundary.
inductive Age where | below | equal | above

def callEdit (a b c d e f : Bool) (age : Age) : S :=
  let sent : X := match age with
    | .below => 1899913600001
    | .equal => 1899913600000
    | .above => 1899913599999
  let s := boot (BitVec.ofNat 64 editCaller.1) (bit a) (bit b) (bit c) (bit d) (bit e) (bit f) sent
  run [editCaller,edit,editBody,editCopy] 64 (s.writeReg64 (.gpr 7) 1900000000000)

theorem caller_ok (a b c d e f : Bool) (age : Age) :
    returned (callEdit a b c d e f age)
      (bit (Decisions.edit a b c d e f (match age with | .below => true | _ => false))) := by
  cases age <;> cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> cases f <;>
    exact ⟨⟨rfl,rfl,rfl⟩,rfl⟩
#print axioms caller_ok


def localCase (pc : Nat) (v : UInt32) (s : Option UInt32) (d junk : UInt32) : Bool :=
  let i : Transitions.Inputs := {version := v, seconds := s, duration := d}
  agrees (timer [localTimer, localTimerBody] pc false i junk) i false

def remoteCase (pc : Nat) (v : UInt32) (s : Option UInt32) (n d : UInt32) (e : Bool) : Bool :=
  let i : Transitions.Inputs := {version := v, seconds := s, incoming := n, duration := d, explicitUpdate := e}
  agrees (timer [remoteTimer, remoteTimerBody, acceptsTimer, acceptsTimerBody] pc true i 0xffffffff) i true

-- Kernel reductions for individual boundary witnesses, separate from the
-- larger executable matrix. In particular, zero is distinct from missing.
theorem local_edges (body : Bool) :
    let pc := if body then localTimerBody.1 else localTimer.1
    localCase pc 0 none 0 0xffffffff ∧
    localCase pc 1 none 60 0xffffffff ∧
    localCase pc 9 (some 60) 60 0 ∧
    localCase pc 0xffffffff (some 60) 0 0 := by
  cases body <;> exact ⟨rfl,rfl,rfl,rfl⟩
#print axioms local_edges

theorem remote_edges (body : Bool) :
    let pc := if body then remoteTimerBody.1 else remoteTimer.1
    remoteCase pc 7 (some 90) 4 0 true ∧
    remoteCase pc 7 (some 90) 4 0 false ∧
    remoteCase pc 7 none 7 90 false ∧
    remoteCase pc 7 (some 60) 0xffffffff 60 false := by
  cases body <;> exact ⟨rfl,rfl,rfl,rfl⟩
#print axioms remote_edges

#eval testTimers [localTimer,localTimerBody] localTimer.1 localTimerBody.1 false
#eval testTimers [remoteTimer,remoteTimerBody,acceptsTimer,acceptsTimerBody] remoteTimer.1 remoteTimerBody.1 true

end SereinISA
