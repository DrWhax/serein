// Closed translation of selected handwritten adapters. Positional variables
// are bound only after checking each parameter name, type and call label.
import Foundation
import SwiftOperators
import SwiftSyntax

private struct Adapter {
    let name: String
    let signature: String
    let callee: String
    let labels: [String]

    var params: [[String]] {
        signature.split(separator: " ").map { $0.split(separator: ":").map(String.init) }
    }

    func translate(_ raw: ExprSyntax) throws -> String {
        let tree = try OperatorTable.standardOperators.foldAll(raw)
        guard let e = tree.as(ExprSyntax.self) else { throw Unsupported("expected expression") }
        return try term(e)
    }

    private func term(_ e: ExprSyntax) throws -> String {
        if let ref = e.as(DeclReferenceExprSyntax.self),
           let i = params.firstIndex(where: { $0[0] == ref.trimmedDescription }) {
            return "x\(i)"
        }
        if let b = e.as(BooleanLiteralExprSyntax.self) { return b.literal.text }
        if let m = e.as(MemberAccessExprSyntax.self), m.base == nil,
           ["off","count","name","message"].contains(m.declName.trimmedDescription) {
            return "Privacy." + m.declName.trimmedDescription
        }
        if let t = e.as(TupleExprSyntax.self), t.elements.count == 1,
           let v = t.elements.first, v.label == nil, v.trailingComma == nil {
            return try term(v.expression)
        }
        if let p = e.as(PrefixOperatorExprSyntax.self), p.operator.text == "!" {
            return try "(!\(term(p.expression)))"
        }
        if let i = e.as(InfixOperatorExprSyntax.self), let op = i.operator.as(BinaryOperatorExprSyntax.self) {
            let l = try term(i.leftOperand), r = try term(i.rightOperand)
            switch op.operator.text {
            case "??": return "(Option.getD \(l) \(r))"
            case "==":
                if let arg = params.first(where: { $0[0] == i.leftOperand.trimmedDescription }), arg[1] == "Bool?" {
                    return "(\(l) == some \(r))"
                }
                return "(\(l) == \(r))"
            case "&&", "||": return "(\(l) \(op.operator.text) \(r))"
            case ">", "<", ">=", "<=": return "(decide (\(l) \(op.operator.text) \(r)))"
            default: break
            }
        }
        throw Unsupported("unsupported adapter expression: \(e.trimmedDescription)")
    }

    func render(_ f: FunctionDeclSyntax) throws -> String {
        let args = f.signature.parameterClause.parameters
        guard f.modifiers.map({ $0.name.text }) == ["static"], f.signature.effectSpecifiers == nil,
              f.genericParameterClause == nil, f.genericWhereClause == nil,
              f.attributes.trimmedDescription == (callee.isEmpty ? "" : "@inline(never)"),
              f.signature.returnClause?.type.trimmedDescription == "Bool",
              args.map({ [$0.firstName.text, $0.type.trimmedDescription] }) == params,
              args.allSatisfy({ $0.secondName == nil && $0.defaultValue == nil && $0.ellipsis == nil &&
                                  $0.attributes.isEmpty && $0.modifiers.isEmpty }),
              let statements = f.body?.statements else { throw Unsupported("changed signature: \(name)") }
        let body: String
        if callee.isEmpty {
            guard statements.count == 2, let early = statements.first?.item.as(GuardStmtSyntax.self),
                  early.conditions.count == 1, let test = early.conditions.first?.condition.as(ExprSyntax.self),
                  early.body.statements.count == 1,
                  let reject = early.body.statements.first?.item.as(ReturnStmtSyntax.self)?.expression,
                  let success = statements.last?.item.as(ReturnStmtSyntax.self)?.expression
            else { throw Unsupported("expected guard and return in \(name)") }
            body = try "(if \(translate(test)) then \(translate(success)) else \(translate(reject)))"
        } else {
            guard statements.count == 1, let call = statements.first?.item.as(FunctionCallExprSyntax.self),
                  call.calledExpression.trimmedDescription == callee, call.trailingClosure == nil,
                  call.additionalTrailingClosures.isEmpty, call.arguments.map({ $0.label?.text ?? "" }) == labels
            else { throw Unsupported("unexpected adapter call: \(name)") }
            let terms = try call.arguments.map { try translate($0.expression) }
            body = (name == "profile" ? "Disclosure.profile" : "Extracted." + name) + " " + terms.joined(separator: " ")
        }
        let types = ["Bool":"Bool", "Bool?":"Option Bool", "UInt8":"UInt8", "NotificationSetting":"Privacy"]
        let binders = try params.enumerated().map { i, p in
            guard let type = types[p[1]] else { throw Unsupported(p[1]) }
            return "(x\(i) : \(type))"
        }
        return "def \(name) \(binders.joined(separator: " ")) : Bool :=\n  \(body)\n"
    }
}

func extractAdapters(_ policies: SourceFileSyntax, _ notifications: SourceFileSyntax) throws -> String {
    let table: [(String, SourceFileSyntax, [Adapter])] = [
        ("PolicyAdapter", policies, [
            Adapter(name: "deletion", signature: "terminated:Bool? admin:Bool isAdmin:Bool? author:Bool",
                    callee: "Transitions.deletion", labels: ["terminated","admin","isAdmin","author"]),
            Adapter(name: "reaction", signature: "deleted:Bool single:Bool? local:Bool same:Bool member:Bool blocked:Bool",
                    callee: "Transitions.reaction", labels: ["deleted","single","local","same","member","blocked"]),
            Adapter(name: "receipt", signature: "skipped:Bool current:UInt8 incoming:UInt8",
                    callee: "Transitions.receipt", labels: ["skipped","later"]),
            Adapter(name: "profile", signature: "owner:Bool key:Bool sharing:Bool? blocked:Bool hidden:Bool",
                    callee: "VerifiedPolicy.profile", labels: ["owner","key","sharing","blocked","hidden"])
        ]),
        ("NotificationContent", notifications, [
            Adapter(name: "showsBody", signature: "setting:NotificationSetting expiring:Bool hideExpiring:Bool",
                    callee: "", labels: [])
        ])
    ]
    var lines = ["-- Generated from handwritten Swift by Tools/extract-decisions.sh.",
                 "import System.Extracted", "import System.Disclosure", "",
                 "namespace SereinSystem.Adapters", "",
                 "inductive Privacy where | off | count | name | message deriving DecidableEq", ""]
    for (owner,file,specs) in table {
        let enums = file.statements.compactMap { $0.item.as(EnumDeclSyntax.self) }.filter { $0.name.text == owner }
        guard enums.count == 1 else { throw Unsupported("missing or ambiguous \(owner)") }
        let funcs = enums[0].memberBlock.members.compactMap { $0.decl.as(FunctionDeclSyntax.self) }
        for spec in specs {
            let candidates = funcs.filter { $0.name.text == spec.name }
            guard candidates.count == 1 else { throw Unsupported("missing or ambiguous \(spec.name)") }
            lines.append(try spec.render(candidates[0]))
        }
    }
    return (lines + ["end SereinSystem.Adapters"]).joined(separator: "\n")
}
