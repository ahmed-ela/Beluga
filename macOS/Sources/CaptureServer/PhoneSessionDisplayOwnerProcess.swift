import Darwin
import Foundation
import VirtualDisplayCore

/// WindowServer can cache the mode catalog of a retired display in its creating process.
/// Keep one fresh process alive for exactly one registration, including app-scoped mode selection.
final class PhoneSessionDisplayOwnerProcess: @unchecked Sendable {
    static let flag = "--_beluga-session-display-owner-v1"
    private static let ready = "beluga-session-display-v1"
    private let process = Process()
    private let lifetime = Pipe()
    private let output = Pipe()
    private let exited = DispatchGroup()
    private let stopLock = NSLock()

    enum Failure: LocalizedError {
        case registration, unexpectedDesktop

        var errorDescription: String? {
            switch self {
            case .registration: "The session display owner did not confirm portrait registration."
            case .unexpectedDesktop: "The original desktop changed before portrait registration."
            }
        }
    }

    init(executableURL: URL, arguments: [String]) {
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = lifetime
        process.standardOutput = output
        // Native registration diagnostics go to the host log, separate from the ready record.
        process.standardError = FileHandle.standardError
    }

    static func arguments(for configuration: VirtualDisplayConfiguration) -> [String] {
        let mode = RestoredDesktopExpectation(afterRetiring: configuration)
        return [flag, String(mode.logicalWidth), String(mode.logicalHeight),
                String(mode.pixelWidth), String(mode.pixelHeight)]
    }

    var isAlive: Bool { process.isRunning }

    /// The child writes one atomic, bounded record. Closing the parent's writer retires it.
    func start(configuration: VirtualDisplayConfiguration, timeout: TimeInterval = 32) throws -> UInt32 {
        exited.enter()
        process.terminationHandler = { [exited] _ in exited.leave() }
        do {
            try process.run()
        } catch {
            exited.leave()
            throw error
        }
        let reader = output.fileHandleForReading
        defer { try? reader.close() }
        var record = [UInt8]()
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while record.count < 128 {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let result = poll(&descriptor, 1, Int32(ceil(remaining * 1000)))
            if result < 0 && errno == EINTR { continue }
            guard result > 0 else { break }
            var buffer = [UInt8](repeating: 0, count: 128 - record.count)
            let capacity = buffer.count
            let count = Darwin.read(reader.fileDescriptor, &buffer, capacity)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            record.append(contentsOf: buffer.prefix(count))
            if record.contains(10) { break }
        }
        let fields = String(decoding: record, as: UTF8.self).split(separator: " ")
        guard record.last == 10, fields.count == 5, fields[0] == Self.ready,
              let id = UInt32(fields[1]), id != 0,
              UInt32(fields[2]) == configuration.vendorID,
              UInt32(fields[3]) == configuration.productID,
              UInt32(fields[4].dropLast()) == configuration.serialNumber, isAlive else {
            throw Failure.registration
        }
        return id
    }

    /// Wait for the actual child to exit before a fresh process proves restored topology.
    func stop() -> Bool {
        stopLock.withLock {
            try? lifetime.fileHandleForWriting.close()
            if exited.wait(timeout: .now() + 2) == .success { return true }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            return exited.wait(timeout: .now() + 2) == .success
        }
    }

    /// Private subprocess entry. Recheck the parent's landscape snapshot before touching CG.
    static func run(_ arguments: [String]) -> Int32 {
        let parent = getppid()
        var metadata = stat()
        guard arguments.count == 6, parent > 1, isSameExecutable(parent),
              fstat(STDIN_FILENO, &metadata) == 0, (metadata.st_mode & S_IFMT) == S_IFIFO
        else { return 64 }

        // The native initializer can block. Losing the lifetime pipe during initialization
        // must also release any partially registered WindowServer resources.
        let initialization = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .global())
        let lock = NSLock()
        var initializing = true
        initialization.setEventHandler {
            lock.withLock { if initializing { _exit(75) } }
        }
        initialization.resume()
        do {
            // Inspect the baseline in a separate probe so this creator first opens its own
            // CoreGraphics connection while registering the new virtual display.
            guard let configuration = try PhoneSessionDesktopProbe.configuration(),
                  Array(arguments.dropFirst()) == Self.arguments(for: configuration)
            else { throw Failure.unexpectedDesktop }
            let owner = try VirtualDisplayOwner(configuration: configuration)
            lock.withLock { initializing = false }
            initialization.cancel()
            guard owner.isAlive, getppid() == parent else { throw Failure.registration }
            let record = "\(ready) \(owner.displayID) \(configuration.vendorID) \(configuration.productID) \(configuration.serialNumber)\n"
            try FileHandle.standardOutput.write(contentsOf: Data(record.utf8))

            // Retaining the owner here keeps app-scoped mode selection alive. EOF and native
            // invalidation both drop the handle before the parent verifies the original desktop.
            return withExtendedLifetime(owner) {
                while owner.isAlive && getppid() == parent {
                    var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                    let result = poll(&descriptor, 1, 250)
                    if result < 0 && errno == EINTR { continue }
                    if result == 0 { continue }
                    var byte: UInt8 = 0
                    return result > 0 && Darwin.read(STDIN_FILENO, &byte, 1) == 0 ? 0 : 75
                }
                return 75
            }
        } catch {
            initialization.cancel()
            fputs("error: session display owner: \(error.localizedDescription)\n", stderr)
            return 75
        }
    }

    private static func isSameExecutable(_ parent: pid_t) -> Bool {
        // Compare the actual running executable paths, including disposable signed trial copies.
        func executable(_ pid: pid_t) -> String? {
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            let capacity = UInt32(path.count)
            guard proc_pidpath(pid, &path, capacity) > 0 else { return nil }
            return path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        }
        guard let own = executable(getpid()), let other = executable(parent) else { return false }
        return own == other
    }
}
