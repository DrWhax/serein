// The create-auth credential for a new call link (POST /v1/call-link/create-auth), as received
// by GroupCredentials.createCallLinkPresentation.
//
// Stricter than Signal-Desktop: since libsignal 0.110 the receive step refuses an issuance day
// more than one UTC day from today. The chat server picks that day and the calling server sees
// it, so without the check it could tag the credential. Desktop 8.39.3 and 8.40.0-beta.4 are
// still on libsignal 0.109.3, which accepts any day-aligned timestamp.

import Foundation
import LibSignalClient
import Testing
@testable import SignalCore

@Suite struct CallLinkCreateCredentialTests {
    static let day: TimeInterval = 86_400
    let server = GenericServerSecretParams.generate()
    let userId = Aci(fromUUID: UUID(uuidString: "00000000-0000-4000-8000-000000000001")!)
    let roomId = Data(repeating: 0x42, count: 32)
    // Noon UTC, so "today" is unambiguous.
    let now = Date(timeIntervalSince1970: 20_000 * Self.day + Self.day / 2)

    private func receive(issuedOnDay offset: Int) throws -> CreateCallLinkCredential {
        let context = CreateCallLinkCredentialRequestContext.forRoomId(roomId)
        let issuedAt = Date(timeIntervalSince1970: (20_000 + TimeInterval(offset)) * Self.day)
        let response = context.getRequest().issueCredential(userId: userId, timestamp: issuedAt, params: server)
        return try GroupCredentials.receiveCreateCallLinkCredential(context, response: response.serialize(), userId: userId,
                                                                    params: server.getPublicParams(), now: now)
    }

    @Test(arguments: [-1, 0, 1])
    func acceptsIssuanceWithinOneDay(offset: Int) throws {
        let credential = try receive(issuedOnDay: offset)
        let params = CallLinkSecretParams.deriveFromRootKey(Data(repeating: 1, count: 16))
        _ = credential.present(roomId: roomId, userId: userId, serverParams: server.getPublicParams(), callLinkParams: params)
    }

    @Test(arguments: [-365, -2, 2, 30])
    func refusesIssuanceFurtherAway(offset: Int) {
        #expect(throws: (any Error).self) { try receive(issuedOnDay: offset) }
    }
}
