// Narrow inverse translation. Inputs are reviewed signatures, Swift syntax and
// integer constants. The specifications live separately in System.BoundaryChecks.
import Foundation
import SwiftOperators
import SwiftSyntax

private func method(_ members: MemberBlockItemListSyntax, _ signature: String) throws -> [CodeBlockItemSyntax] {
    let matches = members.compactMap { $0.decl.as(FunctionDeclSyntax.self) }.filter {
        $0.name.text == signature.prefix(while: { $0 != "(" })
    }
    guard matches.count == 1, let f = matches.first, f.attributes.trimmedDescription == "@inline(never)",
          f.modifiers.trimmedDescription == "static", f.genericParameterClause == nil,
          f.genericWhereClause == nil, f.name.text + f.signature.trimmedDescription == signature,
          let body = f.body else { throw Unsupported("expected exact signature: \(signature)") }
    return Array(body.statements)
}

private func returned(_ stmt: CodeBlockItemSyntax) throws -> ExprSyntax {
    guard let e = stmt.item.as(ReturnStmtSyntax.self)?.expression else { throw Unsupported("expected return") }
    return e
}

private func branch(_ stmt: CodeBlockItemSyntax) -> ExprSyntax? {
    stmt.item.as(ExprSyntax.self) ?? stmt.item.as(ExpressionStmtSyntax.self)?.expression
}

// Translate only complete switch arms with one unguarded pattern and one return.
private func switches(_ members: MemberBlockItemListSyntax, encode: Bool) throws -> String {
    let signature = encode ? "toOptionalBool(_ v: Bool?) -> Signalservice_OptionalBool"
                           : "fromOptionalBool(_ v: Signalservice_OptionalBool) -> Bool?"
    let body = try method(members, signature)
    guard body.count == 1, let sw = branch(body[0])?.as(SwitchExprSyntax.self),
          sw.subject.trimmedDescription == "v" else { throw Unsupported(signature) }
    let optional = ["true?":"some true","false?":"some false","nil":"none"]
    let proto = [".enabled":".enabled",".disabled":".disabled",".unset":".unset"]
    var lines = [encode ? "def toOptionalBool : Option Bool → Flag" : "def fromOptionalBool : Flag → Option Bool"]
    for element in sw.cases {
        guard let c = element.as(SwitchCaseSyntax.self), c.attribute == nil, c.statements.count == 1,
              let stmt = c.statements.first else { throw Unsupported("switch arm") }
        let pattern: String
        if let label = c.label.as(SwitchCaseLabelSyntax.self), label.caseItems.count == 1,
           let arm = label.caseItems.first, arm.whereClause == nil,
           let p = (encode ? optional : proto)[arm.pattern.trimmedDescription] {
            pattern = p
        } else if c.label.is(SwitchDefaultLabelSyntax.self) {
            pattern = "_"
        } else { throw Unsupported("switch pattern: \(c.label)") }
        let raw = try returned(stmt).trimmedDescription
        guard let rhs = encode ? proto[raw] : optional[raw == "nil" ? raw : raw+"?"] else {
            throw Unsupported("switch result: \(raw)")
        }
        lines.append("  | \(pattern) => \(rhs)")
    }
    return lines.joined(separator: "\n") + "\n"
}

private func ordered(_ e: ExprSyntax, names: [String:String], subtract: Bool = false) throws -> String {
    guard let folded = try OperatorTable.standardOperators.foldAll(e).as(ExprSyntax.self) else {
        throw Unsupported("operator folding")
    }
    func render(_ term: ExprSyntax) throws -> String {
        if let atom = names[term.trimmedDescription] { return atom }
        if let binary = term.as(InfixOperatorExprSyntax.self),
           let op = binary.operator.as(BinaryOperatorExprSyntax.self)?.operator.text,
           ["<","<=",">",">="].contains(op) || (subtract && op == "-") {
            return try "(\(render(binary.leftOperand)) \(op) \(render(binary.rightOperand)))"
        }
        throw Unsupported("arithmetic expression: \(term)")
    }
    return try render(folded)
}

private func fits(_ members: MemberBlockItemListSyntax) throws -> String {
    let body = try method(members,"fits(start: Int, length: Int, bodyLength: Int) -> Bool")
    guard body.count == 2, let g = body[0].item.as(GuardStmtSyntax.self),
          g.body.statements.count == 1, let early = g.body.statements.first,
          try returned(early).trimmedDescription == "false" else { throw Unsupported("range guard") }
    let names = ["start":"start","length":"len","bodyLength":"size","0":"0"]
    let tests = try g.conditions.map { condition in
        guard let test = condition.condition.as(ExprSyntax.self) else { throw Unsupported("range condition") }
        return try ordered(test, names: names)
    }
    let tail = try ordered(returned(body[1]),names:names,subtract:true)
    // The subtraction is defined on the guarded path. Emit that obligation
    // with the observed expression so a different operation requires review.
    guard tail == "(len <= (size - start))" else { throw Unsupported("unreviewed subtraction: \(tail)") }
    return """
    def rangeGuard (start len size : Int) : Prop := \(tests.joined(separator: " ∧ "))
    def fits (start len size : Int) : Bool :=
      if \(tests.joined(separator: " ∧ ")) then decide \(tail) else false

    """
}

private func mute(_ members: MemberBlockItemListSyntax) throws -> String {
    let body = try method(members,"muteToProto(_ v: Int64?) -> UInt64")
    let limits = members.compactMap { $0.decl.as(VariableDeclSyntax.self) }.filter {
        $0.bindings.first?.pattern.trimmedDescription == "maxSafeDate"
    }
    guard limits.count == 1, let limit = limits[0].bindings.first,
          limit.typeAnnotation?.type.trimmedDescription == "UInt64",
          let literal = limit.initializer?.value.as(IntegerLiteralExprSyntax.self),
          let n = Int64(literal.literal.text.replacingOccurrences(of: "_", with: "")),
          body.count == 3, let g = body[0].item.as(GuardStmtSyntax.self), g.conditions.count == 2,
          let binding = g.conditions.first?.condition.as(OptionalBindingConditionSyntax.self),
          binding.trimmedDescription == "let v",
          let positive = g.conditions.last?.condition.as(ExprSyntax.self),
          g.body.statements.count == 1, let early = g.body.statements.first,
          try returned(early).trimmedDescription == "0",
          let cutoff = branch(body[1])?.as(IfExprSyntax.self), cutoff.elseBody == nil,
          cutoff.conditions.count == 1, let compare = cutoff.conditions.first?.condition.as(ExprSyntax.self),
          cutoff.body.statements.count == 1, let high = cutoff.body.statements.first,
          try returned(high).trimmedDescription == "UInt64(Int64.max)",
          try returned(body[2]).trimmedDescription == "UInt64(v)" else { throw Unsupported("mute conversion") }
    let names = ["v":"v","0":"0","Int64(maxSafeDate)":String(n)]
    return try """
    def muteToProto : Option Int → Nat
      | none => 0
      | some v => if \(ordered(positive,names:names)) then
          if \(ordered(compare,names:names)) then 9223372036854775807 else v.toNat
        else 0

    """
}

func boundaries(_ storage: SourceFileSyntax, _ ranges: SourceFileSyntax) throws -> String {
    let s = storage.statements.compactMap { $0.item.as(EnumDeclSyntax.self) }.filter { $0.name.text == "StorageLocal" }
    let r = ranges.statements.compactMap { $0.item.as(StructDeclSyntax.self) }.filter { $0.name.text == "MessageBodyRange" }
    guard s.count == 1, r.count == 1 else { throw Unsupported("expected StorageLocal and MessageBodyRange") }
    let members = s[0].memberBlock.members
    return try ["-- Generated from Swift by Tools/extract-decisions.sh.",
                "namespace SereinSystem.BoundarySyntax", "",
                "inductive Flag where | enabled | disabled | unset | unknown (raw : Int) deriving DecidableEq", "",
                switches(members,encode:false),switches(members,encode:true),
                mute(members),fits(r[0].memberBlock.members),"end SereinSystem.BoundarySyntax"].joined(separator:"\n")
}
