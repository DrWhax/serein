/// With a nonnegative limit, the unsigned comparison also rejects every
/// negative count. Keep the release leaf independent for the arm64 check.
@inline(never)
public func fitsCount(_ count: Int, limit: Int) -> Bool {
    limit >= 0 && UInt(bitPattern: count) <= UInt(bitPattern: limit)
}
