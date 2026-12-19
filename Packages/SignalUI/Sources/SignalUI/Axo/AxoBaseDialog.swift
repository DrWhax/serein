// Port of packages/axo/src/dialogs/_AxoBaseDialog.dom.tsx: the modal host (full-window layer that
// centres the dialog, with the dimming overlay) and the shared dialog panel styling
// (curved-30, material-dialog, shadow-elevation-3, type-body-medium text-secondary).

import SwiftUI

public enum AxoBaseDialog {
    /// `<AxoBaseDialog.Host>` + overlay: fills the window, dims it, places `content` (centred,
    /// or 8.37's `bottom-end`).
    public struct Host<Content: View>: View {
        let content: Content
        let position: AxoDialog.ContentPosition
        let onDismiss: (() -> Void)?
        /// - Parameter onDismiss: Radix's `onOpenChange(false)`: a click on the overlay or Escape.
        ///   Nil leaves dismissing to the dialog's own controls.
        public init(position: AxoDialog.ContentPosition = .center, onDismiss: (() -> Void)? = nil, @ViewBuilder content: () -> Content) {
            self.content = content()
            self.position = position
            self.onDismiss = onDismiss
        }
        public var body: some View {
            ZStack {
                Rectangle().fill(AxoColor.fillOverlay).ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { onDismiss?() }
                switch position {
                case .center:
                    WholePointCenter { content.padding(4) }        // m-1
                case .bottomEnd:
                    // `.axo-dialog-content-bottom-end`: the 4px margin plus a 16px last track,
                    // 20px from the bottom and trailing edges.
                    content.padding(4).padding([.bottom, .trailing], 16)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onExitCommand { onDismiss?() }
        }
    }

    /// `items-center-safe justify-center-safe`: centred, but Chromium paints the (composited,
    /// animated) dialog at whole CSS pixels, rounding its centred origin (199.5 → 200).
    struct WholePointCenter: Layout {
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let child = subviews.first?.sizeThatFits(proposal) ?? .zero
            return CGSize(width: proposal.width ?? child.width, height: proposal.height ?? child.height)
        }
        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            guard let child = subviews.first else { return }
            let size = child.sizeThatFits(ProposedViewSize(bounds.size))
            // Math.round (halves up); the 4pt margin is whole, so rounding the padded origin
            // rounds the dialog's.
            func round(_ v: CGFloat) -> CGFloat { (v + 0.5).rounded(.down) }
            child.place(at: CGPoint(x: bounds.minX + round((bounds.width - size.width) / 2), y: bounds.minY + round((bounds.height - size.height) / 2)),
                        proposal: ProposedViewSize(size))
        }
    }

    /// `contentClassName`: the dialog panel. (Its backdrop-blur-thick only shows over
    /// non-uniform content behind the overlay.)
    struct Panel<Content: View>: View {
        let width: CGFloat?
        let content: Content
        /// `focus-visible:axo-focus-ring`: Radix focuses the panel itself when nothing in it can
        /// take the initial focus.
        var focused = false
        @Environment(\.axoDialogBackdropBlur) private var backdropBlur
        var body: some View {
            let shape = SuperellipseRect.curved(30)
            content
                .cssTextColor(.labelSecondary)
                .environment(\.axoInheritedTextSize, (13, 18))    // type-body-medium
                .frame(width: width)
                .background(shape.fill(AxoColor.materialDialog))
                .background { if backdropBlur { WithinWindowBlur() } }
                .clipShape(shape)
                .axoShadow(.shadowElevation3, in: shape)
                .axoFocusRing(focused, in: shape)
        }
    }
}

extension EnvironmentValues {
    /// `backdrop-blur-thick` under dialog panels. Off by default: the window's live content is
    /// only blurred in the app (screenshot tests render the panel over a uniform backdrop,
    /// where the blur is invisible, and offscreen renders cannot draw AppKit views).
    @Entry public var axoDialogBackdropBlur: Bool = false
}
