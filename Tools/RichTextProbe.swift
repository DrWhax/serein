import Foundation

// Compile together with the shipping BodyRanges.swift. The Desktop fixture
// supplies the original UTF-16 splits and grouping. Lean supplies a second,
// per-position specification independent of either event sweep.
@main struct RichTextProbe {
    struct Reference: Decodable { let richText: [String] }
    struct Disagreement: Error { let mask: Int; let actual: String; let expected: String }

    static func main() throws {
        let fixture = try JSONDecoder().decode(Reference.self,
            from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        let lines = try String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8)
            .split(separator: "\n").map(String.init)
        guard fixture.richText.count == 256, lines.count == 256 else { throw CocoaError(.fileReadCorruptFile) }
        let body = "A🌍e\u{0301}\u{fffc}🇳🇱Z"
        let ranges: [BodyRange] = [
            .init(start: 0, length: 6, kind: .formatting(.bold)),
            .init(start: 1, length: 9, kind: .formatting(.italic)),
            .init(start: 3, length: 8, kind: .formatting(.bold)),
            .init(start: 1, length: 9, kind: .formatting(.spoiler, spoilerId: 7)),
            .init(start: 5, length: 1, kind: .mention(aci: "peer", conversationID: "chat", replacementText: "Ada")),
            .init(start: 5, length: 6, kind: .formatting(.strikethrough)),
            .init(start: 0, length: 5, kind: .formatting(.monospace)),
            .init(start: 10, length: 1, kind: .formatting(.spoiler, spoilerId: 7))
        ]
        for mask in 0..<256 {
            let selected = ranges.indices.filter { mask & (1 << $0) != 0 }.map { ranges[$0] }
            let nodes = BodyRanges.collapseToDisplayNodes(body, selected)
            var flags: [String] = []
            for node in nodes {
                var bits = node.isBold ? 1 : 0
                if node.isItalic { bits += 2 }
                if node.isSpoiler { bits += 4 }
                if node.isStrikethrough { bits += 8 }
                if node.isMonospace { bits += 16 }
                for offset in 0..<node.length {
                    let mention = node.mentions.contains { $0.start == offset && $0.kind == ranges[4].kind }
                    flags.append(String(bits + (mention ? 32 : 0)))
                }
            }
            let grouped = BodyRanges.groupContiguousSpoilers(nodes)
            let text = nodes.map(\.text).joined()
            let span = flags.joined(separator: ",")
            let starts = nodes.map { String($0.start) }.joined(separator: ",")
            let groups = grouped.map { String($0.spoilerChildren?.count ?? 0) }.joined(separator: ",")
            let value = "\(span)/\(starts)/\(groups)"
            guard text.utf16.elementsEqual(body.utf16), value == fixture.richText[mask], span == lines[mask] else {
                throw Disagreement(mask: mask, actual: value, expected: fixture.richText[mask] + " " + lines[mask])
            }
        }
        let clipped = BodyRanges.collapseToDisplayNodes(body, [.init(start: 1, length: .max, kind: .formatting(.bold))])
        guard clipped.last?.isBold == true, clipped.last?.length == 10 else { throw CocoaError(.fileReadCorruptFile) }
        print("Rich text: 256 Desktop, Swift and Lean UTF-16 comparisons passed")
    }
}
