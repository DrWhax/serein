// Use Xcode's parser to inventory the actual call sites, their enclosing functions
// and immediate input bindings. Comparison is independent of the whole-file pins.
import Foundation
import SwiftParser
import SwiftSyntax

func text(_ node: some SyntaxProtocol) -> String {
    node.tokens(viewMode: .sourceAccurate).map(\.text).joined(separator: " ")
}

final class Bindings: SyntaxVisitor {
    var functions = [String]()
    var calls = [String]()
    var path = ""
    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        functions.append(node.name.text)
        return .visitChildren
    }
    override func visitPost(_ node: FunctionDeclSyntax) { functions.removeLast() }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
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
    guard raw.contains("VerifiedPolicy") || raw.contains("Transitions") || raw.contains("Self.mayPost") || raw.contains("PolicyAdapter")
            || raw.contains("acceptsLinkedSync") else { continue }
    let syntax = Parser.parse(source: raw)
    if syntax.hasError { fatalError("Swift parse error in \(file)") }
    visitor.path = file
    visitor.walk(syntax)
}
print(visitor.calls.sorted().joined(separator: "\n\n"))
