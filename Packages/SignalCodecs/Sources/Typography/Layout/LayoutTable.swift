// GSUB / GPOS: script, feature and lookup lists, and every lookup subtable compiled into
// Swift values.
//
//   header      := majorVersion:u16{1} minorVersion:u16 scriptList:Offset16 featureList:Offset16
//                  lookupList:Offset16 [featureVariations:Offset32 (1.1)]
//   ScriptList  := scriptCount:u16 (tag:FontTag script:Offset16){n}
//   Script      := defaultLangSys:Offset16 langSysCount:u16 (tag:FontTag langSys:Offset16){n}
//   LangSys     := lookupOrder:Offset16{0} requiredFeatureIndex:u16 featureIndexCount:u16 u16{n}
//   FeatureList := featureCount:u16 (tag:FontTag feature:Offset16){n}
//   Feature     := featureParams:Offset16 lookupIndexCount:u16 u16{n}
//   LookupList  := lookupCount:u16 Offset16{n}
//   Lookup      := lookupType:u16 lookupFlag:u16 subTableCount:u16 Offset16{n} [markFilteringSet:u16]

import CodecCore

struct LangSys: Sendable {
    let requiredFeature: Int?
    let features: [Int]
}

struct ScriptTable: Sendable {
    let defaultLangSys: LangSys?
    let languages: [FontTag: LangSys]

    /// hb_ot_layout_script_select_language: the first of the language's tags the script has,
    /// else its `dflt` language system, else the default one.
    func languageSystem(_ language: Language?) -> LangSys? {
        for tag in language?.openTypeTags ?? [] {
            if let l = languages[tag] { return l }
        }
        return languages[FontTag("dflt")] ?? defaultLangSys
    }
}

struct FeatureRecord: Sendable {
    let tag: FontTag
    let lookups: [Int]
}

/// One FeatureVariationRecord (GSUB/GPOS 1.1): when every condition holds, the listed
/// features' lookups are replaced.
///   FeatureVariations := majorVersion:u16 minorVersion:u16 recordCount:u32
///                        (conditionSetOffset:Offset32 featureTableSubstitutionOffset:Offset32){recordCount}
///   ConditionSet := conditionCount:u16 conditionOffsets:Offset32{conditionCount}
///   Condition format 1 := format:u16 axisIndex:u16 filterRangeMinValue:F2Dot14 filterRangeMaxValue:F2Dot14
///   FeatureTableSubstitution := majorVersion:u16 minorVersion:u16 substitutionCount:u16
///                               (featureIndex:u16 alternateFeatureOffset:Offset32){substitutionCount}
struct FeatureVariation: Sendable {
    struct Condition: Sendable {
        let axis: Int
        let min: Int32
        let max: Int32
    }

    /// nil when a condition has a format other than 1 (the record never applies).
    let conditions: [Condition]?
    let substitutions: [Int: [Int]]

    func matches(_ coords: [Int32]) -> Bool {
        guard let conditions else { return false }
        return conditions.allSatisfy { c in
            let v = c.axis < coords.count ? coords[c.axis] : 0
            return c.min <= v && v <= c.max
        }
    }
}

struct ValueRecord: Sendable, Equatable {
    var xPlacement = 0, yPlacement = 0, xAdvance = 0, yAdvance = 0
    /// VariationIndex device tables (GDEF item variation store indexes), for x placement, y
    /// placement and x advance (y advance varies only in vertical text, which is not laid out).
    var xPlacementVariation = ItemVariationStore.noVariation
    var yPlacementVariation = ItemVariationStore.noVariation
    var xAdvanceVariation = ItemVariationStore.noVariation
    static let zero = ValueRecord()
    var isZero: Bool { self == .zero }
}

struct Anchor: Sendable {
    let x: Int
    let y: Int
    /// Format 3's VariationIndex device tables.
    var xVariation = ItemVariationStore.noVariation
    var yVariation = ItemVariationStore.noVariation
}

struct LookupRecord: Sendable {
    let sequenceIndex: Int
    let lookupIndex: Int
}

/// A sequence rule of a (chained) contextual lookup. For format 1 the values are glyph ids,
/// for format 2 class values; the input excludes the first glyph (matched by coverage/class).
struct SequenceRule: Sendable {
    let backtrack: [UInt16]
    let input: [UInt16]
    let lookahead: [UInt16]
    let records: [LookupRecord]
}

struct ContextSubtable: Sendable {
    enum Kind: Sendable {
        /// Format 1: rules keyed by the first glyph's coverage index.
        case glyphs(rules: [[SequenceRule]])
        /// Format 2: rules keyed by the first glyph's input class.
        case classes(backtrack: ClassDef, input: ClassDef, lookahead: ClassDef, rules: [[SequenceRule]])
        /// Format 3: one coverage per position.
        case coverages(backtrack: [Coverage], input: [Coverage], lookahead: [Coverage], records: [LookupRecord])
    }
    let coverage: Coverage
    let kind: Kind
}

struct Ligature: Sendable {
    let components: [UInt16]  // after the first
    let glyph: UInt16
}

struct MarkRecord: Sendable {
    let markClass: Int
    let anchor: Anchor
}

enum Subtable: Sendable {
    // GSUB
    case singleDelta(Coverage, Int)
    case singleList(Coverage, [UInt16])
    case multiple(Coverage, [[UInt16]])
    case alternate(Coverage, [[UInt16]])
    case ligature(Coverage, [[Ligature]])
    case reverseChain(backtrack: [Coverage], coverage: Coverage, lookahead: [Coverage], substitutes: [UInt16])
    // GPOS
    case singlePosOne(Coverage, ValueRecord)
    case singlePosList(Coverage, [ValueRecord])
    case pairGlyphs(Coverage, [[UInt16: (ValueRecord, ValueRecord)]], secondHasValue: Bool)
    case pairClasses(Coverage, ClassDef, ClassDef, [[(ValueRecord, ValueRecord)]], class2Count: Int, secondHasValue: Bool)
    case cursive(Coverage, [(entry: Anchor?, exit: Anchor?)])
    case markToBase(marks: Coverage, bases: Coverage, markRecords: [MarkRecord], baseAnchors: [[Anchor?]])
    case markToLigature(marks: Coverage, ligatures: Coverage, markRecords: [MarkRecord], ligatureAnchors: [[[Anchor?]]])
    case markToMark(marks: Coverage, marks2: Coverage, markRecords: [MarkRecord], mark2Anchors: [[Anchor?]])
    // Both
    case context(ContextSubtable)
    case unsupported(type: Int)

    /// The coverage the first glyph must be in (nil: the subtable decides).
    var firstCoverage: Coverage? {
        switch self {
        case .singleDelta(let c, _), .singleList(let c, _), .multiple(let c, _), .alternate(let c, _), .ligature(let c, _),
             .singlePosOne(let c, _), .singlePosList(let c, _), .pairGlyphs(let c, _, _), .pairClasses(let c, _, _, _, _, _),
             .cursive(let c, _):
            return c
        case .reverseChain(_, let c, _, _): return c
        case .markToBase(let m, _, _, _), .markToLigature(let m, _, _, _), .markToMark(let m, _, _, _): return m
        case .context(let s): return s.coverage
        case .unsupported: return nil
        }
    }
}

struct Lookup: Sendable {
    struct Flag: OptionSet, Sendable {
        let rawValue: UInt16
        static let rightToLeft = Flag(rawValue: 0x1)
        static let ignoreBaseGlyphs = Flag(rawValue: 0x2)
        static let ignoreLigatures = Flag(rawValue: 0x4)
        static let ignoreMarks = Flag(rawValue: 0x8)
        static let useMarkFilteringSet = Flag(rawValue: 0x10)
        var markAttachmentType: UInt16 { rawValue >> 8 }
    }
    let type: Int
    let flag: Flag
    let markFilteringSet: Int
    let subtables: [Subtable]
    /// Every glyph a subtable can start at (all glyphs when one subtable decides itself).
    let digest: GlyphDigest
    /// Each subtable's first coverage, so a walk reads its enum payload only on a match.
    let coverages: [Coverage?]

    init(type: Int, flag: Flag, markFilteringSet: Int, subtables: [Subtable]) {
        self.type = type
        self.flag = flag
        self.markFilteringSet = markFilteringSet
        self.subtables = subtables
        coverages = subtables.map(\.firstCoverage)
        var d = GlyphDigest()
        for s in subtables {
            guard let c = s.firstCoverage else {
                d = .all
                break
            }
            d.formUnion(c.digest)
        }
        digest = d
    }
}

final class LayoutTable: Sendable {
    enum Kind: Sendable { case substitution, positioning }

    let kind: Kind
    let scripts: [FontTag: ScriptTable]
    let features: [FeatureRecord]
    let lookups: [Lookup]
    let featureVariations: [FeatureVariation]

    static let maxLookups = 8192
    static let maxFeatureVariations = 4096

    /// A table of synthesised lookups (no scripts or features).
    init(kind: Kind, lookups: [Lookup]) {
        self.kind = kind
        scripts = [:]
        features = []
        self.lookups = lookups
        featureVariations = []
    }

    /// The first feature variation record that applies at normalised `coords` (HarfBuzz's
    /// variations index), if any.
    func featureVariation(at coords: [Double]) -> Int? {
        guard !featureVariations.isEmpty else { return nil }
        let fixed = ItemVariationStore.f2dot14(coords)
        return featureVariations.firstIndex { $0.matches(fixed) }
    }

    /// A feature's lookups, as substituted by feature variation record `variation`.
    func featureLookups(_ index: Int, variation: Int?) -> [Int] {
        if let variation, let substituted = featureVariations[variation].substitutions[index] { return substituted }
        return features[index].lookups
    }

    init(_ t: FontData, kind: Kind) throws(ParseFailure) {
        self.kind = kind
        let major = try t.u16(0, "layout.majorVersion")
        guard major == 1 else { throw t.fail(0, "layout.majorVersion", .invalid("\(major)")) }

        var scripts: [FontTag: ScriptTable] = [:]
        if let list = try t.offset16(4, "layout.scriptList") {
            let n = Int(try list.u16(0, "ScriptList.scriptCount"))
            for i in 0..<n {
                let tag = try list.tag(2 + 6 * i, "ScriptRecord.tag")
                guard let s = try list.offset16(6 + 6 * i, "ScriptRecord.offset") else { continue }
                let defaultLangSys = try s.offset16(0, "Script.defaultLangSys").map { (d) throws(ParseFailure) in try Self.langSys(d) }
                var languages: [FontTag: LangSys] = [:]
                let m = Int(try s.u16(2, "Script.langSysCount"))
                for j in 0..<m {
                    let lang = try s.tag(4 + 6 * j, "LangSysRecord.tag")
                    if let d = try s.offset16(8 + 6 * j, "LangSysRecord.offset") { languages[lang] = try Self.langSys(d) }
                }
                scripts[tag] = ScriptTable(defaultLangSys: defaultLangSys, languages: languages)
            }
        }
        self.scripts = scripts

        var features: [FeatureRecord] = []
        if let list = try t.offset16(6, "layout.featureList") {
            let n = Int(try list.u16(0, "FeatureList.featureCount"))
            for i in 0..<n {
                let tag = try list.tag(2 + 6 * i, "FeatureRecord.tag")
                guard let f = try list.offset16(6 + 6 * i, "FeatureRecord.offset") else {
                    features.append(FeatureRecord(tag: tag, lookups: []))
                    continue
                }
                let count = Int(try f.u16(2, "Feature.lookupIndexCount"))
                features.append(FeatureRecord(tag: tag, lookups: try f.u16Array(4, count: count, "Feature.lookupListIndices").map(Int.init)))
            }
        }
        self.features = features

        var lookups: [Lookup] = []
        if let list = try t.offset16(8, "layout.lookupList") {
            let n = Int(try list.u16(0, "LookupList.lookupCount"))
            guard n <= Self.maxLookups else { throw list.fail(0, "LookupList.lookupCount", .limitExceeded("\(n)")) }
            for i in 0..<n {
                guard let l = try list.offset16(2 + 2 * i, "LookupList.offset") else {
                    lookups.append(Lookup(type: 0, flag: [], markFilteringSet: -1, subtables: []))
                    continue
                }
                lookups.append(try Self.lookup(l, kind: kind))
            }
        }
        self.lookups = lookups

        var variations: [FeatureVariation] = []
        if try t.u16(2, "layout.minorVersion") >= 1, let fv = try t.offset32(10, "layout.featureVariations") {
            let n = Int(try fv.u32(4, "FeatureVariations.featureVariationRecordCount"))
            guard n <= Self.maxFeatureVariations else { throw fv.fail(4, "FeatureVariations.featureVariationRecordCount", .limitExceeded("\(n)")) }
            for i in 0..<n {
                var conditions: [FeatureVariation.Condition]? = []
                if let set = try fv.offset32(8 + 8 * i, "FeatureVariationRecord.conditionSetOffset") {
                    let m = Int(try set.u16(0, "ConditionSet.conditionCount"))
                    for k in 0..<m {
                        guard let c = try set.offset32(2 + 4 * k, "ConditionSet.conditionOffset"),
                              try c.u16(0, "Condition.format") == 1 else { conditions = nil; break }
                        conditions?.append(FeatureVariation.Condition(axis: Int(try c.u16(2, "Condition.axisIndex")),
                                                                       min: Int32(try c.i16(4, "Condition.filterRangeMinValue")),
                                                                       max: Int32(try c.i16(6, "Condition.filterRangeMaxValue"))))
                    }
                }
                var substitutions: [Int: [Int]] = [:]
                if let sub = try fv.offset32(12 + 8 * i, "FeatureVariationRecord.featureTableSubstitutionOffset") {
                    let m = Int(try sub.u16(4, "FeatureTableSubstitution.substitutionCount"))
                    for k in 0..<m {
                        let index = Int(try sub.u16(6 + 6 * k, "FeatureTableSubstitutionRecord.featureIndex"))
                        guard index < features.count, substitutions[index] == nil,
                              let f = try sub.offset32(8 + 6 * k, "FeatureTableSubstitutionRecord.alternateFeatureOffset") else { continue }
                        let count = Int(try f.u16(2, "Feature.lookupIndexCount"))
                        substitutions[index] = try f.u16Array(4, count: count, "Feature.lookupListIndices").map(Int.init)
                    }
                }
                variations.append(FeatureVariation(conditions: conditions, substitutions: substitutions))
            }
        }
        featureVariations = variations
    }

    static func langSys(_ d: FontData) throws(ParseFailure) -> LangSys {
        let required = try d.u16(2, "LangSys.requiredFeatureIndex")
        let n = Int(try d.u16(4, "LangSys.featureIndexCount"))
        return LangSys(requiredFeature: required == 0xFFFF ? nil : Int(required),
                       features: try d.u16Array(6, count: n, "LangSys.featureIndices").map(Int.init))
    }

    static func lookup(_ l: FontData, kind: Kind) throws(ParseFailure) -> Lookup {
        let declared = Int(try l.u16(0, "Lookup.lookupType"))
        var type = declared
        let flag = Lookup.Flag(rawValue: try l.u16(2, "Lookup.lookupFlag"))
        let n = Int(try l.u16(4, "Lookup.subTableCount"))
        let markFilteringSet = flag.contains(.useMarkFilteringSet) ? Int(try l.u16(6 + 2 * n, "Lookup.markFilteringSet")) : -1
        var subtables: [Subtable] = []
        let extensionType = kind == .substitution ? 7 : 9
        for i in 0..<n {
            guard var s = try l.offset16(6 + 2 * i, "Lookup.subtableOffset") else { continue }
            var subtype = declared
            if declared == extensionType {
                // Extension := format:u16{1} extensionLookupType:u16 extensionOffset:Offset32
                subtype = Int(try s.u16(2, "Extension.extensionLookupType"))
                guard subtype != extensionType, let inner = try s.offset32(4, "Extension.extensionOffset") else {
                    throw s.fail(2, "Extension.extensionLookupType", .invalid("\(subtype)"))
                }
                s = inner
            }
            if i == 0 { type = subtype }
            subtables.append(kind == .substitution ? try substitution(s, type: subtype) : try positioning(s, type: subtype))
        }
        return Lookup(type: type, flag: flag, markFilteringSet: markFilteringSet, subtables: subtables)
    }

    // MARK: GSUB subtables

    static func substitution(_ s: FontData, type: Int) throws(ParseFailure) -> Subtable {
        let format = try s.u16(0, "GSUB.format")
        switch (type, format) {
        case (1, 1):
            return .singleDelta(try coverage(s, 2), Int(try s.i16(4, "SingleSubst.deltaGlyphID")))
        case (1, 2):
            let n = Int(try s.u16(4, "SingleSubst.glyphCount"))
            return .singleList(try coverage(s, 2), try s.u16Array(6, count: n, "SingleSubst.substituteGlyphIDs"))
        case (2, 1), (3, 1):
            // MultipleSubst / AlternateSubst := format coverage:Offset16 count:u16 Offset16{count} → (n:u16 u16{n})
            let n = Int(try s.u16(4, "Sequence.count"))
            var sequences: [[UInt16]] = []
            for i in 0..<n {
                guard let q = try s.offset16(6 + 2 * i, "Sequence.offset") else {
                    sequences.append([])
                    continue
                }
                sequences.append(try q.u16Array(2, count: Int(try q.u16(0, "Sequence.glyphCount")), "Sequence.glyphs"))
            }
            return type == 2 ? .multiple(try coverage(s, 2), sequences) : .alternate(try coverage(s, 2), sequences)
        case (4, 1):
            let n = Int(try s.u16(4, "LigatureSubst.ligatureSetCount"))
            var sets: [[Ligature]] = []
            for i in 0..<n {
                guard let set = try s.offset16(6 + 2 * i, "LigatureSet.offset") else {
                    sets.append([])
                    continue
                }
                let m = Int(try set.u16(0, "LigatureSet.ligatureCount"))
                var ligatures: [Ligature] = []
                for j in 0..<m {
                    guard let lig = try set.offset16(2 + 2 * j, "Ligature.offset") else { continue }
                    let glyph = try lig.u16(0, "Ligature.ligatureGlyph")
                    let count = Int(try lig.u16(2, "Ligature.componentCount"))
                    guard count >= 1 else { continue }
                    ligatures.append(Ligature(components: try lig.u16Array(4, count: count - 1, "Ligature.componentGlyphIDs"), glyph: glyph))
                }
                sets.append(ligatures)
            }
            return .ligature(try coverage(s, 2), sets)
        case (5, _), (6, _):
            return .context(try context(s, chained: type == 6, format: format))
        case (8, 1):
            let cov = try coverage(s, 2)
            var at = 4
            let back = try coverageList(s, &at, "ReverseChain.backtrack")
            let ahead = try coverageList(s, &at, "ReverseChain.lookahead")
            let n = Int(try s.u16(at, "ReverseChain.glyphCount"))
            return .reverseChain(backtrack: back, coverage: cov, lookahead: ahead, substitutes: try s.u16Array(at + 2, count: n, "ReverseChain.substitutes"))
        default:
            return .unsupported(type: type)
        }
    }

    // MARK: GPOS subtables

    static func positioning(_ s: FontData, type: Int) throws(ParseFailure) -> Subtable {
        let format = try s.u16(0, "GPOS.format")
        switch (type, format) {
        case (1, 1):
            let vf = try s.u16(4, "SinglePos.valueFormat")
            var at = 6
            return .singlePosOne(try coverage(s, 2), try valueRecord(s, &at, vf))
        case (1, 2):
            let vf = try s.u16(4, "SinglePos.valueFormat")
            let n = Int(try s.u16(6, "SinglePos.valueCount"))
            var at = 8
            var values: [ValueRecord] = []
            for _ in 0..<n { values.append(try valueRecord(s, &at, vf)) }
            return .singlePosList(try coverage(s, 2), values)
        case (2, 1):
            let vf1 = try s.u16(4, "PairPos.valueFormat1"), vf2 = try s.u16(6, "PairPos.valueFormat2")
            let n = Int(try s.u16(8, "PairPos.pairSetCount"))
            var sets: [[UInt16: (ValueRecord, ValueRecord)]] = []
            for i in 0..<n {
                guard let set = try s.offset16(10 + 2 * i, "PairSet.offset") else {
                    sets.append([:])
                    continue
                }
                let m = Int(try set.u16(0, "PairSet.pairValueCount"))
                var at = 2
                var pairs: [UInt16: (ValueRecord, ValueRecord)] = [:]
                for _ in 0..<m {
                    let second = try set.u16(at, "PairValueRecord.secondGlyph")
                    at += 2
                    let v1 = try valueRecord(set, &at, vf1), v2 = try valueRecord(set, &at, vf2)
                    if pairs[second] == nil { pairs[second] = (v1, v2) }
                }
                sets.append(pairs)
            }
            return .pairGlyphs(try coverage(s, 2), sets, secondHasValue: vf2 != 0)
        case (2, 2):
            let vf1 = try s.u16(4, "PairPos.valueFormat1"), vf2 = try s.u16(6, "PairPos.valueFormat2")
            let cd1 = try classDef(s, 8), cd2 = try classDef(s, 10)
            let class1Count = Int(try s.u16(12, "PairPos.class1Count")), class2Count = Int(try s.u16(14, "PairPos.class2Count"))
            guard class1Count * class2Count <= 1 << 20 else { throw s.fail(12, "PairPos.class1Count", .limitExceeded("\(class1Count)×\(class2Count)")) }
            var at = 16
            var values: [[(ValueRecord, ValueRecord)]] = []
            for _ in 0..<class1Count {
                var row: [(ValueRecord, ValueRecord)] = []
                row.reserveCapacity(class2Count)
                for _ in 0..<class2Count { row.append((try valueRecord(s, &at, vf1), try valueRecord(s, &at, vf2))) }
                values.append(row)
            }
            return .pairClasses(try coverage(s, 2), cd1, cd2, values, class2Count: class2Count, secondHasValue: vf2 != 0)
        case (3, 1):
            let n = Int(try s.u16(4, "CursivePos.entryExitCount"))
            var records: [(entry: Anchor?, exit: Anchor?)] = []
            for i in 0..<n {
                records.append((try anchor(s, 6 + 4 * i), try anchor(s, 8 + 4 * i)))
            }
            return .cursive(try coverage(s, 2), records)
        case (4, 1), (5, 1), (6, 1):
            let marks = try coverage(s, 2), bases = try coverage(s, 4)
            let classCount = Int(try s.u16(6, "MarkPos.markClassCount"))
            guard let markArray = try s.offset16(8, "MarkPos.markArray"), let baseArray = try s.offset16(10, "MarkPos.baseArray") else {
                throw s.fail(8, "MarkPos.markArray", .invalid("missing"))
            }
            let markCount = Int(try markArray.u16(0, "MarkArray.markCount"))
            var markRecords: [MarkRecord] = []
            for i in 0..<markCount {
                let cls = Int(try markArray.u16(2 + 4 * i, "MarkRecord.markClass"))
                guard let a = try anchor(markArray, 4 + 4 * i) else { throw markArray.fail(4 + 4 * i, "MarkRecord.markAnchor", .invalid("missing")) }
                markRecords.append(MarkRecord(markClass: cls, anchor: a))
            }
            let baseCount = Int(try baseArray.u16(0, "BaseArray.count"))
            if type == 5 {
                var ligatures: [[[Anchor?]]] = []
                for i in 0..<baseCount {
                    guard let attach = try baseArray.offset16(2 + 2 * i, "LigatureAttach.offset") else {
                        ligatures.append([])
                        continue
                    }
                    let components = Int(try attach.u16(0, "LigatureAttach.componentCount"))
                    var rows: [[Anchor?]] = []
                    for c in 0..<components {
                        var row: [Anchor?] = []
                        for k in 0..<classCount { row.append(try anchor(attach, 2 + 2 * (c * classCount + k))) }
                        rows.append(row)
                    }
                    ligatures.append(rows)
                }
                return .markToLigature(marks: marks, ligatures: bases, markRecords: markRecords, ligatureAnchors: ligatures)
            }
            var anchors: [[Anchor?]] = []
            for i in 0..<baseCount {
                var row: [Anchor?] = []
                for k in 0..<classCount { row.append(try anchor(baseArray, 2 + 2 * (i * classCount + k))) }
                anchors.append(row)
            }
            return type == 4 ? .markToBase(marks: marks, bases: bases, markRecords: markRecords, baseAnchors: anchors)
                : .markToMark(marks: marks, marks2: bases, markRecords: markRecords, mark2Anchors: anchors)
        case (7, _), (8, _):
            return .context(try context(s, chained: type == 8, format: format))
        default:
            return .unsupported(type: type)
        }
    }

    // MARK: (chained) context, shared by GSUB 5/6 and GPOS 7/8

    static func context(_ s: FontData, chained: Bool, format: UInt16) throws(ParseFailure) -> ContextSubtable {
        switch format {
        case 1, 2:
            let cov = try coverage(s, 2)
            var at = 4
            var backCD = ClassDef(), inputCD = ClassDef(), aheadCD = ClassDef()
            if format == 2 {
                if chained {
                    backCD = try classDef(s, 4)
                    inputCD = try classDef(s, 6)
                    aheadCD = try classDef(s, 8)
                    at = 10
                } else {
                    inputCD = try classDef(s, 4)
                    at = 6
                }
            }
            let n = Int(try s.u16(at, "RuleSet.count"))
            var sets: [[SequenceRule]] = []
            for i in 0..<n {
                guard let set = try s.offset16(at + 2 + 2 * i, "RuleSet.offset") else {
                    sets.append([])
                    continue
                }
                let m = Int(try set.u16(0, "Rule.count"))
                var rules: [SequenceRule] = []
                for j in 0..<m {
                    guard let r = try set.offset16(2 + 2 * j, "Rule.offset") else { continue }
                    rules.append(try sequenceRule(r, chained: chained))
                }
                sets.append(rules)
            }
            let kind: ContextSubtable.Kind = format == 1 ? .glyphs(rules: sets)
                : .classes(backtrack: backCD, input: inputCD, lookahead: aheadCD, rules: sets)
            return ContextSubtable(coverage: cov, kind: kind)
        case 3:
            var at = 2
            var back: [Coverage] = [], input: [Coverage] = [], ahead: [Coverage] = []
            var records: [LookupRecord] = []
            if chained {
                back = try coverageList(s, &at, "ChainContext3.backtrack")
                input = try coverageList(s, &at, "ChainContext3.input")
                ahead = try coverageList(s, &at, "ChainContext3.lookahead")
                records = try lookupRecords(s, &at, count: Int(try s.u16(at, "ChainContext3.seqLookupCount")), countFieldFirst: true)
            } else {
                let glyphCount = Int(try s.u16(2, "Context3.glyphCount"))
                let recordCount = Int(try s.u16(4, "Context3.seqLookupCount"))
                at = 6
                for _ in 0..<glyphCount {
                    guard let c = try s.offset16(at, "Context3.coverage") else { throw s.fail(at, "Context3.coverage", .invalid("missing")) }
                    input.append(try Coverage(c))
                    at += 2
                }
                records = try lookupRecords(s, &at, count: recordCount, countFieldFirst: false)
            }
            guard let first = input.first else { throw s.fail(2, "Context3.input", .invalid("empty input")) }
            return ContextSubtable(coverage: first, kind: .coverages(backtrack: back, input: Array(input.dropFirst()), lookahead: ahead, records: records))
        default:
            throw s.fail(0, "Context.format", .invalid("\(format)"))
        }
    }

    static func sequenceRule(_ r: FontData, chained: Bool) throws(ParseFailure) -> SequenceRule {
        if !chained {
            // Rule := glyphCount:u16 seqLookupCount:u16 inputSequence:u16{glyphCount-1} SequenceLookupRecord{n}
            let glyphCount = Int(try r.u16(0, "Rule.glyphCount"))
            let recordCount = Int(try r.u16(2, "Rule.seqLookupCount"))
            guard glyphCount >= 1 else { throw r.fail(0, "Rule.glyphCount", .invalid("0")) }
            let input = try r.u16Array(4, count: glyphCount - 1, "Rule.inputSequence")
            var at = 4 + 2 * (glyphCount - 1)
            return SequenceRule(backtrack: [], input: input, lookahead: [], records: try lookupRecords(r, &at, count: recordCount, countFieldFirst: false))
        }
        // ChainRule := backtrackGlyphCount:u16 u16{n} inputGlyphCount:u16 u16{n-1}
        //              lookaheadGlyphCount:u16 u16{n} seqLookupCount:u16 SequenceLookupRecord{n}
        var at = 0
        let nb = Int(try r.u16(at, "ChainRule.backtrackGlyphCount"))
        let back = try r.u16Array(at + 2, count: nb, "ChainRule.backtrackSequence")
        at += 2 + 2 * nb
        let ni = Int(try r.u16(at, "ChainRule.inputGlyphCount"))
        guard ni >= 1 else { throw r.fail(at, "ChainRule.inputGlyphCount", .invalid("0")) }
        let input = try r.u16Array(at + 2, count: ni - 1, "ChainRule.inputSequence")
        at += 2 + 2 * (ni - 1)
        let na = Int(try r.u16(at, "ChainRule.lookaheadGlyphCount"))
        let ahead = try r.u16Array(at + 2, count: na, "ChainRule.lookaheadSequence")
        at += 2 + 2 * na
        let records = try lookupRecords(r, &at, count: Int(try r.u16(at, "ChainRule.seqLookupCount")), countFieldFirst: true)
        return SequenceRule(backtrack: back, input: input, lookahead: ahead, records: records)
    }

    static func lookupRecords(_ d: FontData, _ at: inout Int, count: Int, countFieldFirst: Bool) throws(ParseFailure) -> [LookupRecord] {
        if countFieldFirst { at += 2 }
        var records: [LookupRecord] = []
        for _ in 0..<count {
            records.append(LookupRecord(sequenceIndex: Int(try d.u16(at, "SequenceLookupRecord.sequenceIndex")),
                                        lookupIndex: Int(try d.u16(at + 2, "SequenceLookupRecord.lookupListIndex"))))
            at += 4
        }
        return records
    }

    // MARK: helpers

    static func coverage(_ s: FontData, _ at: Int) throws(ParseFailure) -> Coverage {
        guard let c = try s.offset16(at, "coverageOffset") else { return Coverage() }
        return try Coverage(c)
    }

    static func classDef(_ s: FontData, _ at: Int) throws(ParseFailure) -> ClassDef {
        guard let c = try s.offset16(at, "classDefOffset") else { return ClassDef() }
        return try ClassDef(c)
    }

    static func coverageList(_ s: FontData, _ at: inout Int, _ rule: String) throws(ParseFailure) -> [Coverage] {
        let n = Int(try s.u16(at, rule))
        at += 2
        var list: [Coverage] = []
        for _ in 0..<n {
            list.append(try coverage(s, at))
            at += 2
        }
        return list
    }

    static func valueRecord(_ s: FontData, _ at: inout Int, _ format: UInt16) throws(ParseFailure) -> ValueRecord {
        var v = ValueRecord()
        if format & 0x1 != 0 { v.xPlacement = Int(try s.i16(at, "ValueRecord.xPlacement")); at += 2 }
        if format & 0x2 != 0 { v.yPlacement = Int(try s.i16(at, "ValueRecord.yPlacement")); at += 2 }
        if format & 0x4 != 0 { v.xAdvance = Int(try s.i16(at, "ValueRecord.xAdvance")); at += 2 }
        if format & 0x8 != 0 { v.yAdvance = Int(try s.i16(at, "ValueRecord.yAdvance")); at += 2 }
        // Device offsets (from `s`, the subtable or PairSet, as HarfBuzz): VariationIndex tables
        // are kept; hinting deltas are not applied (no ppem).
        if format & 0x10 != 0 { v.xPlacementVariation = try variationIndex(s, at); at += 2 }
        if format & 0x20 != 0 { v.yPlacementVariation = try variationIndex(s, at); at += 2 }
        if format & 0x40 != 0 { v.xAdvanceVariation = try variationIndex(s, at); at += 2 }
        if format & 0x80 != 0 { at += 2 }
        return v
    }

    /// A device offset's VariationIndex table ((outer << 16) | inner), else noVariation.
    ///   VariationIndex := deltaSetOuterIndex:u16 deltaSetInnerIndex:u16 deltaFormat:u16 (= 0x8000)
    static func variationIndex(_ s: FontData, _ at: Int) throws(ParseFailure) -> UInt32 {
        guard let d = try s.offset16(at, "deviceOffset"), try d.u16(4, "Device.deltaFormat") == 0x8000 else {
            return ItemVariationStore.noVariation
        }
        return UInt32(try d.u16(0, "VariationIndex.deltaSetOuterIndex")) << 16 | UInt32(try d.u16(2, "VariationIndex.deltaSetInnerIndex"))
    }

    /// Anchor formats 1–3 (x, y); format 2's contour point is hinting data, format 3's device
    /// tables may be VariationIndex tables.
    static func anchor(_ s: FontData, _ at: Int) throws(ParseFailure) -> Anchor? {
        guard let a = try s.offset16(at, "anchorOffset") else { return nil }
        var anchor = Anchor(x: Int(try a.i16(2, "Anchor.xCoordinate")), y: Int(try a.i16(4, "Anchor.yCoordinate")))
        if try a.u16(0, "Anchor.format") == 3 {
            anchor.xVariation = try variationIndex(a, 6)
            anchor.yVariation = try variationIndex(a, 8)
        }
        return anchor
    }
}
