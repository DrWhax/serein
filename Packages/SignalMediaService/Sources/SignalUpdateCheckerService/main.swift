// SignalUpdateChecker.xpc: the TUF update check and the release download (docs/updates.md),
// and nothing else. Signed with App Sandbox (outgoing network only) plus the Seatbelt rules of
// Sandbox/SignalUpdateChecker.sb (no user files, no writes, no processes); it refuses to serve
// unless they are in force. TUF metadata and the release manifest are parsed here; the app gets
// checked results and stores the trusted metadata itself, and re-checks the disk image's hash.

import Foundation
import MediaXPCInterface
import UpdateCheck
import WebFetch

ServiceSandbox.requireConfinement("SignalUpdateChecker", systemFiles: true)
let handler = UpdateCheckXPCHandler(transport: PublicDestinationTransport(URLSessionWebTransport(proxy: .direct, timeout: 300)))
XPCServer.serve(UpdateCheckerClient.serviceName, requirement: XPCPeer.required(.app, by: "SignalUpdateChecker"), handler)
