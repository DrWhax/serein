// An attributed string kept in Swift: text plus attribute segments in UTF-16 lengths.
//
// CSSText builds its styled text here and hands CoreText an NSAttributedString made from it,
// or hands Typography the spans. (NSAttributedString's attributes can only be read back through
// pointer APIs, which strict memory safety rules out.)

#if canImport(CoreText)
import Foundation

struct StyledString {
    typealias Attributes = [NSAttributedString.Key: Any]

    struct Segment {
        var length: Int
        var attributes: Attributes
    }

    private(set) var string = ""
    private(set) var length = 0
    private(set) var segments: [Segment] = []

    init() {}

    init(_ text: String, attributes: Attributes) {
        append(text, attributes)
    }

    mutating func append(_ text: String, _ attributes: Attributes) {
        let n = text.utf16.count
        guard n > 0 else { return }
        string += text
        length += n
        segments.append(Segment(length: n, attributes: attributes))
    }

    mutating func append(_ other: StyledString) {
        string += other.string
        length += other.length
        segments += other.segments
    }

    /// The index of the segment starting at `offset`, splitting one if needed.
    private mutating func split(at offset: Int) -> Int {
        var at = 0
        for i in segments.indices {
            if at == offset { return i }
            let n = segments[i].length
            if offset < at + n {
                let head = offset - at
                segments.insert(Segment(length: n - head, attributes: segments[i].attributes), at: i + 1)
                segments[i].length = head
                return i + 1
            }
            at += n
        }
        return segments.count
    }

    /// Changes the attributes of a UTF-16 range.
    mutating func update(_ range: Range<Int>, _ change: (inout Attributes) -> Void) {
        let lo = max(0, range.lowerBound), hi = min(length, range.upperBound)
        guard lo < hi else { return }
        let first = split(at: lo)
        let end = split(at: hi)
        for i in first..<end { change(&segments[i].attributes) }
    }

    mutating func set(_ key: NSAttributedString.Key, _ value: Any?, _ range: Range<Int>) {
        update(range) { $0[key] = value }
    }

    /// Sets `key` on many ranges (ascending, not overlapping) in one pass. One `set` each walks and
    /// splits the segments every time: quadratic in text someone else wrote.
    mutating func set(_ key: NSAttributedString.Key, _ changes: [(range: Range<Int>, value: Any?)]) {
        guard !changes.isEmpty else { return }
        var out: [Segment] = []
        out.reserveCapacity(segments.count + 2 * changes.count)
        var next = 0, at = 0
        for s in segments {
            var start = at
            let end = at + s.length
            while next < changes.count {
                let (range, value) = changes[next]
                let lo = max(range.lowerBound, start), hi = min(range.upperBound, end)
                if range.lowerBound >= end { break }
                if lo < hi {
                    if start < lo { out.append(Segment(length: lo - start, attributes: s.attributes)) }
                    var changed = s.attributes
                    changed[key] = value
                    out.append(Segment(length: hi - lo, attributes: changed))
                    start = hi
                }
                if range.upperBound > end { break }
                next += 1
            }
            if start < end { out.append(Segment(length: end - start, attributes: s.attributes)) }
            at = end
        }
        segments = out
    }

    func attributes(at offset: Int) -> Attributes {
        var at = 0
        for s in segments {
            if offset < at + s.length { return s.attributes }
            at += s.length
        }
        return segments.last?.attributes ?? [:]
    }

    func substring(_ range: Range<Int>) -> StyledString {
        var out = StyledString()
        let units = Array(string.utf16)
        var at = 0
        for s in segments {
            let lo = max(at, range.lowerBound), hi = min(at + s.length, range.upperBound)
            if lo < hi { out.append(String(decoding: units[lo..<hi], as: UTF16.self), s.attributes) }
            at += s.length
        }
        return out
    }

    /// Drops the last `count` UTF-16 units.
    mutating func removeLast(_ count: Int) {
        self = substring(0..<max(0, length - count))
    }

    var ns: NSAttributedString {
        let out = NSMutableAttributedString()
        let units = Array(string.utf16)
        var at = 0
        for s in segments {
            out.append(NSAttributedString(string: String(decoding: units[at..<(at + s.length)], as: UTF16.self), attributes: s.attributes))
            at += s.length
        }
        return out
    }
}
#endif
