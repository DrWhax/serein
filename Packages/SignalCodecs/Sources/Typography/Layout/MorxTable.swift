// Apple's extended glyph metamorphosis table, `morx`: chains of substitution subtables, most of
// them finite-state machines over the glyph stream. Apple fonts use it in place of GSUB
// (Kailasa for Tibetan, Malayalam MN and Malayalam Sangam MN, Apple Color Emoji's sequences).
//
//   morx          := version:u16{2,3} unused:u16 nChains:u32 chain{nChains}
//   chain         := defaultFlags:u32 chainLength:u32 nFeatures:u32 nSubtables:u32
//                    feature{nFeatures} subtable{nSubtables}
//   feature       := type:u16 setting:u16 enableFlags:u32 disableFlags:u32
//   subtable      := length:u32 coverage:u32 subFeatureFlags:u32 body
//     coverage    := vertical:1 backwards:1 allDirections:1 logical:1 reserved:20 type:8
//   stateHeader   := nClasses:u32 classTable:Offset32 stateArray:Offset32 entryTable:Offset32
//     classTable  := lookup of u16 classes (AATLookup)
//     stateArray  := (entryIndex:u16){nClasses} per state
//     entry       := newState:u16 flags:u16 data
//   type 0 rearrangement  := stateHeader                       data := ()
//   type 1 contextual     := stateHeader substitutionTable:Offset32
//                            data := markIndex:u16 currentIndex:u16 (0xFFFF: none)
//                            substitutionTable := (Offset32 to a glyph lookup){…}
//   type 2 ligature       := stateHeader ligActions:Offset32 components:Offset32 ligatures:Offset32
//                            data := ligActionIndex:u16
//   type 4 noncontextual  := glyph lookup
//   type 5 insertion      := stateHeader insertionAction:Offset32
//                            data := currentInsertIndex:u16 markedInsertIndex:u16
// Offsets in a subtable body count from the body's start (the state header).
//
// Classes 0–3 are fixed: end of text, out of bounds, deleted glyph (0xFFFF), end of line.
// States, entries and lookups are read on demand and every read is range-checked: an entry
// that cannot be read takes no action, goes to state 0 and advances, so a machine always ends.
//
// A chain's flags start from its defaults; each user feature maps to an AAT feature type and
// selector (the OpenType tag table below), which the font's `feat` table must expose, and
// a chain feature with that type and selector clears and sets flags:
//
//   feat          := version:u32 nNames:u16 reserved:u16 reserved:u32 name{nNames}
//   name          := type:u16 nSettings:u16 settingTable:Offset32 flags:u16 nameIndex:i16
//                    (flags bit 15: the settings are exclusive)
//
// Ported from HarfBuzz 15.2 (hb-aat-layout-morx-table.hh, hb-aat-layout-common.hh,
// hb-aat-layout.cc, hb-aat-map.cc, hb-aat-ltag-table.hh; MIT licence). The obsolete `mort`
// table is not supported.

import CodecCore

struct MorxTable: Sendable {
    struct Subtable: Sendable {
        enum Kind: Sendable {
            case rearrangement
            case contextual(substitutions: Int)
            case ligature(actions: Int, components: Int, ligatures: Int)
            case noncontextual(AATLookup)
            case insertion(glyphs: Int)
        }
        /// The coverage's top byte: vertical, backwards, all directions, logical.
        let coverage: UInt8
        let flags: UInt32
        let kind: Kind
        /// The state machine, for every kind but noncontextual.
        let machine: AATStateMachine?
    }

    struct Feature: Sendable {
        let type: UInt16
        let setting: UInt16
        let enable: UInt32
        let disable: UInt32
    }

    struct Chain: Sendable {
        let defaultFlags: UInt32
        let features: [Feature]
        let subtables: [Subtable]
    }

    static let maxChains = 256
    static let maxSubtables = 1024

    let chains: [Chain]
    /// `feat`: the feature types the font exposes, and whether their settings are exclusive.
    let exposed: [UInt16: Bool]?
    /// The `ltag` table's language tags, for the Language Tag feature type (39): setting n
    /// turns on for a language that tag n - 1 matches.
    ///
    ///   ltag := version:u32{1} flags:u32 numTags:u32 (offset:u16 length:u16){numTags}
    ///   (offsets from the table's start to ASCII strings)
    let languageTags: [[UInt8]]
    static let maxLanguageTags = 1024

    /// Nil when the table is empty or malformed (HarfBuzz then treats the font as having none).
    init?(_ t: FontData, feat: FontData?, ltag: FontData? = nil, numGlyphs: Int) {
        exposed = feat.flatMap(Self.features)
        languageTags = ltag.map(Self.languageTags) ?? []
        guard let version = try? t.u16(0, "morx.version"), version >= 2,
              let n = try? Int(t.u32(4, "morx.nChains")), n > 0, n <= Self.maxChains else { return nil }
        var chains: [Chain] = []
        var at = 8
        var subtableTotal = 0
        for _ in 0..<n {
            guard let defaultFlags = try? t.u32(at, "morx.chain.defaultFlags"),
                  let length = try? Int(t.u32(at + 4, "morx.chain.length")),
                  let featureCount = try? Int(t.u32(at + 8, "morx.chain.nFeatures")),
                  let subtableCount = try? Int(t.u32(at + 12, "morx.chain.nSubtables")),
                  length >= 16, featureCount <= length / 12, let chain = try? t.sub(at, length: length, "morx.chain")
            else { return nil }
            subtableTotal += subtableCount
            guard subtableTotal <= Self.maxSubtables else { return nil }
            var features: [Feature] = []
            for k in 0..<featureCount {
                let f = 16 + k * 12
                guard let type = try? chain.u16(f, "morx.feature.type"), let setting = try? chain.u16(f + 2, "morx.feature.setting"),
                      let enable = try? chain.u32(f + 4, "morx.feature.enableFlags"),
                      let disable = try? chain.u32(f + 8, "morx.feature.disableFlags") else { return nil }
                features.append(Feature(type: type, setting: setting, enable: enable, disable: disable))
            }
            var subtables: [Subtable] = []
            var s = 16 + featureCount * 12
            for _ in 0..<subtableCount {
                guard let length = try? Int(chain.u32(s, "morx.subtable.length")),
                      let coverage = try? chain.u32(s + 4, "morx.subtable.coverage"),
                      let flags = try? chain.u32(s + 8, "morx.subtable.subFeatureFlags"),
                      length >= 12, let body = try? chain.sub(s + 12, length: length - 12, "morx.subtable")
                else { return nil }
                s += length
                let top = UInt8(coverage >> 24)
                switch coverage & 0xFF {
                case 0:
                    guard let m = try? AATStateMachine(body, dataSize: 0, numGlyphs: numGlyphs) else { return nil }
                    subtables.append(Subtable(coverage: top, flags: flags, kind: .rearrangement, machine: m))
                case 1:
                    guard let m = try? AATStateMachine(body, dataSize: 4, numGlyphs: numGlyphs),
                          let subs = try? body.u32(16, "morx.contextual.substitutionTable") else { return nil }
                    subtables.append(Subtable(coverage: top, flags: flags, kind: .contextual(substitutions: Int(subs)), machine: m))
                case 2:
                    guard let m = try? AATStateMachine(body, dataSize: 2, numGlyphs: numGlyphs),
                          let actions = try? body.u32(16, "morx.ligature.ligActions"),
                          let components = try? body.u32(20, "morx.ligature.components"),
                          let ligatures = try? body.u32(24, "morx.ligature.ligatures"),
                          actions != 0, components != 0, ligatures != 0 else { return nil }
                    subtables.append(Subtable(coverage: top, flags: flags,
                                              kind: .ligature(actions: Int(actions), components: Int(components), ligatures: Int(ligatures)),
                                              machine: m))
                case 4:
                    guard let lookup = try? AATLookup(body, valueSize: .u16, numGlyphs: numGlyphs) else { return nil }
                    subtables.append(Subtable(coverage: top, flags: flags, kind: .noncontextual(lookup), machine: nil))
                case 5:
                    guard let m = try? AATStateMachine(body, dataSize: 4, numGlyphs: numGlyphs),
                          let glyphs = try? body.u32(16, "morx.insertion.insertionAction"), glyphs != 0 else { return nil }
                    subtables.append(Subtable(coverage: top, flags: flags, kind: .insertion(glyphs: Int(glyphs)), machine: m))
                default:
                    continue  // unknown types are skipped, like HarfBuzz's dispatch does
                }
            }
            chains.append(Chain(defaultFlags: defaultFlags, features: features, subtables: subtables))
            at += length
        }
        self.chains = chains
    }
}

// MARK: feature selection

extension MorxTable {
    static let maxFeatureNames = 1024

    private static func features(_ t: FontData) -> [UInt16: Bool]? {
        guard let version = try? t.u32(0, "feat.version"), version != 0,
              let n = try? Int(t.u16(4, "feat.featureNameCount")), n <= Self.maxFeatureNames else { return nil }
        var out: [UInt16: Bool] = [:]
        for k in 0..<n {
            let at = 12 + k * 12
            guard let type = try? t.u16(at, "feat.name.feature"), let settings = try? t.u16(at + 2, "feat.name.nSettings"),
                  let flags = try? t.u16(at + 8, "feat.name.featureFlags") else { return nil }
            if settings > 0 && out[type] == nil { out[type] = flags & 0x8000 != 0 }
        }
        return out
    }

    /// hb_aat_map_builder_t::add_feature and compile for features over the whole text: the
    /// selected (type, setting) pairs. Of the same type (and, for nonexclusive types, the same
    /// on/off pair) the last request wins.
    func selection(_ userFeatures: [(tag: FontTag, value: Int)]) -> [(type: UInt16, setting: UInt16)] {
        guard let exposed else { return [] }
        var picked: [(type: UInt16, setting: UInt16, exclusive: Bool, seq: Int)] = []
        for (seq, f) in userFeatures.enumerated() {
            if f.tag == FontTag("aalt") {
                guard exposed[17] != nil else { continue }
                picked.append((17, UInt16(truncatingIfNeeded: f.value), true, seq))
                continue
            }
            guard let m = Self.featureMappings[f.tag] else { continue }
            var exclusive = exposed[m.type]
            // Small caps may come through the deprecated Letter Case type (harfbuzz#2307).
            if exclusive == nil && m.type == 37 && m.enable == 1 { exclusive = exposed[3] }
            guard let exclusive else { continue }
            picked.append((m.type, f.value != 0 ? m.enable : m.disable, exclusive, seq))
        }
        picked.sort { a, b in
            if a.type != b.type { return a.type < b.type }
            if !a.exclusive && a.setting & ~1 != b.setting & ~1 { return a.setting < b.setting }
            return a.seq > b.seq
        }
        var out: [(type: UInt16, setting: UInt16, exclusive: Bool, seq: Int)] = []
        for p in picked {
            if let last = out.last, last.type == p.type, p.exclusive || last.setting & ~1 == p.setting & ~1 { continue }
            out.append(p)
        }
        return out.map { ($0.type, $0.setting) }
    }

    /// Chain::compile_flags: each chain's flags for the selected features.
    func flags(_ selection: [(type: UInt16, setting: UInt16)], language: Language? = nil) -> [UInt32] {
        chains.map { chain in
            var flags = chain.defaultFlags
            for f in chain.features {
                var type = f.type, setting = f.setting
                while true {
                    if selection.contains(where: { $0.type == type && $0.setting == setting }) {
                        flags &= f.disable
                        flags |= f.enable
                    } else if type == 3 && setting == 3 {
                        // Deprecated small caps (harfbuzz#1342): retry as Lower Case.
                        type = 37
                        setting = 1
                        continue
                    } else if type == 39, setting != 0, let language, Int(setting) - 1 < languageTags.count,
                              language.isMatched(by: languageTags[Int(setting) - 1]) {
                        flags &= f.disable
                        flags |= f.enable
                    }
                    break
                }
            }
            return flags
        }
    }

    private static func languageTags(_ t: FontData) -> [[UInt8]] {
        guard let version = try? t.u32(0, "ltag.version"), version >= 1,
              let n = try? Int(t.u32(8, "ltag.numTags")), n <= maxLanguageTags else { return [] }
        var tags: [[UInt8]] = []
        for i in 0..<n {
            guard let offset = try? t.u16(12 + i * 4, "ltag.offset"), let length = try? t.u16(14 + i * 4, "ltag.length"),
                  let s = try? t.sub(Int(offset), length: Int(length), "ltag.string") else { return [] }
            tags.append((0..<s.count).compactMap { try? s.u8($0, "ltag.char") })
        }
        return tags
    }

    /// hb_aat_feature_mapping_t: OpenType tag → AAT type, selector to enable, to disable.
    static let featureMappings: [FontTag: (type: UInt16, enable: UInt16, disable: UInt16)] = {
        let rows: [(String, UInt16, UInt16, UInt16)] = [
            ("afrc", 11, 1, 0),
            ("c2pc", 38, 2, 0),
            ("c2sc", 38, 1, 0),
            ("calt", 36, 0, 1),
            ("case", 33, 0, 1),
            ("clig", 1, 18, 19),
            ("cpsp", 33, 2, 3),
            ("cswh", 36, 4, 5),
            ("dlig", 1, 4, 5),
            ("expt", 20, 10, 16),
            ("frac", 11, 2, 0),
            ("fwid", 22, 1, 7),
            ("halt", 22, 6, 7),
            ("hist", 40, 0, 1),
            ("hkna", 34, 0, 1),
            ("hlig", 1, 20, 21),
            ("hngl", 23, 1, 0),
            ("hojo", 20, 12, 16),
            ("hwid", 22, 2, 7),
            ("ital", 32, 2, 3),
            ("jp04", 20, 11, 16),
            ("jp78", 20, 2, 16),
            ("jp83", 20, 3, 16),
            ("jp90", 20, 4, 16),
            ("liga", 1, 2, 3),
            ("lnum", 21, 1, 2),
            ("mgrk", 15, 10, 11),
            ("nlck", 20, 13, 16),
            ("onum", 21, 0, 2),
            ("ordn", 10, 3, 0),
            ("palt", 22, 5, 7),
            ("pcap", 37, 2, 0),
            ("pkna", 22, 0, 7),
            ("pnum", 6, 1, 4),
            ("pwid", 22, 0, 7),
            ("qwid", 22, 4, 7),
            ("rlig", 1, 0, 1),
            ("ruby", 28, 2, 3),
            ("sinf", 10, 4, 0),
            ("smcp", 37, 1, 0),
            ("smpl", 20, 1, 16),
            ("ss01", 35, 2, 3),
            ("ss02", 35, 4, 5),
            ("ss03", 35, 6, 7),
            ("ss04", 35, 8, 9),
            ("ss05", 35, 10, 11),
            ("ss06", 35, 12, 13),
            ("ss07", 35, 14, 15),
            ("ss08", 35, 16, 17),
            ("ss09", 35, 18, 19),
            ("ss10", 35, 20, 21),
            ("ss11", 35, 22, 23),
            ("ss12", 35, 24, 25),
            ("ss13", 35, 26, 27),
            ("ss14", 35, 28, 29),
            ("ss15", 35, 30, 31),
            ("ss16", 35, 32, 33),
            ("ss17", 35, 34, 35),
            ("ss18", 35, 36, 37),
            ("ss19", 35, 38, 39),
            ("ss20", 35, 40, 41),
            ("subs", 10, 2, 0),
            ("sups", 10, 1, 0),
            ("swsh", 36, 2, 3),
            ("titl", 19, 4, 0),
            ("tnam", 20, 14, 16),
            ("tnum", 6, 0, 4),
            ("trad", 20, 0, 16),
            ("twid", 22, 3, 7),
            ("unic", 3, 14, 15),
            ("valt", 22, 5, 7),
            ("vert", 4, 0, 1),
            ("vhal", 22, 6, 7),
            ("vkna", 34, 2, 3),
            ("vpal", 22, 5, 7),
            ("vrt2", 4, 0, 1),
            ("vrtr", 4, 2, 3),
            ("zero", 14, 4, 5),
        ]
        var out: [FontTag: (type: UInt16, enable: UInt16, disable: UInt16)] = [:]
        for (tag, type, enable, disable) in rows { out[FontTag(tag)] = (type, enable, disable) }
        return out
    }()
}

/// An extended AAT state machine (StateTable<ExtendedTypes, …>).
struct AATStateMachine: Sendable {
    struct Entry {
        let newState: Int
        let flags: UInt16
        let data0: UInt16
        let data1: UInt16
        /// What an unreadable entry does: nothing, then back to the start state.
        static let inert = Entry(newState: 0, flags: 0, data0: 0xFFFF, data1: 0xFFFF)
    }

    static let endOfText = 0, outOfBounds = 1, deletedGlyph = 2
    static let dontAdvance: UInt16 = 0x4000

    /// The glyph classes: a lookup (extended tables) or, in `kern` and `mort`, a byte array
    /// from a first glyph (ClassTable<HBUINT8>).
    private enum Classes: Sendable {
        case lookup(AATLookup)
        case array(first: Int, count: Int, at: Int)
    }

    let data: FontData
    let classCount: Int
    private let classes: Classes
    let states: Int
    let entries: Int
    let entrySize: Int
    let numGlyphs: Int
    /// STXHeader (u32 fields, u16 states, absolute new states) or the older STHeader (u16
    /// fields, u8 states and entry indices, new states as byte offsets into the state array).
    let extended: Bool

    init(_ data: FontData, dataSize: Int, numGlyphs: Int) throws(ParseFailure) {
        self.data = data
        classCount = Int(try data.u32(0, "stateHeader.nClasses"))
        let classTable = Int(try data.u32(4, "stateHeader.classTable"))
        states = Int(try data.u32(8, "stateHeader.stateArray"))
        entries = Int(try data.u32(12, "stateHeader.entryTable"))
        guard classCount >= 4 else { throw data.fail(0, "stateHeader.nClasses", .invalid("fewer than 4 classes")) }
        classes = .lookup(try AATLookup(try data.sub(classTable, "stateHeader.classTable"), valueSize: .u16, numGlyphs: numGlyphs))
        entrySize = 4 + dataSize
        self.numGlyphs = numGlyphs
        extended = true
    }

    init(obsolete data: FontData, dataSize: Int, numGlyphs: Int) throws(ParseFailure) {
        self.data = data
        classCount = Int(try data.u16(0, "stateHeader.nClasses"))
        let classTable = Int(try data.u16(2, "stateHeader.classTable"))
        states = Int(try data.u16(4, "stateHeader.stateArray"))
        entries = Int(try data.u16(6, "stateHeader.entryTable"))
        guard classCount >= 4 else { throw data.fail(0, "stateHeader.nClasses", .invalid("fewer than 4 classes")) }
        let first = Int(try data.u16(classTable, "classTable.firstGlyph"))
        let count = Int(try data.u16(classTable + 2, "classTable.nGlyphs"))
        classes = .array(first: first, count: count, at: classTable + 4)
        entrySize = 4 + dataSize
        self.numGlyphs = numGlyphs
        extended = false
    }

    func glyphClass(_ glyph: UInt16) -> Int {
        if glyph == 0xFFFF { return Self.deletedGlyph }
        switch classes {
        case .lookup(let lookup):
            return lookup.value(Int(glyph), numGlyphs: numGlyphs).map(Int.init) ?? Self.outOfBounds
        case .array(let first, let count, let at):
            let i = Int(glyph) - first
            guard i >= 0, i < count, let c = try? data.u8(at + i, "classTable.class") else { return Self.outOfBounds }
            return Int(c)
        }
    }

    /// The state is signed: an older table's new state may point before its state array.
    func entry(_ state: Int, _ klass: Int) -> Entry {
        let k = klass < classCount ? klass : Self.outOfBounds
        let cell = state * classCount + k
        let index: Int
        if extended {
            guard let i = try? data.u16(states + cell * 2, "stateArray.entry") else { return .inert }
            index = Int(i)
        } else {
            guard states + cell >= 0, let i = try? data.u8(states + cell, "stateArray.entry") else { return .inert }
            index = Int(i)
        }
        let at = entries + index * entrySize
        guard let newState = try? data.u16(at, "entry.newState"), let flags = try? data.u16(at + 2, "entry.flags") else { return .inert }
        let d0 = entrySize >= 6 ? (try? data.u16(at + 4, "entry.data")) : 0xFFFF
        let d1 = entrySize >= 8 ? (try? data.u16(at + 6, "entry.data")) : 0xFFFF
        guard let d0, let d1 else { return .inert }
        // new_state: older tables store a byte offset into the state array.
        let next = extended ? Int(newState) : (Int(newState) - states) / classCount
        return Entry(newState: next, flags: flags, data0: d0, data1: d1)
    }
}

/// hb_buffer_t's input/output model, as the AAT subtables use it: in-place machines work on
/// `info` at `idx`; out-buffer machines copy glyphs from `info[idx...]` to `out`, and may move
/// back over glyphs already output.
struct AATBuffer {
    var info: [GlyphInfo]
    var out: [GlyphInfo] = []
    var idx = 0
    var haveOutput = false
    var successful = true
    var opsLeft: Int
    let maxLength: Int
    let gdef: GlyphDefinitions

    /// HB_MAX_CONTEXT_LENGTH: the most glyphs a rearrangement or ligature works over.
    static let maxContextLength = 64

    var len: Int { info.count }
    var outLen: Int { out.count }

    mutating func clearOutput() {
        haveOutput = true
        out = []
    }

    mutating func sync() {
        out.append(contentsOf: info[idx...])
        info = out
        out = []
        haveOutput = false
        idx = 0
    }

    mutating func nextGlyph() {
        if haveOutput { out.append(info[idx]) }
        idx += 1
    }

    private mutating func roomFor(_ n: Int) -> Bool {
        if outLen + (len - idx) + n > maxLength { successful = false }
        return successful
    }

    mutating func copyGlyph() -> Bool {
        guard roomFor(1) else { return false }
        out.append(info[idx])
        return true
    }

    mutating func skipGlyph() { idx += 1 }

    /// hb_buffer_t::move_to: `i` is an output position.
    mutating func moveTo(_ i: Int) -> Bool {
        guard haveOutput else {
            idx = i
            return true
        }
        guard successful, i <= outLen + (len - idx) else { return false }
        if outLen < i {
            let count = i - outLen
            out.append(contentsOf: info[idx..<(idx + count)])
            idx += count
        } else if outLen > i {
            let count = outLen - i
            if idx < count {
                // shift_forward: room before the unread glyphs.
                info.insert(contentsOf: out[0..<(count - idx)], at: idx)
                idx = count
            }
            idx -= count
            info.replaceSubrange(idx..<(idx + count), with: out[i..<outLen])
            out.removeLast(count)
        }
        return true
    }

    /// The glyph's GDEF properties after a substitution (_hb_glyph_info_set_glyph_props).
    static func classify(_ g: inout GlyphInfo, _ gdef: GlyphDefinitions) {
        if g.glyph == 0xFFFF {
            // _hb_glyph_info_set_aat_deleted: a hidden format character until removed.
            g.aatDeleted = true
            g.generalCategory = .format
            g.isHidden = true
        }
        guard gdef.hasGlyphClasses else { return }
        g.glyphClass = GlyphInfo.layoutClass(gdef.glyphClass(g.glyph))
        g.substituted = false
        g.ligated = false
        g.multiplied = false
    }

    mutating func replaceInPlace(_ i: Int, _ glyph: UInt16) {
        var g = info[i]
        g.glyph = glyph
        Self.classify(&g, gdef)
        info[i] = g
    }

    /// replace_glyph: output the current glyph as `glyph` and advance.
    mutating func replaceGlyph(_ glyph: UInt16) -> Bool {
        guard idx < len, roomFor(1) else { return false }
        var g = info[idx]
        g.glyph = glyph
        Self.classify(&g, gdef)
        out.append(g)
        idx += 1
        return true
    }

    /// hb_aat_apply_context_t::output_glyphs: each glyph takes the properties of the current
    /// glyph (or, at the end of the text, of the last one output).
    mutating func outputGlyphs(_ glyphs: [UInt16]) -> Bool {
        for glyph in glyphs {
            guard roomFor(1) else { return false }
            if idx == len {
                guard var g = out.last else { return false }
                g.glyph = glyph
                Self.classify(&g, gdef)
                out.append(g)
            } else {
                // HarfBuzz sets the properties on the current glyph, then copies it.
                var g = info[idx]
                g.glyph = glyph
                Self.classify(&g, gdef)
                let kept = info[idx].glyph
                info[idx] = g
                info[idx].glyph = kept
                out.append(g)
            }
        }
        return true
    }

    /// hb_buffer_t::merge_clusters, in place (no output).
    mutating func mergeClusters(_ start: Int, _ end: Int) {
        guard end - start >= 2, successful else { return }
        var start = start, end = end
        var cluster = info[start].cluster
        for i in (start + 1)..<end { cluster = min(cluster, info[i].cluster) }
        if cluster != info[end - 1].cluster {
            while end < len && info[end - 1].cluster == info[end].cluster { end += 1 }
        }
        if cluster != info[start].cluster {
            while idx < start && info[start - 1].cluster == info[start].cluster { start -= 1 }
        }
        var j = outLen
        if idx == start && info[start].cluster != cluster {
            while j > 0 && out[j - 1].cluster == info[start].cluster {
                out[j - 1].cluster = cluster
                j -= 1
            }
        }
        opsLeft -= (end - start) + (outLen - j)
        if opsLeft < 0 { successful = false }
        for i in start..<end { info[i].cluster = cluster }
    }

    /// hb_buffer_t::merge_out_clusters.
    mutating func mergeOutClusters(_ start: Int, _ end: Int) {
        guard end - start >= 2, successful else { return }
        var start = start, end = end
        var cluster = out[start].cluster
        for i in (start + 1)..<end { cluster = min(cluster, out[i].cluster) }
        if cluster != out[start].cluster {
            while start > 0 && out[start - 1].cluster == out[start].cluster { start -= 1 }
        }
        if cluster != out[end - 1].cluster {
            while end < outLen && out[end - 1].cluster == out[end].cluster { end += 1 }
        }
        var j = idx
        if end == outLen {
            while j < len && info[j].cluster == out[end - 1].cluster {
                info[j].cluster = cluster
                j += 1
            }
        }
        opsLeft -= (end - start) + (j - idx)
        if opsLeft < 0 { successful = false }
        for i in start..<end { out[i].cluster = cluster }
    }

    mutating func reverse() { info.reverse() }
}

/// The per-subtable state of a machine's actions (driver_context_t).
protocol AATMachineContext {
    static var inPlace: Bool { get }
    func isActionable(_ e: AATStateMachine.Entry) -> Bool
    mutating func transition(_ b: inout AATBuffer, _ e: AATStateMachine.Entry)
}

extension AATStateMachine {
    /// StateTableDriver::drive (without the unsafe-to-break bookkeeping, which this shaper
    /// does not report).
    func drive<C: AATMachineContext>(_ c: inout C, _ b: inout AATBuffer) {
        if !C.inPlace { b.clearOutput() }
        var state = 0
        b.idx = 0
        while b.successful {
            let klass = b.idx < b.len ? glyphClass(b.info[b.idx].glyph) : Self.endOfText
            let e = entry(state, klass)
            c.transition(&b, e)
            state = e.newState
            if b.idx >= b.len { break }
            if e.flags & Self.dontAdvance == 0 {
                b.nextGlyph()
            } else {
                b.opsLeft -= 1
                if b.opsLeft < 0 { b.nextGlyph() }
            }
        }
        if !C.inPlace { b.sync() }
    }
}

// MARK: subtables

private struct RearrangementContext: AATMachineContext {
    static let inPlace = true
    var start = 0, end = 0

    func isActionable(_ e: AATStateMachine.Entry) -> Bool { e.flags & 0x000F != 0 }

    mutating func transition(_ b: inout AATBuffer, _ e: AATStateMachine.Entry) {
        if e.flags & 0x8000 != 0 { start = b.idx }
        if e.flags & 0x2000 != 0 { end = min(b.idx + 1, b.len) }
        if e.flags & 0x000F != 0 && start < end { perform(&b, Int(e.flags & 0x000F)) }
    }

    /// The verb's two nibbles: how many glyphs move from the start side and from the end
    /// side; 3 moves two and swaps them.
    private static let verbs: [UInt8] = [0x00, 0x10, 0x01, 0x11, 0x20, 0x30, 0x02, 0x03,
                                         0x12, 0x13, 0x21, 0x31, 0x22, 0x32, 0x23, 0x33]

    private func perform(_ b: inout AATBuffer, _ verb: Int) {
        let m = Self.verbs[verb]
        let l = min(2, Int(m >> 4)), r = min(2, Int(m & 0x0F))
        let reverseL = m >> 4 == 3, reverseR = m & 0x0F == 3
        guard end - start >= l + r, end - start <= AATBuffer.maxContextLength else { return }
        b.mergeClusters(start, min(b.idx + 1, b.len))
        b.mergeClusters(start, end)
        let left = Array(b.info[start..<(start + l)])
        let right = Array(b.info[(end - r)..<end])
        let middle = Array(b.info[(start + l)..<(end - r)])
        b.info.replaceSubrange(start..<end, with: right + middle + left)
        if reverseL { b.info.swapAt(end - 1, end - 2) }
        if reverseR { b.info.swapAt(start, start + 1) }
    }
}

private struct ContextualContext: AATMachineContext {
    static let inPlace = true
    let substitutions: Int
    let machine: AATStateMachine
    var markSet = false
    var mark = 0

    func isActionable(_ e: AATStateMachine.Entry) -> Bool { e.data0 != 0xFFFF || e.data1 != 0xFFFF }

    mutating func transition(_ b: inout AATBuffer, _ e: AATStateMachine.Entry) {
        // CoreText applies neither substitution at end of text unless a mark was set.
        if b.idx == b.len && !markSet { return }
        if isActionable(e) {
            if e.data0 != 0xFFFF, mark < b.len, let g = substitute(e.data0, b.info[mark].glyph) {
                b.replaceInPlace(mark, g)
            }
            let i = min(b.idx, b.len - 1)
            if e.data1 != 0xFFFF, i >= 0, let g = substitute(e.data1, b.info[i].glyph) {
                b.replaceInPlace(i, g)
            }
        }
        if e.flags & 0x8000 != 0 {
            markSet = true
            mark = b.idx
        }
    }

    private func substitute(_ table: UInt16, _ glyph: UInt16) -> UInt16? {
        let d = machine.data
        guard let offset = try? d.u32(substitutions + Int(table) * 4, "contextual.substitutionTable"),
              let sub = try? d.sub(substitutions + Int(offset), "contextual.lookup"),
              let lookup = try? AATLookup(sub, valueSize: .u16, numGlyphs: machine.numGlyphs) else { return nil }
        return lookup.value(Int(glyph), numGlyphs: machine.numGlyphs).map { UInt16(truncatingIfNeeded: $0) }
    }
}

private struct LigatureContext: AATMachineContext {
    static let inPlace = false
    static let stackSize = AATBuffer.maxContextLength
    let actions: Int, components: Int, ligatures: Int
    let data: FontData
    var matchPositions = [Int](repeating: 0, count: LigatureContext.stackSize)
    var matchLength = 0

    func isActionable(_ e: AATStateMachine.Entry) -> Bool { e.flags & 0x2000 != 0 }

    mutating func transition(_ b: inout AATBuffer, _ e: AATStateMachine.Entry) {
        if e.flags & 0x8000 != 0 {
            // Never mark the same position twice (DontAdvance).
            if matchLength > 0 && matchPositions[(matchLength - 1) % Self.stackSize] == b.outLen { matchLength -= 1 }
            matchPositions[matchLength % Self.stackSize] = b.outLen
            matchLength += 1
        }
        if e.flags & 0x2000 != 0 { perform(&b, e) }
    }

    private mutating func perform(_ b: inout AATBuffer, _ e: AATStateMachine.Entry) {
        let end = b.outLen
        guard matchLength > 0, b.idx < b.len else { return }
        var cursor = matchLength
        var actionIndex = Int(e.data0)
        var ligatureIndex: UInt32 = 0
        var action: UInt32 = 0
        repeat {
            if cursor == 0 {
                matchLength = 0  // stack underflow
                break
            }
            cursor -= 1
            guard b.moveTo(matchPositions[cursor % Self.stackSize]) else { return }
            guard let a = try? data.u32(actions + actionIndex * 4, "ligature.action") else { break }
            action = a
            var offset = action & 0x3FFF_FFFF
            if offset & 0x2000_0000 != 0 { offset |= 0xC000_0000 }
            let componentIndex = UInt32(b.info[b.idx].glyph) &+ offset
            guard let component = try? data.u16(components + Int(componentIndex) * 2, "ligature.component") else { break }
            ligatureIndex &+= UInt32(component)
            if action & 0xC000_0000 != 0 {
                guard let lig = try? data.u16(ligatures + Int(ligatureIndex) * 2, "ligature.glyph") else { break }
                guard b.replaceGlyph(lig) else { return }
                let ligEnd = matchPositions[(matchLength - 1) % Self.stackSize] + 1
                // Delete the other components.
                while matchLength - 1 > cursor {
                    matchLength -= 1
                    guard b.moveTo(matchPositions[matchLength % Self.stackSize]), b.replaceGlyph(0xFFFF) else { return }
                }
                guard b.moveTo(ligEnd) else { return }
                b.mergeOutClusters(matchPositions[cursor % Self.stackSize], b.outLen)
            }
            actionIndex += 1
        } while action & 0x8000_0000 == 0
        _ = b.moveTo(end)
    }
}

private struct InsertionContext: AATMachineContext {
    static let inPlace = false
    let glyphs: Int
    let data: FontData
    var mark = 0

    func isActionable(_ e: AATStateMachine.Entry) -> Bool {
        e.flags & 0x03FF != 0 && (e.data0 != 0xFFFF || e.data1 != 0xFFFF)
    }

    mutating func transition(_ b: inout AATBuffer, _ e: AATStateMachine.Entry) {
        if e.data1 != 0xFFFF || e.data0 != 0xFFFF {
            perform(&b, e)
        } else if e.flags & 0x8000 != 0 {
            mark = b.outLen
        }
    }

    private func list(_ start: UInt16, _ count: Int) -> [UInt16] {
        var out: [UInt16] = []
        for k in 0..<count {
            guard let g = try? data.u16(glyphs + (Int(start) + k) * 2, "insertion.glyph") else { return [] }
            out.append(g)
        }
        return out
    }

    private mutating func perform(_ b: inout AATBuffer, _ e: AATStateMachine.Entry) {
        let flags = e.flags
        let markLocation = b.outLen
        if e.data1 != 0xFFFF {
            let count = Int(flags & 0x001F)
            b.opsLeft -= count
            if b.opsLeft <= 0 { return }
            let inserted = list(e.data1, count)
            let before = flags & 0x0400 != 0
            let end = b.outLen
            guard b.moveTo(mark) else { return }
            if b.idx < b.len && !before { guard b.copyGlyph() else { return } }
            guard b.outputGlyphs(inserted) else { return }
            if b.idx < b.len && !before { b.skipGlyph() }
            guard b.moveTo(end + inserted.count) else { return }
        }
        if flags & 0x8000 != 0 { mark = markLocation }
        if e.data0 != 0xFFFF {
            let count = Int(flags & 0x03E0) >> 5
            b.opsLeft -= count
            if b.opsLeft <= 0 { return }
            let inserted = list(e.data0, count)
            let before = flags & 0x0800 != 0
            let end = b.outLen
            if b.idx < b.len && !before { guard b.copyGlyph() else { return } }
            guard b.outputGlyphs(inserted) else { return }
            if b.idx < b.len && !before { b.skipGlyph() }
            // With DontAdvance the inserted glyphs are processed next.
            guard b.moveTo(flags & AATStateMachine.dontAdvance != 0 ? end : end + inserted.count) else { return }
        }
    }
}

// MARK: applying

extension MorxTable {
    /// hb_aat_layout_substitute over the chains, with each chain's flags (`flags(_:)`).
    func apply(_ buffer: inout ShapingBuffer, flags chainFlags: [UInt32]) {
        var b = AATBuffer(info: buffer.items, opsLeft: buffer.opsLeft, maxLength: buffer.maxLength, gdef: buffer.font.gdef)
        let backward = buffer.direction == .rightToLeft
        let numGlyphs = buffer.font.numGlyphs
        var reversed = false
        chains: for (k, chain) in chains.enumerated() {
            let flags = k < chainFlags.count ? chainFlags[k] : chain.defaultFlags
            for st in chain.subtables {
                guard st.flags & flags != 0 else { continue }
                // Horizontal text: vertical-only subtables are skipped.
                if st.coverage & 0x20 == 0 && st.coverage & 0x80 != 0 { continue }
                let logical = st.coverage & 0x10 != 0, backwards = st.coverage & 0x40 != 0
                let reverse = logical ? backwards : backwards != backward
                if reverse != reversed {
                    b.reverse()
                    reversed.toggle()
                }
                switch st.kind {
                case .rearrangement:
                    var c = RearrangementContext()
                    st.machine?.drive(&c, &b)
                case .contextual(let substitutions):
                    guard let m = st.machine else { continue }
                    var c = ContextualContext(substitutions: substitutions, machine: m)
                    m.drive(&c, &b)
                case .ligature(let actions, let components, let ligatures):
                    guard let m = st.machine else { continue }
                    var c = LigatureContext(actions: actions, components: components, ligatures: ligatures, data: m.data)
                    m.drive(&c, &b)
                case .noncontextual(let lookup):
                    for i in b.info.indices {
                        if let g = lookup.value(Int(b.info[i].glyph), numGlyphs: numGlyphs) {
                            b.replaceInPlace(i, UInt16(truncatingIfNeeded: g))
                        }
                    }
                case .insertion(let glyphs):
                    guard let m = st.machine else { continue }
                    var c = InsertionContext(glyphs: glyphs, data: m.data)
                    m.drive(&c, &b)
                }
                if !b.successful { break chains }
            }
            if reversed {
                b.reverse()
                reversed = false
            }
        }
        buffer.items = b.info
        buffer.opsLeft = b.opsLeft
    }
}

extension ShapingBuffer {
    /// hb_aat_layout_remove_deleted_glyphs (delete_glyphs_inplace).
    mutating func removeAATDeletedGlyphs() {
        guard items.contains(where: \.aatDeleted) else { return }
        var i = 0
        while i < items.count {
            if items[i].aatDeleted { deleteGlyph(at: i) } else { i += 1 }
        }
    }
}
