// OpenType shaping: code points → positioned glyphs, following HarfBuzz's default shaper
// (Chromium shapes with HarfBuzz on every platform, so its output is the oracle).
//
// Pipeline (hb-ot-shape.cc):
//   1. form clusters (grapheme clusters), map code points to nominal glyphs (cmap, cmap 14);
//   2. GDEF glyph classes (or classes synthesised from Unicode general categories);
//   3. GSUB: the lookups of every enabled feature, in lookup-list order;
//   4. advances from hmtx; GPOS lookups in order; mark widths zeroed (GDEF, late);
//      default ignorables zeroed and hidden; attachment offsets propagated.
//
// The text is the untrusted input. Work is bounded: the buffer may grow to 32× the input
// (at least 8192 glyphs) and the engine performs at most 1024 lookup applications per input
// glyph, as HarfBuzz's max_len / max_ops do; past either bound shaping stops substituting
// and returns what it has (never traps).

public struct ShapedGlyph: Sendable, Equatable {
    public var glyph: UInt16
    /// The cluster value the caller gave the first code point of this glyph's cluster.
    public var cluster: Int
    /// Font units.
    public var xAdvance: Int
    public var yAdvance: Int
    public var xOffset: Int
    public var yOffset: Int
}

public enum TextDirection: Sendable { case leftToRight, rightToLeft }

public struct ShapingRequest: Sendable {
    public var scalars: [Unicode.Scalar]
    /// One cluster value per scalar (for example its UTF-16 offset); clusters are merged to the
    /// smallest value across each grapheme cluster and each ligature.
    public var clusters: [Int]
    public var script: FontTag
    public var language: FontTag?
    public var direction: TextDirection
    /// Feature overrides: 0 disables a default feature, n ≥ 1 enables one (alternate n).
    public var features: [FontTag: Int]

    public init(scalars: [Unicode.Scalar], clusters: [Int], script: FontTag = FontTag("latn"), language: FontTag? = nil,
                direction: TextDirection = .leftToRight, features: [FontTag: Int] = [:]) {
        self.scalars = scalars
        self.clusters = clusters
        self.script = script
        self.language = language
        self.direction = direction
        self.features = features
    }

    /// Clusters are UTF-16 offsets (`.utf16`) or UTF-8 offsets (`.utf8`, as hb-shape reports).
    public enum ClusterUnit: Sendable { case utf16, utf8, scalars }

    public init(_ text: String, clusterUnit: ClusterUnit = .utf16, script: FontTag = FontTag("latn"), language: FontTag? = nil,
                direction: TextDirection = .leftToRight, features: [FontTag: Int] = [:]) {
        var scalars: [Unicode.Scalar] = []
        var clusters: [Int] = []
        var offset = 0
        for s in text.unicodeScalars {
            scalars.append(s)
            clusters.append(offset)
            switch clusterUnit {
            case .utf16: offset += UTF16.width(s)
            case .utf8: offset += UTF8.width(s)
            case .scalars: offset += 1
            }
        }
        self.init(scalars: scalars, clusters: clusters, script: script, language: language, direction: direction, features: features)
    }
}

public enum Shaper {
    /// Features HarfBuzz turns on for horizontal text with the default shaper.
    static let defaultSubstitutionFeatures = ["rvrn", "ltra", "ltrm", "ccmp", "locl", "rlig", "rclt", "calt", "clig", "liga"].map(FontTag.init)
    static let rtlSubstitutionFeatures = ["rtla", "rtlm"].map(FontTag.init)
    static let defaultPositioningFeatures = ["kern", "mark", "mkmk", "curs", "dist", "abvm", "blwm"].map(FontTag.init)

    public static func shape(_ font: OpenTypeFont, _ request: ShapingRequest) -> [ShapedGlyph] {
        var buffer = ShapingBuffer(font: font, request: request)
        buffer.mapGlyphs()
        if let gsub = font.gsub {
            let defaults = defaultSubstitutionFeatures.filter { request.direction == .leftToRight || ($0 != FontTag("ltra") && $0 != FontTag("ltrm")) }
                + (request.direction == .rightToLeft ? rtlSubstitutionFeatures : [])
            for (index, value) in gsub.plan(script: request.script, language: request.language, defaults: defaults, overrides: request.features) {
                buffer.applySubstitution(gsub, lookup: index, value: value)
            }
        }
        buffer.setAdvances()
        if let gpos = font.gpos {
            for (index, value) in gpos.plan(script: request.script, language: request.language, defaults: defaultPositioningFeatures, overrides: request.features) {
                buffer.applyPositioning(gpos, lookup: index, value: value)
            }
        }
        buffer.finishPositions()
        return buffer.output()
    }
}

extension LayoutTable {
    /// The lookups to apply, in lookup-list order, with the feature value that enabled each.
    func plan(script: FontTag, language: FontTag?, defaults: [FontTag], overrides: [FontTag: Int]) -> [(Int, Int)] {
        let s = scripts[script] ?? scripts[FontTag("DFLT")] ?? scripts[FontTag("dflt")] ?? scripts[FontTag("latn")]
        guard let s, let langSys = language.flatMap({ s.languages[$0] }) ?? s.defaultLangSys else { return [] }
        var wanted: [FontTag: Int] = [:]
        for tag in defaults { wanted[tag] = 1 }
        for (tag, value) in overrides { wanted[tag] = value }
        var values: [Int: Int] = [:]
        func add(_ featureIndex: Int, required: Bool) {
            guard featureIndex >= 0, featureIndex < features.count else { return }
            let f = features[featureIndex]
            let value = required ? 1 : (wanted[f.tag] ?? 0)
            guard value > 0 else { return }
            for l in f.lookups where l < lookups.count { values[l] = max(values[l] ?? 0, value) }
        }
        if let r = langSys.requiredFeature { add(r, required: true) }
        for f in langSys.features { add(f, required: false) }
        return values.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }
}

extension OpenTypeFont {
    /// The OpenType script tag to shape `script` with in this font: the first of
    /// `script.openTypeTags` its GSUB or GPOS lists, else the most generic one.
    public func scriptTag(for script: Script) -> FontTag {
        let tags = script.openTypeTags
        for tag in tags where gsub?.scripts[tag] != nil || gpos?.scripts[tag] != nil { return tag }
        return tags[tags.count - 1]
    }
}
