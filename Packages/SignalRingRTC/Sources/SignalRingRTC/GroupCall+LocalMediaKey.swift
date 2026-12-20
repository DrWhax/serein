import CallingWire
import Foundation

extension GroupCall {
    #if SEREIN_CALL_TEST_PEER
    /// The opposite endpoint is identified by its demux. Other devices previously
    /// verified for this account can remain in the room without receiving its key.
    public func hasLocalCallLinkPeer(_ peerID: UInt32, account: Data, existingDevices: Set<UInt32>) -> Bool {
        guard kind == .callLink, localDeviceState.joinState == .joined, localDeviceState.connectionState == .connected,
              let localID = localDeviceState.demuxId, localID != peerID, !existingDevices.contains(localID), !existingDevices.contains(peerID),
              let states = remoteDeviceStates, states.allSatisfy({ $0.userId == account }) else { return false }
        let remoteIDs = Set(states.map(\.demuxId))
        return remoteIDs.count == states.count && remoteIDs.contains(peerID) && remoteIDs.subtracting(existingDevices) == [peerID]
    }

    #endif

    /// Only a complete sending key for the current client may travel on
    /// the link signaling route. No additional fields or duplicate keys.
    public func isLocalCallLinkMediaKey(_ message: Data) -> Bool {
        guard kind == .callLink, localDeviceState.joinState == .joined,
              let linkRoomId, let demux = localDeviceState.demuxId else { return false }
        return (try? Self.mediaKeySender(message, room: linkRoomId)) == demux
    }

    /// The caller supplies the Signal-authenticated sender, never a value
    /// from a calling service event. Return only a revocable membership check.
    public func corroborateLinkMember(_ sender: Data, mediaKey: Data) -> (@Sendable () throws -> Void)? {
        guard kind == .callLink, localDeviceState.joinState == .joined,
              let linkRoomId, let demux = try? Self.mediaKeySender(mediaKey, room: linkRoomId),
              demux != localDeviceState.demuxId, linkRoster[sender]?.contains(demux) == true else { return nil }
        return callLinkAuthorization(for: [sender])
    }

    nonisolated static func mediaKeySender(_ message: Data, room: Data) throws -> UInt32 {
        var envelope = try CallingProtoReader(message, limit: 256)
        guard let group = try envelope.next(), group.number == 1 else { throw CallingWireError.malformed }
        var groupRoom: Data?
        var source: UInt32?
        try envelope.message(group) { field, reader in
            switch field.number {
            case 1 where groupRoom == nil:
                groupRoom = Data(try reader.bytes(field))
            case 2 where source == nil:
                var ratchet: UInt8?, secretLength: Int?, sender: UInt32?
                try reader.message(field) { field, key in
                    switch field.number {
                    case 1 where ratchet == nil:
                        guard let value = UInt8(exactly: try key.integer(field)) else { throw CallingWireError.malformed }
                        ratchet = value
                    case 2 where secretLength == nil: secretLength = try key.bytes(field).count
                    case 3 where sender == nil: sender = try key.uint32(field)
                    default: throw CallingWireError.malformed
                    }
                }
                guard ratchet != nil, secretLength == 32, let sender, sender != 0, sender & 15 == 0 else {
                    throw CallingWireError.malformed
                }
                source = sender
            default: throw CallingWireError.malformed
            }
        }
        guard try envelope.next() == nil, groupRoom == room, let source else { throw CallingWireError.malformed }
        return source
    }
}

#if SEREIN_CALL_TEST_PEER
extension RingRTC {
    /// Feed only this pair's validated media key to the destination client.
    /// This in-memory delivery confers no incoming Signal message or ring authority.
    public func receiveLocalCallLinkMediaKey(_ message: Data, from source: GroupCall, on sender: RingRTC, to destination: GroupCall,
                                             deviceId: DeviceId, existingDevices: Set<UInt32> = []) {
        guard sender !== self, sender.groupCallByClientId[source.clientId] === source, groupCallByClientId[destination.clientId] === destination,
              let aci = selfUuid, sender.selfUuid == aci, let room = source.linkRoomId, room == destination.linkRoomId,
              !groupCallByClientId.values.contains(where: { $0 !== destination && ($0.linkRoomId == room || $0.groupId == room) }),
              source.isLocalCallLinkMediaKey(message), let sourceID = source.localDeviceState.demuxId, let destinationID = destination.localDeviceState.demuxId,
              source.hasLocalCallLinkPeer(destinationID, account: aci, existingDevices: existingDevices),
              destination.hasLocalCallLinkPeer(sourceID, account: aci, existingDevices: existingDevices) else { return }
        _ = try? run("receivedCallMessage", [
            "remoteUserId": .bytes(aci), "remoteDeviceId": .int(Int64(deviceId)), "localDeviceId": .int(Int64(deviceId)),
            "data": .bytes(message), "messageAgeSec": .int(0),
        ], generation: destination.generation)
    }
}
#endif
