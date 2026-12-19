/// Number of complete composited canvases the two limits admit.
/// Keep this leaf independently compilable for the arm64 code check.
@inline(never)
public func frameCapacity(_ frames: UInt, _ bytes: UInt, _ canvasBytes: UInt) -> UInt {
    guard canvasBytes != 0 else { return 0 }
    return min(frames, bytes / canvasBytes)
}
