// swift-tools-version:6.2
//
// SignalCore: SignalSafe's protocol and data layer (Phase 2 of plan.md).
//   * LibSignalClient (vendor/libsignal, Swift bindings over the Rust FFI) for the
//     Signal Protocol, sealed sender, zkgroup and libsignal-net chat connections;
//   * GRDB on SQLCipher (vendor/GRDB.swift with Tools/vendor-patches/grdb-sqlcipher.patch);
//   * SwiftProtobuf code generated from Signal-Desktop/protos (Sources/SignalProtos);
//   * MessageParsing and SignalMessageParser.xpc: decrypted messages parsed in a keyless process.
//
// Build prerequisites: Tools/apply-vendor-patches.sh, then
//   CARGO_BUILD_TARGET=aarch64-apple-darwin vendor/libsignal/swift/build_ffi.sh --release

import Foundation
import PackageDescription

#if os(Linux)
let ffiDir = "/usr/local/lib"
#else
let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
let ffiDir = repoRoot + "/vendor/libsignal/target/aarch64-apple-darwin/release"
#endif

// Strict memory safety (SE-0458, `-strict-memory-safety`) on every target, as an error.
// Unavoidable unsafe calls (CommonCrypto, Security, C globals) are spelled `unsafe`
// and confined to Sources/SignalCore/Support/.
let memorySafety: [SwiftSetting] = [
    .strictMemorySafety(),
    .treatWarning("StrictMemorySafety", as: .error),
]
let strict: [SwiftSetting] = memorySafety + [.treatAllWarnings(as: .error)]
// The local RingRTC test peer (Calling/LocalCallLinkTestPeer.swift): debug builds and QA release
// builds only (`SEREIN_QA_CALL_PEER=1 Tools/build-app.sh` passes -DSEREIN_CALL_TEST_PEER).
let testPeer: [SwiftSetting] = [.define("SEREIN_CALL_TEST_PEER", .when(configuration: .debug))]

let package = Package(
    name: "SignalCore",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "SignalCore", targets: ["SignalCore"]),
        .library(name: "SignalProtos", targets: ["SignalProtos"]),
        .library(name: "MessageParsing", targets: ["MessageParsing"]),
        .executable(name: "SignalMessageParserService", targets: ["SignalMessageParserService"]),
        .executable(name: "SignalMessageParserChild", targets: ["SignalMessageParserChild"]),
    ],
    dependencies: [
        .package(path: "../../vendor/libsignal"),
        .package(path: "../../vendor/GRDB.swift"),
        .package(url: "https://github.com/apple/swift-protobuf.git", exact: "1.39.0"),
        .package(path: "../SignalMediaService"),
        .package(path: "../SignalCodecs"),
        .package(path: "../SignalText"),
        .package(path: "../SignalRingRTC"),
    ],
    targets: [
        .target(
            name: "SignalProtos",
            dependencies: [.product(name: "SwiftProtobuf", package: "swift-protobuf")],
            swiftSettings: [.swiftLanguageMode(.v5)] + memorySafety  // generated code
        ),
        // The keyless structured-message parser: SignalMessageParser.xpc's child processes (one
        // per source) parse decrypted content, contact-sync records, sticker manifests and
        // link-and-sync backups (which they also inflate); SignalCore reads their trees back.
        .target(
            name: "MessageParsing",
            dependencies: ["SignalProtos", .product(name: "SwiftProtobuf", package: "swift-protobuf"),
                           .product(name: "MediaXPCInterface", package: "SignalMediaService")],
            swiftSettings: strict
        ),
        // SignalMessageParser.xpc: no keys, no database, no network, no files (Sandbox/SignalMessageParser.sb).
        // It parses nothing itself: each session gets a SignalMessageParserChild process.
        .executableTarget(
            name: "SignalMessageParserService",
            dependencies: ["MessageParsing", .product(name: "MediaXPCInterface", package: "SignalMediaService")],
            swiftSettings: strict
        ),
        // One source's parser, in SignalMessageParser.xpc's bundle, under its sandbox.
        .executableTarget(
            name: "SignalMessageParserChild",
            dependencies: ["MessageParsing", .product(name: "MediaXPCInterface", package: "SignalMediaService"),
                           // gunzip for link-and-sync archives, here only (the app links no codec code).
                           .product(name: "CodecCore", package: "SignalCodecs")],
            swiftSettings: strict
        ),
        .target(name: "PolicyCore", swiftSettings: strict),
        .target(
            name: "SignalCore",
            dependencies: [
                "PolicyCore",
                "SignalProtos",
                "MessageParsing",
                .product(name: "LibSignalClient", package: "libsignal"),
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
                .product(name: "SignalText", package: "SignalText"),
                // The media service's interface only: decoders never link into SignalCore.
                .product(name: "MediaXPCInterface", package: "SignalMediaService"),
                // Calling: the calls' Swift API only. The Swift engine runs in SignalCalling.xpc;
                // Signal's own RingRTC is only the tests' other phone (RingRTCNative).
                .product(name: "SignalRingRTC", package: "SignalRingRTC"),
            ],
            swiftSettings: strict + testPeer,
            linkerSettings: [.unsafeFlags(["-L", ffiDir])]
        ),
        .testTarget(
            name: "SignalCoreTests",
            dependencies: ["SignalCore", "PolicyCore", "SignalProtos", "MessageParsing", .product(name: "LibSignalClient", package: "libsignal"),
                           .product(name: "SignalRingRTC", package: "SignalRingRTC"),
                           .product(name: "RingRTCNative", package: "SignalRingRTC"),
                           .product(name: "MediaXPCInterface", package: "SignalMediaService"),
                           .product(name: "SignalMediaDecoder", package: "SignalMediaService"),
                           .product(name: "LinkPreviewFetcher", package: "SignalMediaService"),
                           .product(name: "WebFetch", package: "SignalMediaService"),
                           .product(name: "LinkPreviewParser", package: "SignalMediaService"),
                           .product(name: "EncodePNG", package: "SignalCodecs"), .product(name: "CodecCore", package: "SignalCodecs")],
            resources: [.copy("Resources")],
            swiftSettings: memorySafety + testPeer,
            linkerSettings: [.unsafeFlags(["-L", ffiDir])]
        ),
    ]
)

#if os(macOS)
package.targets.append(.executableTarget(
    name: "KeychainLifecycle", dependencies: ["SignalCore"], path: "Tests/KeychainLifecycle",
    swiftSettings: strict,
    linkerSettings: [.unsafeFlags(["-L", ffiDir])]))
#endif

#if os(Linux)
// Map imports in these consumers only. Crypto itself builds its normal Linux implementation.
package.dependencies.append(.package(url: "https://github.com/apple/swift-crypto.git", exact: "5.1.1"))
let cryptoConsumers: Set<String> = ["SignalCore", "SignalCoreTests"]
for target in package.targets where cryptoConsumers.contains(target.name) {
    target.dependencies.append(.product(name: "Crypto", package: "swift-crypto"))
    target.swiftSettings?.append(.unsafeFlags(["-module-alias", "CryptoKit=Crypto"]))
}
#endif

#if os(Linux)
package.targets.append(.systemLibrary(name: "CLibSecret", pkgConfig: "libsecret-1", providers: [.apt(["libsecret-1-dev"])]))
package.targets.append(.target(name: "CLinuxKeyStore", dependencies: ["CLibSecret"]))
if let core = package.targets.first(where: { $0.name == "SignalCore" }) {
    core.dependencies += ["CLinuxKeyStore", .product(name: "LinuxHTTP", package: "SignalMediaService")]
    core.swiftSettings?.append(.enableExperimentalFeature("SafeInteropWrappers"))
}
package.targets.first { $0.name == "MessageParsing" }?.dependencies.append(
    .product(name: "LinuxServiceTransport", package: "SignalMediaService")
)
#endif
