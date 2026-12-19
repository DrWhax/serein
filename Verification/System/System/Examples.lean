import System.Trace

namespace SereinSystem.Examples

private def ready := run (initial sample) [.begin, .decoded 1 true]
private def granted := step ready (.write 1 .committed)

example : (step granted (.present 1)).shown = 1 := by decide
example : (run granted [.present 1, .close, .present 1, .begin]).stage = .idle := by decide
example : (run ready [.write 1 .rollback, .begin, .decoded 2 true, .write 2 .committed,
    .present 2]).shown = 1 := by decide
example : (run ready [.syncOpen, .write 1 .committed, .present 1]).shown = 0 := by decide
example : (run ready [.advance 2000, .write 1 .committed]).disk.message.phase = .unopened := by decide
example : (run granted [.advance 2000, .present 1]).shown = 0 := by decide
example : (run ready [.write 1 .crashAfter, .restart, .begin]).stage = .idle := by decide
example : (run granted [.unlink, .relink 1, .present 1]).shown = 0 := by decide
example : (run ready [.close, .begin, .decoded 1 true, .write 1 .committed]).stage = .decoding := by decide

end SereinSystem.Examples
