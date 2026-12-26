import CaptureCore
import VirtualDisplayCore
import XCTest
@testable import CaptureServer

final class PhoneSessionDesktopTests: XCTestCase {
    func testModeProbeRetryRequiresTheSameLivePrimaryDisplay() async throws {
        let session = UUID()
        let failure = ScreenVideoDisplayModeSubprocessResolverError.probeFailed(64)
        let requirement = ScreenVideoDisplayRequirement(
            vendorID: 0x6F73, productID: 0x1718, serialNumber: 1, requiresSoleMainDisplay: true
        )
        let lifetime = DisplayLifetime()
        let desktop = PhoneSessionDesktop {
            .init(target: .init(displayID: 64, requirement: requirement),
                  isAlive: { lifetime.isAlive }, waitUntilShareable: {}, restore: { true })
        }
        func retry(
            _ error: any Error,
            replacing id: UInt32? = 64,
            profile: WorldwideScreenServiceFeatureProfile = .fullPrimary,
            budget: Int = 1
        ) -> Bool {
            WorldwideScreenService.canRetryScreenCaptureStart(
                error, remainingRetries: budget, replacing: id,
                profile: profile, desktop: desktop, session: session
            )
        }
        XCTAssertFalse(retry(failure))
        try await desktop.acquire(for: session)
        XCTAssertTrue(retry(failure))
        XCTAssertFalse(desktop.ownsLivePrimaryDisplay(64, for: UUID()))
        XCTAssertFalse(retry(failure, replacing: nil))
        XCTAssertFalse(retry(failure, replacing: 65))
        XCTAssertFalse(retry(failure, profile: .secondaryTest))
        XCTAssertFalse(retry(failure, budget: 0))
        XCTAssertFalse(retry(ScreenVideoDisplayModeSubprocessResolverError.probeFailed(65), replacing: 65))
        XCTAssertFalse(retry(ScreenVideoDisplayModeSubprocessResolverError.snapshotUnavailable(64)))
        XCTAssertFalse(retry(ScreenVideoDisplayModeSubprocessResolverError.executableUnavailable))
        XCTAssertFalse(retry(CancellationError()))
        let modeChange = ScreenVideoCaptureError.displayModeChangedDuringStart(64)
        XCTAssertTrue(retry(modeChange, replacing: nil, profile: .secondaryTest))
        XCTAssertFalse(retry(modeChange, budget: 0))
        lifetime.retire()
        XCTAssertFalse(retry(failure))
        _ = await desktop.release(for: session)
    }

    func testLandscapeAtStartupAndDisconnectAndPortraitOnBothConnections() async throws {
        let recorder = DisplayRecorder()
        let desktop = PhoneSessionDesktop(create: recorder.create)
        let first = UUID()
        let next = UUID()
        XCTAssertNil(try desktop.captureTarget(primary: nil, secondary: nil).displayID)
        XCTAssertEqual(recorder.history, [])
        try await desktop.acquire(for: first)
        XCTAssertEqual(try desktop.captureTarget(primary: first, secondary: nil).displayID, 1)
        XCTAssertFalse(desktop.ownsLivePrimaryDisplay(1, for: first))
        XCTAssertThrowsError(try desktop.captureTarget(primary: next, secondary: nil))
        XCTAssertEqual(try desktop.captureTarget(primary: nil, secondary: nil).displayID, 1)
        let firstRestored = await desktop.release(for: first)
        XCTAssertTrue(firstRestored)
        XCTAssertNil(try desktop.captureTarget(primary: nil, secondary: nil).displayID)
        try await desktop.acquire(for: next)
        let staleEnd = await desktop.release(for: first)
        XCTAssertTrue(staleEnd)
        XCTAssertEqual(try desktop.captureTarget(primary: next, secondary: nil).displayID, 2)
        let secondRestored = await desktop.release(for: next)
        XCTAssertTrue(secondRestored)
        XCTAssertEqual(recorder.history, ["portrait 1", "landscape 1", "portrait 2", "landscape 2"])
    }

    func testDisconnectDuringRegistrationRestoresAndNeverAdmitsRetiredSession() async throws {
        let registration = AsyncStream<Void>.makeStream()
        let ready = AsyncStream<Void>.makeStream()
        let recorder = DisplayRecorder()
        let desktop = PhoneSessionDesktop {
            let owner = recorder.create()
            return .init(target: owner.target, isAlive: owner.isAlive, waitUntilShareable: {
                registration.continuation.yield(())
                for await _ in ready.stream { break }
            }, restore: owner.restore)
        }
        let session = UUID()
        let acquisition = Task { try await desktop.acquire(for: session) }
        var entered = registration.stream.makeAsyncIterator()
        _ = await entered.next()
        XCTAssertThrowsError(try desktop.captureTarget(primary: session, secondary: nil))
        XCTAssertThrowsError(try desktop.captureTarget(primary: nil, secondary: nil))
        do {
            try await desktop.acquire(for: UUID())
            XCTFail("A second primary session replaced the first during registration")
        } catch {}
        acquisition.cancel()
        ready.continuation.finish()
        do {
            try await acquisition.value
            XCTFail("The retired session acquired the display")
        } catch is CancellationError {}
        XCTAssertNil(try desktop.captureTarget(primary: nil, secondary: nil).displayID)
        XCTAssertEqual(recorder.history, ["portrait 1", "landscape 1"])
    }

    func testFreshTopologyProbeRejectsMalformedOrUnidentifiedHeadlessResults() throws {
        XCTAssertNil(try PhoneSessionDesktopProbe.configuration(from: "existing"))
        XCTAssertThrowsError(try PhoneSessionDesktopProbe.configuration(from: ""))
        XCTAssertThrowsError(try PhoneSessionDesktopProbe.configuration(from: "headless 0 0 1920 1080 1920 1080"))
    }

    func testNewPhoneSessionsStartAt810AndKeepTheOtherPortraitChoices() throws {
        let configuration = try headlessConfiguration()
        let start = VirtualDisplayResolvedMode(
            logicalWidth: 810, logicalHeight: 1_440, pixelWidth: 810, pixelHeight: 1_440
        )
        XCTAssertEqual(configuration.requiredResolvedModes.first, start)
        XCTAssertEqual(configuration.requiredResolvedModes.filter { $0 == start }.count, 1)
        XCTAssertTrue(configuration.requiredResolvedModes.contains(
            .init(logicalWidth: 1_080, logicalHeight: 1_920, pixelWidth: 1_080, pixelHeight: 1_920)
        ))
        XCTAssertEqual(configuration.modes.first, .init(logicalWidth: 810, logicalHeight: 1_440))
        let choices: [VirtualDisplayMode] = [
            .init(logicalWidth: 1_080, logicalHeight: 1_920),
            .init(logicalWidth: 900, logicalHeight: 1_600),
            .init(logicalWidth: 810, logicalHeight: 1_440),
            .init(logicalWidth: 720, logicalHeight: 1_280),
            .init(logicalWidth: 540, logicalHeight: 960),
            .init(logicalWidth: 1_206, logicalHeight: 2_622),
            .init(logicalWidth: 1_080, logicalHeight: 2_340),
            .init(logicalWidth: 828, logicalHeight: 1_792),
            .init(logicalWidth: 750, logicalHeight: 1_334),
        ]
        XCTAssertEqual(Set(configuration.modes), Set(choices))
        XCTAssertEqual(configuration.modes.count, choices.count)
        XCTAssertEqual(PhoneSessionDisplayOwnerProcess.arguments(for: configuration),
                       [PhoneSessionDisplayOwnerProcess.flag, "1920", "1080", "1920", "1080"])
    }

    func testPhoneDefaultIsIndependentOfTheDesktopRestoredOnDisconnect() throws {
        for original in ["1920 1080 1920 1080", "1080 1920 1080 1920", "540 960 1080 1920",
                         "810 1440 810 1440", "900 1600 900 1600"] {
            let output = "headless " + String(0x756E6B6E) + " " + String(0x76697274) + " " + original
            let configuration = try XCTUnwrap(PhoneSessionDesktopProbe.configuration(from: output))
            XCTAssertEqual(configuration.requiredResolvedModes.first,
                           .init(logicalWidth: 810, logicalHeight: 1_440, pixelWidth: 810, pixelHeight: 1_440))
            XCTAssertEqual(PhoneSessionDisplayOwnerProcess.arguments(for: configuration)
                .dropFirst().joined(separator: " "), original)
            XCTAssertNoThrow(try configuration.validate())
        }
    }

    func testEachSessionKeepsItsOwnProcessUntilDisconnect() throws {
        let configuration = try headlessConfiguration()
        let record = "beluga-session-display-v1 $$ \(configuration.vendorID) \(configuration.productID) \(configuration.serialNumber)"
        func connect() throws -> (PhoneSessionDisplayOwnerProcess, UInt32) {
            let owner = PhoneSessionDisplayOwnerProcess(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "echo \"\(record)\"; read -r lifetime"]
            )
            return (owner, try owner.start(configuration: configuration, timeout: 2))
        }

        let (first, firstID) = try connect()
        defer { _ = first.stop() }
        XCTAssertTrue(first.isAlive)
        XCTAssertTrue(first.stop())
        XCTAssertFalse(first.isAlive)
        let (reconnected, nextID) = try connect()
        defer { _ = reconnected.stop() }
        XCTAssertNotEqual(firstID, nextID)
        XCTAssertTrue(reconnected.isAlive)
        XCTAssertTrue(reconnected.stop())
        XCTAssertFalse(reconnected.isAlive)
    }

    func testRejectsWrongDisplayIdentityAndReapsSilentOrFailedOwner() throws {
        let configuration = try headlessConfiguration()
        for script in ["echo 'beluga-session-display-v1 10 1 2 3'; read -r lifetime",
                       "read -r lifetime", "exit 75"] {
            let owner = PhoneSessionDisplayOwnerProcess(
                executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script]
            )
            defer { _ = owner.stop() }
            XCTAssertThrowsError(try owner.start(configuration: configuration, timeout: 0.3))
            XCTAssertTrue(owner.stop())
            XCTAssertFalse(owner.isAlive)
        }
    }

    private func headlessConfiguration() throws -> VirtualDisplayConfiguration {
        let output = "headless " + String(0x756E6B6E) + " " + String(0x76697274) + " 1920 1080 1920 1080"
        return try XCTUnwrap(PhoneSessionDesktopProbe.configuration(from: output))
    }

    func testPhysicalMonitorKeepsItsOwnDesktop() async throws {
        let desktop = PhoneSessionDesktop { nil }
        let session = UUID()
        try await desktop.acquire(for: session)
        XCTAssertNil(try desktop.captureTarget(primary: session, secondary: nil).displayID)
        XCTAssertFalse(desktop.ownsLivePrimaryDisplay(64, for: session))
        let restored = await desktop.release(for: session)
        XCTAssertTrue(restored)
    }

    func testFailedRegistrationRestoresOriginalDisplayAndAllowsRetry() async throws {
        let recorder = DisplayRecorder()
        recorder.failNextRegistration = true
        let desktop = PhoneSessionDesktop(create: recorder.create)
        do {
            try await desktop.acquire(for: UUID())
            XCTFail("The unavailable phone display was admitted")
        } catch {}
        XCTAssertTrue(desktop.isValid)
        XCTAssertNil(try desktop.captureTarget(primary: nil, secondary: nil).displayID)
        let second = UUID()
        try await desktop.acquire(for: second)
        let restored = await desktop.release(for: second)
        XCTAssertTrue(restored)
        XCTAssertEqual(recorder.history, ["portrait 1", "landscape 1", "portrait 2", "landscape 2"])
    }

    func testUnconfirmedRestorationPreventsAdmissionUntilTeardownProvesIt() async throws {
        let recorder = DisplayRecorder()
        recorder.failNextRestoration = true
        let desktop = PhoneSessionDesktop(create: recorder.create)
        let session = UUID()
        try await desktop.acquire(for: session)
        let restored = await desktop.release(for: session)
        XCTAssertFalse(restored)
        XCTAssertFalse(desktop.isValid)
        XCTAssertThrowsError(try desktop.captureTarget(primary: nil, secondary: nil))
        XCTAssertTrue(desktop.finishShutdown())
        XCTAssertEqual(recorder.history, ["portrait 1", "landscape 1"])
    }
}

private final class DisplayRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var created: UInt32 = 0
    private var events: [String] = []
    var failNextRegistration = false
    var failNextRestoration = false
    var history: [String] { lock.withLock { events } }

    func create() -> PhoneSessionDesktop.Ownership {
        let id = lock.withLock {
            created += 1
            events.append("portrait \(created)")
            return created
        }
        return .init(target: .init(displayID: id), isAlive: { true }, waitUntilShareable: {
            try self.lock.withLock {
                if self.failNextRegistration {
                    self.failNextRegistration = false
                    throw PhoneSessionDesktop.Failure.transitionInProgress
                }
            }
        }, restore: {
            self.lock.withLock {
                if self.failNextRestoration {
                    self.failNextRestoration = false
                    return false
                }
                self.events.append("landscape \(id)")
                return true
            }
        })
    }
}

private final class DisplayLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    var isAlive: Bool { lock.withLock { active } }
    func retire() { lock.withLock { active = false } }
}
