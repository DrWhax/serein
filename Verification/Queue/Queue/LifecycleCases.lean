import Queue.Lifecycle
import Queue.Trace

/-! Settled observations shared with AccountLifecycleConformanceTests. -/
namespace Queue.Lifecycle

private def diskCode (d : Store) : String :=
  let key := if d.credentials then toString d.generation else "-"
  s!"owner={d.owner} link={key} jobs=[{list d.jobs}] history={d.history.length} blocks={d.blocks.length}"

private def active (s : S) : String :=
  match s.loop with
  | some (.executing j) => toString j
  | some .waiting => "-"
  | _ => "unexpected"

/-- Job 7 is held when stopAndWait begins. Job 8 is waiting behind it.
The next queue may start only after the drain returns. -/
def scenario (why : Exit) (o : Outcome) (residue : Bool := false) : Option String := do
  let d : Store := ⟨1, 0, true, [7, 8], [1], [1]⟩
  let s := step (start (S.init d.jobs)) .runLoop
  let es := [Ev.handlerReturns o, .runLoop, .runLoop, .runReturn 0]
  let stopped ← finish s es
  let disk ← handoff d s es why
  let next ← match why with
    | .shutdown => some disk
    | .unlink =>
      let prior := if residue then { disk with jobs := [9] } else disk
      relink prior d.owner
  let q ← resume next
  let ready := settle 32 q
  let again := settle 32 (step ready (.enqueue 7))
  return s!"drained=[{list stopped.db}] {diskCode disk} / {diskCode next} held={active ready} enqueue={active again}"

def lifecycleCase : List String → Option String
  | [mode, outcome] => do
    let why ← match mode with
      | "shutdown" => some Exit.shutdown
      | "unlink" | "residue" => some Exit.unlink
      | _ => none
    let some (.handlerReturns o) := Ev.parse s!"ret.{outcome}" | none
    scenario why o (mode == "residue")
  | _ => none

-- Independent positive and negative controls for successful restart and cleanup.
example : scenario .shutdown .cancelled = some
    "drained=[7,8] owner=1 link=0 jobs=[7,8] history=1 blocks=1 / owner=1 link=0 jobs=[7,8] history=1 blocks=1 held=7 enqueue=7" := by decide
example : scenario .shutdown .ok = some
    "drained=[8] owner=1 link=0 jobs=[8] history=1 blocks=1 / owner=1 link=0 jobs=[8] history=1 blocks=1 held=8 enqueue=8" := by decide
example : scenario .unlink .cancelled = some
    "drained=[7,8] owner=1 link=- jobs=[] history=1 blocks=1 / owner=1 link=1 jobs=[] history=1 blocks=1 held=- enqueue=7" := by decide
example : finish (step (start (S.init [7])) .runLoop) [] = none := by decide
example : scenario .unlink .cancelled true = scenario .unlink .cancelled false := by decide
example : relink ⟨1, 0, false, [7], [1], [1]⟩ 2 = none := by decide
example : relink ⟨1, 0, false, [7], [1], [1]⟩ 1 =
    some ⟨1, 1, true, [], [1], [1]⟩ := by decide

end Queue.Lifecycle
