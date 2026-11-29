import CaptureCore
import Foundation
import RemoteSessionCore

/// Startup outcome presented by the host process.
enum WorldwideHostStartResult: Equatable, Sendable {
    case invitation(String)
    case paired(remoteDisplayName: String?)
    /// Saved trust may exist, but no phone is selected. Never choose a fallback or pair implicitly.
    case unselected
}

/// Injectable paired-availability signaling boundary used by the coordinator.
protocol WorldwideHostAvailabilityTransport: AnyObject, Sendable {
    func connect() async throws -> PairedAvailabilitySignalingClient.EventStream
    func send(_ payload: RemoteAvailabilityPayload) async throws
    func close() async
}

extension PairedAvailabilitySignalingClient: WorldwideHostAvailabilityTransport {}

/// Exact media-owner boundary. Test implementations never construct native capture services.
/// Admission remains in the coordinator; implementations cannot mint a prepared menu target.
protocol WorldwideHostMediaService: AnyObject, Sendable {
    var completion: AsyncStream<Void> { get }
    func startPairedSession() async throws
    func stop() async
    func hasUnconfirmedNativeCaptureStop() async -> Bool
    func moveMediaToConnectedPhone() async throws -> UUID
    func iPhoneMicrophoneForwardingSnapshot() async
        -> WorldwideIPhoneMicrophoneForwardingHostSnapshot
}

extension WorldwideScreenService: WorldwideHostMediaService {}

/// Supervises durable pairing, availability signaling, and one active media session.
///
/// Actor isolation is the ownership boundary for lifecycle state, cryptographic records,
/// signaling clients, and child tasks. The rendezvous endpoint carries authenticated
/// signaling only; `WorldwideScreenService` negotiates end-to-end WebRTC media separately.
actor WorldwideHostCoordinator {
    /// Finishes when the host shuts down normally or with a fatal supervision error.
    nonisolated let completion: AsyncThrowingStream<Void, Error>

    private let endpoint: URL
    private let forceRelay: Bool
    private let phoneDesktop: PhoneSessionDesktop?
    private let screenDisplayID: UInt32?
    private let screenDisplayRequirement: ScreenVideoDisplayRequirement?
    private let systemAudioDisplayID: UInt32?
    private let maximumWidth: Int
    private let framesPerSecond: Int
    private let maximumVideoBitrate: Int
    private let remoteInputController: MacRemoteInputController
    private weak var captureLifetime: CaptureServiceLifetime?
    private let iPhoneMicrophoneForwardingPolicy:
        WorldwideIPhoneMicrophoneForwardingPolicy
    private let store: WorldwidePairingStore
    private let logger: Logger
    private let hostDisplayName: String?
    private let availabilityMarkerProcessIdentifier: Int32
    private let availabilityMarkerGenerationNonce: String
    private let completionContinuation: AsyncThrowingStream<Void, Error>.Continuation
    private let makeAvailabilityClient: @Sendable (
        URL,
        RemoteAvailabilityLocator
    ) throws -> any WorldwideHostAvailabilityTransport
    private let availabilityRetrySleep: @Sendable (Int) async throws -> Void
    private let availabilityRetryProducer: BelugaRustAvailabilityRetryProducer
    private let availabilityLoopDidEndObserver: @Sendable () -> Void
    private let availabilityLoopOverride: (@Sendable () async -> Void)?
    private let connectionTelemetry: any ConnectionTelemetryRecording
    private let teardownDidBegin: @Sendable () -> Void
    private let makeMediaServiceTeardownWatchdog: @Sendable () -> Task<Void, Never>?
    private let makeNativeCaptureWatchdog: @Sendable () -> Task<Void, Never>?
    private let presentation: @Sendable (BelugaHostPresentation) -> Void
    // New durable mutations need caller-composed process ownership and a fresh quiet proof.
    // The default denies them until the GUI/CLI explicitly supplies that admission boundary.
    private let catalogMutationIsAuthorized: @Sendable () -> Bool
    private let catalogOwnerIsValid: @Sendable () -> Bool
    private let makePairingClient: @Sendable (URL, RemoteInvitationCode) throws
        -> any WorldwideHostPairingTransport
    private let makeMediaService: (@Sendable (RemoteRendezvousCredential) throws
        -> any WorldwideHostMediaService)?

    private var lifecycle = WorldwideHostLifecycle()
    private var identity: RemoteDeviceIdentity?
    private var pairedRecord: RemotePairedDeviceRecord?
    private var phoneCatalog: WorldwidePairedPhoneCatalogSnapshot?
    private var runtimeCatalog: BelugaRustRuntimeCatalog
    private var selectionEpoch = UUID()
    private var catalogActionID: UUID?
    private var retiringAvailability: (id: UUID, client: (any WorldwideHostAvailabilityTransport)?,
                                       task: Task<Void, Never>?)?
    private var availabilityIsWaiting = false
    private var pairingBootstrap: WorldwidePairingBootstrap?
    // A user-started first pairing may complete onboarding, but generic catalog writes,
    // startup, and recovery never choose a phone. This authority is not persisted.
    private struct FirstPairActivationIntent {
        let attemptID: UUID
        let selectionEpoch: UUID
        let admittedCatalog: WorldwidePairedPhoneCatalogSnapshot
    }
    private var firstPairActivationIntent: FirstPairActivationIntent?
    private var availabilityClient: (any WorldwideHostAvailabilityTransport)?
    // Retained until native teardown is confirmed, even after menu admission is revoked.
    private var mediaService: (any WorldwideHostMediaService)?
    private struct PreparedMediaOwner {
        let id: UUID
        let service: any WorldwideHostMediaService
        let selectionEpoch: UUID
        let exchangeID: String
        let record: RemotePairedDeviceRecord
    }
    private var preparedMediaOwner: PreparedMediaOwner?
    private var pairingTask: Task<Void, Never>?
    private var pairingPresentationTask: Task<Void, Never>?
    private var presentationRevision: UInt64 = 0
    private var currentPresentationPhase = BelugaHostPresentationPhase.starting
    private var currentInvitation: BelugaPairingInvitation?
    private var availabilityTask: Task<Void, Never>?
    private var availabilityGeneration: UUID?
    private var availabilityBinding: (epoch: UUID, phoneID: UUID, pairID: UUID, commitID: UUID)?
    private var mediaCompletionTask: Task<Void, Never>?
    private var isStarted = false
    private var isStopped = false
    private var shutdownIsInProgress = false
    private var shutdownCompletionWaiters: [CheckedContinuation<Void, Never>] = []

    /// Creates a coordinator with injectable availability and timing dependencies for tests.
    init(
        endpoint: URL,
        forceRelay: Bool,
        screenDisplayID: UInt32?,
        screenDisplayRequirement: ScreenVideoDisplayRequirement? = nil,
        systemAudioDisplayID: UInt32?,
        maximumWidth: Int,
        framesPerSecond: Int,
        maximumVideoBitrate: Int,
        remoteInputController: MacRemoteInputController,
        captureLifetime: CaptureServiceLifetime? = nil,
        phoneDesktop: PhoneSessionDesktop? = nil,
        iPhoneMicrophoneForwardingPolicy:
            WorldwideIPhoneMicrophoneForwardingPolicy = .enabled,
        store: WorldwidePairingStore,
        hostDisplayName: String? = Host.current().localizedName,
        availabilityMarkerProcessIdentifier: Int32 = ProcessInfo.processInfo.processIdentifier,
        availabilityMarkerGenerationNonce: String = String(repeating: "0", count: 64),
        availabilityClientFactory: @escaping @Sendable (
            URL,
            RemoteAvailabilityLocator
        ) throws -> any WorldwideHostAvailabilityTransport = { endpoint, locator in
            try PairedAvailabilitySignalingClient(
                endpoint: endpoint,
                locator: locator,
                role: .host
            )
        },
        availabilityRetrySleep: @escaping @Sendable (Int) async throws -> Void = {
            try await Task.sleep(for: .seconds($0))
        },
        availabilityRetryProducer: BelugaRustAvailabilityRetryProducer = .actual,
        availabilityLoopDidEndObserver: @escaping @Sendable () -> Void = {},
        availabilityLoopOverride: (@Sendable () async -> Void)? = nil,
        connectionTelemetry: any ConnectionTelemetryRecording =
            NoopConnectionTelemetryRecorder(),
        teardownDidBegin: @escaping @Sendable () -> Void = {},
        makeMediaServiceTeardownWatchdog: @escaping @Sendable () -> Task<Void, Never>? = { nil },
        makeNativeCaptureWatchdog: @escaping @Sendable () -> Task<Void, Never>? = { nil },
        presentation: @escaping @Sendable (BelugaHostPresentation) -> Void = { _ in },
        catalogMutationIsAuthorized: @escaping @Sendable () -> Bool = { false },
        catalogOwnerIsValid: @escaping @Sendable () -> Bool = { true },
        runtimeCatalogResultMutation: BelugaRustRuntimeCatalog.ResultMutation? = nil,
        pairingClientFactory: @escaping @Sendable (URL, RemoteInvitationCode) throws
            -> any WorldwideHostPairingTransport = { endpoint, invitation in
                try PairingBootstrapSignalingClient(endpoint: endpoint, invitation: invitation, role: .host)
            },
        mediaServiceFactory: (@Sendable (RemoteRendezvousCredential) throws
            -> any WorldwideHostMediaService)? = nil,
        logger: Logger
    ) {
        let pair = AsyncThrowingStream<Void, Error>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        completion = pair.stream
        completionContinuation = pair.continuation
        self.endpoint = endpoint
        self.forceRelay = forceRelay
        self.screenDisplayID = screenDisplayID
        self.screenDisplayRequirement = screenDisplayRequirement
        self.systemAudioDisplayID = systemAudioDisplayID
        self.maximumWidth = maximumWidth
        self.framesPerSecond = framesPerSecond
        self.maximumVideoBitrate = maximumVideoBitrate
        self.remoteInputController = remoteInputController
        self.phoneDesktop = phoneDesktop
        self.captureLifetime = captureLifetime
        self.iPhoneMicrophoneForwardingPolicy =
            iPhoneMicrophoneForwardingPolicy
        self.store = store
        self.hostDisplayName = hostDisplayName
        self.availabilityMarkerProcessIdentifier = availabilityMarkerProcessIdentifier
        self.availabilityMarkerGenerationNonce = availabilityMarkerGenerationNonce
        makeAvailabilityClient = availabilityClientFactory
        self.availabilityRetrySleep = availabilityRetrySleep
        self.availabilityRetryProducer = availabilityRetryProducer
        self.availabilityLoopDidEndObserver = availabilityLoopDidEndObserver
        self.availabilityLoopOverride = availabilityLoopOverride
        self.connectionTelemetry = connectionTelemetry
        self.teardownDidBegin = teardownDidBegin
        self.makeMediaServiceTeardownWatchdog = makeMediaServiceTeardownWatchdog
        self.makeNativeCaptureWatchdog = makeNativeCaptureWatchdog
        self.presentation = presentation
        self.catalogMutationIsAuthorized = catalogMutationIsAuthorized
        self.catalogOwnerIsValid = catalogOwnerIsValid
        runtimeCatalog = BelugaRustRuntimeCatalog(resultMutation: runtimeCatalogResultMutation)
        makePairingClient = pairingClientFactory
        makeMediaService = mediaServiceFactory
        self.logger = logger
    }

    // MARK: - Host lifecycle

    /// Loads durable identity state, then begins pairing or paired-device availability.
    ///
    /// Migration precedes every legacy writer. Reset means forget ONLY the selected phone;
    /// nil selection is a no-op, never a fallback, clear-all, or invitation permission.
    func start(resetPairing: Bool) async throws -> WorldwideHostStartResult {
        try runtimeCatalog.require(.startupGuard, [isStarted, isStopped])
        try runtimeCatalog.require(.owner, [catalogOwnerIsValid()])
        let identity = try store.loadOrCreateHostIdentity(displayName: hostDisplayName)
        var snapshot = try store.phoneCatalog.loadOrMigrate(for: identity)
        if resetPairing, let selected = snapshot.selectedPhoneID {
            try runtimeCatalog.require(.owner, [catalogOwnerIsValid()])
            try runtimeCatalog.require(.authorization, [catalogMutationIsAuthorized()])
            snapshot = try store.phoneCatalog.forgetPhone(
                selected, for: identity, expectedToken: snapshot.token
            )
        }
        let record = snapshot.selectedRecord

        try runtimeCatalog.require(.startupInstalled, [!resetPairing, snapshot.records.isEmpty,
            snapshot.selectedPhoneID == nil, snapshot.token.revision == 1,
            snapshot.legacyImportReceipt == nil])
        self.identity = identity
        phoneCatalog = snapshot
        pairedRecord = record
        isStarted = true

        if let record {
            try lifecycle.start(hasPairedViewer: true)
            publishPresentation(.pairedConnecting)
            startAvailabilityLoop()
            if runtimeCatalog.isPoisoned {
                await shutdown(throwing: WorldwidePhoneCatalogRuntimeError.invalidRuntimeCatalogBridge)
            }
            try runtimeCatalog.requireHealthy()
            if record.pairingState == .active {
                logger.info("Loaded the paired iPhone and started worldwide availability")
            } else {
                logger.info("Loaded an interrupted pairing and started secure commit recovery")
            }
            return .paired(remoteDisplayName: record.remoteDisplayName)
        }

        publishPresentation(.unselected)
        if runtimeCatalog.isPoisoned {
            await shutdown(throwing: WorldwidePhoneCatalogRuntimeError.invalidRuntimeCatalogBridge)
        }
        try runtimeCatalog.requireHealthy()
        return .unselected
    }

    /// Value-only catalog view; contains trust records, so the UI must not log/serialize it.
    func pairedPhones() throws -> WorldwidePairedPhoneCatalogSnapshot {
        try runtimeCatalog.require(.catalogPresence, [phoneCatalog != nil, identity != nil])
        let phoneCatalog = self.phoneCatalog!, identity = self.identity!
        let fresh = try store.phoneCatalog.loadOrMigrate(for: identity)
        try runtimeCatalog.require(.catalogFresh, [fresh == phoneCatalog])
        return fresh
    }

    /// An admission ticket is not permission to disconnect a viewer. Only a current validated
    /// waiting boundary (or no selected owner), no media/bootstrap, and external owner proof qualify.
    func phoneCatalogAction() throws -> WorldwidePhoneCatalogAction {
        try requireQuietCatalog()
        guard let phoneCatalog else { throw WorldwideHostCoordinatorError.invalidLifecycle }
        return WorldwidePhoneCatalogAction(token: phoneCatalog.token, selectionEpoch: selectionEpoch)
    }

    func selectPhone(_ phoneID: UUID?, action: WorldwidePhoneCatalogAction) async throws {
        try runtimeCatalog.require(.preflight, [phoneID != nil,
            phoneID.map { id in phoneCatalog?.records.contains(where: { $0.remoteDeviceID == id }) == true } ?? false], operation: .select)
        let operation = try beginCatalogAction(action, operation: .select).id
        try await retireAvailabilityForCatalogAction(operation)
        var needsFinalEnd = true
        defer { if needsFinalEnd { endCatalogAction(operation) } }
        do {
            try revalidateCatalogAction(operation, action: action)
            guard let identity else { throw WorldwideHostCoordinatorError.invalidLifecycle }
            phoneCatalog = try store.phoneCatalog.selectPhone(phoneID, for: identity, expectedToken: action.token)
            resumeSelectedPhone()
            try runtimeCatalog.requireHealthy()
            needsFinalEnd = false
            try await finishCatalogActionSuccessfully(operation)
        } catch {
            if runtimeCatalog.isPoisoned {
                await shutdown(throwing: WorldwidePhoneCatalogRuntimeError.invalidRuntimeCatalogBridge)
            }
            recoverCatalogActionIfSafe(operation)
            throw error
        }
    }

    func forgetPhone(_ phoneID: UUID, action: WorldwidePhoneCatalogAction) async throws {
        try runtimeCatalog.require(.preflight, [false,
            phoneCatalog?.records.contains(where: { $0.remoteDeviceID == phoneID }) == true], operation: .forget)
        let operation = try beginCatalogAction(action, operation: .forget).id
        try await retireAvailabilityForCatalogAction(operation)
        var needsFinalEnd = true
        defer { if needsFinalEnd { endCatalogAction(operation) } }
        do {
            try revalidateCatalogAction(operation, action: action)
            guard let identity else { throw WorldwideHostCoordinatorError.invalidLifecycle }
            phoneCatalog = try store.phoneCatalog.forgetPhone(phoneID, for: identity, expectedToken: action.token)
            resumeSelectedPhone()
            try runtimeCatalog.requireHealthy()
            needsFinalEnd = false
            try await finishCatalogActionSuccessfully(operation)
        } catch {
            if runtimeCatalog.isPoisoned {
                await shutdown(throwing: WorldwidePhoneCatalogRuntimeError.invalidRuntimeCatalogBridge)
            }
            recoverCatalogActionIfSafe(operation)
            throw error
        }
    }

    /// Pairs a new independent phone. Only an explicitly started, pristine first pairing
    /// may select its own ACTIVE record after teardown; adding itself never selects.
    /// Interrupted new records remain addressable by exact ID for a later explicit selection.
    func pairAnotherPhone(action: WorldwidePhoneCatalogAction) async throws -> WorldwideHostStartResult {
        try runtimeCatalog.require(.preflight, [false, false, Task.isCancelled,
            phoneCatalog != nil, (phoneCatalog?.records.count ?? WorldwidePairedPhoneCatalogStore.maximumPhoneCount)
                < WorldwidePairedPhoneCatalogStore.maximumPhoneCount], operation: .pair)
        let phoneCatalog = self.phoneCatalog!
        let admission = try beginCatalogAction(action, operation: .pair)
        let operation = admission.id
        let activateFirstPair = admission.activateFirst
        try await retireAvailabilityForCatalogAction(operation)
        var needsFinalEnd = true
        defer { if needsFinalEnd { endCatalogAction(operation) } }
        try revalidateCatalogAction(operation, action: action)
        do {
            try Task.checkCancellation()
        } catch {
            // Caller cancellation is not a request to deselect the predecessor. The exact
            // transport has drained and revalidation above excluded foreign catalog/owner
            // changes; the helper still rereads both before resuming that unchanged phone.
            recoverCatalogActionIfSafe(operation)
            throw error
        }
        try runtimeCatalog.require(.pairIdentity, [identity != nil])
        let identity = self.identity!
        lifecycle = WorldwideHostLifecycle()
        try lifecycle.start(hasPairedViewer: false)

        do {
            let checkpoint = WorldwidePairingCatalogCheckpoint(
                store: store, identity: identity, snapshot: phoneCatalog, ownerIsValid: catalogOwnerIsValid
            )
            let bootstrap = try WorldwidePairingBootstrap(
                endpoint: endpoint,
                identity: identity,
                checkpoint: checkpoint,
                signalingFactory: makePairingClient,
                logger: logger
            )
            pairingBootstrap = bootstrap
            let intent = try runtimeCatalog.require(.installIntent, [activateFirstPair])
            firstPairActivationIntent = intent.value == 1 ? FirstPairActivationIntent(
                attemptID: checkpoint.attemptID, selectionEpoch: selectionEpoch,
                admittedCatalog: phoneCatalog
            ) : nil
            publishPresentation(.inviting)
            try runtimeCatalog.requireHealthy()
            pairingPresentationTask = Task { [weak self, bootstrap] in
                for await event in bootstrap.invitationEvents {
                    await self?.pairingInvitationChanged(event, bootstrap: bootstrap)
                }
            }
            let code = try await bootstrap.start()
            do {
                try runtimeCatalog.require(.bootstrapStartBeforeOwner, [!isStopped, !Task.isCancelled,
                    catalogActionID == operation])
                try runtimeCatalog.require(.bootstrapStartAfterOwner, [catalogOwnerIsValid(),
                    pairingBootstrap === bootstrap])
            } catch {
                checkpoint.revoke()
                await bootstrap.stop()
                throw error
            }
            let completionLogger = logger
            pairingTask = Task { [weak self, bootstrap] in
                // Observe the owned task's terminal boundary, not merely transport close.
                // This carries no invitation, phone identity, or pairing material.
                defer { completionLogger.info("Worldwide pairing completion task finished") }
                do {
                    for try await record in bootstrap.completion {
                        await self?.pairingDidCommit(record, bootstrap: bootstrap)
                        return
                    }
                    await self?.pairingBootstrapDidEnd(
                        error: WorldwideHostCoordinatorError.pairingEndedBeforeCommit,
                        bootstrap: bootstrap
                    )
                } catch is CancellationError {
                    return
                } catch {
                    await self?.pairingBootstrapDidEnd(
                        error: error,
                        bootstrap: bootstrap
                    )
                }
            }
            needsFinalEnd = false
            try await finishCatalogActionSuccessfully(operation)
            return .invitation(code)
        } catch {
            _ = try? runtimeCatalog.decide(.clearIntent)
            firstPairActivationIntent = nil
            pairingBootstrap?.checkpoint.revoke()
            await pairingBootstrap?.stop()
            pairingBootstrap = nil
            pairingPresentationTask?.cancel()
            pairingPresentationTask = nil
            if runtimeCatalog.permits(.pairCatchBeforeOwner, [!isStopped, catalogActionID == operation]),
               runtimeCatalog.permits(.pairCatchAfterOwner, [catalogOwnerIsValid()]) {
                resumeSelectedPhone()
            }
            throw error
        }
    }

    private func requireQuietCatalog() throws {
        try runtimeCatalog.require(.quietStructural, [isStarted, !isStopped, catalogActionID == nil,
            retiringAvailability == nil, pairingBootstrap == nil, pairingTask == nil,
            mediaService == nil, mediaCompletionTask == nil, pairedRecord == nil || availabilityIsWaiting,
            lifecycle.activeExchangeID == nil, lifecycle.mediaExchangeID == nil])
        try runtimeCatalog.require(.owner, [catalogOwnerIsValid()])
        try runtimeCatalog.require(.authorization, [catalogMutationIsAuthorized()])
        _ = try pairedPhones()
    }

    private func beginCatalogAction(_ action: WorldwidePhoneCatalogAction,
                                    operation role: BelugaRustRuntimeCatalog.Operation) throws
        -> (id: UUID, activateFirst: Bool) {
        try requireQuietCatalog()
        let admission = try runtimeCatalog.require(.begin, [phoneCatalog?.token == action.token,
            selectionEpoch == action.selectionEpoch], operation: role)
        let operation = UUID()
        catalogActionID = operation
        // Retire generation before the first await. Old callbacks cannot persist or claim media.
        preparedMediaOwner = nil
        selectionEpoch = UUID()
        let retirement = (id: operation, client: availabilityClient, task: availabilityTask)
        retiringAvailability = retirement
        availabilityClient = nil
        availabilityTask = nil
        availabilityGeneration = nil
        availabilityBinding = nil
        availabilityIsWaiting = false
        retirement.task?.cancel()
        return (operation, admission.value == 1)
    }

    private func retireAvailabilityForCatalogAction(_ operation: UUID) async throws {
        try runtimeCatalog.require(.retirementEnter, [retiringAvailability != nil,
            retiringAvailability?.id == operation])
        let retirement = retiringAvailability!
        await retirement.client?.close()
        await retirement.task?.value
        let drained = try runtimeCatalog.decide(.retirementDrained, [retiringAvailability?.id == operation])
        if drained.value == 1 { retiringAvailability = nil }
        try runtimeCatalog.require(.retirementFinish, [!isStopped, catalogActionID == operation])
    }

    private func revalidateCatalogAction(_ operation: UUID, action: WorldwidePhoneCatalogAction) throws {
        try runtimeCatalog.require(.revalidate, [!isStopped, catalogActionID == operation,
            retiringAvailability == nil, mediaService == nil, lifecycle.activeExchangeID == nil,
            lifecycle.mediaExchangeID == nil, phoneCatalog?.token == action.token])
        try runtimeCatalog.require(.owner, [catalogOwnerIsValid()])
        try runtimeCatalog.require(.authorization, [catalogMutationIsAuthorized()])
        _ = try pairedPhones()
    }

    private func endCatalogAction(_ operation: UUID) {
        guard let end = try? runtimeCatalog.decide(.end, [catalogActionID == operation, !isStopped]),
              end.decision == 0 else { return }
        catalogActionID = nil
        if end.value == 1 {
            publishPresentation(currentPresentationPhase, invitation: currentInvitation)
        }
    }

    /// Final End and its presentation queries are part of a successful action's proof.
    /// Failing paths retain their original deferred cleanup and domain-error precedence.
    private func finishCatalogActionSuccessfully(_ operation: UUID) async throws {
        endCatalogAction(operation)
        if runtimeCatalog.isPoisoned {
            await shutdown(throwing: WorldwidePhoneCatalogRuntimeError.invalidRuntimeCatalogBridge)
        }
        try runtimeCatalog.requireHealthy()
    }

    /// A failed write may resume only the same unchanged durable selection after confirmed
    /// transport drain. Foreign revision/owner loss remains fenced, not guessed or rolled back.
    private func recoverCatalogActionIfSafe(_ operation: UUID) {
        guard runtimeCatalog.permits(.recoveryStructural, [!isStopped, catalogActionID == operation,
                retiringAvailability == nil]),
              runtimeCatalog.permits(.recoveryOwner, [catalogOwnerIsValid()]),
              runtimeCatalog.permits(.recoveryPresence, [identity != nil, phoneCatalog != nil]),
              let identity, let phoneCatalog,
              let fresh = try? store.phoneCatalog.loadOrMigrate(for: identity),
              runtimeCatalog.permits(.recoveryFresh, [fresh == phoneCatalog]) else { return }
        resumeSelectedPhone()
    }

    private func resumeSelectedPhone() {
        guard runtimeCatalog.permits(.resumeBeforeOwner, [!isStopped]),
              runtimeCatalog.permits(.resumeOwner, [catalogOwnerIsValid()]) else { return }
        preparedMediaOwner = nil
        pairedRecord = phoneCatalog?.selectedRecord
        lifecycle = WorldwideHostLifecycle()
        if pairedRecord != nil {
            // Only a fresh lifecycle is admitted; any unexpected refusal starts no availability.
            do { try lifecycle.start(hasPairedViewer: true) }
            catch { return }
            publishPresentation(.pairedConnecting)
            startAvailabilityLoop()
        } else {
            publishPresentation(.unselected)
        }
    }

    /// Performs idempotent, ordered shutdown of every child service and completion stream.
    @discardableResult
    func stop() async -> Bool {
        if isStopped {
            await waitForShutdownToFinish()
            return await retryRetainedMediaStopIfNeeded()
        }
        return await shutdown(throwing: nil)
    }

    /// Returns the current forwarding boundary without treating absence as failure.
    func iPhoneMicrophoneForwardingSnapshot() async
        -> WorldwideIPhoneMicrophoneForwardingHostSnapshot {
        guard let mediaService else {
            return .inactive(
                policy: iPhoneMicrophoneForwardingPolicy
            )
        }
        return await mediaService.iPhoneMicrophoneForwardingSnapshot()
    }

    // MARK: - Pairing completion

    /// Promotes an active bootstrap record into durable availability.
    private func pairingDidCommit(
        _ record: RemotePairedDeviceRecord,
        bootstrap: WorldwidePairingBootstrap
    ) async {
        guard runtimeCatalog.permits(.commitBeforeOwner, [!isStopped]),
              runtimeCatalog.permits(.commitAfterOwner, [catalogOwnerIsValid(),
                pairingBootstrap === bootstrap, record.pairingState == .active]) else { return }
        let activationIntent = firstPairActivationIntent
        do {
            try runtimeCatalog.require(.takeIntent, [activationIntent != nil])
        } catch {
            await fail(error, bootstrap: bootstrap)
            return
        }
        firstPairActivationIntent = nil
        await bootstrap.stop()
        guard runtimeCatalog.permits(.commitStoppedBeforeOwner, [!isStopped, !Task.isCancelled]),
              runtimeCatalog.permits(.commitStoppedAfterOwner, [catalogOwnerIsValid(),
                pairingBootstrap === bootstrap]) else { return }
        do {
            let readback = try bootstrap.checkpoint.readback()
            try runtimeCatalog.require(.recordReadback, [readback.record == record])
            if let intent = activationIntent {
                try runtimeCatalog.require(.activationAuthority, [catalogMutationIsAuthorized(), identity != nil])
                let identity = self.identity!
                try runtimeCatalog.require(.activationIntent, [
                    intent.attemptID == bootstrap.checkpoint.attemptID, intent.selectionEpoch == selectionEpoch,
                    phoneCatalog == intent.admittedCatalog, intent.admittedCatalog.records.isEmpty,
                    intent.admittedCatalog.selectedPhoneID == nil, intent.admittedCatalog.token.revision == 1,
                    intent.admittedCatalog.legacyImportReceipt == nil,
                    readback.snapshot.token.catalogID == intent.admittedCatalog.token.catalogID,
                    readback.snapshot.records == [record], readback.snapshot.selectedPhoneID == nil,
                    readback.snapshot.legacyImportReceipt == nil])
                phoneCatalog = try store.phoneCatalog.selectPhone(
                    record.remoteDeviceID, for: identity, expectedToken: readback.snapshot.token
                )
            } else {
                phoneCatalog = readback.snapshot
            }
        } catch {
            await fail(error, bootstrap: bootstrap)
            return
        }
        pairingPresentationTask?.cancel()
        pairingPresentationTask = nil
        pairingBootstrap = nil
        pairingTask = nil
        // An existing selection resumes unchanged; only the exact first-pair intent can select.
        resumeSelectedPhone()
        if runtimeCatalog.isPoisoned {
            await shutdown(throwing: WorldwidePhoneCatalogRuntimeError.invalidRuntimeCatalogBridge)
        }
    }

    /// Recovers a bootstrap disconnect when a durable commit checkpoint already exists.
    private func pairingBootstrapDidEnd(
        error: any Error,
        bootstrap: WorldwidePairingBootstrap
    ) async {
        guard runtimeCatalog.permits(.bootstrapEndBeforeOwner, [!isStopped]),
              runtimeCatalog.permits(.bootstrapEndAfterOwner, [catalogOwnerIsValid(),
                pairingBootstrap === bootstrap, identity != nil]) else { return }
        do {
            try runtimeCatalog.require(.clearIntent)
        } catch {
            await fail(error, bootstrap: bootstrap)
            return
        }
        firstPairActivationIntent = nil
        await bootstrap.stop()
        guard runtimeCatalog.permits(.bootstrapEndStoppedBeforeOwner, [!isStopped]),
              runtimeCatalog.permits(.bootstrapEndStoppedAfterOwner, [catalogOwnerIsValid(),
                pairingBootstrap === bootstrap]) else { return }
        do {
            let readback = try bootstrap.checkpoint.readback()
            phoneCatalog = readback.snapshot
            pairingPresentationTask?.cancel()
            pairingPresentationTask = nil
            pairingBootstrap = nil
            pairingTask = nil
            logger.info(readback.record == nil
                ? "New-phone pairing ended without a durable checkpoint; previous selection retained"
                : "New-phone pairing checkpoint retained; select that exact phone explicitly to recover")
            resumeSelectedPhone()
            if runtimeCatalog.isPoisoned {
                await shutdown(throwing: WorldwidePhoneCatalogRuntimeError.invalidRuntimeCatalogBridge)
            }
        } catch {
            await fail(error, bootstrap: bootstrap)
        }
    }

    // MARK: - Availability supervision

    /// Starts exactly one generation-tagged availability supervisor task.
    private func startAvailabilityLoop() {
        guard runtimeCatalog.permits(.availabilityStartBeforeOwner, [availabilityTask == nil, !isStopped]),
              runtimeCatalog.permits(.availabilityStartAfterOwner, [catalogOwnerIsValid(),
                pairedRecord != nil, phoneCatalog?.selectedRecord == pairedRecord]),
              let pairedRecord else { return }
        let generation = UUID()
        let epoch = selectionEpoch
        availabilityGeneration = generation
        availabilityBinding = (epoch, pairedRecord.remoteDeviceID, pairedRecord.pairID, pairedRecord.commitID)
        recordConnectionTelemetry(
            .availabilityLoopStarted,
            generation: generation
        )
        let override = availabilityLoopOverride
        availabilityTask = Task { [weak self] in
            guard let self else { return }
            if let override {
                await override()
            } else {
                await self.runAvailabilityLoop(generation: generation, epoch: epoch)
            }
            await self.availabilityLoopDidEnd(generation: generation)
        }
    }

    /// Converts an unsanctioned current-loop exit into a fatal host failure.
    private func availabilityLoopDidEnd(generation: UUID) async {
        defer { availabilityLoopDidEndObserver() }
        // Native exact custody fences even bridge-failure cleanup. A retiring task must
        // never shut down a successor or join itself through shutdown's retirement slot.
        guard availabilityGeneration == generation else { return }
        let admitted = runtimeCatalog.permits(.availabilityEnded, [true])
        if runtimeCatalog.isPoisoned {
            await shutdown(throwing: WorldwidePhoneCatalogRuntimeError.invalidRuntimeCatalogBridge)
            return
        }
        guard admitted else { return }
        availabilityGeneration = nil
        availabilityBinding = nil
        availabilityTask = nil
        let terminal = runtimeCatalog.permits(.availabilityEndedTerminal, [!Task.isCancelled, !isStopped])
        if runtimeCatalog.isPoisoned {
            await shutdown(throwing: WorldwidePhoneCatalogRuntimeError.invalidRuntimeCatalogBridge)
            return
        }
        guard terminal else { return }
        recordConnectionTelemetry(
            .availabilityLoopUnexpectedlyEnded,
            generation: generation,
            failure: .unexpectedLoopEnd,
            terminal: .failed
        )
        await shutdown(
            throwing: WorldwideHostCoordinatorError.availabilityLoopEndedUnexpectedly
        )
    }

    /// Maintains paired availability indefinitely with validated-state exponential backoff.
    ///
    /// A WebSocket upgrade alone does not reset backoff: the Worker must first send a
    /// protocol state proving that this socket owns the host availability role.
    private func runAvailabilityLoop(generation: UUID, epoch: UUID) async {
        var retryPolicy = WorldwideAvailabilityRetryPolicy()
        var retryOrdinal: UInt16 = 0
        while !Task.isCancelled, ownsAvailabilityGeneration(generation, epoch: epoch) {
            var iterationClient: (any WorldwideHostAvailabilityTransport)?
            do {
                guard let record = pairedRecord else {
                    throw WorldwideHostCoordinatorError.activePairMissing
                }
                let client = try makeAvailabilityClient(
                    endpoint,
                    record.availabilityLocator()
                )
                iterationClient = client
                recordConnectionTelemetry(
                    .availabilitySocketOpening,
                    retryOrdinal: retryOrdinal
                )
                availabilityClient = client
                availabilityIsWaiting = false
                let events = try await client.connect()
                guard isCurrentAvailabilityClient(client) else {
                    await client.close()
                    return
                }
                recordConnectionTelemetry(
                    .availabilitySocketOpened,
                    retryOrdinal: retryOrdinal
                )
                for try await event in events {
                    try Task.checkCancellation()
                    guard !isStopped, isCurrentAvailabilityClient(client) else { return }
                    try await handleAvailabilityEvent(event, client: client)
                    guard isCurrentAvailabilityClient(client) else { return }
                    if event.validatesHostAvailability,
                       try retryPolicy.observedValidAvailabilityState(using: availabilityRetryProducer) {
                        retryOrdinal = 0
                        logger.info(
                            "Worldwide paired-device availability is online " +
                            "pid=\(availabilityMarkerProcessIdentifier) " +
                            "nonce=\(availabilityMarkerGenerationNonce)"
                        )
                    }
                }
                guard ownsAvailabilityGeneration(generation, epoch: epoch) else { return }
                throw RendezvousSignalingError.connectionClosed
            } catch {
                // Foundation transports can surface a literal CancellationError without
                // cancelling this owner task. Treat only owner cancellation as terminal;
                // otherwise the durable-pair availability loop must clean up and retry.
                guard !Task.isCancelled, ownsAvailabilityGeneration(generation, epoch: epoch) else { return }
                if let exchangeID = lifecycle.activeExchangeID {
                    lifecycle.availabilityPeerLeft(exchangeID: exchangeID)
                }
                // Close only this iteration's exact client, never a successor's global slot.
                if let iterationClient, isCurrentAvailabilityClient(iterationClient) {
                    availabilityClient = nil
                    availabilityIsWaiting = false
                }
                await iterationClient?.close()
                guard !Task.isCancelled, ownsAvailabilityGeneration(generation, epoch: epoch) else { return }
                // A copied-policy fault is not a transport failure and must not consume a second proposal.
                if error is WorldwideAvailabilityRetryError {
                    await failAvailabilityRetryBridge()
                    return
                }
                let retryDelaySeconds: Int
                do {
                    retryDelaySeconds = try retryPolicy.delayAfterFailure(using: availabilityRetryProducer)
                } catch {
                    await failAvailabilityRetryBridge()
                    return
                }
                recordConnectionTelemetry(
                    .retryScheduled,
                    retryOrdinal: retryOrdinal,
                    delayMilliseconds: UInt64(retryDelaySeconds) * 1_000,
                    failure: connectionTelemetryFailure(for: error)
                )
                retryOrdinal = retryOrdinal == .max ? .max : retryOrdinal + 1
                let sanitizedFailure = connectionTelemetryFailure(for: error).rawValue
                publishPresentation(.unavailable)
                logger.error(
                    "Worldwide availability disconnected; retrying in " +
                    "\(retryDelaySeconds) seconds " +
                    "(failure=\(sanitizedFailure))"
                )
                do {
                    try await availabilityRetrySleep(retryDelaySeconds)
                } catch {
                    guard !Task.isCancelled, ownsAvailabilityGeneration(generation, epoch: epoch) else { return }
                    logger.error(
                        "Worldwide availability retry delay failed without owner " +
                        "cancellation; retrying immediately"
                    )
                }
            }
        }
    }

    /// Called only after this iteration's exact client was closed and current generation rechecked.
    private func failAvailabilityRetryBridge() async {
        recordConnectionTelemetry(.attemptFailed, failure: .unknown, terminal: .failed)
        logger.error("Worldwide availability retry policy bridge invalid; host stopped")
        await shutdown(throwing: WorldwideAvailabilityRetryError.invalidBridge)
    }

    /// Uses object identity to reject callbacks from a replaced signaling connection.
    private func isCurrentAvailabilityClient(
        _ client: any WorldwideHostAvailabilityTransport
    ) -> Bool {
        guard runtimeCatalog.permits(.currentClientPresence, [availabilityClient != nil,
                availabilityGeneration != nil]),
              let availabilityClient, let generation = availabilityGeneration,
              ownsAvailabilityGeneration(generation, epoch: selectionEpoch) else { return false }
        return runtimeCatalog.permits(.currentClientExact,
            [ObjectIdentifier(availabilityClient) == ObjectIdentifier(client)])
    }

    private func ownsAvailabilityGeneration(_ generation: UUID, epoch: UUID) -> Bool {
        guard runtimeCatalog.permits(.generationBeforeOwner, [!isStopped]) else { return false }
        let ownerIsValid = catalogOwnerIsValid()
        let binding = availabilityBinding
        return runtimeCatalog.permits(.generationAfterOwner, [ownerIsValid,
            availabilityGeneration == generation, selectionEpoch == epoch, binding != nil,
            binding?.epoch == epoch, pairedRecord != nil,
            binding.map { phoneCatalog?.selectedPhoneID == $0.phoneID } ?? false,
            binding.map { pairedRecord?.remoteDeviceID == $0.phoneID } ?? false,
            binding.map { pairedRecord?.pairID == $0.pairID } ?? false,
            binding.map { pairedRecord?.commitID == $0.commitID } ?? false])
    }

    /// Existing selected binding only: never add, upsert, select, or consult legacy bytes.
    private func persistSelected(_ record: RemotePairedDeviceRecord,
                                 client: any WorldwideHostAvailabilityTransport) throws {
        try runtimeCatalog.require(.persistSelected, [isCurrentAvailabilityClient(client),
            identity != nil, phoneCatalog != nil, phoneCatalog?.selectedPhoneID == record.remoteDeviceID,
            pairedRecord?.pairID == record.pairID, pairedRecord?.commitID == record.commitID])
        let identity = self.identity!, snapshot = phoneCatalog!
        phoneCatalog = try store.phoneCatalog.updatePairedPhone(
            record, for: identity, expectedToken: snapshot.token
        )
        pairedRecord = record
    }

    /// Applies one authenticated availability event to exchange and media ownership.
    private func handleAvailabilityEvent(
        _ event: PairedAvailabilitySignalingEvent,
        client: any WorldwideHostAvailabilityTransport
    ) async throws {
        switch event {
        case .waiting:
            availabilityIsWaiting = lifecycle.activeExchangeID == nil
            publishPresentation(mediaService == nil ? .pairedWaiting : .sessionPrepared)
            recordConnectionTelemetry(.hostWorkerWaitingForViewer)
            logger.debug("Worldwide availability is waiting for the paired iPhone")

        case .ready(_, let exchangeID):
            availabilityIsWaiting = false
            recordConnectionTelemetry(
                .availabilityReady,
                exchangeID: exchangeID.wireValue
            )
            if let activeExchangeID = lifecycle.activeExchangeID,
               activeExchangeID != exchangeID.wireValue {
                // Rotate only availability here. A prepared media owner is retired
                // by an authenticated reconnect, its own completion, or shutdown.
                guard isCurrentAvailabilityClient(client) else { throw CancellationError() }
                lifecycle.availabilityPeerLeft(exchangeID: activeExchangeID)
            }
            try lifecycle.availabilityReady(exchangeID: exchangeID.wireValue)
            publishPresentation(.preparingSession)
            try await sendPairingRecoveryIfNeeded(client: client)

        case .signal(.pairingCommit(let commit)):
            try await handlePairingRecoveryCommit(commit, client: client)

        case .signal(.reconnectRequest(let request)):
            guard let exchangeValue = lifecycle.activeExchangeID else {
                throw WorldwideHostCoordinatorError.reconnectWithoutExchange
            }
            recordConnectionTelemetry(
                .reconnectRequestReceived,
                exchangeID: exchangeValue
            )
            try await beginMediaSession(
                request: request,
                exchangeID: exchangeValue,
                client: client
            )

        case .signal(.reconnectResponse):
            throw WorldwideHostCoordinatorError.unexpectedAvailabilityPayload

        case .peerLeft(_, let exchangeID):
            lifecycle.availabilityPeerLeft(exchangeID: exchangeID.wireValue)
            availabilityIsWaiting = lifecycle.activeExchangeID == nil
            publishPresentation(mediaService == nil ? .pairedWaiting : .sessionPrepared)
            logger.debug("The paired iPhone left the availability exchange")

        case .serverError(let error):
            throw WorldwideHostCoordinatorError.availabilityServer(error)
        }
    }

    // MARK: - Pairing recovery

    /// Sends the next crash-recoverable pairing commit required by the stored record.
    private func sendPairingRecoveryIfNeeded(
        client: any WorldwideHostAvailabilityTransport
    ) async throws {
        guard isCurrentAvailabilityClient(client),
              let identity,
              var record = pairedRecord else {
            throw WorldwideHostCoordinatorError.activePairMissing
        }

        let commit: RemotePairingCommit?
        switch record.recoveryAction {
        case .awaitProposal, .none:
            commit = nil
        case .invalidBridge:
            throw RemoteSessionCoreError.invalidPairingCommitBridge
        case .issueProposal:
            commit = try record.prepareProposal(using: identity)
            try persistSelected(record, client: client)
        case .issueCompletion:
            commit = try record.prepareCompletion(using: identity)
            try persistSelected(record, client: client)
        case .resend(let savedCommit):
            commit = savedCommit
        }
        pairedRecord = record
        guard let commit else { return }

        try await client.send(.pairingCommit(commit))
        guard isCurrentAvailabilityClient(client), pairedRecord == record else { throw CancellationError() }
        if commit.phase == .completion {
            try record.markCompletionSent(commitID: commit.commitID)
            try persistSelected(record, client: client)
            pairedRecord = record
        }
    }

    /// Authenticates and persists inbound recovery phases before responding.
    private func handlePairingRecoveryCommit(
        _ commit: RemotePairingCommit,
        client: any WorldwideHostAvailabilityTransport
    ) async throws {
        guard isCurrentAvailabilityClient(client),
              let identity,
              var record = pairedRecord else {
            throw WorldwideHostCoordinatorError.activePairMissing
        }
        switch commit.phase {
        case .acknowledgement:
            try record.acceptAcknowledgement(commit)
            try persistSelected(record, client: client)
            let completion = try record.prepareCompletion(using: identity)
            try persistSelected(record, client: client)
            pairedRecord = record

            try await client.send(.pairingCommit(completion))
            guard isCurrentAvailabilityClient(client), pairedRecord == record else { throw CancellationError() }
            try record.markCompletionSent(commitID: completion.commitID)
            try persistSelected(record, client: client)
            pairedRecord = record

        case .activationAcknowledgement:
            try record.acceptActivationAcknowledgement(commit)
            try persistSelected(record, client: client)
            pairedRecord = record
            logger.info("Worldwide pairing commit recovery completed")

        case .proposal, .completion:
            throw WorldwideHostCoordinatorError.unexpectedAvailabilityPayload
        }
    }

    // MARK: - Media sessions

    private var connectedMediaTarget: BelugaConnectedPhoneMediaTarget? {
        guard runtimeCatalog.permits(.mediaTargetBeforeOwner, [!isStopped, !shutdownIsInProgress]) else { return nil }
        let ownerIsValid = catalogOwnerIsValid()
        let owner = preparedMediaOwner
        guard runtimeCatalog.permits(.mediaTargetAfterOwner, [ownerIsValid, owner != nil,
                mediaService != nil, owner.map { mediaService === $0.service } ?? false,
                owner.map { selectionEpoch == $0.selectionEpoch } ?? false,
                owner.map { lifecycle.mediaExchangeID == $0.exchangeID } ?? false,
                pairedRecord != nil, pairedRecord?.pairingState == .active,
                owner.map { pairedRecord == $0.record } ?? false,
                phoneCatalog?.selectedRecord == pairedRecord]),
              let owner, let record = pairedRecord else { return nil }
        return .init(phoneID: record.remoteDeviceID, selectionEpoch: owner.selectionEpoch,
                     exchangeID: owner.exchangeID, mediaOwnerID: owner.id)
    }

    /// Revoke only this exact owner's menu admission before suspending for native teardown.
    /// This must not release retained source ownership or grant a quiet catalog boundary.
    private func retirePreparedMediaOwner(service: (any WorldwideHostMediaService)?) {
        guard let service, let owner = preparedMediaOwner, owner.service === service else { return }
        // This is revocation only. A corrupt admission bridge cannot prevent exact native
        // cleanup or convert logical revocation into release of retained capture custody.
        if !runtimeCatalog.isPoisoned {
            _ = runtimeCatalog.permits(.preparedRetire, [true, true, true])
        }
        preparedMediaOwner = nil
        publishPresentation(currentPresentationPhase, invitation: currentInvitation)
    }

    /// Never reinterpret a delayed menu click as permission to address a newer phone/session.
    /// This returns an offer ID, not a completed transfer; the phone shows native completion.
    func moveMediaToConnectedPhone(target: BelugaConnectedPhoneMediaTarget) async throws -> UUID {
        try runtimeCatalog.require(.mediaMovePrefix, [!Task.isCancelled])
        try runtimeCatalog.require(.mediaMove, [connectedMediaTarget == target,
            mediaService != nil])
        let service = mediaService!
        let id = try await service.moveMediaToConnectedPhone()
        try runtimeCatalog.require(.mediaMovePrefix, [!Task.isCancelled])
        try runtimeCatalog.require(.mediaMove, [connectedMediaTarget == target,
            mediaService === service])
        return id
    }

    /// Authenticates a reconnect request and prepares one fresh WebRTC media rendezvous.
    ///
    /// The replay high-water mark is persisted before the response leaves the Mac, so a
    /// crash can never make the same signed reconnect request valid again.
    private func beginMediaSession(
        request: RemoteReconnectRequest,
        exchangeID: String,
        client: any WorldwideHostAvailabilityTransport
    ) async throws {
        guard isCurrentAvailabilityClient(client),
              lifecycle.activeExchangeID == exchangeID,
              let identity,
              var record = pairedRecord else {
            throw WorldwideHostCoordinatorError.reconnectWithoutExchange
        }

        let responder = try record.respond(to: request, using: identity)
        // The replay high-water mark must be durable before any response is sent.
        try persistSelected(record, client: client)
        pairedRecord = record
        let admittedSelectionEpoch = selectionEpoch

        try await stopActiveMediaSession()
        guard !isStopped,
              isCurrentAvailabilityClient(client),
              lifecycle.activeExchangeID == exchangeID else {
            throw CancellationError()
        }

        let service: any WorldwideHostMediaService
        if let makeMediaService {
            service = try makeMediaService(responder.credential)
        } else {
            service = try WorldwideScreenService(
                endpoint: endpoint,
                sessionCredential: responder.credential,
                forceRelay: forceRelay,
                screenDisplayID: screenDisplayID,
                screenDisplayRequirement: screenDisplayRequirement,
                systemAudioDisplayID: systemAudioDisplayID,
                maximumWidth: maximumWidth,
                framesPerSecond: framesPerSecond,
                maximumVideoBitrate: maximumVideoBitrate,
                featureProfile: .fullPrimary,
                remoteInputController: remoteInputController,
                captureLifetime: captureLifetime,
                phoneDesktop: phoneDesktop,
                iPhoneMicrophoneForwardingPolicy:
                    iPhoneMicrophoneForwardingPolicy,
                makeServiceTeardownWatchdog: makeMediaServiceTeardownWatchdog,
                makeNativeCaptureWatchdog: makeNativeCaptureWatchdog,
                logger: logger
            )
        }
        try lifecycle.mediaStarted(exchangeID: exchangeID)
        mediaService = service
        do {
            try await service.startPairedSession()
            guard !isStopped,
                  isCurrentAvailabilityClient(client),
                  lifecycle.activeExchangeID == exchangeID,
                  mediaService === service else {
                throw CancellationError()
            }
            mediaCompletionTask = Task { [weak self, service] in
                for await _ in service.completion { break }
                await self?.mediaDidEnd(service: service, exchangeID: exchangeID)
            }
            try await client.send(.reconnectResponse(responder.response))
            try runtimeCatalog.require(.preparedLifecyclePrefix, [!isStopped, !shutdownIsInProgress,
                !Task.isCancelled])
            try runtimeCatalog.require(.preparedBeforeOwner, [isCurrentAvailabilityClient(client),
                lifecycle.activeExchangeID == exchangeID, lifecycle.mediaExchangeID == exchangeID,
                mediaService === service, selectionEpoch == admittedSelectionEpoch])
            try runtimeCatalog.require(.preparedAfterOwner, [catalogOwnerIsValid(),
                pairedRecord == record, record.pairingState == .active, phoneCatalog?.selectedRecord == record])
            // A fresh nonce distinguishes replacement services even on the same availability
            // exchange. A retained service or generic availability phase never grants this.
            preparedMediaOwner = .init(id: UUID(), service: service,
                selectionEpoch: admittedSelectionEpoch, exchangeID: exchangeID, record: record)
            recordConnectionTelemetry(
                .reconnectResponseSent,
                exchangeID: exchangeID
            )
            recordConnectionTelemetry(
                .mediaSignalingPrepared,
                exchangeID: exchangeID
            )
            logger.info("A fresh encrypted media rendezvous is ready for the paired iPhone")
            publishPresentation(.sessionPrepared)
        } catch {
            retirePreparedMediaOwner(service: service)
            await service.stop()
            if await service.hasUnconfirmedNativeCaptureStop() {
                let stopError = WorldwideHostCoordinatorError.nativeCaptureStopUnconfirmed
                logger.error(stopError.localizedDescription)
                await shutdown(throwing: stopError)
                throw stopError
            }
            if mediaService === service {
                mediaService = nil
                mediaCompletionTask?.cancel()
                mediaCompletionTask = nil
                if lifecycle.mediaExchangeID == exchangeID {
                    lifecycle.mediaEnded(exchangeID: exchangeID)
                }
            }
            throw error
        }
    }

    /// Releases only the media service that still owns the active exchange.
    private func mediaDidEnd(
        service: any WorldwideHostMediaService,
        exchangeID: String
    ) async {
        guard mediaService === service else { return }
        retirePreparedMediaOwner(service: service)
        let nativeStopIsUnconfirmed = await service.hasUnconfirmedNativeCaptureStop()
        guard mediaService === service else {
            logger.debug("A retired media completion was ignored")
            return
        }
        guard !isStopped else { return }
        if nativeStopIsUnconfirmed {
            let error = WorldwideHostCoordinatorError.nativeCaptureStopUnconfirmed
            logger.error(error.localizedDescription)
            await shutdown(throwing: error)
            return
        }
        mediaService = nil
        mediaCompletionTask = nil
        lifecycle.mediaEnded(exchangeID: exchangeID)
        publishPresentation(.pairedWaiting)
        logger.info("Worldwide media ended; the Mac remains available for the paired iPhone")
    }

    /// Retains media ownership until native screen teardown is confirmed.
    private func stopActiveMediaSession() async throws {
        mediaCompletionTask?.cancel()
        mediaCompletionTask = nil
        let service = mediaService
        let exchangeID = lifecycle.mediaExchangeID
        retirePreparedMediaOwner(service: service)
        await service?.stop()
        if let service, await service.hasUnconfirmedNativeCaptureStop() {
            let error = WorldwideHostCoordinatorError.nativeCaptureStopUnconfirmed
            logger.error(error.localizedDescription)
            await shutdown(throwing: error)
            throw error
        }
        if mediaService === service {
            mediaService = nil
            if let exchangeID, lifecycle.mediaExchangeID == exchangeID {
                lifecycle.mediaEnded(exchangeID: exchangeID)
            }
        }
    }

    /// Escalates a current bootstrap failure into full coordinator shutdown.
    private func fail(
        _ error: any Error,
        bootstrap: WorldwidePairingBootstrap
    ) async {
        guard pairingBootstrap === bootstrap, !isStopped else { return }
        logger.error("Worldwide host stopped: \(error.localizedDescription)")
        await shutdown(throwing: error)
    }

    /// Cancels child tasks, closes transports in dependency order, then flushes telemetry.
    @discardableResult
    private func shutdown(throwing error: (any Error)?) async -> Bool {
        guard !isStopped else {
            await waitForShutdownToFinish()
            return await retryRetainedMediaStopIfNeeded()
        }
        teardownDidBegin()
        isStopped = true
        preparedMediaOwner = nil
        runtimeCatalog.revoke()
        firstPairActivationIntent = nil
        catalogActionID = nil
        selectionEpoch = UUID()
        shutdownIsInProgress = true
        defer { finishShutdown() }
        lifecycle.stop()
        publishPresentation(.stopped)

        pairingTask?.cancel()
        pairingTask = nil
        pairingPresentationTask?.cancel()
        pairingPresentationTask = nil
        let availabilityTask = availabilityTask
        self.availabilityTask = nil
        availabilityGeneration = nil
        availabilityBinding = nil
        availabilityIsWaiting = false
        availabilityTask?.cancel()
        mediaCompletionTask?.cancel()
        mediaCompletionTask = nil

        let bootstrap = pairingBootstrap
        bootstrap?.checkpoint.revoke()
        pairingBootstrap = nil
        let availability = availabilityClient
        availabilityClient = nil
        let media = mediaService
        let retirement = retiringAvailability

        // Revoke media and restore audio routing before waiting on network transports. A wedged
        // WebSocket must never extend the interval in which capture callbacks remain authorized.
        await media?.stop()
        let nativeScreenStopIsUnconfirmed = if let media {
            await media.hasUnconfirmedNativeCaptureStop()
        } else {
            false
        }
        if !nativeScreenStopIsUnconfirmed, mediaService === media {
            mediaService = nil
        }
        async let bootstrapStop: Void = bootstrap?.stop() ?? ()
        async let availabilityStop: Void = availability?.close() ?? ()
        async let retiredAvailabilityStop: Void = retirement?.client?.close() ?? ()
        _ = await (bootstrapStop, availabilityStop, retiredAvailabilityStop)
        await retirement?.task?.value
        if retiringAvailability?.id == retirement?.id { retiringAvailability = nil }

        let terminalError: (any Error)? = error ?? (
            nativeScreenStopIsUnconfirmed
                ? WorldwideHostCoordinatorError.nativeCaptureStopUnconfirmed
                : nil
        )
        if let terminalError {
            _ = await connectionTelemetry.flush()
            completionContinuation.finish(throwing: terminalError)
        } else {
            recordConnectionTelemetry(.hostStopped, terminal: .success)
            _ = await connectionTelemetry.flush()
            completionContinuation.yield(())
            completionContinuation.finish()
        }
        return !nativeScreenStopIsUnconfirmed
    }

    private func pairingInvitationChanged(
        _ event: BelugaPairingInvitationEvent, bootstrap: WorldwidePairingBootstrap
    ) {
        guard runtimeCatalog.permits(.invitationChanged, [!isStopped, pairingBootstrap === bootstrap]) else { return }
        switch event {
        case .available(let invitation): publishPresentation(.inviting, invitation: invitation)
        case .hidden: publishPresentation(.inviting)
        }
    }

    private func publishPresentation(
        _ phase: BelugaHostPresentationPhase, invitation: BelugaPairingInvitation? = nil
    ) {
        currentPresentationPhase = phase
        currentInvitation = invitation
        presentationRevision += 1
        let ticket = try? phoneCatalogAction()
        let phones = BelugaPhoneCatalogPresentation(
            items: phoneCatalog?.records.map {
                BelugaPairedPhonePresentation(id: $0.remoteDeviceID, name: $0.remoteDisplayName,
                                              needsPairingRecovery: $0.pairingState != .active)
            } ?? [],
            selectedPhoneID: phoneCatalog?.selectedPhoneID,
            action: ticket,
            canAddPhone: ticket != nil && (phoneCatalog?.records.count ?? 0)
                < WorldwidePairedPhoneCatalogStore.maximumPhoneCount
        )
        presentation(BelugaHostPresentation(
            revision: presentationRevision, phase: phase,
            pairedPhoneName: pairedRecord?.remoteDisplayName, invitation: invitation, phones: phones,
            connectedMediaTarget: connectedMediaTarget
        ))
    }

    /// Retries an exact source retained by a failed native stop and preserves it on uncertainty.
    private func retryRetainedMediaStopIfNeeded() async -> Bool {
        guard let media = mediaService else { return true }
        retirePreparedMediaOwner(service: media)
        await media.stop()
        guard await media.hasUnconfirmedNativeCaptureStop() else {
            if mediaService === media {
                mediaService = nil
            }
            return true
        }
        return false
    }

    /// Joins the coordinator invocation that owns media and signaling teardown.
    private func waitForShutdownToFinish() async {
        guard shutdownIsInProgress else { return }
        await withCheckedContinuation { continuation in
            shutdownCompletionWaiters.append(continuation)
        }
    }

    /// Publishes full coordinator teardown before another owner can release process resources.
    private func finishShutdown() {
        shutdownIsInProgress = false
        let waiters = shutdownCompletionWaiters
        shutdownCompletionWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }
    }

    // MARK: - Privacy-preserving telemetry

    /// Records connection state using one-way references instead of raw pair/exchange IDs.
    private func recordConnectionTelemetry(
        _ stage: ConnectionTelemetryStage,
        generation: UUID? = nil,
        exchangeID: String? = nil,
        retryOrdinal: UInt16? = nil,
        delayMilliseconds: UInt64? = nil,
        failure: ConnectionTelemetryFailure? = nil,
        terminal: ConnectionTelemetryTerminal? = nil
    ) {
        let activeGeneration = generation ?? availabilityGeneration
        let attemptReference = activeGeneration.map {
            ConnectionTelemetryFingerprint.derive(domain: .attempt, uuid: $0)
        }
        let pairReference = pairedRecord.map {
            ConnectionTelemetryFingerprint.derive(domain: .pair, uuid: $0.pairID)
        }
        let exchangeReference = exchangeID.map {
            ConnectionTelemetryFingerprint.derive(
                domain: .exchange,
                bytes: Data($0.utf8)
            )
        }
        connectionTelemetry.record(
            ConnectionTelemetryDraft(
                role: .host,
                stage: stage,
                attemptReference: attemptReference,
                pairReference: pairReference,
                exchangeReference: exchangeReference,
                retryOrdinal: retryOrdinal,
                delayMilliseconds: delayMilliseconds,
                failure: failure,
                terminal: terminal
            )
        )
    }

    /// Maps rich local errors into the bounded, non-sensitive telemetry vocabulary.
    private func connectionTelemetryFailure(
        for error: any Error
    ) -> ConnectionTelemetryFailure {
        if error is CancellationError { return .transportCancellation }
        if let signaling = error as? RendezvousSignalingError {
            switch signaling {
            case .connectionClosed, .notConnected:
                return .connectionClosed
            case .connectionFailed:
                return .connectionFailed
            case .sendFailed:
                return .sendFailed
            case .invalidServerMessage, .eventBufferOverflow:
                return .protocolViolation
            case .invalidEndpoint, .alreadyConnected:
                return .unknown
            }
        }
        if let coordinator = error as? WorldwideHostCoordinatorError {
            switch coordinator {
            case .availabilityServer(.peerUnavailable):
                return .peerUnavailable
            case .availabilityServer(.roleConflict):
                return .roleConflict
            case .unexpectedAvailabilityPayload, .reconnectWithoutExchange:
                return .protocolViolation
            case .availabilityLoopEndedUnexpectedly:
                return .unexpectedLoopEnd
            case .nativeCaptureStopUnconfirmed:
                return .unknown
            case .invalidLifecycle, .pairingEndedBeforeCommit,
                 .activePairMissing, .availabilityServer:
                return .unknown
            }
        }
        if let core = error as? RemoteSessionCoreError,
           core == .authenticationFailed {
            return .authenticationFailed
        }
        return .unknown
    }
}

/// Fatal lifecycle, authentication-flow, and availability protocol failures.
enum WorldwideHostCoordinatorError: LocalizedError {
    case invalidLifecycle
    case pairingEndedBeforeCommit
    case activePairMissing
    case reconnectWithoutExchange
    case unexpectedAvailabilityPayload
    case availabilityServer(RendezvousServerError)
    case availabilityLoopEndedUnexpectedly
    case nativeCaptureStopUnconfirmed

    var errorDescription: String? {
        switch self {
        case .invalidLifecycle:
            "The worldwide host cannot be started in its current state."
        case .pairingEndedBeforeCommit:
            "Worldwide pairing ended before both devices committed."
        case .activePairMissing:
            "The active paired-iPhone record is unavailable."
        case .reconnectWithoutExchange:
            "The reconnect request is not bound to an active availability exchange."
        case .unexpectedAvailabilityPayload:
            "The paired iPhone sent an unexpected availability payload."
        case .availabilityServer(let error):
            switch error {
            case .peerUnavailable:
                "The paired iPhone is no longer available on this exchange."
            case .rateLimited:
                "The availability service rate-limited the Mac; retrying with backoff."
            case .roleConflict:
                "Another Mac availability connection still owns this paired-device channel."
            case .invitationUnavailable, .invitationExpired, .requestRejected:
                "The availability service rejected the Mac connection."
            }
        case .availabilityLoopEndedUnexpectedly:
            "The worldwide availability supervisor ended unexpectedly."
        case .nativeCaptureStopUnconfirmed:
            "Native screen or system-audio capture did not confirm shutdown; the worldwide host is " +
                "terminating instead of advertising another media session."
        }
    }

}

private extension PairedAvailabilitySignalingEvent {
    /// Whether this event proves the current socket has a valid host role at the Worker.
    var validatesHostAvailability: Bool {
        switch self {
        case .waiting, .ready:
            true
        case .signal, .peerLeft, .serverError:
            false
        }
    }
}
