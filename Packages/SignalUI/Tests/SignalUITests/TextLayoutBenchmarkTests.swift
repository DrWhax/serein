// Timeline-scale text cost, CoreText against Typography: 500 varied message bodies laid out
// at bubble width, then drawn. Prints timings; fails only if Typography is far slower.
// Meaningful in release (`swift test -c release --filter TextLayoutBenchmark`).

#if canImport(CoreText)
import CoreText
import Foundation
import SwiftUI
import Testing
@testable import SignalUI

@Suite(.serialized) struct TextLayoutBenchmarkTests {
    static let bodies: [String] = {
        let samples = [
            "Are we still on for dinner tomorrow? I can bring dessert 🍰",
            "https://signal.org/blog/ has a new post about usernames, worth a read",
            "ok 👍",
            "שלום! מה שלומך היום? I hope everything is fine.",
            "مرحبا، كيف حالك؟ أتمنى أن تكون بخير",
            "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et dolore magna aliqua.",
            "नमस्ते, आप कैसे हैं? क्षत्रिय ज्ञान",
            "👨‍👩‍👧‍👦 family photo coming soon 📸✨",
            "東京で会いましょう。明日の午後三時はどうですか？",
            "Привет! Как дела? Давно не виделись.",
        ]
        return (0..<500).map { i in
            let a = samples[i % samples.count], b = samples[(i * 7 + 3) % samples.count]
            return i % 3 == 0 ? a + " " + b : a
        }
    }()

    static let style = CSSTextStyle(fontName: AxoFonts.interName(weight: 400), size: 14, lineHeight: 20)

    static func layoutAll(swift: Bool) -> (Duration, [CSSTextLayout]) {
        SwiftParagraph.$override.withValue(swift) {
            var layouts: [CSSTextLayout] = []
            let elapsed = ContinuousClock().measure {
                for body in bodies {
                    layouts.append(CSSTextLayout.make(runs: [CSSTextRun(body)], style, wrap: .wrap, maxWidth: 280, colors: nil))
                }
            }
            return (elapsed, layouts)
        }
    }

    @MainActor static func drawAll(_ layouts: [CSSTextLayout], swift: Bool) -> Duration {
        SwiftParagraph.$override.withValue(swift) {
            let view = Canvas { context, _ in
                context.withCGContext { cg in
                    for (i, layout) in layouts.enumerated() {
                        cg.saveGState()
                        cg.translateBy(x: CGFloat(i % 4) * 300, y: CGFloat(i / 4) * 2)
                        layout.draw(in: cg, width: 280, alignment: .start, color: CGColor(gray: 0, alpha: 1))
                        cg.restoreGState()
                    }
                }
            }.frame(width: 1200, height: 400)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            return ContinuousClock().measure { _ = renderer.cgImage }
        }
    }

    @MainActor @Test func timelineLayoutAndDraw() {
        AxoFonts.register()
        // Warm both paths (font loading, plan caches), then measure.
        _ = Self.layoutAll(swift: false)
        _ = Self.layoutAll(swift: true)
        var results: [String: (Duration, Duration)] = [:]
        for swift in [false, true] {
            var layout = Duration.seconds(1000), draw = Duration.seconds(1000)
            for _ in 0..<3 {
                let (l, layouts) = Self.layoutAll(swift: swift)
                layout = min(layout, l)
                draw = min(draw, Self.drawAll(layouts, swift: swift))
            }
            results[swift ? "typography" : "coretext"] = (layout, draw)
            print("BENCH \(swift ? "typography" : "coretext") layout \(layout) draw \(draw)")
        }
        let ct = results["coretext"]!, ours = results["typography"]!
        #expect(ours.0 < ct.0 * 4, "layout \(ours.0) vs CoreText \(ct.0)")
    }
}
#endif
