// Extract a projection of a Swift record and a left-to-right array loop.
// Refuse unknown statements and calls. Only the names in the table below
// become Lean identifiers, never text copied from an arbitrary expression.
import Foundation
import SwiftSyntax
import SwiftOperators

private func body(_ tree: SourceFileSyntax, _ owner: String, _ signature: String,
                  _ modifiers: String, attributes: String = "") throws -> [CodeBlockItemSyntax] {
    let types = tree.statements.compactMap { $0.item.as(EnumDeclSyntax.self) }.filter { $0.name.text == owner }
    guard types.count == 1 else { throw Unsupported(owner) }
    let methods = types[0].memberBlock.members.compactMap { $0.decl.as(FunctionDeclSyntax.self) }.filter {
        $0.name.text == signature.prefix(while: { $0 != "(" })
    }
    guard methods.count == 1, let f = methods.first,
          f.attributes.trimmedDescription == attributes, f.modifiers.trimmedDescription == modifiers,
          f.genericParameterClause == nil, f.genericWhereClause == nil,
          f.name.text + f.signature.trimmedDescription == signature, let block = f.body else {
        throw Unsupported("review collection signature: \(signature)")
    }
    return Array(block.statements)
}

private func expression(_ e: ExprSyntax, names: [String:String]) throws -> String {
    guard let tree = try OperatorTable.standardOperators.foldAll(e).as(ExprSyntax.self) else {
        throw Unsupported("cannot fold collection expression")
    }
    func term(_ x: ExprSyntax) throws -> String {
        if let atom = names[x.trimmedDescription] { return atom }
        if let group = x.as(TupleExprSyntax.self), group.elements.count == 1,
           let item = group.elements.first, item.label == nil, item.trailingComma == nil {
            return try term(item.expression)
        }
        if let prefix = x.as(PrefixOperatorExprSyntax.self), prefix.operator.text == "!" {
            return "(!\(try term(prefix.expression)))"
        }
        if let literal = x.as(BooleanLiteralExprSyntax.self) { return literal.literal.text }
        if let infix = x.as(InfixOperatorExprSyntax.self), let op = infix.operator.as(BinaryOperatorExprSyntax.self)?.operator.text {
            let a = try term(infix.leftOperand), b = try term(infix.rightOperand)
            if ["&&","||","==","+"].contains(op) { return "(\(a) \(op) \(b))" }
            if [">",">=","<","<="].contains(op) { return "(decide (\(a) \(op) \(b)))" }
        }
        throw Unsupported("unsupported collection term \(x)")
    }
    return try term(tree)
}

private func result(_ statements: CodeBlockItemListSyntax, _ names: [String:String]) throws -> String {
    guard statements.count == 1, let e = statements.first?.item.as(ReturnStmtSyntax.self)?.expression else {
        throw Unsupported("expected one return")
    }
    return try expression(e,names:names)
}

private func profile(_ file: SourceFileSyntax) throws -> String {
    let fields = ["allowAllCalls":"Bool","allowAllMentions":"Bool","allowedMembers":"Set<String>"]
    let types = file.statements.compactMap { $0.item.as(StructDeclSyntax.self) }.filter { $0.name.text == "NotificationProfile" }
    guard types.count == 1 else { throw Unsupported("profile type") }
    var matched = Set<String>()
    for member in types[0].memberBlock.members {
        guard let decl = member.decl.as(VariableDeclSyntax.self) else { continue }
        for binding in decl.bindings {
            let key = binding.pattern.trimmedDescription
            if let type = fields[key] {
                guard binding.accessorBlock == nil, binding.typeAnnotation?.type.trimmedDescription == type,
                      matched.insert(key).inserted else { throw Unsupported(key) }
            }
        }
    }
    guard matched == Set(fields.keys) else { throw Unsupported("profile fields") }
    let items = try body(file, "NotificationProfiles",
        "shouldNotify(isCall: Bool, isMentionOrReply: Bool, conversationId: String, activeProfile: NotificationProfile?) -> Bool", "public static")
    guard items.count >= 2, let g = items[0].item.as(GuardStmtSyntax.self),
          g.conditions.count == 1, let binding = g.conditions.first?.condition.as(OptionalBindingConditionSyntax.self),
          binding.trimmedDescription == "let p = activeProfile",
          let last = items.last?.item.as(ReturnStmtSyntax.self)?.expression else { throw Unsupported("profile control flow") }
    let names = ["isCall":"call","isMentionOrReply":"mention","p.allowAllCalls":"p.calls",
                 "p.allowAllMentions":"p.mentions","p.allowedMembers.contains(conversationId)":"(p.members.contains chat)"]
    var tail = try expression(last,names:names)
    for stmt in items.dropFirst().dropLast().reversed() {
        let expr = stmt.item.as(ExprSyntax.self) ?? stmt.item.as(ExpressionStmtSyntax.self)?.expression
        guard let early = expr?.as(IfExprSyntax.self), early.elseBody == nil,
              early.conditions.count == 1, let test = early.conditions.first?.condition.as(ExprSyntax.self) else {
            throw Unsupported("profile branch")
        }
        tail = try "if \(expression(test,names:names)) then \(result(early.body.statements,names)) else \(tail)"
    }
    return try """
    structure Profile where
      calls : Bool
      mentions : Bool
      members : List Nat

    def permits (call mention : Bool) (chat : Nat) : Option Profile → Bool
      | none => \(result(g.body.statements,[:]))
      | some p => \(tail)
    """
}

private func budget(_ file: SourceFileSyntax) throws -> String {
    let items = try body(file,"ResourceAccounting","fits(_ costs: [Int64], limit: Int64 = automaticLimit) -> Bool","static")
    guard items.count == 3,
          items[0].item.as(VariableDeclSyntax.self)?.trimmedDescription == "var left = limit",
          let loop = items[1].item.as(ForStmtSyntax.self), loop.pattern.trimmedDescription == "cost",
          loop.sequence.trimmedDescription == "costs", loop.whereClause == nil, loop.caseKeyword == nil,
          loop.tryKeyword == nil, loop.awaitKeyword == nil, loop.typeAnnotation == nil,
          loop.body.statements.count == 2,
          let g = loop.body.statements.first?.item.as(GuardStmtSyntax.self),
          loop.body.statements.last?.item.trimmedDescription == "left -= cost",
          let final = items[2].item.as(ReturnStmtSyntax.self)?.expression else {
        throw Unsupported("expected guarded subtraction in array loop")
    }
    let names = ["cost":"cost","left":"left","0":"0"]
    let conditions = try g.conditions.map { condition in
        guard let e = condition.condition.as(ExprSyntax.self) else { throw Unsupported("loop guard") }
        return try expression(e,names:names)
    }
    return try """
    def fits (left : Int) : List Int → Bool
      | [] => \(expression(final,names:names))
      | cost :: rest =>
        if \(conditions.joined(separator:" && ")) then fits (left - cost) rest else \(result(g.body.statements,[:]))
    """
}

private func delivery(_ tree: SourceFileSyntax) throws -> String {
    let pointer = "Signalservice_AttachmentPointer"
    let array = "[\(pointer)]"
    func method(_ signature: String, _ names: [String:String], leaf: Bool = false) throws -> String {
        let statements = try body(tree, "DeliveryRules", signature, "static", attributes: leaf ? "@inline(never)" : "")
        return try result(CodeBlockItemListSyntax(statements), names)
    }
    let transcript = try method("transcript(update: Bool, exists: Bool) -> Bool",
        ["update":"update","exists":"present"], leaf: true)
    let visible = try method("visible(erased: Bool, deleted: Bool, expired: Bool) -> Bool",
        ["erased":"erased","deleted":"deleted","expired":"expired"], leaf: true)
    let mirror = try method("mirror(edited: Bool, latest: Bool, original: Bool) -> Bool",
        ["edited":"edited","latest":"latest","original":"original"], leaf: true)
    let accept = try method("accept(owner: Bool, occurrence: Bool, revision: Bool, peer: Bool) -> Bool",
        ["owner":"owner","occurrence":"occurrence","revision":"revision","peer":"peer"], leaf: true)
    let retry = try method("retry(planned: Bool, current: Bool, sent: Bool) -> Bool",
        ["planned":"planned","current":"current","sent":"sent"], leaf: true)
    let publish = try method("publish(same: Bool, live: Bool, cancelled: Bool) -> Bool",
        ["same":"same","live":"live","cancelled":"cancelled"], leaf: true)
    let order = try method("ordered(_ long: \(pointer)?, _ files: \(array)) -> \(array)",
        ["[long].compactMap { $0 }":"([long].filterMap id)", "files":"files"])
    let matches = try method("matches(_ stored: \(array), _ wire: \(array)) -> Bool",
        ["stored":"stored","wire":"wire"])
    return """
    def transcript (update present : Bool) := \(transcript)
    def visible (erased deleted expired : Bool) := \(visible)
    def mirror (edited latest original : Bool) := \(mirror)
    def accept (owner occurrence revision peer : Bool) := \(accept)
    def retry (planned current sent : Bool) := \(retry)
    def publish (same live cancelled : Bool) := \(publish)
    def ordered (long : Option Nat) (files : List Nat) := \(order.replacingOccurrences(of: " + ", with: " ++ "))
    def matchesWire (stored wire : List Nat) := \(matches)
    """
}

func extractCollections(_ profiles: SourceFileSyntax, _ resources: SourceFileSyntax, _ plan: SourceFileSyntax) throws -> String {
    try ["-- Generated from Swift by Tools/extract-decisions.sh.", "namespace SereinSystem.CollectionSyntax","",
         profile(profiles),"",budget(resources),"",delivery(plan),"","end SereinSystem.CollectionSyntax"].joined(separator:"\n")
}
