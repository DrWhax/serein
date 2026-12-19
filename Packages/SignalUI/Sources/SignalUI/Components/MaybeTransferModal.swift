// Port of ts/components/MaybeTransferModal.dom.tsx: what linking an unlinked device again does
// with the chats on it. "Don't transfer" keeps them; "Transfer" replaces them with the phone's
// history, after DeleteDataAndRelinkConfirmationDialog.

import SignalI18n
import SwiftUI

public struct MaybeTransferModal: View {
    let onDontTransfer: () -> Void
    let onTransfer: () -> Void
    @Environment(\.i18n) var i18n
    @Environment(\.openURL) var openURL

    static let linkedDevices = URL(string: "https://support.signal.org/hc/articles/360007320551-Linked-Devices")!

    public init(onDontTransfer: @escaping () -> Void = {}, onTransfer: @escaping () -> Void = {}) {
        self.onDontTransfer = onDontTransfer
        self.onTransfer = onTransfer
    }

    /// `<a>`: underlined.
    var learnMore: CSSTextRun {
        var run = CSSTextRun(i18n("icu:MaybeTransferModal__learnMore"), color: .labelAccent, action: "learnMore")
        run.underline = true
        return run
    }

    public var body: some View {
        AxoDialog.Content(size: .md, hasHeader: false) {
            AxoDialog.Body(maxHeight: 600) {
                DesktopAndPhone().frame(width: 100, height: 100 * 92 / 138).frame(maxWidth: .infinity).padding(.bottom, 10)
                CSSText(i18n("icu:MaybeTransferModal__title"), type: .titleMedium, wrap: .balance, color: .labelPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 10)
                    .accessibilityAddTraits(.isHeader)
                CSSText(runs: [CSSTextRun(i18n("icu:MaybeTransferModal__description") + " "),
                               learnMore],
                        style: CSSTextStyle(AxoType.bodyMedium), color: .labelSecondary, onTap: { _ in openURL(Self.linkedDevices) })
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 10)
                VStack(alignment: .leading, spacing: 10) {
                    item("message-thread", CSSTextRun.runs(i18n.richText("icu:MaybeTransferModal__replaceHistory"),
                                                           tags: ["bold": I18nTagStyle(fontName: AxoFonts.interName(weight: 700))]))
                    item("qrcode", [CSSTextRun(i18n("icu:MaybeTransferModal__scanQrCode"))])
                    item("backup", [CSSTextRun(i18n("icu:MaybeTransferModal__media"))])
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            AxoDialog.Footer {
                AxoDialog.Actions {
                    AxoDialog.Action(i18n("icu:MaybeTransferModal__dontTransfer"), variant: .subtleSecondary, autoFocus: true, action: onDontTransfer)
                    AxoDialog.Action(i18n("icu:MaybeTransferModal__transfer"), variant: .strongPrimary, action: onTransfer)
                }
            }
        }
    }

    /// ListItemWithIcon: the symbol in a 32px circle, at the top beside the text (centred when shorter).
    func item(_ symbol: AxoSymbol.Name, _ runs: [CSSTextRun]) -> some View {
        HStack(alignment: .top, spacing: 8) {
            AxoSymbol.Icon(symbol, size: 20, label: nil).frame(width: 32, height: 32).background(Circle().fill(AxoColor.fillPrimary))
            CSSText(runs: runs, style: CSSTextStyle(AxoType.bodyMedium), color: .labelSecondary)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

/// `DeleteDataAndRelinkConfirmationDialog`
public struct DeleteDataAndRelinkConfirmationDialog: View {
    let onCancel: () -> Void
    let onConfirm: () -> Void
    @Environment(\.i18n) var i18n

    public init(onCancel: @escaping () -> Void = {}, onConfirm: @escaping () -> Void = {}) {
        self.onCancel = onCancel
        self.onConfirm = onConfirm
    }

    public var body: some View {
        AxoAlertDialog.Content {
            AxoAlertDialog.Body {
                AxoAlertDialog.Title(i18n("icu:DeleteDataAndRelinkConfirmationDialog__title"))
                AxoAlertDialog.Description(i18n("icu:DeleteDataAndRelinkConfirmationDialog__body"))
            }
            AxoAlertDialog.Footer {
                AxoAlertDialog.Cancel(i18n("icu:cancel"), action: onCancel)
                AxoAlertDialog.Action(i18n("icu:delete"), variant: .strongDestructive, action: onConfirm)
            }
        }
    }
}

/// images/desktop-and-phone.svg (viewBox 138 × 92).
struct DesktopAndPhone: View {
    private static let paths: [(d: String, fill: UInt32, evenOdd: Bool)] = [
        ("M61.26 29.835H45.148c-.636 0-1.249.101-1.824.284V46.55a6 6 0 0 0 1.824.284H61.26a6 6 0 0 0 6-6v-5a6 6 0 0 0-6-6Z", 0xe4e7ff, false),
        ("M95.372 57.835a6 6 0 0 1 6-6h23.139a6 6 0 0 1 6 6v8a6 6 0 0 1-6 6h-23.139a6 6 0 0 1-6-6z", 0x6b88e8, false),
        ("M34.128 16.835a6 6 0 0 1 6-6H76.32a6 6 0 0 1 6 6v5a6 6 0 0 1-6 6H40.128a6 6 0 0 1-6-6z", 0xe4e7ff, false),
        ("M18.198 69.902a5 5 0 0 1 5-5h9.879a5 5 0 0 1 5 5v4.667a5 5 0 0 1-5 5h-9.879a5 5 0 0 1-5-5z", 0x6b88e8, false),
        ("M5.681 56.568a5.133 5.133 0 0 1 5.133-5.133h9.612a5.133 5.133 0 1 1 0 10.266h-9.612a5.133 5.133 0 0 1-5.133-5.133m0-11.466a5.133 5.133 0 0 1 5.133-5.133h15.502a5.133 5.133 0 1 1 0 10.266H10.814a5.133 5.133 0 0 1-5.133-5.133", 0xe4e7ff, false),
        ("M125 0H38.033c-7.089 0-12.835 5.746-12.835 12.835v10.632H12C5.464 23.467.165 28.765.165 35.302v44.533C.165 86.371 5.464 91.67 12 91.67h20.495c4.654 0 8.669-2.693 10.602-6.6H125c7.089 0 12.835-5.746 12.835-12.835v-59.4C137.835 5.746 132.089 0 125 0M40.659 79.835A8.166 8.166 0 0 1 32.494 88H12a8.166 8.166 0 0 1-8.165-8.165V35.302A8.166 8.166 0 0 1 12 27.137h20.495a8.166 8.166 0 0 1 8.165 8.165v44.533Zm93.505-7.6a9.165 9.165 0 0 1-9.165 9.165H44.214c.068-.513.115-1.033.115-1.565V35.302c0-6.536-5.299-11.835-11.835-11.835h-3.627V12.835a9.165 9.165 0 0 1 9.165-9.165h86.967a9.165 9.165 0 0 1 9.165 9.165z", 0x8f8f8f, true),
    ]
    static let shapes = paths.map { (SVGPathData.parse($0.d) ?? Path(), $0.fill, $0.evenOdd) }

    var body: some View {
        Canvas { context, size in
            let scale = CGAffineTransform(scaleX: size.width / 138, y: size.height / 92)
            for (path, fill, evenOdd) in Self.shapes {
                context.fill(path.applying(scale), with: .style(AxoColor(RGBA(hex: fill))), style: FillStyle(eoFill: evenOdd))
            }
        }
        .accessibilityHidden(true)
    }
}
