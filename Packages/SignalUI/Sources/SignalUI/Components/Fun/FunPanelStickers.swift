// Port of ts/components/fun/panels/FunPanelStickers.dom.tsx and FunStickerPicker.dom.tsx:
// the sticker panel. Search, then sections (Featured time stickers, Favorites, Recently Used,
// each installed pack) of 4 × 80px cells holding the sticker at its natural size within the
// cell, and a horizontally scrolling sub-nav (Favorites, Recents, each pack's 26px cover;
// 40px fades at both ends) with an optional "add sticker pack" button.
//
// Not ported yet: the sticker lightbox (long press) and the time stickers.

import SignalI18n
import SwiftUI

public struct FunStickerItem: Hashable, Sendable {
    public var id: Int
    public var packId: String
    public var image: RGBAImage?
    public var emoji: String?
    public init(id: Int, packId: String, image: RGBAImage?, emoji: String? = nil) {
        self.id = id
        self.packId = packId
        self.image = image
        self.emoji = emoji
    }
}

public struct FunStickerPack: Hashable, Sendable {
    public var id: String
    public var title: String
    public var cover: RGBAImage?
    /// The cover's sticker, for `FunPanelStickers.loadingImages` when `cover` is nil.
    public var coverStickerId: Int?
    public var stickers: [FunStickerItem]
    public init(id: String, title: String, cover: RGBAImage?, coverStickerId: Int? = nil, stickers: [FunStickerItem]) {
        self.id = id
        self.title = title
        self.cover = cover
        self.coverStickerId = coverStickerId
        self.stickers = stickers
    }
}

public enum FunStickersSection: Hashable, Sendable {
    case searchResults, favorites, recents, featured
    case pack(String)
}

public struct FunPanelStickers: View {
    let packs: [FunStickerPack]
    let favorites: [FunStickerItem]
    let recents: [FunStickerItem]
    let isFavoriteStickersEnabled: Bool
    let showAddStickerPackButton: Bool
    var onSelectSticker: (FunStickerItem) -> Void
    let onAddStickerPack: () -> Void
    /// `onMarkStickerAsFavorite` (the cell's context menu while favourites are enabled).
    let onMarkStickerAsFavorite: (FunStickerItem, Bool) -> Void
    /// 8.37: the Favorites tab is offered while favourites are enabled; with none, it shows
    /// the hint toast (`ToastType.StickerFavoritesHint`) instead of scrolling.
    let onShowFavoritesHint: () -> Void
    /// The media editor's "Featured" section: the analog and digital time stickers.
    var showTimeStickers = false
    /// The grid centred in what is visible (upstream pads it 12px left, 1px right, which leaves
    /// it leaning left); off only to compare with upstream's captures.
    var centersGrid = true
    var onSelectTimeSticker: (_ analog: Bool) -> Void = { _ in }
    /// Reads a sticker's image when its cell (or a cover) is drawn and the item carries none:
    /// only what scrolls into view loads, and an image arriving redraws that cell, not the
    /// whole grid (which, while hundreds decoded after launch, threw the scroll position back).
    var loadImage: ((_ packId: String, _ stickerId: Int) -> RGBAImage?)?
    @State private var searchInput = ""
    @State private var selected: FunStickersSection?
    @Environment(\.i18n) var i18n
    @Environment(\.axoStaticRendering) var staticRendering

    static let columns = 4, cell: CGFloat = 80

    public init(packs: [FunStickerPack], favorites: [FunStickerItem], recents: [FunStickerItem], isFavoriteStickersEnabled: Bool = true,
                showAddStickerPackButton: Bool = false, onSelectSticker: @escaping (FunStickerItem) -> Void = { _ in },
                onAddStickerPack: @escaping () -> Void = {}, onMarkStickerAsFavorite: @escaping (FunStickerItem, Bool) -> Void = { _, _ in },
                onShowFavoritesHint: @escaping () -> Void = {}) {
        self.onMarkStickerAsFavorite = onMarkStickerAsFavorite
        self.onShowFavoritesHint = onShowFavoritesHint
        self.packs = packs
        self.favorites = favorites
        self.recents = recents
        self.isFavoriteStickersEnabled = isFavoriteStickersEnabled
        self.showAddStickerPackButton = showAddStickerPackButton
        self.onSelectSticker = onSelectSticker
        self.onAddStickerPack = onAddStickerPack
        let first: FunStickersSection? = isFavoriteStickersEnabled && !favorites.isEmpty ? .favorites
            : !recents.isEmpty ? .recents : packs.first.map { .pack($0.id) }
        _selected = State(initialValue: first)
    }

    var sections: [(id: FunStickersSection, title: String, stickers: [FunStickerItem])] {
        let q = searchInput.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty {
            let data = EmojiData.shared, lower = q.lowercased()
            let hits = packs.flatMap(\.stickers).filter { s in s.emoji.map { (data.shortName($0) ?? "").contains(lower) } ?? false }
            return [(.searchResults, i18n("icu:FunPanelStickers__SectionTitle--SearchResults"), hits)]
        }
        var out: [(FunStickersSection, String, [FunStickerItem])] = []
        if isFavoriteStickersEnabled && !favorites.isEmpty { out.append((.favorites, i18n("icu:FunPanelStickers__SectionTitle--Favorites"), favorites)) }
        if !recents.isEmpty { out.append((.recents, i18n("icu:FunPanelStickers__SectionTitle--Recents"), recents)) }
        for p in packs { out.append((.pack(p.id), p.title, p.stickers)) }
        return out
    }

    public var body: some View {
        let sections = self.sections
        FunPanel {
            AxoSearchField.Root(value: $searchInput) {
                AxoSearchField.Icon()
                AxoSearchField.Input(placeholder: i18n("icu:FunPanelStickers__SearchPlaceholder"), autoFocus: true)
                AxoSearchField.Clear()
            }
            .accessibilityLabel(i18n("icu:FunPanelStickers__SearchLabel"))
        } body: {
            if sections.allSatisfy({ $0.stickers.isEmpty }) && !searchInput.isEmpty {
                FunResultsHeader(runs: [CSSTextRun(i18n("icu:FunPanelStickers__SearchResults__EmptyHeading") + " "), Emojify.run("🙁")])
            } else {
                let featured = showTimeStickers && searchInput.trimmingCharacters(in: .whitespaces).isEmpty
                ScrollViewReader { proxy in
                    FunScroller(centering: centersGrid ? CGFloat(Self.columns) * Self.cell : nil) {
                        // One lazy list of headers and rows (not a lazy stack per section in an
                        // eager one), so what is not on screen is neither laid out nor drawn.
                        LazyVStack(alignment: .leading, spacing: 0) {
                            if featured { featuredSection }
                            ForEach(Self.gridRows(sections, gapBeforeFirst: featured)) { row in rowView(row) }
                        }
                    }
                    .onChange(of: selected) { if !staticRendering, let selected { proxy.scrollTo(GridRow.ID.header(selected), anchor: .top) } }
                }
            }
        } footer: {
            if searchInput.isEmpty { subNav }
        }
    }

    /// `favoriteStickersSet`.
    func isFavorite(_ s: FunStickerItem) -> Bool { favorites.contains { $0.packId == s.packId && $0.id == s.id } }

    /// A section header (20px above it but the first) or a row of up to four stickers.
    struct GridRow: Identifiable {
        enum ID: Hashable {
            case header(FunStickersSection)
            case stickers(FunStickersSection, row: Int)
        }
        let id: ID
        var title = ""
        var gapAbove = false
        var stickers: [FunStickerItem] = []
    }

    static func gridRows(_ sections: [(id: FunStickersSection, title: String, stickers: [FunStickerItem])], gapBeforeFirst: Bool) -> [GridRow] {
        var out: [GridRow] = []
        for (i, s) in sections.enumerated() {
            out.append(GridRow(id: .header(s.id), title: s.title, gapAbove: i > 0 || gapBeforeFirst))
            for (r, start) in stride(from: 0, to: s.stickers.count, by: columns).enumerated() {
                out.append(GridRow(id: .stickers(s.id, row: r), stickers: Array(s.stickers[start..<min(start + columns, s.stickers.count)])))
            }
        }
        return out
    }

    @ViewBuilder func rowView(_ row: GridRow) -> some View {
        switch row.id {
        case .header:
            FunGridHeader(title: row.title) { EmptyView() }.padding(.top, row.gapAbove ? 20 : 0)
        case .stickers:
            HStack(spacing: 0) {
                ForEach(Array(row.stickers.enumerated()), id: \.offset) { _, sticker in
                    FunItemButton(label: sticker.emoji ?? "") { onSelectSticker(sticker) } content: {
                        LoadedStickerImage(image: sticker.image, load: loader(sticker.packId, sticker.id)) { FittedSticker(image: $0, box: Self.cell - 4) }
                    }
                    .frame(width: Self.cell, height: Self.cell)
                    // StickerContextMenu: add or remove the favourite.
                    .contextMenu {
                        if isFavoriteStickersEnabled {
                            if isFavorite(sticker) {
                                SwiftUI.Button(i18n("icu:FunPanelStickers__StickerContextMenu--RemoveFavorite"), systemImage: "star.slash") {
                                    onMarkStickerAsFavorite(sticker, false)
                                }
                            } else {
                                SwiftUI.Button(i18n("icu:FunPanelStickers__StickerContextMenu--AddFavorite"), systemImage: "star") {
                                    onMarkStickerAsFavorite(sticker, true)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    func loader(_ packId: String, _ stickerId: Int?) -> (() -> RGBAImage?)? {
        guard let loadImage, let stickerId else { return nil }
        return { loadImage(packId, stickerId) }
    }

    /// With the stickers' images read on demand (see `loadImage`).
    public func loadingImages(_ load: @escaping (_ packId: String, _ stickerId: Int) -> RGBAImage?) -> FunPanelStickers {
        var p = self
        p.loadImage = load
        return p
    }

    var featuredSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            FunGridHeader(title: i18n("icu:FunPanelStickers__SectionTitle--Featured")) { EmptyView() }
            HStack(spacing: 0) {
                ForEach([true, false], id: \.self) { analog in
                    FunItemButton(label: analog ? "analog" : "digital") { onSelectTimeSticker(analog) } content: {
                        TimeStickerPreview(analog: analog).frame(width: 68, height: 68)
                    }
                    .frame(width: Self.cell, height: Self.cell)
                }
            }
        }
        .id(FunStickersSection.featured)
    }

    /// With the media editor's time stickers.
    public func timeStickers(_ onSelect: @escaping (_ analog: Bool) -> Void) -> FunPanelStickers {
        var p = self
        p.showTimeStickers = true
        p.onSelectTimeSticker = onSelect
        return p
    }

    var subNav: some View {
        var items: [(FunStickersSection, String, AnyView)] = []
        if isFavoriteStickersEnabled {
            items.append((.favorites, i18n("icu:FunPanelStickers__SubNavCategoryLabel--Favorites"),
                          AnyView(SignalIcon("v3/star/star", size: 20, color: .labelSecondary, mask: true))))
        }
        if !recents.isEmpty {
            items.append((.recents, i18n("icu:FunPanelStickers__SubNavCategoryLabel--Recents"),
                          AnyView(SignalIcon("v3/recent/recent", size: 20, color: .labelSecondary, mask: true))))
        }
        for p in packs {
            let isSelected = selected == .pack(p.id)
            items.append((.pack(p.id), p.title, AnyView(LoadedStickerImage(image: p.cover, load: loader(p.id, p.coverStickerId)) { cover in
                // FunSubNav__Image: 26px, (10 − 3)px corners, 90% when selected
                PixelImage(cover, fit: .fill).frame(width: 26, height: 26).clipShape(RoundedRectangle(cornerRadius: 7))
                    .scaleEffect(isSelected ? 0.9 : 1)
            })))
        }
        return HStack(spacing: 0) {
            FunSubNavScroller {
                HStack(spacing: 0) {
                    ForEach(items.indices, id: \.self) { i in
                        FunSubNavContentButton(label: items[i].1, isSelected: items[i].0 == selected) {
                            if items[i].0 == .favorites && favorites.isEmpty { return onShowFavoritesHint() }
                            selected = items[i].0
                        } content: { items[i].2 }
                            .padding(.vertical, 1)
                            .padding(.leading, i == 0 ? 6 : 1)
                            .padding(.trailing, i == items.count - 1 ? 6 : 1)
                    }
                }
                .padding(.vertical, 6)
            }
            if showAddStickerPackButton {
                FunSubNavContentButton(label: i18n("icu:FunPanelStickers__SubNavButton--AddStickerPack"), isSelected: false, action: onAddStickerPack) {
                    SignalIcon("v3/plus/plus-circle", size: 20, color: .labelSecondary, mask: true)
                }
                .padding(6)
            }
        }
    }
}

/// A sticker's image, given or read by `load` in this view's own body: what `load` observes
/// (the session's image cache) then redraws this view alone.
struct LoadedStickerImage<Content: View>: View {
    let image: RGBAImage?
    let load: (() -> RGBAImage?)?
    @ViewBuilder let content: (RGBAImage) -> Content
    var body: some View {
        if let image = image ?? load?() { content(image) }
    }
}

/// A sticker at its natural size, scaled down (aspect kept) to fit `box`.
struct FittedSticker: View {
    let image: RGBAImage
    let box: CGFloat
    var body: some View {
        let w = CGFloat(image.width) / image.scale, h = CGFloat(image.height) / image.scale
        let s = min(1, box / w, box / h)
        PixelImage(image, fit: .fill).frame(width: w * s, height: h * s).clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

/// A 32px sub-nav button around arbitrary content (an icon or a pack cover).
struct FunSubNavContentButton<Content: View>: View {
    let label: String
    let isSelected: Bool
    let action: () -> Void
    let content: Content
    @State private var hovered = false
    init(label: String, isSelected: Bool, action: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.label = label
        self.isSelected = isSelected
        self.action = action
        self.content = content()
    }
    var body: some View {
        SwiftUI.Button(action: action) {
            content
                .frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: 10).fill(isSelected ? AxoColor.fillPrimaryPressed : hovered ? AxoColor.fillPrimary : AxoColor(RGBA(0, 0, 0, 0))))
                .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// `FunSubNavScroller`: horizontal scrolling, with 40px material-dialog fades at the edges.
struct FunSubNavScroller<Content: View>: View {
    let content: Content
    @Environment(\.axoStaticRendering) var staticRendering
    @Environment(\.colorScheme) var scheme
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View {
        let bg = AxoColor.materialDialog.value(for: scheme)
        Group {
            if staticRendering {
                Color.clear.frame(height: 46).overlay(alignment: .leading) { content.fixedSize() }.clipped()
            } else {
                ScrollView(.horizontal, showsIndicators: false) { content }
            }
        }
        .overlay(alignment: .leading) { fade(bg, from: .leading) }
        .overlay(alignment: .trailing) { fade(bg, from: .trailing) }
        .frame(maxWidth: .infinity)
    }
    func fade(_ c: RGBA, from edge: UnitPoint) -> some View {
        // linear-gradient(to right, mask 20%, transparent)
        LinearGradient(stops: [.init(color: c.color, location: 0), .init(color: c.color, location: 0.2), .init(color: c.color.opacity(0), location: 1)],
                       startPoint: edge, endPoint: edge == .leading ? .trailing : .leading)
            .frame(width: 40)
            .allowsHitTesting(false)
    }
}

/// `FunStickerPicker`: the sticker panel in a Fun popover.
public struct FunStickerPicker: View {
    let panel: FunPanelStickers
    public init(panel: FunPanelStickers) { self.panel = panel }
    public var body: some View { FunPopoverDialog { panel } }
}

/// `DigitalTimeSticker` / `AnalogTimeSticker` (FunPanelStickers.scss): a 512-unit box, the
/// time in 256-unit white Hatsuishi (16 units up), or the Arabic dial with its hour (16 × 112)
/// and minute (16 × 176) hands rotated about the centre.
struct TimeStickerPreview: View {
    let analog: Bool
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { t in
            Canvas { ctx, size in
                var c = ctx
                c.scaleBy(x: size.width / 512, y: size.height / 512)
                if analog {
                    let time = AnalogTime(date: t.date)
                    SignalIconDrawing.draw("analog-time/Arabic", in: CGRect(x: 0, y: 0, width: 512, height: 512), ctx: c)
                    for (deg, name, h) in [(time.hour, "hour", 112.0), (time.minute, "minute", 176.0)] {
                        var r = c
                        r.translateBy(x: 256, y: 256)
                        r.rotate(by: .degrees(deg))
                        SignalIconDrawing.draw("analog-time/Arabic-\(name)", in: CGRect(x: -8, y: -h, width: 16, height: h), ctx: r)
                    }
                } else {
                    let f = DateFormatter()
                    f.setLocalizedDateFormatFromTemplate("jmm")
                    let text = f.string(from: t.date)
                    #if os(Linux)
                    var textContext = c
                    textContext.translateBy(x: 256, y: 256 - 16)
                    MediaEditorText.draw(text, fontSize: 256, fontName: DigitalClockLayout.timeFont, fill: RGBA(1, 1, 1), stroke: nil, background: nil, in: textContext)
                    #else
                    c.withCGContext { cg in
                        cg.translateBy(x: 256, y: 256 - 16)
                        MediaEditorText.draw(text, fontSize: 256, fontName: DigitalClockLayout.timeFont, fill: RGBA(1, 1, 1), stroke: nil, background: nil, in: cg)
                    }
                    #endif
                }
            }
        }
        .accessibilityHidden(true)
    }
}
