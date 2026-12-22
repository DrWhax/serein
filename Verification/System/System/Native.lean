import System.Transitions
import System.Decisions

namespace SereinSystem.Transitions

private def bit (b : Bool) := if b then "1" else "0"
private def opt (x : Option UInt32) := x.map toString |>.getD "-"
private def flagText (x : Option Bool) := x.map bit |>.getD "-"
private def row (xs : List String) := IO.println (String.intercalate " " xs)

/-- Input and expected output pairs. Use the source semantics before lowering. -/
def nativeCases : IO Unit := do
  let words : List UInt32 := [0,1,2,60,65535,2147483647,2147483648,4294967294,4294967295]
  for v in words do
    for s in none :: words.map some do
      for d in words do
        let i : Inputs := {version := v, seconds := s, duration := d}
        let args := [toString v, opt s, toString d]
        row (["localTimer"] ++ args ++ [toString (eval i localVersion), opt (eval i normalized), bit (eval i changed)])
        for n in words do
          for e in [false,true] do
            let j := {i with incoming := n, explicitUpdate := e}
            row (["remoteTimer"] ++ args ++ [toString n, bit e, toString (eval j remoteVersion),
              opt (eval j remoteSeconds), bit (eval j notice)])
  let requests : List Request := [.accept,.delete,.block,.blockAndDelete,.spam,.blockAndSpam]
  for (r,k) in requests.zipIdx 1 do
    let i : Inputs := {request := r}
    row ["response", toString k, flagText (eval i blocked), flagText (eval i sharing),
      bit (eval i removes), bit (eval i reports)]
  for k in [0:32] do
    let i : Inputs := {first := k.testBit 0, known := k.testBit 1, supplied := k.testBit 2,
                       same := k.testBit 3, aci := k.testBit 4}
    let answer := match eval i identity with
      | .keep => "keep"
      | .install => "install"
      | .refresh => "refresh"
    row ["identity",bit i.first,bit i.known,bit i.supplied,bit i.same,bit i.aci,answer]
  for p in Decisions.registry do
    for k in [0:2^p.labels.length] do
      let bits := (List.range p.labels.length).map k.testBit
      row ([p.name] ++ bits.map bit ++ [bit (p.run bits)])

end SereinSystem.Transitions
