import Foundation
import Observation

@MainActor
@Observable
final class BackendLifecycleModel {
    private let backend: any EngineBackend
    private let engineInstaller: (any EngineInstalling)?
    private let serviceManager: (any ServiceLifecycleManaging)?
    private let serviceTester: (any ServiceConnectionTesting)?
    private let systemProxyClient: any SystemProxyClient
    private let systemProxyOperations: any TargetSystemProxyOperating
    private let runtimeOperations: any TargetRuntimeOperating
    private let connectionOperations: any TargetConnectionOperating
    private let runtimeObservationOperations: any TargetRuntimeObserving
    private let runtimeConnectionProvider: (any RuntimeConnectionProviding)?
    private let runtimeLogProvider: (any RuntimeLogProviding)?
    private var operationTask: Task<Void, Never>?
    private var observationTask: Task<Void, Never>?
    private var observationRuntimeGeneration: Int?
    private var connectionObservers: Set<UUID> = []
    private let legacyConnectionObserver = UUID()
    private var observesConnectionDetails: Bool { !connectionObservers.isEmpty }
    private var observationTaskID: UUID?
    private var logObservers: Set<UUID> = []
    private let legacyLogObserver = UUID()
    private var observesLogs: Bool { !logObservers.isEmpty }
    private var trafficHistoryModel = RuntimeTrafficHistory()
    private let hostNetworkSafetyMode: HostNetworkSafetyMode
    private let serviceRegistrationStatusProvider: @Sendable () -> ServiceInstallationState
    private let registerService: @Sendable () throws -> Void
    private let unregisterService: @Sendable () throws -> Void
    private let cancellationReconciliationTimeout = Duration.milliseconds(250)

    private(set) var tunnelSelected = false
    private(set) var tunnelError: TunnelError?
    private(set) var status: BackendStatus
    private(set) var serviceInstallation: ServiceInstallationState
    private(set) var xpcState: XPCConnectionState
    private(set) var lifecycleState: BackendLifecycleState
    private(set) var error: BackendError?
    private(set) var pingResult: String?
    private(set) var systemProxyStatus = SystemProxyStatus.disabled
    private(set) var hasAuthoritativeSystemProxyStatus = false
    private(set) var runtimeObservation = RuntimeObservation.stopped
    private(set) var trafficHistory: [RuntimeTrafficSample] = []
    private(set) var runtimeConnections = RuntimeConnectionObservation.stopped
    private(set) var runtimeLogState: RuntimeObservationState = .stopped
    private(set) var runtimeLogEntries: [RuntimeLogEntry] = []
    /// Changes only when the non-sensitive identity of the effective engine runtime changes.
    /// Profiles use this to discard transient observations made against a prior runtime.
    private(set) var runtimeChangeGeneration = 0

    init(
        backend: any EngineBackend = SingBoxBackend(),
        systemProxyClient: any SystemProxyClient = TargetServiceXPCClient(),
        systemProxyOperations: (any TargetSystemProxyOperating)? = nil,
        runtimeOperations: (any TargetRuntimeOperating)? = nil,
        connectionOperations: (any TargetConnectionOperating)? = nil,
        runtimeObservationOperations: any TargetRuntimeObserving = UnavailableRuntimeObservationProvider(),
        runtimeConnectionProvider: (any RuntimeConnectionProviding)? = nil,
        runtimeLogProvider: (any RuntimeLogProviding)? = nil,
        hostNetworkSafetyMode: HostNetworkSafetyMode = TargetValidationPolicy.hostNetworkSafetyMode,
        serviceRegistrationStatusProvider: @escaping @Sendable () -> ServiceInstallationState = {
            TargetServiceRegistration.status
        },
        registerService: @escaping @Sendable () throws -> Void = {
            try TargetServiceRegistration.register()
        },
        unregisterService: @escaping @Sendable () throws -> Void = {
            try TargetServiceRegistration.unregister()
        }
    ) {
        self.backend = backend
        self.engineInstaller = backend as? any EngineInstalling
        self.serviceManager = backend as? any ServiceLifecycleManaging
        self.serviceTester = backend as? any ServiceConnectionTesting
        self.systemProxyClient = systemProxyClient
        let resolvedSystemProxyOperations = systemProxyOperations ?? TargetSystemProxyOperations(client: systemProxyClient)
        self.systemProxyOperations = resolvedSystemProxyOperations
        let resolvedRuntimeOperations = runtimeOperations ?? TargetRuntimeOperations(
            backend: backend,
            systemProxyClient: systemProxyClient,
            systemProxyOperations: resolvedSystemProxyOperations,
            hostNetworkSafetyMode: hostNetworkSafetyMode
        )
        self.runtimeOperations = resolvedRuntimeOperations
        self.connectionOperations = connectionOperations
            ?? (resolvedRuntimeOperations as? any TargetConnectionOperating)
            ?? UnavailableTargetConnectionOperations()
        self.runtimeObservationOperations = runtimeObservationOperations
        self.runtimeConnectionProvider = runtimeConnectionProvider ?? (backend as? any RuntimeConnectionProviding)
        self.runtimeLogProvider = runtimeLogProvider ?? (backend as? any RuntimeLogProviding)
        self.hostNetworkSafetyMode = hostNetworkSafetyMode
        self.serviceRegistrationStatusProvider = serviceRegistrationStatusProvider
        self.registerService = registerService
        self.unregisterService = unregisterService
        self.status = .mockDefault
        self.serviceInstallation = serviceRegistrationStatusProvider()
        self.xpcState = .unknown
        self.lifecycleState = .stopped
        self.error = nil
        self.pingResult = nil
    }

    var isBusy: Bool {
        operationTask != nil
    }

    var isEngineRunning: Bool {
        status.engineState == .running
    }

    var canInstallEngine: Bool { !isBusy && status.engineInstallation != .installed }

    var canSelectTunnel: Bool {
        !isBusy && !isEngineRunning && (tunnelSelected || (hostNetworkSafetyMode.permitsNetworkWrites
            && serviceInstallation == .enabled && backend is any TunnelStarting
            && systemProxyStatus.isSafeForServiceRemoval))
    }

    func selectTunnel(_ selected: Bool) {
        guard canSelectTunnel else { return }
        tunnelSelected = selected
        tunnelError = nil
    }

    var canStart: Bool {
        !isBusy
            && status.engineInstallation == .installed
            && status.engineState == .stopped
            && status.hasSelectedValidProfile
    }

    var canStop: Bool {
        !isBusy && (status.engineState == .running
            || (hostNetworkSafetyMode.permitsNetworkWrites
                && (systemProxyStatus.state != .disabled || systemProxyStatus.hasRecoverySnapshot)))
    }

    var canRestart: Bool { canStop && status.restartRequired }

    var backendStateKey: String { "backend.status.sing-box" }
    var engineInstallationKey: String { status.engineInstallation.localizedKey }
    var engineStateKey: String { status.engineState.localizedKey }
    var serviceInstallationKey: String { serviceInstallation.localizedKey }
    var xpcStateKey: String { xpcState.localizedKey }
    var errorKey: String? { error?.localizedKey }
    var systemProxyStateKey: String { systemProxyStatus.state.localizedKey }
    var systemProxyErrorKey: String? { systemProxyStatus.error?.localizedKey }
    var canEnableSystemProxy: Bool {
        !status.tunnelActive && hostNetworkSafetyMode.permitsNetworkWrites && !isBusy && lifecycleState == .running && systemProxyStatus.state != .enabled
    }
    var canDisableSystemProxy: Bool {
        hostNetworkSafetyMode.permitsNetworkWrites && !isBusy && [.enabled, .recoveryRequired, .failed].contains(systemProxyStatus.state)
    }
    var systemProxyRecoveryCapability: SystemProxyRecoveryCapability {
        systemProxyStatus.recoveryCapability(
            hostNetworkSafetyMode: hostNetworkSafetyMode,
            isOperationInProgress: isBusy
        )
    }
    var canRecoverSystemProxy: Bool { systemProxyRecoveryCapability.isAvailable }
    /// Service registration is independent from host-network changes. Keep it
    /// available in Host Safe Mode so a user can approve and repair the bundled
    /// daemon without enabling proxy, DNS, route, firewall, or TUN operations.
    var canManageService: Bool { !isBusy }
    var canRemoveService: Bool {
        canManageService && !status.tunnelActive
            && serviceInstallation != .notRegistered
            && hasAuthoritativeSystemProxyStatus
            && systemProxyStatus.isSafeForServiceRemoval
    }
    var safeModeKey: String { "host-safety.status.safe" }
    var isHostSafeMode: Bool { !hostNetworkSafetyMode.permitsNetworkWrites }
    var isUTMValidationMode: Bool { hostNetworkSafetyMode == .authorizedNetworkTest }

    func refresh() {
        guard !isBusy else { return }
        operationTask = Task { [weak self, backend] in
            do {
                let engineStatus = try await backend.queryStatus()
                try Task.checkCancellation()
                self?.applyAuthoritativeEngineStatus(engineStatus)
                await self?.refreshServiceStatus()
                await self?.loadSystemProxyStatus()
                try Task.checkCancellation()
                self?.error = nil
                self?.lifecycleState = .settled(from: engineStatus)
                self?.updateObservationLifecycle(for: engineStatus)
                self?.operationTask = nil
            } catch is CancellationError {
                await self?.finishCancellation(afterReconciling: backend)
            } catch let error as BackendError {
                self?.finish(with: error)
            } catch {
                self?.finish(with: .serviceUnavailable)
            }
        }
    }

    func refreshSystemProxyStatus() {
        guard !isBusy else { return }
        operationTask = Task { [weak self] in
            await self?.loadSystemProxyStatus()
            guard !Task.isCancelled else { return }
            self?.operationTask = nil
        }
    }

    func installService() {
        guard canManageService else { return }
        operationTask = Task { [weak self] in
            do {
                try self?.registerService()
                self?.serviceInstallation = self?.serviceRegistrationStatusProvider() ?? .error
                self?.operationTask = nil
            } catch let error as BackendError {
                self?.finish(with: error)
            } catch {
                self?.finish(with: .serviceRegistrationFailed)
            }
        }
    }

    func installEngine() {
        guard let engineInstaller else {
            finish(with: .engineInstallationFailed)
            return
        }
        error = nil
        run { _ in
            try await engineInstaller.installEngine()
        }
    }

    func validateConfiguration() {
        error = nil
        run { backend in
            try await backend.validateConfiguration(XPCConfigurationRequest(profileName: "Local Direct"))
            return try await backend.queryStatus()
        }
    }

    func removeService() {
        guard canManageService else { return }
        operationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.systemProxyOperations.removeService(
                    unregisterService: self.unregisterService,
                    serviceStatus: self.serviceRegistrationStatusProvider
                )
                self.systemProxyStatus = result.systemProxyStatus
                self.hasAuthoritativeSystemProxyStatus = true
                self.serviceInstallation = result.serviceInstallation
                self.operationTask = nil
            } catch let error as TargetSystemProxyOperationError {
                if error.operationError == .statusUnavailable {
                    var unavailableStatus = error.reconciledStatus.preservingRecoveryEvidenceWhileStatusIsUnavailable()
                    unavailableStatus.hasRecoverySnapshot = unavailableStatus.hasRecoverySnapshot || self.systemProxyStatus.hasRecoverySnapshot
                    self.systemProxyStatus = unavailableStatus
                    self.hasAuthoritativeSystemProxyStatus = false
                } else {
                    self.systemProxyStatus = error.reconciledStatus
                    self.hasAuthoritativeSystemProxyStatus = true
                }
                self.operationTask = nil
                return
            } catch let error as BackendError {
                self.finish(with: error)
            } catch {
                self.systemProxyStatus = self.systemProxyStatus.preservingRecoveryEvidenceWhileStatusIsUnavailable()
                self.hasAuthoritativeSystemProxyStatus = false
                self.operationTask = nil
                return
            }
        }
    }

    func enableSystemProxy() {
        guard canEnableSystemProxy else { return }
        systemProxyStatus = SystemProxyStatus(state: .enabling, engineReachable: true, affectedServiceCount: 0, error: nil)
        operationTask = Task { [weak self] in
            do {
                let status = try await self?.systemProxyOperations.enable()
                guard !Task.isCancelled, let status else { return }
                self?.systemProxyStatus = status
                self?.hasAuthoritativeSystemProxyStatus = true
                self?.operationTask = nil
            } catch let error as TargetSystemProxyOperationError {
                self?.finishSystemProxyFailure(error)
            } catch {
                self?.finishUnknownSystemProxyFailure()
            }
        }
    }

    func disableSystemProxy() {
        guard canDisableSystemProxy else { return }
        systemProxyStatus = SystemProxyStatus(
            state: .disabling,
            engineReachable: systemProxyStatus.engineReachable,
            affectedServiceCount: systemProxyStatus.affectedServiceCount,
            error: nil,
            hasRecoverySnapshot: systemProxyStatus.hasRecoverySnapshot
        )
        operationTask = Task { [weak self] in
            do {
                let status = try await self?.systemProxyOperations.disable()
                guard !Task.isCancelled, let status else { return }
                self?.systemProxyStatus = status
                self?.hasAuthoritativeSystemProxyStatus = true
                self?.operationTask = nil
            } catch let error as TargetSystemProxyOperationError {
                self?.finishSystemProxyFailure(error)
            } catch {
                self?.finishUnknownSystemProxyFailure()
            }
        }
    }

    func recoverSystemProxy() {
        guard canRecoverSystemProxy else { return }
        systemProxyStatus = SystemProxyStatus(
            state: .recoveryRequired,
            engineReachable: systemProxyStatus.engineReachable,
            affectedServiceCount: systemProxyStatus.affectedServiceCount,
            error: systemProxyStatus.error,
            hasRecoverySnapshot: systemProxyStatus.hasRecoverySnapshot
        )
        operationTask = Task { [weak self] in
            do {
                let status = try await self?.systemProxyOperations.recover()
                guard !Task.isCancelled, let status else { return }
                self?.systemProxyStatus = status
                self?.hasAuthoritativeSystemProxyStatus = true
                self?.operationTask = nil
            } catch let error as TargetSystemProxyOperationError {
                self?.finishSystemProxyFailure(error)
            } catch {
                self?.finishUnknownSystemProxyFailure()
            }
        }
    }

    /* Legacy service-backed engine support remains available to alternative backends. */
    private func removeServiceUsingBackend() {
        guard let serviceManager else {
            finish(with: .serviceUnavailable)
            return
        }
        error = nil
        run { _ in
            try await serviceManager.removeService()
        }
    }

    func pingService() {
        guard let serviceTester else {
            finish(with: .serviceUnavailable)
            return
        }
        error = nil
        operationTask = Task { [weak self] in
            do {
                let result = try await serviceTester.pingService()
                guard !Task.isCancelled else { return }
                self?.finishPing(with: result)
            } catch let error as BackendError {
                self?.finish(with: error)
            } catch {
                self?.finish(with: .serviceUnavailable)
            }
        }
    }

    private func connectTunnel(restart: Bool) {
        guard let starter = backend as? any TunnelStarting, hostNetworkSafetyMode.permitsNetworkWrites else {
            tunnelError = .unavailable
            return
        }
        lifecycleState = .starting
        tunnelError = nil
        error = nil
        operationTask = Task { [weak self, backend, runtimeOperations] in
            guard let self else { return }
            do {
                if restart {
                    let stopped = try await runtimeOperations.stopEngineSafely()
                    applyAuthoritativeEngineStatus(stopped.engineStatus)
                }
                await loadSystemProxyStatus()
                guard hasAuthoritativeSystemProxyStatus, systemProxyStatus.isSafeForServiceRemoval else {
                    throw TunnelError.conflict
                }
                try Task.checkCancellation()
                let updated = try await starter.startTunnel { [weak self] failure in
                    Task { @MainActor in
                        guard let self else { return }
                        self.tunnelError = failure
                        self.status.tunnelActive = false
                        self.refresh()
                    }
                }
                finish(with: updated)
            } catch {
                let actual = try? await backend.queryStatus()
                if let actual { applyAuthoritativeEngineStatus(actual) }
                if let failure = error as? BackendError { finish(with: failure) }
                else {
                    if !(error is CancellationError) { tunnelError = error as? TunnelError ?? .unavailable }
                    lifecycleState = .settled(from: status)
                    operationTask = nil
                }
            }
        }
    }

    func start() {
        guard canStart else { return }
        if tunnelSelected { connectTunnel(restart: false); return }
        do {
            lifecycleState = try BackendLifecycleState.begin(.start, from: lifecycleState)
            error = nil
        } catch let error as BackendError {
            self.error = error
            lifecycleState = .failed(error)
            return
        } catch {
            finish(with: .serviceUnavailable)
            return
        }
        let connectionOperations = connectionOperations
        operationTask = Task { [weak self, backend] in
            do {
                let result = try await connectionOperations.connect()
                if Task.isCancelled {
                    await self?.finishCancellation(afterReconciling: backend)
                    return
                }
                self?.systemProxyStatus = result.systemProxyStatus
                self?.hasAuthoritativeSystemProxyStatus = true
                self?.finish(with: result.engineStatus)
            } catch is CancellationError {
                await self?.finishCancellation(afterReconciling: backend)
            } catch let error as TargetConnectionOperationError {
                self?.finishConnectionFailure(error)
            } catch let error as BackendError {
                self?.finish(with: error)
            } catch {
                self?.finish(with: .serviceUnavailable)
            }
        }
    }

    func stop() {
        guard !isBusy else { return }
        guard status.engineState == .running
                || (hostNetworkSafetyMode.permitsNetworkWrites
                    && (systemProxyStatus.state != .disabled || systemProxyStatus.hasRecoverySnapshot)) else {
            finish(with: .invalidLifecycleTransition)
            return
        }
        lifecycleState = .stopping
        error = nil
        let connectionOperations = connectionOperations
        operationTask = Task { [weak self, backend] in
            do {
                let result = try await connectionOperations.disconnect()
                if Task.isCancelled {
                    await self?.finishCancellation(afterReconciling: backend)
                    return
                }
                if let proxyStatus = result.systemProxyStatus {
                    self?.systemProxyStatus = proxyStatus
                    self?.hasAuthoritativeSystemProxyStatus = true
                }
                self?.finish(with: result.engineStatus)
            } catch is CancellationError {
                await self?.finishCancellation(afterReconciling: backend)
            } catch let error as BackendError {
                await self?.finishStopFailure(afterReconciling: backend, error: error)
            } catch {
                await self?.finishStopFailure(afterReconciling: backend, error: .serviceUnavailable)
            }
        }
    }

    func restartWithCurrentProfile() {
        guard canRestart else { return }
        if status.tunnelActive { connectTunnel(restart: true); return }
        lifecycleState = .stopping
        error = nil
        let backend = backend
        let connectionOperations = connectionOperations
        operationTask = Task { [weak self] in
            do {
                let startResult = try await connectionOperations.restart()
                if Task.isCancelled {
                    await self?.finishCancellation(afterReconciling: backend)
                    return
                }
                self?.systemProxyStatus = startResult.systemProxyStatus
                self?.hasAuthoritativeSystemProxyStatus = true
                self?.finish(with: startResult.engineStatus)
            } catch is CancellationError {
                await self?.finishCancellation(afterReconciling: backend)
            } catch let error as TargetConnectionOperationError {
                self?.finishConnectionFailure(error)
            } catch let error as BackendError {
                await self?.finishStopFailure(afterReconciling: backend, error: error)
            } catch {
                await self?.finishStopFailure(afterReconciling: backend, error: .serviceUnavailable)
            }
        }
    }

    private func startUsingBackend() {
        begin(.stop) { backend in
            try await backend.startEngine()
        }
    }

    func cancelCurrentOperation() {
        operationTask?.cancel()
    }

    func prepareForApplicationTermination() async -> Bool {
        observationTask?.cancel()
        observationTask = nil
        operationTask?.cancel()
        if let operationTask {
            await operationTask.value
            self.operationTask = nil
        }

        guard status.engineState == .running
                || systemProxyStatus.state != .disabled
                || systemProxyStatus.hasRecoverySnapshot else { return true }
        do {
            let result = try await runtimeOperations.stopEngineSafely()
            applyAuthoritativeEngineStatus(result.engineStatus)
            if let proxyStatus = result.systemProxyStatus {
                systemProxyStatus = proxyStatus
            }
            lifecycleState = .settled(from: result.engineStatus)
            return result.engineStatus.engineState == .stopped
                && systemProxyStatus.state == .disabled
                && !systemProxyStatus.hasRecoverySnapshot
        } catch let backendError as BackendError {
            error = backendError
            return false
        } catch {
            self.error = .serviceUnavailable
            return false
        }
    }

    func setConnectionObservationActive(_ active: Bool, consumerID: UUID? = nil) {
        let wasActive = observesConnectionDetails
        let id = consumerID ?? legacyConnectionObserver
        if active { connectionObservers.insert(id) } else { connectionObservers.remove(id) }
        guard wasActive != observesConnectionDetails else { return }
        if !observesConnectionDetails {
            runtimeConnections = .stopped
            return
        }
        runtimeConnections = status.engineState == .running ? .loading : .stopped
        updateObservationLifecycle(for: status)
    }

    func setLogObservationActive(_ active: Bool, consumerID: UUID? = nil) {
        let wasActive = observesLogs
        let id = consumerID ?? legacyLogObserver
        if active { logObservers.insert(id) } else { logObservers.remove(id) }
        guard wasActive != observesLogs else { return }
        if !observesLogs {
            runtimeLogState = .stopped
            runtimeLogEntries = []
            return
        }
        runtimeLogState = status.engineState == .running ? .loading : .stopped
        updateObservationLifecycle(for: status)
    }

    func clearRuntimeLogs() {
        guard let runtimeLogProvider else { return }
        let generation = runtimeChangeGeneration
        Task { [weak self] in
            await runtimeLogProvider.clearRuntimeLogs()
            let entries = await runtimeLogProvider.runtimeLogs()
            guard !Task.isCancelled,
                  self?.runtimeChangeGeneration == generation,
                  self?.observesLogs == true else { return }
            self?.runtimeLogEntries = entries
        }
    }

    func applyAutomationEngineStatus(_ engineStatus: BackendStatus) {
        guard !isBusy else { return }
        applyAuthoritativeEngineStatus(engineStatus)
        lifecycleState = .settled(from: engineStatus)
        error = nil
        updateObservationLifecycle(for: engineStatus)
    }

    func applyAutomationSystemProxyStatus(_ proxyStatus: SystemProxyStatus) {
        guard !isBusy else { return }
        systemProxyStatus = proxyStatus
        hasAuthoritativeSystemProxyStatus = proxyStatus.error != .statusUnavailable
    }

    private func begin(
        _ operation: BackendOperation,
        action: @escaping @Sendable (any EngineBackend) async throws -> BackendStatus
    ) {
        guard operationTask == nil else { return }
        do {
            lifecycleState = try BackendLifecycleState.begin(operation, from: lifecycleState)
            error = nil
        } catch let error as BackendError {
            self.error = error
            lifecycleState = .failed(error)
            return
        } catch {
            self.error = .serviceUnavailable
            lifecycleState = .failed(.serviceUnavailable)
            return
        }

        run(action)
    }

    private func run(
        _ action: @escaping @Sendable (any EngineBackend) async throws -> BackendStatus
    ) {
        let backend = backend
        operationTask = Task { [weak self] in
            do {
                let updatedStatus = try await action(backend)
                if Task.isCancelled {
                    await self?.finishCancellation(afterReconciling: backend)
                    return
                }
                self?.finish(with: updatedStatus)
            } catch is CancellationError {
                await self?.finishCancellation(afterReconciling: backend)
            } catch let error as BackendError {
                self?.finish(with: error)
            } catch {
                self?.finish(with: .serviceUnavailable)
            }
        }
    }

    private func finish(with updatedStatus: BackendStatus) {
        applyAuthoritativeEngineStatus(updatedStatus)
        error = nil
        lifecycleState = .settled(from: updatedStatus)
        operationTask = nil
        updateObservationLifecycle(for: updatedStatus)
    }

    private func finish(with error: BackendError) {
        self.error = error
        if error == .serviceRegistrationFailed {
            serviceInstallation = .error
        }
        lifecycleState = .failed(error)
        operationTask = nil
    }

    private func finishConnectionFailure(_ connectionError: TargetConnectionOperationError) {
        applyAuthoritativeEngineStatus(connectionError.engineStatus)
        systemProxyStatus = connectionError.systemProxyStatus
        hasAuthoritativeSystemProxyStatus = connectionError.systemProxyStatus.error != .statusUnavailable
        error = .serviceUnavailable
        lifecycleState = .failed(.serviceUnavailable)
        operationTask = nil
        updateObservationLifecycle(for: connectionError.engineStatus)
    }

    private func finishPing(with result: String) {
        pingResult = result
        operationTask = nil
    }

    private func finishCancellation(afterReconciling backend: any EngineBackend) async {
        if let currentStatus = await reconciledStatus(from: backend) {
            applyAuthoritativeEngineStatus(currentStatus)
            lifecycleState = .settled(from: currentStatus)
        } else {
            lifecycleState = .failed(.operationCancelled)
        }
        if hostNetworkSafetyMode.permitsNetworkWrites {
            await loadSystemProxyStatus()
        }
        error = .operationCancelled
        operationTask = nil
        updateObservationLifecycle(for: status)
    }

    private func finishStopFailure(afterReconciling backend: any EngineBackend, error: BackendError) async {
        if let currentStatus = await reconciledStatus(from: backend) {
            applyAuthoritativeEngineStatus(currentStatus)
            lifecycleState = .settled(from: currentStatus)
        } else {
            lifecycleState = .failed(error)
        }
        if hostNetworkSafetyMode.permitsNetworkWrites {
            await loadSystemProxyStatus()
        }
        self.error = error
        operationTask = nil
        updateObservationLifecycle(for: status)
    }

    private func reconciledStatus(from backend: any EngineBackend) async -> BackendStatus? {
        let timeout = cancellationReconciliationTimeout
        let reconciliation = Task.detached { () -> BackendStatus? in
            let results = AsyncStream<BackendStatus?> { continuation in
                Task.detached {
                    do {
                        continuation.yield(try await backend.queryStatus())
                        continuation.finish()
                    } catch {
                        // The timeout below is authoritative when status cannot be read.
                    }
                }
                Task.detached {
                    do {
                        try await Task.sleep(for: timeout)
                        continuation.yield(nil)
                        continuation.finish()
                    } catch {
                        continuation.finish()
                    }
                }
            }
            var iterator = results.makeAsyncIterator()
            return await iterator.next() ?? nil
        }
        return await reconciliation.value
    }

    private func applyAuthoritativeEngineStatus(_ updatedStatus: BackendStatus) {
        let previousIdentity = EffectiveRuntimeIdentity(status: status)
        let updatedIdentity = EffectiveRuntimeIdentity(status: updatedStatus)
        status = updatedStatus
        if previousIdentity != updatedIdentity {
            runtimeChangeGeneration &+= 1
            resetTrafficHistory()
            runtimeConnections = updatedStatus.engineState == .running ? .loading : .stopped
            runtimeLogEntries = []
            runtimeLogState = updatedStatus.engineState == .running ? .loading : .stopped
        }
    }

    private struct EffectiveRuntimeIdentity: Equatable {
        let engineState: EngineState
        let runningProfileID: UUID?
        let runningProfileRevision: Int?
        let enginePort: Int?

        init(status: BackendStatus) {
            engineState = status.engineState
            runningProfileID = status.runningProfileID
            runningProfileRevision = status.runningProfileRevision
            enginePort = status.enginePort
        }
    }

    private func refreshServiceStatus() async {
        let installation = serviceRegistrationStatusProvider()
        serviceInstallation = installation
        guard installation == .enabled else {
            xpcState = .unknown
            return
        }
        do {
            _ = try await systemProxyClient.ping()
            xpcState = ServiceConnectionAssessment.xpcState(registration: installation, xpcReachable: true)
        } catch {
            xpcState = ServiceConnectionAssessment.xpcState(registration: installation, xpcReachable: false)
        }
    }

    private func loadSystemProxyStatus() async {
        do {
            systemProxyStatus = try await systemProxyOperations.queryStatus()
            hasAuthoritativeSystemProxyStatus = true
        } catch let error as TargetSystemProxyOperationError {
            if error.reconciledStatus.isSafeForServiceRemoval {
                var unavailableStatus = error.reconciledStatus.preservingRecoveryEvidenceWhileStatusIsUnavailable()
                unavailableStatus.hasRecoverySnapshot = unavailableStatus.hasRecoverySnapshot || systemProxyStatus.hasRecoverySnapshot
                systemProxyStatus = unavailableStatus
            } else {
                systemProxyStatus = error.reconciledStatus
            }
            hasAuthoritativeSystemProxyStatus = false
        } catch {
            systemProxyStatus = systemProxyStatus.preservingRecoveryEvidenceWhileStatusIsUnavailable()
            hasAuthoritativeSystemProxyStatus = false
        }
    }

    private func finishSystemProxyFailure(_ failure: TargetSystemProxyOperationError) {
        var status = failure.reconciledStatus
        if status.error == nil {
            status.error = failure.operationError
        }
        systemProxyStatus = status
        hasAuthoritativeSystemProxyStatus = status.error != .statusUnavailable
        operationTask = nil
    }

    private func finishUnknownSystemProxyFailure() {
        systemProxyStatus = systemProxyStatus.preservingRecoveryEvidenceWhileStatusIsUnavailable()
        hasAuthoritativeSystemProxyStatus = false
        operationTask = nil
    }

    private func updateObservationLifecycle(for status: BackendStatus) {
        guard status.engineState == .running else {
            observationTask?.cancel()
            observationTask = nil
            observationRuntimeGeneration = nil
            runtimeObservation = .stopped
            resetTrafficHistory()
            runtimeConnections = .stopped
            runtimeLogEntries = []
            runtimeLogState = .stopped
            return
        }
        let generation = runtimeChangeGeneration
        if observationRuntimeGeneration != generation {
            observationTask?.cancel()
            observationTask = nil
            observationRuntimeGeneration = generation
            resetTrafficHistory()
            runtimeConnections = observesConnectionDetails ? .loading : .stopped
            runtimeLogEntries = []
            runtimeLogState = observesLogs ? .loading : .stopped
        }
        guard observationTask == nil else { return }
        runtimeObservation = .loading
        let operations = runtimeObservationOperations
        let connectionProvider = runtimeConnectionProvider
        let logProvider = runtimeLogProvider
        let taskID = UUID()
        observationTaskID = taskID
        observationTask = Task { [weak self] in
            defer {
                if self?.observationTaskID == taskID {
                    self?.observationTask = nil
                    self?.observationTaskID = nil
                    self?.observationRuntimeGeneration = nil
                }
            }
            while !Task.isCancelled {
                let activity = await operations.readActivity()
                let observation = activity.summary
                guard !Task.isCancelled, let self,
                      self.runtimeChangeGeneration == generation else { return }
                self.runtimeObservation = observation
                self.appendTrafficSample(observation)
                if self.observesConnectionDetails {
                    if let snapshot = activity.snapshot {
                        self.runtimeConnections = .init(
                            state: .available, connections: snapshot.connections, observedAt: observation.observedAt,
                            totalConnectionCount: snapshot.totals.activeConnectionCount
                        )
                    } else if let connectionProvider {
                        let availability = await connectionProvider.runtimeConnectionAvailability()
                        guard !Task.isCancelled, self.runtimeChangeGeneration == generation else { return }
                        if self.observesConnectionDetails {
                            if availability != .loading {
                                self.runtimeConnections = availability == .stopped ? .stopped : .unavailable
                            } else {
                                let connections = await connectionProvider.currentRuntimeConnections()
                                guard !Task.isCancelled, self.runtimeChangeGeneration == generation else { return }
                                if self.observesConnectionDetails {
                                    self.runtimeConnections = connections.map {
                                        .init(state: .available, connections: $0, observedAt: .now)
                                    } ?? .unavailable
                                }
                            }
                        }
                    }
                }
                if self.observesLogs, let logProvider {
                    let availability = await logProvider.runtimeLogAvailability()
                    guard !Task.isCancelled, self.runtimeChangeGeneration == generation else { return }
                    if self.observesLogs {
                        let entries = availability == .available ? await logProvider.runtimeLogs() : []
                        guard !Task.isCancelled, self.runtimeChangeGeneration == generation else { return }
                        if self.observesLogs {
                            self.runtimeLogState = availability
                            if self.runtimeLogEntries != entries { self.runtimeLogEntries = entries }
                        }
                    }
                }
                if observation.state == .stopped { return }
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
            }
        }
    }

    private func appendTrafficSample(_ observation: RuntimeObservation) {
        trafficHistoryModel.append(observation)
        trafficHistory = trafficHistoryModel.samples
    }

    private func resetTrafficHistory() {
        trafficHistoryModel.reset()
        trafficHistory = []
    }
}
