// The feature map: which lookups run, in which stage, on which glyphs (masks).
//
// A port of HarfBuzz's hb-ot-map (MIT, https://github.com/harfbuzz/harfbuzz): shapers
// register features with flags and stages; pauses between GSUB stages run shaper code
// (Arabic joining stretch, Indic reordering). Each non-global feature gets mask bits; a
// lookup only applies to glyphs whose mask has one of its feature's bits.

struct FeatureFlags: OptionSet, Sendable {
    let rawValue: UInt8
    static let global = FeatureFlags(rawValue: 1 << 0)
    static let hasFallback = FeatureFlags(rawValue: 1 << 1)
    static let manualZWNJ = FeatureFlags(rawValue: 1 << 2)
    static let manualZWJ = FeatureFlags(rawValue: 1 << 3)
    static let globalSearch = FeatureFlags(rawValue: 1 << 4)
    static let random = FeatureFlags(rawValue: 1 << 5)
    static let perSyllable = FeatureFlags(rawValue: 1 << 6)

    static let manualJoiners: FeatureFlags = [.manualZWNJ, .manualZWJ]
    static let globalManualJoiners: FeatureFlags = [.global, .manualZWNJ, .manualZWJ]
    static let globalHasFallback: FeatureFlags = [.global, .hasFallback]
}

/// Shaper code run between GSUB stages. Returns nothing; may reorder or edit the buffer.
typealias PauseFunction = @Sendable (ShapePlan, inout ShapingBuffer) -> Void

struct MapBuilder {
    struct FeatureInfo {
        var tag: FontTag
        var seq: Int
        var maxValue: Int
        var flags: FeatureFlags
        var defaultValue: Int
        var stage: (Int, Int)
    }

    var features: [FeatureInfo] = []
    var currentStage = [0, 0]
    var pauses: [[(stage: Int, pause: PauseFunction?)]] = [[], []]

    mutating func addFeature(_ tag: String, _ flags: FeatureFlags = [], value: Int = 1) {
        addFeature(FontTag(tag), flags, value: value)
    }

    mutating func addFeature(_ tag: FontTag, _ flags: FeatureFlags = [], value: Int = 1) {
        features.append(FeatureInfo(tag: tag, seq: features.count, maxValue: value, flags: flags,
                                    defaultValue: flags.contains(.global) ? value : 0,
                                    stage: (currentStage[0], currentStage[1])))
    }

    mutating func enableFeature(_ tag: String, _ flags: FeatureFlags = [], value: Int = 1) {
        addFeature(FontTag(tag), flags.union(.global), value: value)
    }

    mutating func disableFeature(_ tag: String) {
        addFeature(FontTag(tag), .global, value: 0)
    }

    mutating func addGSUBPause(_ pause: PauseFunction?) {
        pauses[0].append((currentStage[0], pause))
        currentStage[0] += 1
    }

    mutating func addGPOSPause(_ pause: PauseFunction?) {
        pauses[1].append((currentStage[1], pause))
        currentStage[1] += 1
    }

    /// hb_ot_map_builder_t::compile.
    mutating func compile(gsub: LayoutTable?, gpos: LayoutTable?, scriptTags: [FontTag], language: Language?,
                          coordinates: [Double] = [], conditionStore: LayoutVariations? = nil) -> ShapeMap {
        let globalShift: UInt32 = 31
        let globalBit: UInt32 = 1 << globalShift
        var map = ShapeMap(globalMask: globalBit)
        let tables = [gsub, gpos]
        // Per table: the first candidate script tag it has, else DFLT, dflt, latn.
        for t in 0..<2 {
            guard let table = tables[t] else { continue }
            if let tag = scriptTags.first(where: { table.scripts[$0] != nil }) {
                map.chosenScript[t] = tag
                map.foundScript[t] = true
            } else if let tag = ["DFLT", "dflt", "latn"].map({ FontTag($0) }).first(where: { table.scripts[$0] != nil }) {
                map.chosenScript[t] = tag
            }
        }
        let langSys: [LangSys?] = (0..<2).map { t in
            guard let table = tables[t], let tag = map.chosenScript[t], let s = table.scripts[tag] else { return nil }
            return s.languageSystem(language)
        }

        // Merge duplicate requests (sorted by tag, then registration order).
        features.sort { $0.tag != $1.tag ? $0.tag < $1.tag : $0.seq < $1.seq }
        var merged: [FeatureInfo] = []
        for f in features {
            if var last = merged.last, last.tag == f.tag {
                if f.flags.contains(.global) {
                    last.flags.insert(.global)
                    last.maxValue = f.maxValue
                    last.defaultValue = f.defaultValue
                } else {
                    last.flags.remove(.global)
                    last.maxValue = max(last.maxValue, f.maxValue)
                }
                if f.flags.contains(.hasFallback) { last.flags.insert(.hasFallback) }
                last.stage = (min(last.stage.0, f.stage.0), min(last.stage.1, f.stage.1))
                merged[merged.count - 1] = last
            } else {
                merged.append(f)
            }
        }

        var requiredStage = [0, 0]
        var requiredIndex: [Int?] = [nil, nil]
        var requiredTag: [FontTag?] = [nil, nil]
        var featureIndex: [[FontTag: Int]] = [[:], [:]]
        for t in 0..<2 {
            guard let table = tables[t], let ls = langSys[t] else { continue }
            if let r = ls.requiredFeature, r < table.features.count {
                requiredIndex[t] = r
                requiredTag[t] = table.features[r].tag
            }
            // The first listing of a tag wins.
            for i in ls.features.reversed() where i < table.features.count { featureIndex[t][table.features[i].tag] = i }
        }

        var nextBit: UInt32 = 4  // HarfBuzz keeps the low bits for glyph flags
        for info in merged {
            let bitsNeeded: UInt32
            if info.flags.contains(.global) && info.maxValue == 1 {
                bitsNeeded = 0
            } else {
                bitsNeeded = min(8, UInt32(Int.bitWidth - info.maxValue.leadingZeroBitCount))
            }
            if info.maxValue == 0 || nextBit + bitsNeeded > globalShift { continue }
            var found = false
            var index: [Int?] = [nil, nil]
            for t in 0..<2 {
                if requiredTag[t] == info.tag { requiredStage[t] = t == 0 ? info.stage.0 : info.stage.1 }
                if let i = featureIndex[t][info.tag] {
                    index[t] = i
                    found = true
                }
            }
            if !found && info.flags.contains(.globalSearch) {
                for t in 0..<2 {
                    if let table = tables[t], let i = table.features.firstIndex(where: { $0.tag == info.tag }) {
                        index[t] = i
                        found = true
                    }
                }
            }
            if !found && !info.flags.contains(.hasFallback) { continue }
            var f = ShapeMap.Feature(tag: info.tag, index: index, stage: [info.stage.0, info.stage.1],
                                     shift: 0, mask: 0, oneMask: 0, needsFallback: !found,
                                     autoZWNJ: !info.flags.contains(.manualZWNJ), autoZWJ: !info.flags.contains(.manualZWJ),
                                     random: info.flags.contains(.random), perSyllable: info.flags.contains(.perSyllable),
                                     isGlobal: info.flags.contains(.global))
            if info.flags.contains(.global) && info.maxValue == 1 {
                f.shift = globalShift
                f.mask = globalBit
            } else {
                f.shift = nextBit
                f.mask = (1 << (nextBit + bitsNeeded)) - (1 << nextBit)
                nextBit += bitsNeeded
                map.globalMask |= (UInt32(truncatingIfNeeded: info.defaultValue) << f.shift) & f.mask
            }
            f.oneMask = (1 << f.shift) & f.mask
            map.features.append(f)
        }

        addGSUBPause(nil)
        addGPOSPause(nil)
        for t in 0..<2 {
            guard let table = tables[t] else {
                map.stages[t] = pauses[t].map { ShapeMap.Stage(lastLookup: 0, pause: $0.pause) }
                continue
            }
            let variation = table.variationState(at: coordinates, store: conditionStore)
            var lookups: [ShapeMap.LookupEntry] = []
            var pauseIndex = 0
            var lastCount = 0
            for stage in 0..<currentStage[t] {
                if let r = requiredIndex[t], requiredStage[t] == stage {
                    add(table.featureLookups(r, state: variation), table, mask: globalBit, autoZWNJ: true, autoZWJ: true,
                        random: false, perSyllable: false, into: &lookups)
                }
                for f in map.features where f.stage[t] == stage {
                    guard let i = f.index[t] else { continue }
                    add(table.featureLookups(i, state: variation), table, mask: f.mask, autoZWNJ: f.autoZWNJ, autoZWJ: f.autoZWJ,
                        random: f.random, perSyllable: f.perSyllable, into: &lookups)
                }
                // Sort this stage's lookups by index and merge duplicates.
                if lastCount + 1 < lookups.count {
                    var stagePart = Array(lookups[lastCount...])
                    stagePart.sort { $0.index < $1.index }
                    var dedup: [ShapeMap.LookupEntry] = []
                    for l in stagePart {
                        if var last = dedup.last, last.index == l.index {
                            last.mask |= l.mask
                            last.autoZWNJ = last.autoZWNJ && l.autoZWNJ
                            last.autoZWJ = last.autoZWJ && l.autoZWJ
                            dedup[dedup.count - 1] = last
                        } else {
                            dedup.append(l)
                        }
                    }
                    lookups.replaceSubrange(lastCount..., with: dedup)
                }
                lastCount = lookups.count
                if pauseIndex < pauses[t].count && pauses[t][pauseIndex].stage == stage {
                    map.stages[t].append(ShapeMap.Stage(lastLookup: lastCount, pause: pauses[t][pauseIndex].pause))
                    pauseIndex += 1
                }
            }
            map.lookups[t] = lookups
        }
        map.features.sort { $0.tag < $1.tag }
        return map
    }

    private func add(_ indices: [Int], _ table: LayoutTable, mask: UInt32, autoZWNJ: Bool, autoZWJ: Bool,
                     random: Bool, perSyllable: Bool, into lookups: inout [ShapeMap.LookupEntry]) {
        for i in indices where i < table.lookups.count {
            lookups.append(ShapeMap.LookupEntry(index: i, mask: mask, autoZWNJ: autoZWNJ, autoZWJ: autoZWJ,
                                                random: random, perSyllable: perSyllable))
        }
    }
}

struct ShapeMap: Sendable {
    struct Feature: Sendable {
        var tag: FontTag
        var index: [Int?]
        var stage: [Int]
        var shift: UInt32
        var mask: UInt32
        var oneMask: UInt32
        var needsFallback: Bool
        var autoZWNJ: Bool
        var autoZWJ: Bool
        var random: Bool
        var perSyllable: Bool
        var isGlobal: Bool
    }

    struct LookupEntry: Sendable {
        var index: Int
        var mask: UInt32
        var autoZWNJ: Bool
        var autoZWJ: Bool
        var random: Bool
        var perSyllable: Bool
    }

    struct Stage: Sendable {
        var lastLookup: Int
        var pause: PauseFunction?
    }

    var globalMask: UInt32
    var features: [Feature] = []
    var lookups: [[LookupEntry]] = [[], []]
    var stages: [[Stage]] = [[], []]
    var foundScript: [Bool] = [false, false]
    var chosenScript: [FontTag?] = [nil, nil]

    init(globalMask: UInt32) { self.globalMask = globalMask }

    func feature(_ tag: FontTag) -> Feature? {
        var lo = 0, hi = features.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if features[mid].tag < tag { lo = mid + 1 } else { hi = mid }
        }
        return lo < features.count && features[lo].tag == tag ? features[lo] : nil
    }

    func mask(_ tag: String) -> UInt32 { feature(FontTag(tag))?.mask ?? 0 }
    func oneMask(_ tag: String) -> UInt32 { feature(FontTag(tag))?.oneMask ?? 0 }
    func needsFallback(_ tag: String) -> Bool { feature(FontTag(tag))?.needsFallback ?? false }
}


// MARK: shapers

enum ZeroWidthMarks: Sendable { case none, byGDEFEarly, byGDEFLate }

/// What a shaper knows when it registers features (hb_ot_shape_planner_t).
struct PlanProperties: Sendable {
    let font: OpenTypeFont
    let script: Script
    let direction: TextDirection
    let language: Language?
    /// The script tags to look for (hb_ot_tags_from_script_and_language).
    var scriptTags: [FontTag] { language?.openTypeScriptOverride.map { [$0] } ?? script.openTypeTags }
    /// The script tag GSUB was matched with (hb chosen_script[0]).
    var gsubScript: FontTag?

    /// Whether the font's GSUB or GPOS language system lists `tag` (hb has_feature).
    func fontHasFeature(_ tag: String) -> Bool {
        let t = FontTag(tag)
        for table in [font.gsub, font.gpos] {
            guard let table else { continue }
            let tags = scriptTags + ["DFLT", "dflt", "latn"].map { FontTag($0) }
            guard let chosen = tags.first(where: { table.scripts[$0] != nil }), let s = table.scripts[chosen],
                  let ls = s.languageSystem(language) else { continue }
            if ls.features.contains(where: { $0 < table.features.count && table.features[$0].tag == t }) { return true }
        }
        return false
    }
}

/// What a shaper derives its state from once the map is compiled (hb data_create).
struct PlanInfo: Sendable {
    let font: OpenTypeFont
    let props: PlanProperties
    let map: ShapeMap
    let hasGPOSMark: Bool
}

/// A script-specific shaper (hb_ot_shaper_t). Immutable: a prototype registers features, and
/// `compiled` returns the instance the plan keeps, with what it derives from the map, so
/// plans can be shared between threads.
protocol ComplexShaper: AnyObject, Sendable {
    /// GPOS applies only when the font's GPOS picked this script tag (hb gpos_tag).
    var gposTag: FontTag? { get }
    var normalizationMode: NormalizationMode { get }
    var zeroWidthMarks: ZeroWidthMarks { get }
    var fallbackPosition: Bool { get }
    func collectFeatures(_ map: inout MapBuilder, _ props: PlanProperties)
    func overrideFeatures(_ map: inout MapBuilder, _ props: PlanProperties)
    /// The shaper for a compiled map (hb data_create).
    func compiled(_ info: PlanInfo) -> any ComplexShaper
    func preprocessText(_ plan: ShapePlan, _ buffer: inout ShapingBuffer)
    func decompose(_ ab: UInt32) -> (UInt32, UInt32)?
    func compose(_ a: UInt32, _ b: UInt32) -> UInt32?
    func reorderMarks(_ plan: ShapePlan, _ buffer: inout ShapingBuffer, _ range: Range<Int>)
    func setupMasks(_ plan: ShapePlan, _ buffer: inout ShapingBuffer)
    func postprocessGlyphs(_ plan: ShapePlan, _ buffer: inout ShapingBuffer)
}

extension ComplexShaper {
    var gposTag: FontTag? { nil }
    var normalizationMode: NormalizationMode { .auto }
    var zeroWidthMarks: ZeroWidthMarks { .byGDEFLate }
    var fallbackPosition: Bool { true }
    func collectFeatures(_ map: inout MapBuilder, _ props: PlanProperties) {}
    func overrideFeatures(_ map: inout MapBuilder, _ props: PlanProperties) {}
    func compiled(_ info: PlanInfo) -> any ComplexShaper { self }
    func preprocessText(_ plan: ShapePlan, _ buffer: inout ShapingBuffer) {}
    func decompose(_ ab: UInt32) -> (UInt32, UInt32)? { Normalizer.decomposition(ab) }
    func compose(_ a: UInt32, _ b: UInt32) -> UInt32? { Normalizer.compose(a, b) }
    func reorderMarks(_ plan: ShapePlan, _ buffer: inout ShapingBuffer, _ range: Range<Int>) {}
    func setupMasks(_ plan: ShapePlan, _ buffer: inout ShapingBuffer) {}
    func postprocessGlyphs(_ plan: ShapePlan, _ buffer: inout ShapingBuffer) {}
}

final class DefaultShaper: ComplexShaper {}

/// _hb_ot_shaper_dumber: what script shapers become when AAT `morx` does the substitution.
final class DumberShaper: ComplexShaper {
    var zeroWidthMarks: ZeroWidthMarks { .none }
    var fallbackPosition: Bool { false }
}

/// A compiled shaping plan (hb_ot_shape_plan_t): feature map, shaper and positioning rules
/// for one font, script, direction, language and feature set.
final class ShapePlan: Sendable {
    let font: OpenTypeFont
    let props: PlanProperties
    let shaper: any ComplexShaper
    let map: ShapeMap
    let userFeatures: [FontTag: Int]

    let rtlmMask: UInt32
    let fracMask: UInt32
    let numrMask: UInt32
    let dnomMask: UInt32
    let hasFrac: Bool
    /// The font's AAT `morx` substitutes instead of GSUB (all horizontal text, as in HarfBuzz).
    let applyMorx: Bool
    /// Each morx chain's subtable flags for the user features.
    let morxFlags: [UInt32]
    let applyGPOS: Bool
    let applyKerx: Bool
    let applyKern: Bool
    /// HarfBuzz applies `trak` to "modern" fonts: those with a STAT table too.
    let applyTrak: Bool
    let kernMask: UInt32
    let zeroMarks: Bool
    let hasGPOSMark: Bool
    let adjustMarkPositioningWhenZeroing: Bool
    let fallbackMarkPositioning: Bool
    let fallbackGlyphClasses: Bool
    /// Text split after spaces shapes as the whole (WordSeparation.swift): words can be cached.
    var separatesAtSpaces: Bool { wordSeparationBlocker == nil }
    let wordSeparationBlocker: String?

    init(font: OpenTypeFont, script: Script, direction: TextDirection, language: Language?, features: [FontTag: Int]) {
        self.font = font
        var props = PlanProperties(font: font, script: script, direction: direction, language: language)
        let tags = props.scriptTags
        props.gsubScript = font.gsub.flatMap { gsub in
            tags.first(where: { gsub.scripts[$0] != nil }) ?? ["DFLT", "dflt", "latn"].map({ FontTag($0) }).first(where: { gsub.scripts[$0] != nil })
        }
        self.props = props
        // hb_ot_shape_planner_t: zero-width marks and fallback positioning follow the script's
        // shaper; with morx, any other shaper than the default becomes the dumber one
        // (https://github.com/harfbuzz/harfbuzz/issues/1528).
        let scriptShaper = Self.categorize(props)
        applyMorx = font.morx != nil
        morxFlags = font.morx.map {
            $0.flags($0.selection(features.sorted(by: { $0.key < $1.key }).map { ($0.key, $0.value) }), language: language)
        } ?? []
        let shaper: any ComplexShaper = applyMorx && !(scriptShaper is DefaultShaper) ? DumberShaper() : scriptShaper
        userFeatures = features

        // hb_ot_shape_collect_features.
        var b = MapBuilder()
        b.enableFeature("rvrn")
        b.addGSUBPause(nil)
        if direction == .leftToRight {
            b.enableFeature("ltra")
            b.enableFeature("ltrm")
        } else {
            b.enableFeature("rtla")
            b.addFeature("rtlm")
        }
        b.addFeature("frac")
        b.addFeature("numr")
        b.addFeature("dnom")
        b.enableFeature("rand", .random, value: 255)
        b.enableFeature("Harf")
        b.enableFeature("HARF")
        shaper.collectFeatures(&b, props)
        b.enableFeature("Buzz")
        b.enableFeature("BUZZ")
        b.addFeature("abvm", .global)
        b.addFeature("blwm", .global)
        b.addFeature("ccmp", .global)
        b.addFeature("locl", .global)
        b.addFeature("mark", .globalManualJoiners)
        b.addFeature("mkmk", .globalManualJoiners)
        b.addFeature("rlig", .global)
        b.addFeature("calt", .global)
        b.addFeature("clig", .global)
        b.addFeature("curs", .global)
        b.addFeature("dist", .global)
        b.addFeature("kern", .globalHasFallback)
        b.addFeature("liga", .global)
        b.addFeature("rclt", .global)
        for (tag, value) in features.sorted(by: { $0.key < $1.key }) {
            b.addFeature(tag, .global, value: value)
        }
        shaper.overrideFeatures(&b, props)
        map = b.compile(gsub: font.gsub, gpos: font.gpos, scriptTags: tags, language: language, coordinates: font.coordinates,
                          conditionStore: font.layoutVariations)

        rtlmMask = map.oneMask("rtlm")
        fracMask = map.oneMask("frac")
        numrMask = map.oneMask("numr")
        dnomMask = map.oneMask("dnom")
        hasFrac = fracMask != 0 || (numrMask != 0 && dnomMask != 0)
        fallbackGlyphClasses = !font.gdef.hasGlyphClasses
        let hasGSUB = !applyMorx && font.gsub != nil
        let hasGPOS = font.gpos != nil && (shaper.gposTag == nil || shaper.gposTag == map.chosenScript[1])
        let hasKerx = font.kerx != nil
        var applyGPOS = hasGPOS, applyKerx = false
        // Prefer GPOS over kerx only when GSUB is present (harfbuzz#3008).
        if hasKerx && !(hasGSUB && hasGPOS) {
            applyKerx = true
            applyGPOS = false
        }
        kernMask = map.mask("kern")
        let hasGPOSKern = map.feature(FontTag("kern"))?.index[1] != nil
        let needsKerning = !hasGPOSKern || !applyGPOS
        if needsKerning && hasKerx { applyKerx = true }
        self.applyGPOS = applyGPOS
        self.applyKerx = applyKerx
        applyTrak = font.trak != nil && font.hasStyleAttributes
        let kern = font.kern
        applyKern = needsKerning && !applyKerx && kern != nil && scriptShaper.fallbackPosition
        zeroMarks = scriptShaper.zeroWidthMarks != .none && (!applyKerx || applyGPOS) && (!applyKern || kern?.hasStateMachine != true)
        hasGPOSMark = applyGPOS && map.oneMask("mark") != 0
        let adjust = !applyGPOS && !applyKerx && (!applyKern || kern?.hasCrossStream != true)
        fallbackMarkPositioning = adjust && scriptShaper.fallbackPosition
        // Apple Color Emoji's morx sequences expect no mark adjustment (harfbuzz#2967).
        adjustMarkPositioningWhenZeroing = applyMorx ? false : adjust
        wordSeparationBlocker = Self.wordSeparationBlocker(font: font, map: map, direction: direction, shaper: shaper, applyMorx: applyMorx,
                                                           applyKerx: applyKerx, applyKern: applyKern,
                                                           fallbackGlyphClasses: fallbackGlyphClasses)
        self.shaper = shaper.compiled(PlanInfo(font: font, props: props, map: map, hasGPOSMark: hasGPOSMark))
    }

    /// hb_ot_shaper_categorize.
    static func categorize(_ p: PlanProperties) -> any ComplexShaper {
        let gsub = p.gsubScript
        switch p.script {
        case .arab, .syrc:
            return gsub != FontTag("DFLT") || p.script == .arab ? ArabicShaper() : DefaultShaper()
        case .hebr:
            return HebrewShaper()
        case .thai, .laoo:
            return ThaiShaper()
        case .hang:
            return HangulShaper()
        case .deva, .beng, .guru, .gujr, .orya, .taml, .telu, .knda, .mlym:
            if gsub == FontTag("DFLT") || gsub == FontTag("latn") { return DefaultShaper() }
            if let g = gsub, g.value & 0xFF == 0x33 { return USEShaper() }
            return IndicShaper()
        case .khmr:
            return KhmerShaper()
        case .mymr:
            if gsub == FontTag("DFLT") || gsub == FontTag("latn") || gsub == FontTag("mymr") { return DefaultShaper() }
            return MyanmarShaper()
        default:
            guard Self.useScripts.contains("\(p.script)") else { return DefaultShaper() }
            if gsub == FontTag("DFLT") || gsub == FontTag("latn") { return DefaultShaper() }
            return USEShaper()
        }
    }

    /// Scripts HarfBuzz shapes with the Universal Shaping Engine.
    static let useScripts: Set<String> = [
        "tibt", "mong", "sinh", "buhd", "hano", "tglg", "tagb", "limb", "tale", "bugi", "khar", "sylo", "tfng", "bali",
        "nkoo", "phag", "cham", "kali", "lepc", "rjng", "saur", "sund", "egyp", "java", "kthi", "mtei", "lana", "tavt",
        "batk", "brah", "mand", "cakm", "plrd", "shrd", "takr", "dupl", "gran", "khoj", "sind", "mahj", "mani", "modi",
        "hmng", "phlp", "sidd", "tirh", "ahom", "mult", "adlm", "bhks", "marc", "newa", "gonm", "soyo", "zanb", "dogr",
        "gong", "rohg", "maka", "medf", "sogo", "sogd", "elym", "nand", "hmnp", "wcho", "chrs", "diak", "kits", "yezi",
        "cpmn", "ougr", "tnsa", "toto", "vith", "kawi", "nagm", "gara", "gukh", "krai", "onao", "sunu", "todr", "tutg",
        "berf", "sidt", "tayo", "tols", "jurc", "pcun", "seal",
    ]

    func lookupContext(table: LayoutTable, _ entry: ShapeMap.LookupEntry, positioning: Bool) -> LookupContext? {
        guard entry.index < table.lookups.count else { return nil }
        return LookupContext(table: table, lookup: table.lookups[entry.index], mask: entry.mask, autoZWNJ: entry.autoZWNJ,
                             autoZWJ: entry.autoZWJ, perSyllable: entry.perSyllable, random: entry.random,
                             positioning: positioning)
    }

    /// hb_ot_map_t::apply for GSUB: lookups stage by stage, running each stage's pause.
    func substitute(_ buffer: inout ShapingBuffer) {
        if applyMorx {
            font.morx?.apply(&buffer, flags: morxFlags)
            return
        }
        guard let gsub = font.gsub else {
            for stage in map.stages[0] { stage.pause?(self, &buffer) }
            return
        }
        var i = 0
        buffer.refreshGlyphDigest()
        for stage in map.stages[0] {
            while i < stage.lastLookup && i < map.lookups[0].count {
                if let c = lookupContext(table: gsub, map.lookups[0][i], positioning: false) { buffer.applySubstitution(c) }
                i += 1
            }
            if let pause = stage.pause {
                buffer.glyphDigest = nil
                pause(self, &buffer)
                buffer.refreshGlyphDigest()
            }
        }
        buffer.glyphDigest = nil
    }

    func position(_ buffer: inout ShapingBuffer) {
        guard let gpos = font.gpos else { return }
        buffer.layoutVariations = font.layoutVariations
        var i = 0
        buffer.refreshGlyphDigest()
        for stage in map.stages[1] {
            while i < stage.lastLookup && i < map.lookups[1].count {
                if let c = lookupContext(table: gpos, map.lookups[1][i], positioning: true) { buffer.applyPositioning(c) }
                i += 1
            }
            if let pause = stage.pause {
                buffer.glyphDigest = nil
                pause(self, &buffer)
                buffer.refreshGlyphDigest()
            }
        }
        buffer.glyphDigest = nil
    }
}
