// OpenType shaping: code points → positioned glyphs, following HarfBuzz 15.2's OpenType
// shaper (Chromium shapes with HarfBuzz on every platform, so its output is the oracle).
//
// Pipeline (hb_ot_shape_internal in hb-ot-shape.cc):
//   1. Unicode properties, grapheme clusters, native direction, shaper preprocessing;
//   2. mirroring (RTL), normalisation and nominal glyphs (cmap, cmap 14), masks;
//   3. GDEF glyph classes (or classes synthesised from Unicode general categories);
//   4. GSUB lookups stage by stage, with the shaper's pauses (ShapePlan);
//   5. advances from hmtx; GPOS lookups; mark widths zeroed as the shaper asks;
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
    public var script: Script
    /// The text's language (BCP 47): selects OpenType language systems (`locl` forms) and
    /// AAT language features.
    public var language: Language?
    public var direction: TextDirection
    /// Feature overrides: 0 disables a default feature, n ≥ 1 enables one (alternate n).
    public var features: [FontTag: Int]
    /// The text starts a paragraph: a leading combining mark gets a dotted circle (hb BOT).
    public var beginningOfText = false
    /// Text around the run, nearest first (hb_buffer_t context, at most 5 each): joining
    /// scripts keep their connecting forms across a run boundary inside a word.
    public var preContext: [Unicode.Scalar] = []
    public var postContext: [Unicode.Scalar] = []
    /// The size in points (hb_font_set_ptem) for size-dependent `trak` tracking; nil uses
    /// HarfBuzz's default of 12.
    public var pointSize: Double?
    /// Whether HarfBuzz's `trak` step runs (for fonts with `trak` and `STAT`).
    public var appliesTracking = true

    public init(scalars: [Unicode.Scalar], clusters: [Int], script: Script = .latn, language: Language? = nil,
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

    public init(_ text: String, clusterUnit: ClusterUnit = .utf16, script: Script = .latn, language: Language? = nil,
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
    public static func shape(_ font: OpenTypeFont, _ request: ShapingRequest) -> [ShapedGlyph] {
        let plan = ShapePlan(font: font, script: request.script, direction: request.direction,
                             language: request.language, features: request.features)
        return shape(plan, request)
    }

    static func shape(_ plan: ShapePlan, _ request: ShapingRequest) -> [ShapedGlyph] {
        let font = plan.font
        let target = request.direction
        var buffer = ShapingBuffer(font: font, direction: target, inputLength: request.scalars.count)
        let clusters = request.clusters.count == request.scalars.count ? request.clusters : Array(0..<request.scalars.count)
        buffer.items = zip(request.scalars, clusters).map { GlyphInfo(codepoint: $0.value, cluster: $1) }
        buffer.preContext = request.preContext.prefix(ShapingBuffer.contextLength).map(\.value)
        buffer.postContext = request.postContext.prefix(ShapingBuffer.contextLength).map(\.value)
        setUnicodeProperties(&buffer, globalMask: plan.map.globalMask)
        if request.beginningOfText { insertDottedCircle(&buffer) }
        for g in buffer.graphemes() { buffer.mergeClusters(g) }
        ensureNativeDirection(&buffer, script: request.script)
        plan.shaper.preprocessText(plan, &buffer)

        // Substitution.
        if target == .rightToLeft {
            for i in buffer.items.indices {
                let u = buffer.items[i].codepoint
                if let m = Unicode.Scalar(u)?.mirrored, m != u, buffer.nominalGlyph(m) != nil {
                    buffer.items[i].codepoint = m
                } else {
                    buffer.items[i].mask |= plan.rtlmMask
                }
            }
        }
        buffer.normalize(plan)
        setupMasks(plan, &buffer)
        if plan.fallbackMarkPositioning { buffer.recategorizeMarks() }
        for i in buffer.items.indices {
            buffer.items[i].glyphClass = GlyphInfo.layoutClass(font.gdef.glyphClass(buffer.items[i].glyph))
            buffer.items[i].ligatureID = 0
            buffer.items[i].isLigatureBase = false
            buffer.items[i].ligatureComponentRaw = 0
        }
        if plan.fallbackGlyphClasses {
            for i in buffer.items.indices {
                let it = buffer.items[i]
                buffer.items[i].glyphClass = it.generalCategory != .nonspacingMark || it.isDefaultIgnorable ? .base : .mark
            }
        }
        plan.substitute(&buffer)
        if plan.applyMorx && plan.applyGPOS { buffer.removeAATDeletedGlyphs() }

        // Positioning (hb_ot_position).
        buffer.setAdvances()
        fallbackSpaces(&buffer)
        let adjustOffsets = plan.adjustMarkPositioningWhenZeroing && buffer.direction == .leftToRight
        if plan.zeroMarks && plan.shaper.zeroWidthMarks == .byGDEFEarly { buffer.zeroMarkWidths(adjustOffsets: adjustOffsets) }
        if plan.applyGPOS { plan.position(&buffer) }
        if plan.applyKerx, let kerx = font.kerx { buffer.applyKern(kerx, kernMask: plan.kernMask, applyGPOS: plan.applyGPOS) }
        if plan.applyKern, let kern = font.kern { buffer.applyKern(kern, kernMask: plan.kernMask, applyGPOS: plan.applyGPOS) }
        if plan.applyTrak, request.appliesTracking, let trak = font.trak {
            // hb_aat_layout_track: the tracking goes on each grapheme's first glyph.
            let ptem = request.pointSize.map(Float.init).flatMap { $0 > 0 ? $0 : nil } ?? 12
            let add = Int(trak.harfBuzzTracking(ptem: ptem).rounded())
            for g in buffer.graphemes() { buffer.positions[g.lowerBound].xAdvance += add }
        }
        if plan.zeroMarks && plan.shaper.zeroWidthMarks == .byGDEFLate { buffer.zeroMarkWidths(adjustOffsets: adjustOffsets) }
        buffer.zeroDefaultIgnorableWidths()
        buffer.propagateAttachments()
        if plan.fallbackMarkPositioning { buffer.fallbackMarkPosition(plan, adjustOffsets: adjustOffsets) }
        if buffer.direction == .rightToLeft { buffer.reverse() }

        // hb_ot_substitute_post.
        if plan.applyMorx && !plan.applyGPOS { buffer.removeAATDeletedGlyphs() }
        buffer.hideDefaultIgnorables()
        plan.shaper.postprocessGlyphs(plan, &buffer)
        return buffer.output()
    }

    /// hb_set_unicode_props: continuations (marks, emoji modifiers, regional-indicator pairs,
    /// ZWJ and the pictograph after it, tags, half-width voicing marks).
    static func setUnicodeProperties(_ buffer: inout ShapingBuffer, globalMask: UInt32) {
        var i = 0
        let count = buffer.items.count
        while i < count {
            buffer.items[i].mask = globalMask
            let it = buffer.items[i]
            defer { i += 1 }
            guard it.codepoint >= 0x80 else { continue }
            switch it.generalCategory {
            case .lowercaseLetter, .uppercaseLetter, .titlecaseLetter, .otherLetter, .spaceSeparator: continue
            default: break
            }
            let u = it.codepoint
            if it.generalCategory == .modifierSymbol && (0x1F3FB...0x1F3FF).contains(u) {
                buffer.items[i].continuation = true
            } else if i > 0 && (0x1F1E6...0x1F1FF).contains(u) {
                let p = buffer.items[i - 1]
                if (0x1F1E6...0x1F1FF).contains(p.codepoint) && !p.continuation { buffer.items[i].continuation = true }
            } else if it.isZWJ {
                buffer.items[i].continuation = true
                if i + 1 < count, CharacterProperties(buffer.items[i + 1].codepoint).isExtendedPictographic {
                    i += 1
                    buffer.items[i].mask = globalMask
                    buffer.items[i].continuation = true
                }
            } else if (0xFF9E...0xFF9F).contains(u) || (0xE0020...0xE007F).contains(u) {
                buffer.items[i].continuation = true
            }
        }
    }

    static func insertDottedCircle(_ buffer: inout ShapingBuffer) {
        guard buffer.preContext.isEmpty, let first = buffer.items.first, first.isUnicodeMark, buffer.nominalGlyph(0x25CC) != nil else { return }
        var dc = GlyphInfo(codepoint: 0x25CC, cluster: first.cluster)
        dc.mask = first.mask
        buffer.items.insert(dc, at: 0)
    }

    /// hb_ensure_native_direction: shape right-to-left scripts in their own direction (and
    /// reverse back after positioning); digits-only runs of those scripts stay left to right.
    static func ensureNativeDirection(_ buffer: inout ShapingBuffer, script: Script) {
        // hb_script_get_horizontal_direction: Old Hungarian, Old Italic, Runic and Tifinagh go
        // either way.
        var native: TextDirection? = script.isRightToLeft ? .rightToLeft : .leftToRight
        if [.hung, .ital, .runr, .tfng].contains(script) { native = nil }
        if native == .rightToLeft && buffer.direction == .leftToRight {
            var number = false, letter = false, regional = false
            for it in buffer.items {
                switch it.generalCategory {
                case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: letter = true
                case .decimalNumber: number = true
                default: if (0x1F1E6...0x1F1FF).contains(it.codepoint) { regional = true }
                }
                if letter { break }
            }
            if (number || regional) && !letter { native = .leftToRight }
        }
        if let native, native != buffer.direction {
            buffer.reverseGraphemes()
            buffer.direction = native
        }
    }

    /// hb_ot_shape_setup_masks: automatic fractions, then the shaper's masks.
    static func setupMasks(_ plan: ShapePlan, _ buffer: inout ShapingBuffer) {
        if plan.hasFrac && buffer.items.contains(where: { $0.codepoint == 0x2044 }) {
            let forward = buffer.direction == .leftToRight
            let pre = forward ? plan.numrMask | plan.fracMask : plan.fracMask | plan.dnomMask
            let post = forward ? plan.fracMask | plan.dnomMask : plan.numrMask | plan.fracMask
            var i = 0
            while i < buffer.items.count {
                if buffer.items[i].codepoint == 0x2044 {
                    var start = i, end = i + 1
                    while start > 0 && buffer.items[start - 1].generalCategory == .decimalNumber { start -= 1 }
                    while end < buffer.items.count && buffer.items[end].generalCategory == .decimalNumber { end += 1 }
                    if start != i && end != i + 1 {
                        for j in start..<i { buffer.items[j].mask |= pre }
                        buffer.items[i].mask |= plan.fracMask
                        for j in (i + 1)..<end { buffer.items[j].mask |= post }
                        i = end - 1
                    }
                }
                i += 1
            }
        }
        plan.shaper.setupMasks(plan, &buffer)
    }

    /// _hb_ot_shape_fallback_spaces: widths for spaces drawn with the ASCII space glyph.
    static func fallbackSpaces(_ buffer: inout ShapingBuffer) {
        let em = buffer.font.unitsPerEm
        for i in buffer.items.indices where buffer.items[i].generalCategory == .spaceSeparator && !buffer.items[i].ligated {
            switch buffer.items[i].spaceFallback {
            case .none, .space: break
            case .em(let n): buffer.positions[i].xAdvance = (em + n / 2) / n
            case .fourEm18: buffer.positions[i].xAdvance = em * 4 / 18
            case .figure:
                if let g = (UInt32(0x30)...0x39).compactMap({ u in buffer.nominalGlyph(u) }).first {
                    buffer.positions[i].xAdvance = buffer.font.advance(g)
                }
            case .punctuation:
                if let g = buffer.nominalGlyph(0x2E) ?? buffer.nominalGlyph(0x2C) {
                    buffer.positions[i].xAdvance = buffer.font.advance(g)
                }
            case .narrow: buffer.positions[i].xAdvance /= 2
            }
        }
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
