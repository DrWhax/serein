import System.SessionPolicy
import System.Handoffs
import System.Production
import System.ResultABI
import System.Trace
import System.Boundaries
import System.Lifecycle
import System.Continuity
import System.Interleaving
import System.Swift
import System.PolicyArm64
import System.Transitions
import System.TypedArm64
import System.Membership
import System.CompositionCases
import System.Decisions
import System.Native
import System.Queries
import System.Workflows
import System.Authority
import System.Recipients
import System.Dispatch
import System.Incoming
import System.BoundaryChecks
import System.SessionChecks
import System.Delivery
import System.Acknowledgements
import System.LinkedSync
import System.SQL

open SereinSystem

private def randomEvent (s : State) (x : Nat) : Event :=
  let id := if x % 5 == 0 then s.token - 1 else s.token
  match x % 24 with
  | 0 | 1 | 2 | 3 => .begin
  | 4 | 5 | 6 => .decoded id true
  | 7 => .decoded id false
  | 8 | 9 | 10 => .write id .committed
  | 11 => .write id .rollback
  | 12 => .write id .crashBefore
  | 13 => .write id .crashAfter
  | 14 | 15 | 16 => .present id
  | 17 => .close
  | 18 => .restart
  | 19 => .unlink
  | 20 => .relink 1
  | 21 => .syncOpen
  | 22 => .advance ((x / 24) % 2500)
  | _ => .remove

private def explore (seed count length : Nat) : IO Unit := do
  let mut rng := seed.toUInt64
  let mut single := true
  let mut authorized := true
  let mut atomic := true
  let mut positives := 0
  for _ in [0:count] do
    let mut s := initial sample
    for _ in [0:length] do
      rng := rng * 6364136223846793005 + 1442695040888963407
      let e := randomEvent s (rng >>> 32).toNat
      let next := step s e
      single := single && next.shown ≤ 1
      if next.shown != s.shown then
        positives := positives + 1
        authorized := authorized && e == .present s.token && s.stage == .granted &&
          s.disk.message.phase == .consumed && s.disk.account.credentials && !Media.Lifetime.due s.disk.message
      if let .write _ r := e then
        atomic := atomic && (next.disk == s.disk || next.disk == consumed s.disk)
        if r != .committed then atomic := atomic && (next.stage == s.stage || next.stage == .idle)
      s := next
  for (name, ok) in [("single", single), ("authorized", authorized), ("atomic", atomic), ("progress-example", decide (positives > 0))] do
    IO.println s!"{if ok then "OK" else "FAIL"} {name}"

def main (args : List String) : IO UInt32 := do
  match args with
  | ["linked-cases"] =>
    IO.print Decisions.linkedCases
    return 0
  | ["arm64-transitions"] =>
    for (name, words) in TypedArm64.programs do
      IO.println (String.intercalate " " (name :: words.map toString))
    return 0
  | ["native-cases"] =>
    Transitions.nativeCases
    return 0
  | ["swift-transitions"] =>
    IO.print (Transitions.swift ++ Decisions.swift)
    return 0
  | ["swift-policy"] =>
    IO.print Interleaving.swift
    return 0
  | ["arm64-policy"] =>
    for (name, words) in Interleaving.Arm64.programs do
      IO.println (String.intercalate " " (name :: words.map toString))
    return 0
  | ["explore", seed, n, len] =>
    explore seed.toNat! n.toNat! len.toNat!
    return 0
  | [mode] =>
    if !["replay", "inspect", "viewer", "clock", "lifecycle", "continuity", "interleaving", "policy", "membership", "queries", "workflows", "authority", "recipients", "dispatch", "incoming", "boundaries", "sessions", "delivery", "acknowledgements", "linkedSync", "resultABI", "production", "handoffs", "sessionPolicy", "sendlog", "composition"].contains mode then return 2
    let stdin ← IO.getStdin
    repeat
      let raw ← stdin.getLine
      if raw.isEmpty then break
      let line := raw.trimAsciiEnd.toString
      let run := match mode with
        | "membership" => Membership.scenario
        | "queries" => Queries.scenario
        | "workflows" => Workflows.scenario
        | "authority" => Authority.scenario
        | "recipients" => Recipients.scenario
        | "dispatch" => Dispatch.scenario
        | "incoming" => Incoming.scenario
        | "boundaries" => BoundaryChecks.scenario
        | "sessions" => SessionChecks.scenario
        | "delivery" => Delivery.scenario
        | "acknowledgements" => Acknowledgements.scenario
        | "linkedSync" => LinkedSync.scenario
        | "sessionPolicy" => SessionPolicy.scenario
        | "handoffs" => Handoffs.scenario
        | "production" => Production.scenario
        | "resultABI" => ResultABI.scenario
        | "sendlog" => SQL.scenario
        | "composition" => Composition.scenario
        | "policy" => Interleaving.policyCase
        | "interleaving" => Interleaving.scenario
        | "continuity" => Continuity.scenario
        | "lifecycle" => Lifecycle.scenario
        | "clock" => clockCase
        | "replay" => replay
        | "viewer" => viewer
        | _ => inspectTrace
      let some result := run line
        | IO.eprintln s!"invalid event in {line}"; return 1
      IO.println result
    return 0
  | _ => IO.eprintln "usage: oracle replay | viewer | inspect | clock | lifecycle | continuity | interleaving | policy | membership | queries | workflows | authority | recipients | dispatch | incoming | boundaries | sessions | delivery | acknowledgements | linkedSync | resultABI | sendlog | composition | swift-policy | arm64-policy | swift-transitions | arm64-transitions | native-cases | explore <seed> <traces> <length>"; return 2
