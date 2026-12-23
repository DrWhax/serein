// SwiftSyntax projections of the shipping group announcement, delivery guards
// and linked expiry decision. Keep the expected laws separate in Handoffs.lean.
import SwiftSyntax
import SwiftOperators

private func tokens(_ syntax: some SyntaxProtocol) -> String {
    syntax.tokens(viewMode: .sourceAccurate).map(\.text).joined(separator: " ")
}

private func method(_ members: MemberBlockItemListSyntax, _ name: String, _ signature: String) throws -> [CodeBlockItemSyntax] {
    let matches = members.compactMap { $0.decl.as(FunctionDeclSyntax.self) }.filter { $0.name.text == name }
    guard matches.count == 1, let f = matches.first, let body = f.body,
          f.attributes.isEmpty, f.genericParameterClause == nil, f.genericWhereClause == nil,
          tokens(f.signature) == signature else { throw Unsupported("review \(name) signature") }
    return Array(body.statements)
}

// Only the listed atoms are interpreted. In particular, use no source text as
// Lean identifiers and reject unknown calls rather than assuming a pure leaf.
private func term(_ expr: ExprSyntax, _ atoms: [String:String]) throws -> String {
    if let atom = atoms[tokens(expr)] { return atom }
    if let unary = expr.as(PrefixOperatorExprSyntax.self), unary.operator.text == "!" {
        return "(!\(try term(unary.expression,atoms)))"
    }
    if let group = expr.as(TupleExprSyntax.self), group.elements.count == 1,
       let only = group.elements.first, only.label == nil, only.trailingComma == nil {
        return try term(only.expression,atoms)
    }
    if let infix = expr.as(InfixOperatorExprSyntax.self),
       let op = infix.operator.as(BinaryOperatorExprSyntax.self)?.operator.text {
        let l = try term(infix.leftOperand,atoms), r = try term(infix.rightOperand,atoms)
        if ["&&","||","==","!=","*","-"].contains(op) { return "(\(l) \(op) \(r))" }
        if ["<","<=",">",">="].contains(op) { return "(decide (\(l) \(op) \(r)))" }
    }
    throw Unsupported("unrecognized handoff expression \(tokens(expr))")
}

private func condition(_ list: ConditionElementListSyntax, _ atoms: [String:String]) throws -> String {
    guard !list.isEmpty else { throw Unsupported("empty guard") }
    return try list.map {
        guard let e = $0.condition.as(ExprSyntax.self) else { throw Unsupported("condition binding") }
        return try term(e,atoms)
    }.joined(separator: " && ")
}

private func groups(_ source: SourceFileSyntax) throws -> String {
    let blocks = source.statements.compactMap { $0.item.as(ExtensionDeclSyntax.self) }
        .filter { $0.extendedType.trimmedDescription == "GroupsService" }
    guard blocks.count == 1, let members = blocks.first?.memberBlock.members else { throw Unsupported("GroupsService") }
    let constants = members.compactMap { $0.decl.as(VariableDeclSyntax.self) }.filter {
        $0.bindings.first?.pattern.trimmedDescription == "maxEmbeddedGroupChangeBytes"
    }
    guard constants.count == 1, let constant = constants.first, constant.bindings.count == 1,
          tokens(constant.modifiers) == "static", constant.bindingSpecifier.text == "let",
          let literal = constant.bindings.first?.initializer?.value.as(IntegerLiteralExprSyntax.self),
          let limit = UInt64(literal.literal.text) else { throw Unsupported("group embedding limit") }
    let body = try method(members,"sendUpdate",
        "( _ keys : GroupKeys , revision : Int , groupChange : Data ? , before : GroupV2State ? , after : GroupV2State , timestamp : UInt64 , syncOnly : Bool = false , deleteData : GroupDeleteData ? = nil ) async throws")
    let lines = body.map(tokens)
    guard let start = lines.firstIndex(where: { $0.hasPrefix("var recipients = ") }),
          let end = lines.firstIndex(where: { $0.hasPrefix("let sharing = ") }), start < end,
          lines.filter({ $0.contains("recipients") }).count == end-start+2,
          lines.contains("if let groupChange , groupChange . count <= Self . maxEmbeddedGroupChangeBytes { context . groupChange = groupChange }"),
          lines.contains("if sharing , Self . areAllInGroup ( recipients , after ) , let pk = account . profileKey { data . profileKey = pk }"),
          lines.filter({ $0.contains(". profileKey") }).count == 1 else { throw Unsupported("announcement shape") }
    // Reject changes in ordering or routing, including sending before persistence.
    let own = try method(members,"applyOwnChange",
        "( _ response : Signalservice_GroupChangeResponse , keys : GroupKeys , before : GroupV2State , stored : GroupStore . Stored , syncOnly : Bool = false , deleteData : GroupDeleteData ? = nil ) async throws -> [ String ]")
    let stages = own.map(tokens)
    guard stages.count == 9,
          stages[5].hasPrefix("let ids = try await integrate ( "),
          stages[6] == "let after = try await database . pool . read { try GroupStore . load ( $0 , conversationId : stored . conversationId ) ? . state } ?? before",
          stages[7] == "try await sendUpdate ( keys , revision : after . revision , groupChange : try signed . serializedData ( ) , before : before , after : after , timestamp : timestamp , syncOnly : syncOnly , deleteData : deleteData )",
          stages[8] == "return ids",
          lines.contains("context . revision = UInt32 ( revision )"),
          lines.contains("data . groupV2 = context"),
          Array(lines.suffix(11)) == [
            "var content = Signalservice_Content ( )", "content . dataMessage = data",
            "if ! syncOnly { _ = try await groupSender . send ( OutgoingPayload ( content : content , timestamp : timestamp , contentHint : . resendable ) , keys : keys , recipients : Array ( recipients ) ) }",
            "var sent = Signalservice_SyncMessage . Sent ( )", "sent . timestamp = timestamp", "sent . message = data",
            "var sync = Messenger . syncMessage ( )", "sync . sent = sent",
            "var syncContent = Signalservice_Content ( )", "syncContent . syncMessage = sync",
            "_ = try ? await groupSender . sender . send ( OutgoingPayload ( content : syncContent , timestamp : timestamp ) , to : ourAci )"
          ] else { throw Unsupported("group persistence or announcement routing") }
    let initSet = #"var recipients = Set ( after . membersV2 . map ( \ . aci ) + ( before ? . membersV2 . map ( \ . aci ) ?? [ ] ) )"#
    guard lines[start] == initSet else { throw Unsupported("initial audience \(lines[start])") }
    var recipient = "(current || previous)"
    for line in lines[(start+1)..<end] {
        switch line {
        case #"recipients . formUnion ( after . pendingMembersV2 . map ( \ . serviceId ) . filter { ! $0 . hasPrefix ( " PNI: " ) } )"#:
            recipient = "(\(recipient) || (invited && !pni))"
        case #"recipients . formUnion ( ( before ? . pendingAdminApprovalV2 ?? [ ] ) . map ( \ . aci ) )"#:
            recipient = "(\(recipient) || requesting)"
        case "recipients . remove ( ourAci )":
            recipient = "(\(recipient) && !owner)"
        default: throw Unsupported("audience operation \(line)")
        }
    }
    let subset = try method(members,"areAllInGroup","( _ recipients : Set < String > , _ state : GroupV2State ) -> Bool")
    guard subset.map(tokens) == [#"recipients . isSubset ( of : state . membersV2 . map ( \ . aci ) + state . pendingMembersV2 . map ( \ . serviceId ) )"#]
    else { throw Unsupported("profile audience") }
    return """
    def groupRemote (syncOnly : Bool) := !syncOnly
    def groupRecipient (current previous invited pni requesting owner : Bool) := \(recipient)
    def groupEmbed (bytes : Nat) := decide (bytes ≤ \(limit))
    def groupProfile (sharing key : Bool) (recipients members invited : List Nat) :=
      sharing && key && recipients.all (fun p => members.contains p || invited.contains p)
    """
}

private func deliveryGuards(_ source: SourceFileSyntax) throws -> String {
    let enums = source.statements.compactMap { $0.item.as(EnumDeclSyntax.self) }.filter { $0.name.text == "DeliveryCheck" }
    guard enums.count == 1, let members = enums.first?.memberBlock.members else { throw Unsupported("DeliveryCheck") }
    let body = try method(members,"validate","( _ db : Database , account : Account , ids : [ String ] , groupId : Data , targets : [ String ] ) throws")
    guard body.count == 2, tokens(body[0]) == "try Task . checkCancellation ( )",
          let sw = body[1].item.as(ExpressionStmtSyntax.self)?.expression.as(SwitchExprSyntax.self) ?? body[1].item.as(SwitchExprSyntax.self),
          tokens(sw.subject) == "self", sw.cases.count == 3 else { throw Unsupported("delivery dispatch") }
    func extract(_ label: String, _ index: Int, _ atoms: [String:String], _ failure: String) throws -> String {
        let matches = sw.cases.compactMap { $0.as(SwitchCaseSyntax.self) }.filter { tokens($0.label) == label }
        guard matches.count == 1, let arm = matches.first, arm.statements.count == index + 2,
              let g = Array(arm.statements)[index].item.as(GuardStmtSyntax.self),
              g.body.statements.count == 1, g.body.statements.first?.trimmedDescription == failure else {
            throw Unsupported("guard for \(label)")
        }
        if index == 1 {
            guard arm.statements.first?.trimmedDescription == "let current = try plan.targets(db, owner: .init(account), chat: plan.parent.chat, groupId: groupId, checking: Set(targets))",
                  arm.statements.last?.trimmedDescription == "if let files { try plan.checkFiles(db, files) }" else {
                throw Unsupported("delivery plan inputs")
            }
        } else if arm.statements.last?.trimmedDescription != "try snapshot.validate(db, account: account)" {
            throw Unsupported("missing transcript validation")
        }
        return try condition(g.conditions,atoms)
    }
    let queued = try extract("case . queued ( let plan , let files ) :",1,
        ["ids == [ plan . parent . id ]":"same", "targets . isEmpty":"empty",
         "targets . allSatisfy ( current . contains )":"eligible", "files != nil":"files", "plan . edit != nil":"edited"],
        #"throw JobError.permanent("delivery changed")"#)
    let sync = try extract("case . transcript ( let snapshot ) :",0,
        ["targets == [ account . aci ]":"localOnly", "groupId . isEmpty":"direct",
         "ids == [ snapshot . plan . parent . id ]":"same"],
        #"throw JobError.permanent("transcript destination changed")"#)
    return """
    def queuedRoute (same empty eligible files edited : Bool) := \(queued)
    def syncRoute (localOnly direct same : Bool) := \(sync)
    """
}

private func expiration(_ source: SourceFileSyntax) throws -> String {
    let structs = source.statements.compactMap { $0.item.as(StructDeclSyntax.self) }.filter { $0.name.text == "LinkedRecipients" }
    guard structs.count == 1, let members = structs.first?.memberBlock.members else { throw Unsupported("LinkedRecipients") }
    let lines = try method(members,"expired","( start : Int64 , seconds : UInt32 , now : Int64 ) -> Bool")
    guard lines.count == 1, let expression = lines.first?.item.as(ExprSyntax.self) else { throw Unsupported("expiry expression") }
    let atoms = ["seconds":"seconds", "0":"0", "start":"start", "now":"now", "Int64 ( seconds )":"seconds", "1000":"1000"]
    return "def expired (start seconds now : Int) := \(try term(expression,atoms))"
}

// Project the comparison at the GRDB writer. "stable" stands for equality
// of the stored and live states excluding description. Description tokens
// distinguish absent from present values.
private func reconciliation(_ source: SourceFileSyntax) throws -> String {
    let types = source.statements.compactMap { $0.item.as(ActorDeclSyntax.self) }.filter { $0.name.text == "GroupsService" }
    guard types.count == 1, let members = types.first?.memberBlock.members else { throw Unsupported("GroupsService actor") }
    let body = try method(members, "integrate",
        "( _ steps : [ ( DecryptedGroupActions ? , Signalservice_Group ? ) ] , stored : GroupStore . Stored , timestamp : UInt64 , endorsements : Data ? = nil , deleteData : GroupDeleteData ? = nil , silent : Bool = false , preview : GroupV2State ? = nil ) async throws -> [ String ]")
    let writers = body.filter { tokens($0).hasPrefix("let ids = try await database . pool . write") }
    guard writers.count == 1,
          let binding = writers.first?.item.as(VariableDeclSyntax.self)?.bindings.first,
          let attempt = binding.initializer?.value.as(TryExprSyntax.self),
          let awaited = attempt.expression.as(AwaitExprSyntax.self),
          let closure = awaited.expression.as(FunctionCallExprSyntax.self)?.trailingClosure
    else { throw Unsupported("group writer") }
    let items = Array(closure.statements)
    guard items.count == 11,
          tokens(items[0]) == #"guard let live = try GroupStore . load ( db , conversationId : stored . conversationId ) , live . keys == stored . keys else { throw GroupsServiceError . badChange ( " group replaced during refresh " ) }"#,
          tokens(items[1]) == "var expected = stored . state", tokens(items[2]) == "var merged = final",
          let branch = items[3].item.as(IfExprSyntax.self) ?? items[3].item.as(ExpressionStmtSyntax.self)?.expression.as(IfExprSyntax.self),
          branch.elseBody == nil, tokens(branch.body) == "{ expected ? . description = live . state ? . description merged . description = live . state ? . description }",
          tokens(items[4]) == #"guard live . state == expected else { throw GroupsServiceError . badChange ( " group changed during refresh " ) }"#,
          tokens(items[5]) == "try GroupStore . save ( db , conversationId : stored . conversationId , state : merged , ourAci : ourAci )",
          tokens(items[8]).hasPrefix("let ids = try GroupStore . appendChangeMessages ( db , conversationId : stored . conversationId , changeMessages , timestamp : timestamp )")
    else { throw Unsupported("group reconciliation shape") }
    let keep = try condition(branch.conditions,["final . description":"accepted","stored . state ? . description":"stored"])
    return """
    def reconcile (keys stable : Bool) (stored live accepted : Nat) : Option Nat :=
      let keep := \(keep)
      if keys && stable && (keep || live == stored) then some (if keep then live else accepted) else none
    """
}

func extractHandoffs(_ inputs: [SourceFileSyntax]) throws -> String {
    let trees = try inputs.map { try OperatorTable.standardOperators.foldAll($0).cast(SourceFileSyntax.self) }
    return try ["-- Generated from Swift by Tools/extract-decisions.sh.", "namespace SereinSystem.HandoffSyntax","",
        groups(trees[0]), deliveryGuards(trees[1]), expiration(trees[2]), reconciliation(trees[3]), "", "end SereinSystem.HandoffSyntax"].joined(separator:"\n")
}
