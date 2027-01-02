import Foundation

/// Explicit destinations keep a late tap from inverting a change made on the Mac.
public enum WebRTCSkydiveVoiceCommand: String, Codable, Sendable {
    case status, mute, unmute
}

public enum WebRTCSkydiveVoiceState: String, Codable, Sendable {
    case listening, muted, unavailable, unconfirmed
}

public struct WebRTCSkydiveVoiceRequest: Equatable, Codable, Sendable {
    public let id: UInt64
    public let screenRequestID: UInt64
    public let inputSessionID: UUID
    public let command: WebRTCSkydiveVoiceCommand

    init(id: UInt64, capability: WebRTCInputCapability, command: WebRTCSkydiveVoiceCommand) {
        self.id = id
        self.screenRequestID = capability.screenRequestID
        self.inputSessionID = capability.inputSessionID
        self.command = command
    }

    public func matches(_ capability: WebRTCInputCapability?) -> Bool {
        guard let capability else { return false }
        return id > 0 && capability.isValid && capability.supportsSkydiveVoice
            && inputSessionID == capability.inputSessionID
            && screenRequestID == capability.screenRequestID
    }
}

struct WebRTCSkydiveVoiceReply: Equatable, Codable, Sendable {
    let request: WebRTCSkydiveVoiceRequest
    let state: WebRTCSkydiveVoiceState
}
