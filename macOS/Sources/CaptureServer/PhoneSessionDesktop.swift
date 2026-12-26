import CoreGraphics
import CaptureCore
import Foundation
import VirtualDisplayCore

/// The desktop belongs to the primary media session. The optional test viewer may capture the
/// current desktop, but must drain its native capture before either topology change.
final class PhoneSessionDesktop: @unchecked Sendable {
    typealias ResumeScreen = @Sendable () async -> Void

    struct Target: Sendable {
        var displayID: UInt32?
        var requirement: ScreenVideoDisplayRequirement?
    }

    struct Ownership: Sendable {
        let target: Target
        let isAlive: @Sendable () -> Bool
        let waitUntilShareable: @Sendable () async throws -> Void
        let restore: @Sendable () -> Bool
    }

    enum Failure: Error {
        case transitionInProgress, obsoleteSession, restorationUnconfirmed
    }

    private enum Phase: Equatable {
        case idle, preparing(UUID), connected(UUID), retiring(UUID), failed
    }

    private let lock = NSLock()
    private var phase: Phase = .idle
    private var owner: Ownership?
    private struct UnconfirmedCreation: Error {
        let verifyRestoration: @Sendable () -> Bool
    }
    private var verifyFailedCreation: (@Sendable () -> Bool)?
    private weak var secondaryScreen: WorldwideScreenService?
    private let create: @Sendable () throws -> Ownership?

    init(create: @escaping @Sendable () throws -> Ownership?) {
        self.create = create
    }

    static func live(deadline: VirtualDisplayTeardownDeadline) -> PhoneSessionDesktop {
        PhoneSessionDesktop {
            // A physical monitor has its own geometry. Only replace Apple's headless desktop.
            guard let configuration = try PhoneSessionDesktopProbe.configuration() else {
                return nil
            }
            guard let executable = Bundle.main.executableURL else {
                throw ScreenVideoDisplayModeSubprocessResolverError.executableUnavailable
            }
            let display = PhoneSessionDisplayOwnerProcess(
                executableURL: executable, arguments: PhoneSessionDisplayOwnerProcess.arguments(for: configuration)
            )
            let restore: @Sendable () -> Bool = {
                guard display.stop() else { return false }
                return RestoredDesktopSubprocessVerifier.live()?.verify(.init(afterRetiring: configuration)) == true
            }
            let displayID: UInt32
            do {
                let watchdog = deadline.makeInitializationWatchdog()
                defer { watchdog.cancel() }
                displayID = try display.start(configuration: configuration)
            } catch {
                guard restore() else { throw UnconfirmedCreation(verifyRestoration: restore) }
                throw error
            }
            let requirement = ScreenVideoDisplayRequirement(
                vendorID: configuration.vendorID, productID: configuration.productID,
                serialNumber: configuration.serialNumber, requiresSoleMainDisplay: true
            )
            return Ownership(
                target: Target(displayID: displayID, requirement: requirement),
                isAlive: { display.isAlive },
                waitUntilShareable: {
                    try await VirtualDisplayShareabilityGate.waitForSessionDisplay(
                        displayID: displayID, requirement: requirement, displayIsAlive: { display.isAlive }
                    )
                },
                restore: restore
            )
        }
    }

    /// The monitor must distinguish an intentional removal from unexpected owner invalidation.
    var isValid: Bool {
        lock.withLock {
            switch phase {
            case .failed: return false
            case .connected: return owner?.isAlive() ?? true
            default: return true
            }
        }
    }

    func acquire(for session: UUID) async throws {
        let secondary = try lock.withLock {
            guard phase == .idle else { throw Failure.transitionInProgress }
            phase = .preparing(session)
            return secondaryScreen
        }
        var resume: ResumeScreen?
        do {
            resume = try await secondary?.stopScreenForDesktopTransition()
            try Task.checkCancellation()
            let display = try create()
            lock.withLock { owner = display }
            try await display?.waitUntilShareable()
            try Task.checkCancellation()
            lock.withLock { phase = .connected(session) }
            if let resume { Task { await resume() } }
        } catch {
            let display = lock.withLock { owner }
            let restored = display?.restore() ?? true
            let verifyCreation = (error as? UnconfirmedCreation)?.verifyRestoration
            lock.withLock {
                if restored { owner = nil }
                verifyFailedCreation = verifyCreation
                phase = restored && verifyCreation == nil ? .idle : .failed
            }
            if restored, verifyCreation == nil, let resume { Task { await resume() } }
            throw error
        }
    }

    func ownsLivePrimaryDisplay(_ displayID: UInt32, for session: UUID) -> Bool {
        lock.withLock {
            guard phase == .connected(session), let owner,
                  owner.target.displayID == displayID,
                  owner.target.requirement?.requiresSoleMainDisplay == true else { return false }
            return owner.isAlive()
        }
    }

    func waitForCaptureTarget(for session: UUID) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while lock.withLock({ phase != .connected(session) }) {
            guard isValid, clock.now < deadline else { throw Failure.transitionInProgress }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    /// Capture and transition admission share one lock. A registered secondary that entered
    /// before a transition drains on its own actor; a later Show must retry after the change.
    func captureTarget(primary: UUID?, secondary: WorldwideScreenService?) throws -> Target {
        try lock.withLock {
            if let primary {
                guard phase == .connected(primary) else { throw Failure.obsoleteSession }
            } else {
                switch phase {
                case .idle, .connected: secondaryScreen = secondary
                default: throw Failure.transitionInProgress
                }
            }
            return owner?.target ?? Target()
        }
    }

    func release(for session: UUID) async -> Bool {
        let transition: (Ownership?, WorldwideScreenService?)? = lock.withLock {
            guard phase == .connected(session) else { return nil }
            phase = .retiring(session)
            return (owner, secondaryScreen)
        }
        guard let (display, secondary) = transition else { return isValid }
        do {
            let resume = display == nil ? nil : try await secondary?.stopScreenForDesktopTransition()
            guard display?.restore() != false else { throw Failure.restorationUnconfirmed }
            lock.withLock {
                owner = nil
                phase = .idle
            }
            if let resume { Task { await resume() } }
            return true
        } catch {
            lock.withLock { phase = .failed }
            return false
        }
    }

    /// Called only after the enclosing capture lifetime confirms every source has drained.
    func finishShutdown() -> Bool {
        let display = lock.withLock { () -> Ownership? in
            if owner != nil { phase = .retiring(UUID()) }
            return owner
        }
        guard let display else {
            let verify = lock.withLock { verifyFailedCreation }
            return verify?() ?? true
        }
        guard display.restore() else {
            lock.withLock { phase = .failed }
            return false
        }
        lock.withLock {
            owner = nil
            phase = .idle
        }
        return true
    }
}

/// Query topology through a fresh WindowServer connection on every primary reconnect.
enum PhoneSessionDesktopProbe {
    static let flag = "--_beluga-session-desktop-probe-v1"

    static func inspect() -> String? {
        var online = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(online.count), &online, &count) == .success,
              count > 0, count < online.count else { return nil }
        let ids = online.prefix(Int(count))
        let main = CGMainDisplayID()
        guard ids.contains(main), CGDisplayIsActive(main) != 0,
              !ids.contains(where: { CGDisplayVendorNumber($0) == 0x6F73 &&
                  [0x1717, 0x1718].contains(CGDisplayModelNumber($0)) }) else { return nil }
        let vendor = CGDisplayVendorNumber(main)
        let product = CGDisplayModelNumber(main)
        // A known Apple headless main must be the sole display before it may be replaced.
        if vendor == 0x756E6B6E && product == 0x76697274 {
            guard count == 1, let mode = CGDisplayCopyDisplayMode(main) else { return nil }
            return "headless \(vendor) \(product) \(mode.width) \(mode.height) \(mode.pixelWidth) \(mode.pixelHeight)"
        }
        // A distinct active desktop already exists. Never take it over.
        guard vendor != 0, product != 0 else { return nil }
        return "existing"
    }

    static func configuration() throws -> VirtualDisplayConfiguration? {
        guard let resolver = ScreenVideoDisplayModeSubprocessResolver.live(),
              let output = resolver.runner(resolver.executableURL, [flag], ScreenVideoDisplayModeSubprocessResolver.timeout)
        else { throw HeadlessDesktopReplacementError.displayEnumerationFailed }
        return try configuration(from: output)
    }

    static func configuration(from output: String) throws -> VirtualDisplayConfiguration? {
        let fields = output.split(whereSeparator: \.isWhitespace)
        if fields == ["existing"] { return nil }
        guard fields.count == 7, fields[0] == "headless",
              let vendor = UInt32(fields[1]), let product = UInt32(fields[2]),
              let width = Int(fields[3]), let height = Int(fields[4]),
              let pixelsWide = Int(fields[5]), let pixelsHigh = Int(fields[6]),
              let configuration = try HeadlessDesktopReplacement.makeConfiguration(
                  vendorID: vendor, productID: product, logicalWidth: width, logicalHeight: height,
                  pixelWidth: pixelsWide, pixelHeight: pixelsHigh, forPhoneSession: true
              ) else { throw HeadlessDesktopReplacementError.displayEnumerationFailed }
        return configuration
    }
}
