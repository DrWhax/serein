// ts/components/ProfileEditor.dom.stories.tsx (names, about and colour as the capture drew
// them from `casual` and getRandomColor).

import ImageIO
import SwiftUI
import Testing
@testable import SignalUI

@MainActor
@Suite struct ProfileEditorTests {
    static let about = "Quis perferendis a sit inventore eaque totam dicta."

    static func editor(first: String = "Kristian", family: String? = "Wunsch", about: String? = about, emoji: String? = nil, avatar: RGBAImage? = nil,
                       username: String? = nil, corrupted: Bool = false, state: UsernameEditState = .editing) -> some View {
        ProfileEditor(aboutEmoji: emoji, aboutText: about, color: "A140", avatar: avatar, firstName: first, familyName: family, username: username,
                      usernameCorrupted: corrupted, usernameLink: "https://signal.me/#eu/testtest", editState: .constant(.none),
                      usernameEditState: .constant(state))
            .frame(width: 1168)
    }

    @Test(arguments: ["light", "dark"])
    func stories(theme: String) throws {
        let s = "components-profileeditor--"
        let cases: [(String, AnyView)] = [
            ("full-set", AnyView(Self.editor(first: "Abelardo", family: "Pfannerstill", about: "Live. Laugh. Love", emoji: "🙏",
                                             avatar: fixtureImage("kitten-3-64-64.jpg")))),
            ("with-full-name", AnyView(Self.editor(family: "Zulauf"))),
            ("with-custom-about", AnyView(Self.editor(about: "Live. Laugh. Love", emoji: "🙏"))),
            ("with-username", AnyView(Self.editor(username: "signaluser.123"))),
            ("deleting-username", AnyView(Self.editor(username: "signaluser.123", state: .deleting))),
            ("corrupted", AnyView(Self.editor(username: "signaluser.123", corrupted: true))),
        ]
        for (story, view) in cases {
            try Snapshot.assertMatches(TimelineMessageTests.stage(view), story: s + story, theme: theme)
        }
        let confirming = PortalStage { TimelineMessageTests.stage(Self.editor(username: "signaluser.123", state: .confirmingDelete)) } modal: { EmptyView() }
        try Snapshot.assertMatches(confirming.axoViewport(), story: s + "confirming-delete", theme: theme)
    }
    /// The About page's five presets are whole items: each its own row with emoji and label
    /// (they once collapsed onto one row in the item group's grid, labels hidden).
    @Test func bioPresetsAreRows() throws {
        AxoFonts.register()
        let view = ProfileBioEditor(aboutText: "Out of Office 4/1/2027", aboutEmoji: nil, onSave: { _, _ in }, onCancel: {})
            .frame(width: 700)
            .environment(\.colorScheme, .dark)
            .environment(\.axoAnimationsDisabled, true)
            .environment(\.axoStaticRendering, true)
            .background(Color.black)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        if let dir = ProcessInfo.processInfo.environment["BIO_RENDER_DIR"],
           let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: dir).appendingPathComponent("bio.png") as CFURL, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, image, nil)
            CGImageDestinationFinalize(dest)
        }
        // Field (~48) + five 40pt rows + footer (~72): well over 300pt.
        #expect(CGFloat(image.height) / 2 > 300)
    }
}
