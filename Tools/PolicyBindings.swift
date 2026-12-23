// Use Xcode's parser to inventory the actual call sites, their enclosing functions
// and immediate input bindings. Comparison is independent of the whole-file pins.
import Foundation
import SwiftParser
import SwiftSyntax

func text(_ node: some SyntaxProtocol) -> String {
    node.tokens(viewMode: .sourceAccurate).map(\.text).joined(separator: " ")
}

final class Bindings: SyntaxVisitor {
    let handoffs = CommandLine.arguments.contains("--handoffs")
    var workers = Set<String>()
    var joins = Set<String>()
    override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
        if handoffs && path == "SignalClient.swift" && functions.isEmpty {
            for b in node.bindings {
                guard let type = b.typeAnnotation?.type else { continue }
                let value = text(type)
                if ["JobQueue","Maintenance","AttachmentDownloadManager","MessageReceiver","SessionWork"].contains(value) {
                    workers.insert(text(b.pattern))
                }
            }
        }
        return .visitChildren
    }
    var functions = [String]()
    var calls = [String]()
    var path = ""
    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        functions.append(node.name.text)
        return .visitChildren
    }
    override func visitPost(_ node: FunctionDeclSyntax) { functions.removeLast() }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if handoffs {
            let call = text(node.calledExpression)
            let member = node.calledExpression.as(MemberAccessExprSyntax.self)
            let name = member?.declName.baseName.text ?? call
            if path == "Calling/CallingService+Group.swift" && name != "sendCallLink" { return .visitChildren }
            if path == "Messaging/Messenger.swift" &&
                !["UploadGrant","UploadParent","PendingUpload","publish","uploadAttachments","queued","DeliveryPlan","targets","syncAccepted","migrateDelivery"].contains(name) {
                return .visitChildren
            }
            if path == "SignalClient.swift" && functions.last == "stopWorkers" && name == "stopAndWait",
               let receiver = member?.base.map(text), receiver.hasPrefix("session . ") {
                joins.insert(String(receiver.dropFirst("session . ".count)))
            }
            let tracked: Set<String> = [
                "DirectAttempt", "GroupAttempt", "authorization", "authorizeSubmission",
                "submit", "sendMultiRecipient", "callLinkAudience", "sendCallLink", "sealedSenderMultiRecipientEncrypt",
                "accepted", "acknowledge", "mirror", "accept", "syncAccepted", "TranscriptSnapshot", "migrateDelivery",
                "DeliveryPlan", "StoryGrant", "queued", "targets", "checkEdit", "retry", "ordered", "matches",
                "UploadGrant", "UploadParent", "PendingUpload", "publish", "uploadAttachments",
                "consume", "decryptAndDispatch", "stopAndWait",
                "stopWorkers", "JobQueue", "SessionWork", "MessageReceiver", "Task.detached"
            ]
            if call.hasPrefix("LinkedRecipients . ") || call == "LinkedRecipients" ||
                call == "DeliveryRules . transcript" || call == "DeliveryRules . visible" ||
                tracked.contains(name) || call == "Task . detached" || call == "Task" ||
                (path == "Messaging/GroupSender+CallLinks.swift" && ["scope","addresses","send"].contains(name)) ||
                call.hasSuffix("followUps . start") || call == "work . start" ||
                node.arguments.contains(where: { $0.label?.text == "authorize" }) {
                var inputs = node.arguments.map { ($0.label?.text ?? "_") + " = " + text($0.expression) }
                if name == "sendMultiRecipient", let closure = node.trailingClosure {
                    inputs.append("authorize = " + text(closure))
                }
                let heading = path + " / " + functions.joined(separator: ".") + " / " + call
                calls.append(([heading] + inputs).joined(separator: "\n    "))
            }
            return .visitChildren
        }
        guard let access = node.calledExpression.as(MemberAccessExprSyntax.self) else { return .visitChildren }
        let base = access.base.map(text) ?? ""
        let name = access.declName.baseName.text
        guard ["Transitions", "VerifiedPolicy", "PolicyAdapter"].contains(base) ||
                (base == "Self" && ["acceptsLinkedSync", "mayPost"].contains(name)) else { return .visitChildren }
        if name == "Request" { return .visitChildren }
        let args = node.arguments.map { ($0.label?.text ?? "_") + " = " + text($0.expression) }
        var lines = [path + " / " + functions.joined(separator: ".") + " / " + base + "." + name] + args
        // Follow referenced locals in this lexical scope in reverse declaration order.
        var names = Set(node.arguments.tokens(viewMode: .sourceAccurate).map(\.text))
        var cursor = node.parent
        while let parent = cursor {
            if let block = parent.as(CodeBlockSyntax.self) {
                for s in block.statements.reversed() where s.endPosition <= node.position {
                    guard let vars = s.item.as(VariableDeclSyntax.self) else { continue }
                    for binding in vars.bindings.reversed() {
                        if let id = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text,
                           names.remove(id) != nil, let rhs = binding.initializer?.value {
                            lines.append(vars.bindingSpecifier.text + " " + id + " = " + text(rhs))
                            names.formUnion(rhs.tokens(viewMode: .sourceAccurate).map(\.text))
                        }
                    }
                }
            }
            cursor = parent.parent
        }
        calls.append(lines.joined(separator: "\n    "))
        return .visitChildren
    }
}

let visitor = Bindings(viewMode: .sourceAccurate)
let root = URL(fileURLWithPath: "Packages/SignalCore/Sources/SignalCore", isDirectory: true)
let paths = FileManager.default.enumerator(atPath: root.path)!
for case let file as String in paths where file.hasSuffix(".swift") && !file.hasSuffix(".generated.swift") {
    let raw = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
    if visitor.handoffs {
        guard ["SignalClient.swift", "Messaging/MessageReceiver.swift", "Messaging/MessageSender.swift", "Messaging/Messenger.swift",
               "Messaging/Acknowledgement.swift", "Messaging/DeliveryPlan.swift", "Messaging/LinkedTranscript.swift", "Messaging/UploadGrant.swift", "Messaging/Messenger+LongText.swift",
               "Messaging/Messenger+Modifiers.swift", "Stories/Messenger+Stories.swift",
               "Messaging/GroupSender.swift", "Messaging/GroupSender+CallLinks.swift", "Calling/CallingService+Group.swift",
               "Net/SocketManager.swift", "Attachments/PendingFileDeleter.swift"].contains(file)
        else { continue }
    } else {
        guard raw.contains("VerifiedPolicy") || raw.contains("Transitions") || raw.contains("Self.mayPost") || raw.contains("PolicyAdapter")
                || raw.contains("acceptsLinkedSync") else { continue }
    }
    let syntax = Parser.parse(source: raw)
    if syntax.hasError { fatalError("Swift parse error in \(file)") }
    visitor.path = file
    visitor.walk(syntax)
}
if visitor.handoffs {
    guard !visitor.workers.isEmpty, visitor.workers == visitor.joins else {
        fatalError("Session worker/drain mismatch: \(visitor.workers.symmetricDifference(visitor.joins).sorted())")
    }
}
print(visitor.calls.sorted().joined(separator: "\n\n"))
