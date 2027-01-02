import XCTest
import WebRTCTransport
@testable import CaptureServer

final class MacSkydiveVoiceControlTests: XCTestCase {
    private typealias Control = MacSkydiveVoiceControl.Control
    private typealias Operation = MacSkydiveVoiceControl.Operation

    func testOnlyKnownVoiceControlsAreEligible() {
        XCTAssertNil(Control(help: "", value: "Listening"))
        XCTAssertNil(Control(help: "Stop Voice", value: "Listening"))
        XCTAssertNil(Control(help: "Expand voice input", value: "Starting"))
        XCTAssertEqual(Control(help: "Expand voice input", value: "Listening"), .expand(.listening))
        XCTAssertEqual(Control(help: "Expand voice input", value: "Microphone muted"), .expand(.muted))
        XCTAssertEqual(Control(help: "Mute microphone", value: nil), .mute)
        XCTAssertEqual(Control(help: "Unmute microphone", value: nil), .unmute)
    }

    func testStatusAndAlreadySatisfiedCommandsNeverPressAnything() {
        var status = Operation(command: .status)
        var mute = Operation(command: .mute)
        var unmute = Operation(command: .unmute)
        XCTAssertEqual(status.next(nil), .finish(.unavailable))
        XCTAssertEqual(status.next(.expand(.listening)), .finish(.listening))
        XCTAssertEqual(status.next(.unmute), .finish(.muted))
        XCTAssertEqual(mute.next(.expand(.muted)), .finish(.muted))
        XCTAssertEqual(unmute.next(.mute), .finish(.listening))
        XCTAssertEqual(unmute.next(nil), .finish(.unavailable))
    }

    func testStoppedVoiceOnlyStartsOnAnExplicitUnmuteAndRequiresReadback() {
        var status = Operation(command: .status)
        var mute = Operation(command: .mute)
        var unmute = Operation(command: .unmute)
        XCTAssertEqual(status.next(.startVoice), .finish(.muted))
        XCTAssertEqual(mute.next(.startVoice), .finish(.muted))
        XCTAssertEqual(unmute.next(.startVoice), .press)
        XCTAssertEqual(unmute.next(.startVoice), .wait)
        XCTAssertEqual(unmute.next(nil), .wait)
        XCTAssertEqual(unmute.next(.unmute), .wait)
        XCTAssertEqual(unmute.next(.expand(.listening)), .finish(.listening))
    }

    func testLocalStopWhileExpandingNeverRestartsVoice() {
        var unmute = Operation(command: .unmute)
        XCTAssertEqual(unmute.next(.expand(.muted)), .press)
        XCTAssertEqual(unmute.next(.startVoice), .finish(.muted))
    }

    func testCollapsedLauncherExpandsOnceAndMuteRequiresReadback() {
        var mute = Operation(command: .mute)
        XCTAssertEqual(mute.next(.expand(.listening)), .press)
        XCTAssertEqual(mute.next(.expand(.listening)), .wait)
        XCTAssertEqual(mute.next(nil), .wait)
        XCTAssertEqual(mute.next(.mute), .press)
        XCTAssertEqual(mute.next(.mute), .wait)
        XCTAssertEqual(mute.next(.expand(.listening)), .wait)
        XCTAssertEqual(mute.next(.unmute), .finish(.muted))
    }

    func testUnmuteNeverRepeatsAndRespectsLocalChanges() {
        var unmute = Operation(command: .unmute)
        XCTAssertEqual(unmute.next(.unmute), .press)
        XCTAssertEqual(unmute.next(.unmute), .wait)
        XCTAssertEqual(unmute.next(.expand(.listening)), .finish(.listening))
        var changedLocally = Operation(command: .unmute)
        XCTAssertEqual(changedLocally.next(.expand(.muted)), .press)
        XCTAssertEqual(changedLocally.next(.mute), .finish(.listening))
    }
}
