// Links partly covered by a collapsed spoiler or a mention are not links (8.39,
// MessageTextRenderer removeHiddenLinks), and which content types give a file extension.

import Testing
@testable import SignalUI

@Suite struct HiddenLinkTests {
    private func linkedText(_ ranges: [BodyRange], expanded: [Int: Bool] = [:]) -> String {
        let links = [BodyRange(start: 4, length: 18, kind: .link(url: "https://signal.org"))]
        var hidden: [BodyRange] = []
        var spoiler = 0
        for r in ranges {
            if case .formatting(.spoiler, _) = r.kind { spoiler += 1; if expanded[spoiler] != true { hidden.append(r) } } else if r.isMention { hidden.append(r) }
        }
        return MessageTextRenderer.removeHiddenLinks(links, hidden).isEmpty ? "" : "link"
    }

    @Test func overlaps() {
        func spoiler(_ s: Int, _ l: Int) -> BodyRange { BodyRange(start: s, length: l, kind: .formatting(.spoiler)) }
        #expect(linkedText([]) == "link")
        #expect(linkedText([spoiler(0, 4)]) == "link")          // ends where the link starts
        #expect(linkedText([spoiler(22, 5)]) == "link")         // starts where it ends
        #expect(linkedText([spoiler(0, 5)]).isEmpty)
        #expect(linkedText([spoiler(10, 2)]).isEmpty)
        #expect(linkedText([spoiler(21, .max)]).isEmpty)        // no overflow
        #expect(linkedText([spoiler(10, 2)], expanded: [1: true]) == "link")
        #expect(linkedText([BodyRange(start: 12, length: 1, kind: .mention(aci: "a", conversationID: "c", replacementText: "Bob"))]).isEmpty)
    }

    /// Through the renderer: the runs of the covered link carry no link action.
    @Test func rendererDropsCoveredLinks() {
        let text = "see https://signal.org now"
        func actions(_ ranges: [BodyRange], expanded: [Int: Bool] = [:]) -> [String] {
            MessageTextRenderer.runs(text: text, bodyRanges: ranges, style: LegacyType.body1(), renderLocation: .timeline, disableLinks: false,
                                     isSpoilerExpanded: expanded).compactMap(\.action)
        }
        let spoiler = BodyRange(start: 12, length: 3, kind: .formatting(.spoiler))
        #expect(actions([]).contains { $0.contains("signal.org") })
        #expect(!actions([spoiler]).contains { $0.contains("signal.org") })
        #expect(actions([spoiler], expanded: [1: true]).contains { $0.contains("signal.org") })
    }
}
