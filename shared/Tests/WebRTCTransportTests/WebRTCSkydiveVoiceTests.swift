import Foundation
import XCTest
@testable import WebRTCTransport

final class WebRTCSkydiveVoiceTests: XCTestCase {
    private let capability = WebRTCInputCapability(
        inputSessionID: UUID(), screenRequestID: 21, supportsSkydiveVoice: true
    )

    func testLegacyAndMalformedCapabilitiesDoNotAuthorizeVoiceControl() throws {
        let legacy = WebRTCInputCapability(
            inputSessionID: capability.inputSessionID, screenRequestID: capability.screenRequestID
        )
        let encoded = try JSONEncoder().encode(legacy)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(object["supportsSkydiveVoice"])
        XCTAssertFalse(try JSONDecoder().decode(WebRTCInputCapability.self, from: encoded).supportsSkydiveVoice)
        for malformed: Any in [NSNull(), "true", 1] {
            object["supportsSkydiveVoice"] = malformed
            XCTAssertThrowsError(try JSONDecoder().decode(
                WebRTCInputCapability.self, from: JSONSerialization.data(withJSONObject: object)
            ))
        }
        let request = WebRTCSkydiveVoiceRequest(id: 1, capability: capability, command: .unmute)
        XCTAssertTrue(request.matches(capability))
        XCTAssertFalse(request.matches(legacy))
        XCTAssertFalse(request.matches(.init(
            inputSessionID: UUID(), screenRequestID: 21, supportsSkydiveVoice: true
        )))
        XCTAssertFalse(request.matches(.init(
            inputSessionID: capability.inputSessionID, screenRequestID: 22, supportsSkydiveVoice: true
        )))
        XCTAssertFalse(WebRTCSkydiveVoiceRequest(id: 0, capability: capability, command: .mute)
            .matches(capability))
    }

    #if DEBUG
    func testRequestsAndReadbackUseBoundOrderedControlChannel() async throws {
        let viewer = try WebRTCPeer(configuration: .init(
            role: .viewer, iceServers: [], mediaTopology: .videoControlOnly
        ))
        let host = try WebRTCPeer(configuration: .init(
            role: .host, iceServers: [], mediaTopology: .videoControlOnly
        ))
        let viewerToken = WebRTCInputAuthorization()
        let hostToken = WebRTCInputAuthorization()
        let capability = self.capability
        try await viewer.installViewerInputSessionForTesting(capability: capability, authorization: viewerToken)
        try await host.installHostInputSessionForTesting(capability: capability, authorization: hostToken)
        await viewer.beginRemoteInputControlDataCaptureForTesting()
        await host.beginRemoteInputControlDataCaptureForTesting()

        let changes: [(WebRTCSkydiveVoiceCommand, WebRTCSkydiveVoiceState)] = [
            (.status, .listening), (.mute, .muted), (.unmute, .listening)
        ]
        for (index, change) in changes.enumerated() {
            let (command, state) = change
            let task = Task {
                try await viewer.requestSkydiveVoice(
                    command, capability: capability, authorization: viewerToken
                )
            }
            let data = try await capturedPacket(from: viewer, at: index)
            let request = WebRTCSkydiveVoiceRequest(
                id: UInt64(index + 1), capability: capability, command: command
            )
            XCTAssertEqual(try JSONDecoder().decode(ControlChannelMessage.self, from: data),
                           .skydiveVoiceRequest(request))
            await host.receiveControlChannelDataForTesting(data)
            try await host.sendSkydiveVoiceReply(for: request, state: state, authorization: hostToken)
            let reply = try await capturedPacket(from: host, at: index)
            let unrelated = WebRTCSkydiveVoiceRequest(id: request.id + 1, capability: capability, command: command)
            await viewer.receiveControlChannelDataForTesting(try JSONEncoder().encode(
                ControlChannelMessage.skydiveVoiceReply(.init(request: unrelated, state: .unavailable))
            ))
            await viewer.receiveControlChannelDataForTesting(reply)
            let confirmed = try await task.value
            XCTAssertEqual(confirmed, state)

            await host.receiveControlChannelDataForTesting(data)
            do {
                try await host.sendSkydiveVoiceReply(for: request, state: state, authorization: hostToken)
                XCTFail("A duplicate must not produce another host action.")
            } catch WebRTCTransportError.inputUnavailable {}
        }
        await host.close()
        await viewer.close()
        var actions: [WebRTCSkydiveVoiceCommand] = []
        for await event in host.events {
            if case .skydiveVoiceRequestReceived(let request, let authorization) = event {
                XCTAssertTrue(authorization === hostToken)
                actions.append(request.command)
            }
        }
        XCTAssertEqual(actions, [.status, .mute, .unmute])
    }

    func testNewShowRetiresPendingReplyAndRejectsOldAuthorization() async throws {
        let viewer = try WebRTCPeer(configuration: .init(
            role: .viewer, iceServers: [], mediaTopology: .videoControlOnly
        ))
        let capability = self.capability
        let old = WebRTCInputAuthorization()
        try await viewer.installViewerInputSessionForTesting(capability: capability, authorization: old)
        await viewer.beginRemoteInputControlDataCaptureForTesting()
        let outstanding = Task {
            try await viewer.requestSkydiveVoice(.mute, capability: capability, authorization: old)
        }
        _ = try await capturedPacket(from: viewer, at: 0)
        let next = WebRTCInputCapability(inputSessionID: UUID(), screenRequestID: 22, supportsSkydiveVoice: true)
        let fresh = WebRTCInputAuthorization()
        try await viewer.installViewerInputSessionForTesting(capability: next, authorization: fresh)
        let result = try await outstanding.value
        XCTAssertEqual(result, .unconfirmed)
        XCTAssertFalse(old.isValid)
        fresh.revoke()
        for token in [old, fresh] {
            do {
                _ = try await viewer.requestSkydiveVoice(.unmute, capability: next, authorization: token)
                XCTFail("A revoked or superseded viewer cannot resume listening.")
            } catch WebRTCTransportError.inputUnavailable {}
        }
        let snapshot = await viewer.remoteInputReceiveDebugSnapshotForTesting()
        XCTAssertEqual(snapshot.capturedControlData.count, 1)
        await viewer.close()
    }

    func testHideRevokesPendingHostWorkAndBlocksReplay() async throws {
        let host = try WebRTCPeer(configuration: .init(
            role: .host, iceServers: [], mediaTopology: .videoControlOnly
        ))
        let token = WebRTCInputAuthorization()
        try await host.installHostInputSessionForTesting(capability: capability, authorization: token)
        await host.beginRemoteInputControlDataCaptureForTesting()
        let request = WebRTCSkydiveVoiceRequest(id: 1, capability: capability, command: .unmute)
        let data = try JSONEncoder().encode(ControlChannelMessage.skydiveVoiceRequest(request))
        await host.receiveControlChannelDataForTesting(data)
        await host.receiveControlChannelDataForTesting(try JSONEncoder().encode(
            ControlChannelMessage.command(.init(id: 22, command: .hideScreen))
        ))
        XCTAssertFalse(token.isValid)
        await host.receiveControlChannelDataForTesting(data)
        do {
            try await host.sendSkydiveVoiceReply(for: request, state: .listening, authorization: token)
            XCTFail("Hide must retire outstanding replies.")
        } catch WebRTCTransportError.inputUnavailable {}
        let snapshot = await host.remoteInputReceiveDebugSnapshotForTesting()
        XCTAssertTrue(snapshot.capturedControlData.isEmpty)
        await host.close()
        var events = 0
        for await event in host.events {
            if case .skydiveVoiceRequestReceived(_, let authorization) = event {
                events += 1
                XCTAssertFalse(authorization.isValid)
            }
        }
        XCTAssertEqual(events, 1)
    }

    func testMissingReplyDoesNotRetryOrReportSuccess() async throws {
        let viewer = try WebRTCPeer(configuration: .init(
            role: .viewer, iceServers: [], mediaTopology: .videoControlOnly
        ))
        let token = WebRTCInputAuthorization()
        try await viewer.installViewerInputSessionForTesting(capability: capability, authorization: token)
        await viewer.beginRemoteInputControlDataCaptureForTesting()
        let state = try await viewer.requestSkydiveVoice(
            .unmute, capability: capability, authorization: token
        )
        XCTAssertEqual(state, .unconfirmed)
        let snapshot = await viewer.remoteInputReceiveDebugSnapshotForTesting()
        XCTAssertEqual(snapshot.capturedControlData.count, 1)
        XCTAssertTrue(token.isValid)
        await viewer.close()
    }

    private func capturedPacket(from peer: WebRTCPeer, at index: Int) async throws -> Data {
        for _ in 0..<100 {
            let packets = await peer.remoteInputReceiveDebugSnapshotForTesting().capturedControlData
            if packets.indices.contains(index) { return packets[index] }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw WebRTCTransportError.inputUnavailable
    }
    #endif
}
