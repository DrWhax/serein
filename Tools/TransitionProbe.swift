// Compiled as a separate client of the optimized generated Swift module.

func bit(_ x: Bool) -> String { x ? "1" : "0" }
func timer(_ t: (version: UInt32, seconds: UInt32?, notice: Bool)) -> [String] {
    [String(t.version), t.seconds.map(String.init) ?? "-", bit(t.notice)]
}

// Probe the actual compiler layout. Never observe padding or nil payloads.
private func checkLayout() {
    func tag<T>(_ x: T) -> UInt8 {
        precondition(MemoryLayout<T>.size == 1)
        return withUnsafeBytes(of: x) { $0[0] }
    }
    precondition([false, true, nil].map { tag($0 as Bool?) } == [0, 1, 2])
    let actions: [Transitions.IdentityAction] = [.keep, .install, .refresh]
    let requests: [Transitions.Request] = [.accept, .delete, .block, .blockAndDelete, .spam, .blockAndSpam]
    precondition(actions.map(tag) == [0, 1, 2])
    precondition(requests.map(tag) == [0, 1, 2, 3, 4, 5])
    typealias Result = (version: UInt32, seconds: UInt32?, notice: Bool)
    precondition(MemoryLayout<UInt32?>.size == 5 && MemoryLayout<UInt32?>.stride == 8)
    precondition(MemoryLayout<Result>.size == 10 && MemoryLayout<Result>.stride == 12)
    precondition(MemoryLayout<Result>.alignment == 4)
    for duration: UInt32 in [0, 0x11223344] {
        let t = Transitions.localTimer(version: 0x55667787, seconds: 1, duration: duration)
        withUnsafeBytes(of: t) { raw in
            precondition(Array(raw[0...3]) == [0x88,0x77,0x66,0x55])
            if duration != 0 { precondition(Array(raw[4...7]) == [0x44,0x33,0x22,0x11]) }
            precondition(raw[8] == (duration == 0 ? 1 : 0) && raw[9] == 1)
        }
    }
}

public func checkTransitions() {
  checkLayout()
  while let line = readLine() {
    let a = line.split(separator: " ").map(String.init)
    func b(_ n: Int) -> Bool { a[n] == "1" }
    func w(_ n: Int) -> UInt32 { UInt32(a[n])! }
    let result: [String]
    switch a[0] {
    case "remoteTimer":
        result = timer(Transitions.remoteTimer(version: w(1), seconds: UInt32(a[2]), incoming: w(4),
                                               duration: w(3), explicitUpdate: b(5)))
    case "localTimer":
        result = timer(Transitions.localTimer(version: w(1), seconds: UInt32(a[2]), duration: w(3)))
    case "identity":
        let action = Transitions.identity(first: b(1), known: b(2), supplied: b(3), same: b(4), aci: b(5))
        switch action {
        case .keep: result = ["keep"]
        case .install: result = ["install"]
        case .refresh: result = ["refresh"]
        }
    case "response":
        let x = Transitions.response(.init(rawValue: Int(a[1])!)!)
        result = [x.blocked.map(bit) ?? "-", x.sharing.map(bit) ?? "-", bit(x.remove), bit(x.report)]
    case "mayRequest": result = [bit(Transitions.mayRequest(member: b(1), pending: b(2), approval: b(3)))]
    case "promote": result = [bit(Transitions.promote(member: b(1), invited: b(2)))]
    case "profileKey": result = [bit(Transitions.profileKey(selfSource: b(1), known: b(2)))]
    case "edit": result = [bit(Transitions.edit(outgoing: b(1), deleted: b(2), sms: b(3), poll: b(4),
                                                   body: b(5), note: b(6), recent: b(7)))]
    case "deletion": result = [bit(Transitions.deletion(terminated: b(1), admin: b(2), isAdmin: b(3), author: b(4)))]
    case "reaction": result = [bit(Transitions.reaction(deleted: b(1), single: b(2), local: b(3),
                                                           same: b(4), member: b(5), blocked: b(6)))]
    case "receipt": result = [bit(Transitions.receipt(skipped: b(1), later: b(2)))]
    case "acceptsLinkedSync": result = [bit(Transitions.acceptsLinkedSync(sameDevice: b(1), sameAccount: b(2)))]
    case "reviewIdentity": result = [bit(Transitions.reviewIdentity(activeAccount: b(1), activeKey: b(2), reviewAccount: b(3), reviewKey: b(4), peerKey: b(5)))]
    case "submitIdentity": result = [bit(Transitions.submitIdentity(sameKey: b(1), needsApproval: b(2), blocked: b(3)))]
    case "senderGeneration": result = [bit(Transitions.senderGeneration(present: b(1), matchesGeneration: b(2), reset: b(3)))]
    case "storyAudience": result = [bit(Transitions.storyAudience(mine: b(1), exclusions: b(2), connection: b(3), listed: b(4), replies: b(5), canReply: b(6)))]
    case "manifestBase": result = [bit(Transitions.manifestBase(owner: b(1), version: b(2), sameKey: b(3)))]
    default: fatalError("Unexpected transition")
    }
    print(result.joined(separator: " "))
  }
}
