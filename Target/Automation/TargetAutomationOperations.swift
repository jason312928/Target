import Foundation
import TargetCore

actor TargetAutomationOperations {
    private struct SystemProxyStatusRead {
        let status: SystemProxyStatus?
        let isAuthoritative: Bool
    }

    private let profileStore: ProfileStore
    private let subscriptionOperations: TargetSubscriptionOperations
    private let policyOperations: any TargetPolicyOperating
    private let smartOperations: any SmartApplicationOperating
    private let smartAuto: SmartAutoSwitchCoordinator?
    private let backend: any EngineBackend
    private let serviceClient: any SystemProxyClient
    private let systemProxyOperations: any TargetSystemProxyOperating
    private let runtimeOperations: any TargetRuntimeOperating
    private let connectionOperations: any TargetConnectionOperating
    private let runtimeObservationOperations: any TargetRuntimeObserving
    private let hostNetworkSafetyMode: HostNetworkSafetyMode
    private let engineStatusObserver: (@Sendable (BackendStatus) async -> Void)?
    private let systemProxyStatusObserver: (@Sendable (SystemProxyStatus) async -> Void)?

    init(
        profileStore: ProfileStore = ProfileStore(),
        subscriptionFetcher: any ProfileSubscriptionFetching = SecureSubscriptionFetcher(),
        policyOperations: (any TargetPolicyOperating)? = nil,
        backend: any EngineBackend = SingBoxBackend(),
        serviceClient: any SystemProxyClient = TargetServiceXPCClient(),
        systemProxyOperations: (any TargetSystemProxyOperating)? = nil,
        runtimeOperations: (any TargetRuntimeOperating)? = nil,
        connectionOperations: (any TargetConnectionOperating)? = nil,
        runtimeObservationOperations: any TargetRuntimeObserving = UnavailableRuntimeObservationProvider(),
        hostNetworkSafetyMode: HostNetworkSafetyMode = TargetValidationPolicy.hostNetworkSafetyMode,
        smartOperations: (any SmartApplicationOperating)? = nil,
        smartAuto: SmartAutoSwitchCoordinator? = nil,
        engineStatusObserver: (@Sendable (BackendStatus) async -> Void)? = nil,
        systemProxyStatusObserver: (@Sendable (SystemProxyStatus) async -> Void)? = nil
    ) {
        self.smartAuto = smartAuto
        self.profileStore = profileStore
        self.subscriptionOperations = TargetSubscriptionOperations(store: profileStore, fetcher: subscriptionFetcher)
        let resolvedPolicy = policyOperations ?? TargetPolicyOperations(profileStore: profileStore,
            runtimeEvidenceProvider: (backend as? any PolicyRuntimeEvidenceProviding) ?? StoppedPolicyRuntimeEvidenceProvider())
        self.policyOperations = resolvedPolicy
        if let smartOperations {
            self.smartOperations = smartOperations
        } else {
            let shadow = SmartPolicyShadowOperations(
                catalogReader: PolicyCatalogOperation(profileStore: profileStore),
                runtime: (backend as? any SmartShadowRuntimeReading) ?? UnavailableSmartShadowRuntime()
            )
            let smartApply = SmartPolicyApplyOperations(evaluator: shadow, policy: resolvedPolicy)
            let continuity = SmartContinuityOperations(
                runtime: (backend as? any SmartContinuityRuntimeReading) ?? UnavailableSmartContinuityRuntime()
            )
            let continuityApply = SmartContinuityApplyOperations(
                continuity: continuity, smartApply: smartApply, policy: resolvedPolicy
            )
            self.smartOperations = TargetSmartApplicationOperations(
                shadow: shadow, smartApply: smartApply, continuity: continuity, continuityApply: continuityApply
            )
        }
        self.backend = backend
        self.serviceClient = serviceClient
        let resolvedSystemProxyOperations = systemProxyOperations ?? TargetSystemProxyOperations(client: serviceClient)
        self.systemProxyOperations = resolvedSystemProxyOperations
        let resolvedRuntimeOperations = runtimeOperations ?? TargetRuntimeOperations(
            backend: backend,
            systemProxyClient: serviceClient,
            systemProxyOperations: resolvedSystemProxyOperations,
            hostNetworkSafetyMode: hostNetworkSafetyMode
        )
        self.runtimeOperations = resolvedRuntimeOperations
        self.connectionOperations = connectionOperations
            ?? (resolvedRuntimeOperations as? any TargetConnectionOperating)
            ?? UnavailableTargetConnectionOperations()
        self.runtimeObservationOperations = runtimeObservationOperations
        self.hostNetworkSafetyMode = hostNetworkSafetyMode
        self.engineStatusObserver = engineStatusObserver
        self.systemProxyStatusObserver = systemProxyStatusObserver
    }

    func handle(_ request: AutomationRequest) async -> AutomationResponse {
        guard request.protocolVersion == AutomationProtocol.version else {
            return .failure(code: "unsupported_version", message: "The protocol version is not supported.")
        }
        do {
            if Self.argumentFreeActions.contains(request.action), !request.arguments.isEmpty {
                return .failure(code: "invalid_arguments", message: "This action does not accept arguments.")
            }
            if Self.autoInvalidatingActions.contains(request.action) {
                await smartAuto?.off(reason: request.action.hasPrefix("policy.") || request.action.hasPrefix("smart.") ? "manualSelection" : "identityChanged")
            }
            switch request.action {
            case "capabilities": return capabilities()
            case "status": return await consolidatedStatus()
            case "smart.auto.evidence.on", "smart.auto.evidence.off", "smart.auto.evidence.show":
                guard let smartAuto else { return .failure(code: "auto_unavailable", message: "Auto is unavailable.") }
                return await smartAuto.evidenceResponse(action: request.action)
            case "smart.auto.on":
                guard let smartAuto else { return .failure(code: "auto_unavailable", message: "Auto is unavailable.") }
                return .success(await smartAuto.on().automationJSON())
            case "smart.auto.off":
                return .success(await smartAuto?.off().automationJSON() ?? SmartAutoStatus().automationJSON())
            case "smart.auto.status":
                return .success(await smartAuto?.status.automationJSON() ?? SmartAutoStatus().automationJSON())
            case "smart.shadow": return .success(try await smartOperations.evaluateShadow().automationJSON())
            case "smart.apply": return .success(await smartOperations.applySwitch().automationJSON())
            case "smart.continuity":
                return .success((await smartOperations.evaluateContinuity()).automationJSON())
            case "smart.continuity.apply": return .success(await smartOperations.applyContinuity().automationJSON())
            case "runtime.status": return await runtimeStatus()
            case "profile.import": return try profileImport(request.arguments)
            case "profile.subscribe": return try await profileSubscribe(request.arguments)
            case "profile.subscription-update": return try await profileSubscriptionUpdate(request.arguments)
            case "profile.list": return try profileList()
            case "profile.select": return try profileSelect(request.arguments)
            case "policy.list": return try await policyList()
            case "policy.select": return try await policySelect(request.arguments)
            case "policy.probe": return try await policyProbe(request.arguments)
            case "policy.reset": return try await policyReset()
            case "route.list": return try routeList()
            case "route.bind": return try routeBind(request.arguments)
            case "route.remove": return try routeRemove(request.arguments)
            case "profile.delete": return try profileDelete(request.arguments)
            case "engine.status": return await engineStatus()
            case "engine.start": return try await engineStart()
            case "engine.stop": return try await engineStop()
            case "connection.start": return await connectionStart()
            case "connection.stop": return await connectionStop()
            case "connection.restart": return await connectionRestart()
            case "service.status": return serviceStatus()
            case "service.install": return try serviceInstall()
            case "service.ping": return await servicePing()
            case "service.remove": return try await serviceRemove()
            case "proxy.status": return await proxyStatus()
            case "proxy.enable": return try await proxyAction(systemProxyOperations.enable)
            case "proxy.disable": return try await proxyAction(systemProxyOperations.disable)
            case "proxy.recover": return try await proxyAction(systemProxyOperations.recover)
            default: return .failure(code: "unknown_action", message: "The requested action is not supported.")
            }
        } catch let error as ProfileTransferError {
            return profileTransferFailure(error)
        } catch let error as SubscriptionFetchFailure {
            return subscriptionFailure(error.cause)
        } catch let error as SubscriptionUpdateError {
            return subscriptionFailure(error)
        } catch let error as SubscriptionIntakeFailure {
            return subscriptionIntakeFailure(error.cause)
        } catch let error as SubscriptionIntakeError {
            return subscriptionIntakeFailure(error)
        } catch let error as TargetPolicyOperationError {
            return policyFailure(error)
        } catch let error as ProfileStoreError {
            return profileStoreFailure(error)
        } catch let error as BackendError {
            return backendFailure(error)
        } catch let error as SystemProxyError {
            return serviceFailure(xpcError(error).code)
        } catch let error as TargetSystemProxyOperationError {
            return serviceFailure(xpcError(error.operationError).code)
        } catch let error as NSError where error.domain == "com.jason312928.Target.TargetService" {
            return serviceFailure(error.code)
        } catch {
            return .failure(code: "operation_failed", message: "The operation could not be completed.")
        }
    }

    private func capabilities() -> AutomationResponse {
        .success(.object([
            "commands": .array(Self.commands.map(JSONValue.string)),
            "phase": .string("Local Automation Phase 1"),
            "protocolVersion": .integer(AutomationProtocol.version)
        ]))
    }

    private func consolidatedStatus() async -> AutomationResponse {
        let engine = try? await backend.queryStatus()
        let service = TargetServiceRegistration.status
        let xpcReachable = service == .enabled ? (try? await serviceClient.ping()) != nil : nil
        let proxyRead = await systemProxyStatusRead()
        await observeSystemProxyStatus(proxyRead.status)
        let proxy = proxyRead.status
        let recoveryCapability = proxy?.recoveryCapability(
            hostNetworkSafetyMode: hostNetworkSafetyMode,
            isOperationInProgress: false
        )
        let selectedValid = (try? profileStore.selectedValidVersion()) != nil
        return .success(.object([
            "buildChannel": .string(Bundle.main.object(forInfoDictionaryKey: "TargetBuildChannel") as? String ?? "unknown"),
            "engineState": .string(engine?.engineState.rawValue ?? "unknown"),
            "engineReachable": .boolean(proxy?.engineReachable ?? false),
            "affectedServiceCount": .integer(proxy?.affectedServiceCount ?? 0),
            "hasRecoverySnapshot": .boolean(proxy?.hasRecoverySnapshot ?? false),
            "hostSafety": .string(hostNetworkSafetyMode.automationValue),
            "recoveryRequired": .boolean(proxy?.state == .recoveryRequired),
            "recoveryAvailable": .boolean(recoveryCapability?.isAvailable ?? false),
            "recoveryBlocker": recoveryCapability.map {
                $0.blocker.map { .string($0.rawValue) } ?? .null
            } ?? .string(SystemProxyRecoveryBlocker.statusUnavailable.rawValue),
            "selectedValidProfile": .boolean(selectedValid),
            "serviceState": .string(service.rawValue),
            "sourceSHA": .string(Bundle.main.object(forInfoDictionaryKey: "TargetSourceCommit") as? String ?? "unknown"),
            "statusAuthoritative": .boolean(proxyRead.isAuthoritative),
            "systemProxyState": .string(proxy?.state.rawValue ?? "unavailable"),
            "utmValidation": .boolean(TargetValidationPolicy.isUTMValidation),
            "xpcState": .string(ServiceConnectionAssessment.xpcState(registration: service, xpcReachable: xpcReachable).rawValue)
        ]))
    }

    private func profileImport(_ arguments: [String: String]) throws -> AutomationResponse {
        guard Set(arguments.keys) == ["file", "name"],
              let path = arguments["file"], let name = arguments["name"] else {
            return .failure(code: "invalid_arguments", message: "Profile import requires file and name arguments.")
        }
        let candidate = try profileStore.prepareImportCandidate(from: URL(fileURLWithPath: path))
        let profile = try profileStore.importCandidate(candidate, name: name)
        return .success(.object([
            "id": .string(profile.id.uuidString.lowercased()),
            "name": .string(profile.name),
            "revision": .integer(profile.validRevision),
            "selected": .boolean((try profileStore.selectedProfileID()) == profile.id),
            "valid": .boolean(profile.validation.status == .valid)
        ]))
    }

    private func profileSubscribe(_ arguments: [String: String]) async throws -> AutomationResponse {
        guard Set(arguments.keys) == ["name", "url", "confirm"],
              arguments["confirm"] == "true", let name = arguments["name"],
              let rawURL = arguments["url"], let url = URL(string: rawURL) else {
            return .failure(code: "subscription_confirmation_required", message: "Subscription creation requires an explicit confirmation and a valid URL.")
        }
        let pending = try await subscriptionOperations.prepareNew(name: name, url: url)
        let profile = try subscriptionOperations.commit(pending)
        return try subscriptionResult(profile: profile, pending: pending)
    }

    private func profileSubscriptionUpdate(_ arguments: [String: String]) async throws -> AutomationResponse {
        guard Set(arguments.keys) == ["id", "confirm"], let idText = arguments["id"],
              arguments["confirm"] == idText, let id = UUID(uuidString: idText) else {
            return .failure(code: "subscription_confirmation_required", message: "Subscription update requires confirmation with the Profile ID.")
        }
        let prepared = try await subscriptionOperations.prepareUpdate(profileID: id)
        guard let pending = prepared.candidate else {
            let profile = try subscriptionOperations.commitNotModified(prepared)
            return .success(.object([
                "formatVersion": .integer(1), "profileID": .string(profile.id.uuidString.lowercased()),
                "name": .string(profile.name), "revision": .integer(profile.validRevision),
                "notModified": .boolean(true), "selected": .boolean((try profileStore.selectedProfileID()) == profile.id),
                "valid": .boolean(profile.validation.status == .valid)
            ]))
        }
        let profile = try subscriptionOperations.commit(pending)
        return try subscriptionResult(profile: profile, pending: pending)
    }

    private func subscriptionResult(profile: Profile, pending: PendingSubscriptionIntake) throws -> AutomationResponse {
        let summary = pending.normalization.summary
        return .success(.object([
            "formatVersion": .integer(1),
            "profileID": .string(profile.id.uuidString.lowercased()),
            "name": .string(profile.name),
            "revision": .integer(profile.validRevision),
            "detectedFormat": .string(summary.format.rawValue),
            "nodeCount": .integer(summary.nodeCount),
            "totalNodeCount": .integer(summary.totalNodeCount),
            "skippedNodeCount": .integer(summary.skippedNodeCount),
            "skippedTLSVerificationNodeCount": .integer(summary.skippedTLSVerificationNodeCount),
            "skippedProtocols": .array(summary.skippedProtocols.map { .string($0.rawValue) }),
            "protocols": .array(summary.protocols.map { .string($0.rawValue) }),
            "compatibilityWarnings": .array(summary.warnings.map { .string($0.rawValue) }),
            "selected": .boolean((try profileStore.selectedProfileID()) == profile.id),
            "valid": .boolean(profile.validation.status == .valid)
        ]))
    }

    private func profileList() throws -> AutomationResponse {
        let selected = try profileStore.selectedProfileID()
        let profiles = try profileStore.listProfiles().map { profile in
            JSONValue.object([
                "id": .string(profile.id.uuidString.lowercased()),
                "name": .string(profile.name),
                "revision": .integer(profile.validRevision),
                "selected": .boolean(profile.id == selected),
                "valid": .boolean(profile.validation.status == .valid)
            ])
        }
        return .success(.object(["profiles": .array(profiles)]))
    }

    private func profileSelect(_ arguments: [String: String]) throws -> AutomationResponse {
        guard Set(arguments.keys) == ["id"], let idText = arguments["id"] else {
            return .failure(code: "invalid_arguments", message: "Profile selection requires a Profile ID or none.")
        }
        let id = UUID(uuidString: idText)
        guard idText == "none" || id != nil else {
            return .failure(code: "invalid_arguments", message: "Profile selection requires a Profile ID or none.")
        }
        try profileStore.select(id)
        let selected = try profileStore.selectedProfileID()
        return .success(.object([
            "id": id.map { .string($0.uuidString.lowercased()) } ?? .null,
            "selected": .boolean(id != nil && selected == id)
        ]))
    }

    private func policyList() async throws -> AutomationResponse {
        .success(try await policyOperations.read().automationJSON())
    }

    private func policySelect(_ arguments: [String: String]) async throws -> AutomationResponse {
        guard Set(arguments.keys) == ["selector", "outbound"],
              let selectorTag = arguments["selector"], !selectorTag.isEmpty,
              let outboundTag = arguments["outbound"], !outboundTag.isEmpty else {
            return .failure(
                code: "invalid_arguments",
                message: "Policy selection requires selector and outbound arguments."
            )
        }
        let catalog = try await policyOperations.select(
            selectorTag: selectorTag,
            outboundTag: outboundTag
        )
        guard let selector = catalog.selectors.first(where: { $0.tag == selectorTag }) else {
            return .failure(code: "operation_failed", message: "The operation could not be completed.")
        }
        return .success(.object([
            "desiredSelection": selector.effectiveDesired.map(JSONValue.string) ?? .null,
            "formatVersion": .integer(1),
            "profileID": catalog.profileID.map { .string($0.uuidString.lowercased()) } ?? .null,
            "profileRevision": catalog.profileRevision.map(JSONValue.integer) ?? .null,
            "restartRequired": .boolean(selector.restartRequired),
            "runningSelection": selector.runningSelection.map(JSONValue.string) ?? .null,
            "runtimeConvergence": .string(selector.runtimeConvergence.rawValue),
            "selector": .string(selectorTag)
        ]))
    }

    private func policyReset() async throws -> AutomationResponse {
        let result = try await policyOperations.reset()
        let catalog = result.catalog
        return .success(.object([
            "catalog": catalog.automationJSON(),
            "clearedOverrideCount": .integer(result.clearedOverrideCount),
            "formatVersion": .integer(1),
            "profileID": catalog.profileID.map { .string($0.uuidString.lowercased()) } ?? .null,
            "profileRevision": catalog.profileRevision.map(JSONValue.integer) ?? .null,
            "restartRequired": .boolean(catalog.selectors.contains(where: \.restartRequired))
        ]))
    }

    private func policyProbe(_ arguments: [String: String]) async throws -> AutomationResponse {
        guard Set(arguments.keys) == ["selector"],
              let selectorTag = arguments["selector"], !selectorTag.isEmpty else {
            return .failure(
                code: "invalid_arguments",
                message: "Policy latency probing requires a selector argument."
            )
        }
        return .success(try await policyOperations.probeLatency(selectorTag: selectorTag).automationJSON())
    }

    private func routeList() throws -> AutomationResponse {
        let version = try profileStore.selectedValidVersion()
        return .success(.object([
            "bindings": .array(version.profile.routeBindings.map { binding in
                .object([
                    "country": .string(binding.countryCode),
                    "domain": .string(binding.domain),
                    "outbound": .string(binding.outboundTag)
                ])
            }),
            "formatVersion": .integer(1),
            "profileID": .string(version.profile.id.uuidString.lowercased()),
            "profileRevision": .integer(version.revision)
        ]))
    }

    private func routeBind(_ arguments: [String: String]) throws -> AutomationResponse {
        guard Set(arguments.keys) == ["url", "country", "outbound"],
              let rawURL = arguments["url"], let url = URL(string: rawURL),
              let domain = ProfileRouteBinding.domain(from: url),
              let outbound = arguments["outbound"], let country = arguments["country"],
              let binding = ProfileRouteBinding(domain: domain, outboundTag: outbound, countryCode: country) else {
            return .failure(code: "invalid_arguments", message: "Route binding requires a website URL, country, and outbound.")
        }
        let version = try profileStore.selectedValidVersion()
        try profileStore.persistRouteBinding(
            profileID: version.profile.id,
            expectedRevision: version.revision,
            binding: binding
        )
        return .success(.object([
            "country": .string(binding.countryCode),
            "domain": .string(binding.domain),
            "formatVersion": .integer(1),
            "outbound": .string(binding.outboundTag),
            "profileID": .string(version.profile.id.uuidString.lowercased()),
            "profileRevision": .integer(version.revision),
            "restartRequired": .boolean(true)
        ]))
    }

    private func routeRemove(_ arguments: [String: String]) throws -> AutomationResponse {
        guard Set(arguments.keys) == ["domain"], let domain = arguments["domain"] else {
            return .failure(code: "invalid_arguments", message: "Route removal requires a domain.")
        }
        let version = try profileStore.selectedValidVersion()
        let removed = try profileStore.removeRouteBinding(
            profileID: version.profile.id,
            expectedRevision: version.revision,
            domain: domain
        )
        return .success(.object([
            "domain": .string(ProfileRouteBinding.normalizedDomain(domain) ?? domain),
            "formatVersion": .integer(1),
            "profileID": .string(version.profile.id.uuidString.lowercased()),
            "removed": .boolean(removed)
        ]))
    }

    private func profileDelete(_ arguments: [String: String]) throws -> AutomationResponse {
        guard Set(arguments.keys) == ["id", "confirm"],
              let idText = arguments["id"], arguments["confirm"] == idText,
              let id = UUID(uuidString: idText) else {
            return .failure(code: "confirmation_required", message: "Profile deletion requires an exact identifier confirmation.")
        }
        try profileStore.delete(id)
        return .success(.object(["deleted": .boolean(true), "id": .string(id.uuidString.lowercased())]))
    }

    private func engineStatus() async -> AutomationResponse {
        do { return engineResult(try await backend.queryStatus()) }
        catch let error as BackendError { return backendFailure(error) }
        catch { return .failure(code: "engine_unavailable", message: "Engine status is unavailable.") }
    }

    private func runtimeStatus() async -> AutomationResponse {
        let observation = await runtimeObservationOperations.read()
        return .success(observation.automationJSON())
    }

    private func engineStart() async throws -> AutomationResponse {
        let result = try await runtimeOperations.startEngine()
        await engineStatusObserver?(result.engineStatus)
        await observeSystemProxyStatus(result.systemProxyStatus)
        return engineResult(result.engineStatus)
    }

    private func engineStop() async throws -> AutomationResponse {
        let result = try await runtimeOperations.stopEngineSafely()
        await engineStatusObserver?(result.engineStatus)
        await observeSystemProxyStatus(result.systemProxyStatus)
        return engineResult(result.engineStatus)
    }

    private func connectionStart() async -> AutomationResponse {
        do {
            let result = try await connectionOperations.connect()
            await engineStatusObserver?(result.engineStatus)
            await observeSystemProxyStatus(result.systemProxyStatus)
            return connectionResult(
                result.engineStatus,
                result.systemProxyStatus,
                statusAuthoritative: result.systemProxyStatus.error != .statusUnavailable
            )
        } catch let error as TargetConnectionOperationError {
            await engineStatusObserver?(error.engineStatus)
            await observeSystemProxyStatus(error.systemProxyStatus)
            return connectionFailure(error)
        } catch let error as BackendError {
            let failure = backendFailure(error)
            return await connectionStatusFailure(
                code: failure.error?.code ?? "connection_failed",
                message: failure.error?.message ?? "The connection could not be established safely."
            )
        } catch {
            return await connectionStatusFailure(
                code: "connection_failed",
                message: "The connection could not be established safely."
            )
        }
    }

    private func connectionRestart() async -> AutomationResponse {
        do {
            let result = try await connectionOperations.restart()
            await engineStatusObserver?(result.engineStatus)
            await observeSystemProxyStatus(result.systemProxyStatus)
            return connectionResult(
                result.engineStatus,
                result.systemProxyStatus,
                statusAuthoritative: result.systemProxyStatus.error != .statusUnavailable
            )
        } catch let error as TargetConnectionOperationError {
            await engineStatusObserver?(error.engineStatus)
            await observeSystemProxyStatus(error.systemProxyStatus)
            return connectionFailure(error)
        } catch let error as BackendError {
            let failure = backendFailure(error)
            return await connectionStatusFailure(
                code: failure.error?.code ?? "connection_restart_failed",
                message: failure.error?.message ?? "The connection could not be restarted safely."
            )
        } catch {
            return await connectionStatusFailure(
                code: "connection_restart_failed",
                message: "The connection could not be restarted safely."
            )
        }
    }

    private func connectionStop() async -> AutomationResponse {
        do {
            let result = try await connectionOperations.disconnect()
            await engineStatusObserver?(result.engineStatus)
            await observeSystemProxyStatus(result.systemProxyStatus)
            let proxyStatus = result.systemProxyStatus ?? .disabled
            return connectionResult(result.engineStatus, proxyStatus, statusAuthoritative: result.systemProxyStatus != nil)
        } catch let error as BackendError {
            let failure = backendFailure(error)
            return await connectionStatusFailure(
                code: failure.error?.code ?? "disconnect_failed",
                message: failure.error?.message ?? "The connection could not be stopped safely."
            )
        } catch let error as SystemProxyError {
            return await connectionStatusFailure(
                code: serviceFailure(xpcError(error).code).error?.code ?? "disconnect_failed",
                message: "The connection could not be stopped safely."
            )
        } catch {
            return await connectionStatusFailure(
                code: "disconnect_failed",
                message: "The connection could not be stopped safely."
            )
        }
    }

    private func connectionStatusFailure(code: String, message: String) async -> AutomationResponse {
        let engineStatus = try? await backend.queryStatus()
        let proxyRead = await systemProxyStatusRead()
        if let engineStatus { await engineStatusObserver?(engineStatus) }
        await observeSystemProxyStatus(proxyRead.status)
        return AutomationResponse(
            protocolVersion: AutomationProtocol.version,
            ok: false,
            result: .object([
                "connected": .boolean(engineStatus?.engineState == .running && proxyRead.status?.state == .enabled),
                "engineState": .string(engineStatus?.engineState.rawValue ?? "unknown"),
                "hasRecoverySnapshot": .boolean(proxyRead.status?.hasRecoverySnapshot ?? false),
                "statusAuthoritative": .boolean(proxyRead.isAuthoritative),
                "systemProxyState": .string(proxyRead.status?.state.rawValue ?? "unavailable")
            ]),
            error: AutomationErrorPayload(code: code, message: message)
        )
    }

    private func connectionResult(
        _ engineStatus: BackendStatus,
        _ proxyStatus: SystemProxyStatus,
        statusAuthoritative: Bool
    ) -> AutomationResponse {
        .success(.object([
            "connected": .boolean(engineStatus.engineState == .running && proxyStatus.state == .enabled),
            "engineState": .string(engineStatus.engineState.rawValue),
            "hasRecoverySnapshot": .boolean(proxyStatus.hasRecoverySnapshot),
            "statusAuthoritative": .boolean(statusAuthoritative),
            "systemProxyState": .string(proxyStatus.state.rawValue)
        ]))
    }

    private func connectionFailure(_ error: TargetConnectionOperationError) -> AutomationResponse {
        let stableCode = serviceFailure(xpcError(error.operationError).code).error?.code ?? "connection_failed"
        return AutomationResponse(
            protocolVersion: AutomationProtocol.version,
            ok: false,
            result: .object([
                "connected": .boolean(false),
                "engineState": .string(error.engineStatus.engineState.rawValue),
                "hasRecoverySnapshot": .boolean(error.systemProxyStatus.hasRecoverySnapshot),
                "statusAuthoritative": .boolean(error.systemProxyStatus.error != .statusUnavailable),
                "systemProxyState": .string(error.systemProxyStatus.state.rawValue)
            ]),
            error: AutomationErrorPayload(code: stableCode, message: "The connection could not be established safely.")
        )
    }

    private func engineResult(_ status: BackendStatus) -> AutomationResponse {
        .success(.object([
            "engineInstallation": .string(status.engineInstallation.rawValue),
            "engineState": .string(status.engineState.rawValue),
            "restartRequired": .boolean(status.restartRequired),
            "selectedValidProfile": .boolean(status.hasSelectedValidProfile)
        ]))
    }

    private func serviceStatus() -> AutomationResponse {
        .success(.object(["serviceState": .string(TargetServiceRegistration.status.rawValue)]))
    }

    private func serviceInstall() throws -> AutomationResponse {
        try TargetServiceRegistration.register()
        return serviceStatus()
    }

    private func servicePing() async -> AutomationResponse {
        do {
            _ = try await serviceClient.ping()
            return .success(.object(["xpcState": .string("connected")]))
        } catch {
            return .failure(code: "xpc_unavailable", message: "The privileged service is unavailable.")
        }
    }

    private func serviceRemove() async throws -> AutomationResponse {
        do {
            let result = try await systemProxyOperations.removeService(
                unregisterService: { try TargetServiceRegistration.unregister() },
                serviceStatus: { TargetServiceRegistration.status }
            )
            await observeSystemProxyStatus(result.systemProxyStatus)
            return .success(.object(["serviceState": .string(result.serviceInstallation.rawValue)]))
        } catch let error as TargetSystemProxyOperationError {
            let reconciledStatus = error.operationError == .statusUnavailable
                ? error.reconciledStatus.preservingRecoveryEvidenceWhileStatusIsUnavailable()
                : error.reconciledStatus
            await observeSystemProxyStatus(reconciledStatus)
            return .failure(code: "service_remove_blocked", message: "Remove Service requires authoritative System Proxy status showing disabled with no recovery snapshot.")
        }
    }

    private func proxyStatus() async -> AutomationResponse {
        let read = await systemProxyStatusRead()
        await observeSystemProxyStatus(read.status)
        return proxyResult(read)
    }

    private func proxyAction(_ operation: () async throws -> SystemProxyStatus) async throws -> AutomationResponse {
        do {
            let status = try await operation()
            await observeSystemProxyStatus(status)
            return proxyResult(SystemProxyStatusRead(status: status, isAuthoritative: true))
        } catch let error as TargetSystemProxyOperationError {
            await observeSystemProxyStatus(error.reconciledStatus)
            throw error
        }
    }

    private func observeSystemProxyStatus(_ status: SystemProxyStatus?) async {
        if let status { await systemProxyStatusObserver?(status) }
    }

    private func systemProxyStatusRead() async -> SystemProxyStatusRead {
        do {
            return SystemProxyStatusRead(
                status: try await systemProxyOperations.queryStatus(),
                isAuthoritative: true
            )
        } catch let error as TargetSystemProxyOperationError {
            return SystemProxyStatusRead(status: error.reconciledStatus, isAuthoritative: false)
        } catch {
            return SystemProxyStatusRead(status: nil, isAuthoritative: false)
        }
    }

    private func proxyResult(_ read: SystemProxyStatusRead) -> AutomationResponse {
        let capability = read.status?.recoveryCapability(
            hostNetworkSafetyMode: hostNetworkSafetyMode,
            isOperationInProgress: false
        )
        return .success(.object([
            "affectedServiceCount": .integer(read.status?.affectedServiceCount ?? 0),
            "engineReachable": .boolean(read.status?.engineReachable ?? false),
            "hasRecoverySnapshot": .boolean(read.status?.hasRecoverySnapshot ?? false),
            "recoveryAvailable": .boolean(capability?.isAvailable ?? false),
            "recoveryBlocker": capability.map {
                $0.blocker.map { .string($0.rawValue) } ?? .null
            } ?? .string(SystemProxyRecoveryBlocker.statusUnavailable.rawValue),
            "recoveryRequired": .boolean(read.status?.state == .recoveryRequired),
            "statusAuthoritative": .boolean(read.isAuthoritative),
            "systemProxyState": .string(read.status?.state.rawValue ?? "unavailable")
        ]))
    }

    func serviceFailure(_ code: Int) -> AutomationResponse {
        let stableCode: String
        switch code {
        case 100: stableCode = "proxy_safe_mode_blocked"
        case 101: stableCode = "proxy_conflict"
        case 102: stableCode = "proxy_no_active_service"
        case 103: stableCode = "proxy_engine_unavailable"
        case 104: stableCode = "proxy_snapshot_failed"
        case 105: stableCode = "proxy_snapshot_owner_invalid"
        case 106: stableCode = "proxy_external_change_conflict"
        case 107: stableCode = "proxy_apply_failed"
        case 108: stableCode = "proxy_verification_failed"
        case 109: stableCode = "proxy_recovery_failed"
        case 110: stableCode = "proxy_status_unavailable"
        default: stableCode = "service_operation_failed"
        }
        return .failure(code: stableCode, message: "The privileged service operation failed safely.")
    }

    private func profileTransferFailure(_ error: ProfileTransferError) -> AutomationResponse {
        switch error {
        case .unreadableImport: .failure(code: "profile_file_unreadable", message: "The Profile file cannot be read safely.")
        case .importTooLarge: .failure(code: "profile_file_too_large", message: "The Profile file exceeds the size limit.")
        case .importInvalidUTF8: .failure(code: "profile_invalid_utf8", message: "The Profile file is not valid UTF-8.")
        case .importInvalidJSON: .failure(code: "profile_invalid_json", message: "The Profile file is not valid JSON.")
        case .importValidationFailed: .failure(code: "profile_validation_failed", message: "The Profile failed sing-box validation.")
        case .unsafeExportDestination, .exportFailed, .exportCleanupFailed:
            .failure(code: "operation_failed", message: "The operation could not be completed.")
        }
    }

    private func subscriptionFailure(_ error: SubscriptionUpdateError) -> AutomationResponse {
        switch error {
        case .noSubscription:
            .failure(code: "subscription_not_configured", message: "The Profile has no subscription source.")
        case .unsafeURL, .unsafeRedirect:
            .failure(code: "invalid_subscription_url", message: "Only public HTTPS subscription URLs are allowed.")
        case .responseTooLarge:
            .failure(code: "subscription_payload_invalid", message: "The subscription response exceeds the safe limit.")
        case .cancelled:
            .failure(code: "subscription_fetch_failed", message: "The subscription request was cancelled.")
        case .timedOut:
            .failure(code: "subscription_fetch_failed", message: "The subscription download timed out. Check connectivity and retry.")
        case .httpStatus(let status):
            .failure(code: "subscription_fetch_failed", message: "The subscription server returned HTTP \(status). Check the subscription link and access.")
        case .transport(let failure):
            .failure(
                code: "subscription_fetch_failed",
                message: "Subscription connection failed (\(failure.category.rawValue)). Check connectivity and the provider URL."
            )
        case .invalidResponse, .transportFailure:
            .failure(code: "subscription_fetch_failed", message: "The subscription server response could not be read.")
        }
    }

    private func subscriptionIntakeFailure(_ error: SubscriptionIntakeError) -> AutomationResponse {
        switch error {
        case .formatUnsupported:
            .failure(code: "subscription_format_unsupported", message: "The subscription format is not supported.")
        case .webPageReturned:
            .failure(code: "subscription_web_page_returned", message: "The server returned a web page instead of a subscription.")
        case .protocolUnsupported:
            .failure(code: "subscription_protocol_unsupported", message: "The subscription contains an unsupported protocol.")
        case .variantUnsupported:
            .failure(code: "subscription_variant_unsupported", message: "The subscription contains an unsupported protocol variant.")
        case .validationFailed:
            .failure(code: "subscription_validation_failed", message: "The normalized Profile failed sing-box validation.")
        case .emptyPayload, .invalidUTF8, .payloadInvalid, .complexityLimitExceeded:
            .failure(code: "subscription_payload_invalid", message: "The subscription payload is invalid or exceeds safe limits.")
        }
    }

    private func policyFailure(_ error: TargetPolicyOperationError) -> AutomationResponse {
        switch error {
        case .selectorNotFound:
            .failure(code: "policy_selector_not_found", message: "The Policy selector was not found.")
        case .selectorAmbiguous:
            .failure(code: "policy_selector_ambiguous", message: "The Policy selector tag is ambiguous.")
        case .selectorUnavailable:
            .failure(code: "policy_selector_unavailable", message: "The Policy selector is structurally unavailable.")
        case .outboundNotFound:
            .failure(code: "policy_outbound_not_found", message: "The Policy outbound was not found.")
        case .outboundUnavailable:
            .failure(code: "policy_outbound_unavailable", message: "The Policy outbound is unavailable.")
        case .persistenceFailed:
            .failure(code: "policy_persistence_failed", message: "The Policy change could not be persisted.")
        }
    }

    func profileStoreFailure(_ error: ProfileStoreError) -> AutomationResponse {
        switch error {
        case .profileNotFound: .failure(code: "profile_not_found", message: "The Profile was not found.")
        case .profileInUse: .failure(code: "profile_in_use", message: "Stop the engine before deleting this Profile.")
        case .invalidName: .failure(code: "invalid_profile_name", message: "A valid Profile name is required.")
        case .noSelectedProfile: .failure(code: "profile_not_selected", message: "No valid Profile is selected.")
        case .noValidVersion: .failure(code: "profile_no_valid_version", message: "The selected Profile has no valid revision.")
        case .keychainReadFailed: .failure(code: "profile_keychain_unavailable", message: "The Profile encryption key is unavailable.")
        case .encryptedStoreKeyMissing: .failure(code: "profile_keychain_key_missing", message: "The Profile encryption key is missing.")
        case .invalidEncryptionKey, .invalidEncryptedEnvelope, .unsupportedStorageVersion,
             .encryptedStorageAuthenticationFailed, .encryptedStorageAADMismatch:
            .failure(code: "profile_store_authentication_failed", message: "Profile storage authentication failed.")
        case .invalidStoredMetadata, .invalidStoredSelection, .mixedOrDowngradedStorage, .missingEncryptedRecord:
            .failure(code: "profile_store_invalid", message: "Profile storage is structurally invalid.")
        default: .failure(code: "profile_store_unavailable", message: "Profile storage could not be loaded safely.")
        }
    }

    func backendFailure(_ error: BackendError) -> AutomationResponse {
        switch error {
        case .serviceNotInstalled: .failure(code: "service_not_installed", message: "The privileged service is not installed.")
        case .serviceRegistrationFailed: .failure(code: "service_registration_failed", message: "The privileged service registration failed.")
        case .serviceUnavailable: .failure(code: "service_unavailable", message: "The backend service is unavailable.")
        case .engineNotInstalled: .failure(code: "engine_not_installed", message: "The Target engine is not installed.")
        case .engineInstallationFailed: .failure(code: "engine_installation_failed", message: "The Target engine installation failed.")
        case .configurationCheckFailed: .failure(code: "configuration_check_failed", message: "The selected Profile failed the installed engine check.")
        case .engineLaunchFailed: .failure(code: "engine_launch_failed", message: "The Target engine could not be launched.")
        case .enginePortUnavailable: .failure(code: "engine_port_unavailable", message: "A dynamic local engine port is unavailable.")
        case .profileNotSelected: .failure(code: "profile_not_selected", message: "No valid Profile is selected.")
        case .profileNoValidVersion: .failure(code: "profile_no_valid_version", message: "The selected Profile has no valid revision.")
        case .profileConfigurationUnsafe: .failure(code: "profile_configuration_unsafe", message: "The selected Profile is outside the user-mode safety boundary.")
        case .profileConfigurationInvalid: .failure(code: "profile_configuration_invalid", message: "The selected Profile cannot be prepared for the engine.")
        case .invalidLifecycleTransition: .failure(code: "invalid_engine_state", message: "The engine cannot perform that transition.")
        case .operationCancelled: .failure(code: "operation_cancelled", message: "The operation was cancelled.")
        case .invalidConfiguration, .notImplemented:
            .failure(code: "backend_operation_failed", message: "The backend operation failed.")
        }
    }

    private static let commands = [
        "capabilities", "status", "runtime.status", "smart.auto.on", "smart.auto.off", "smart.auto.status", "smart.auto.evidence.on", "smart.auto.evidence.off", "smart.auto.evidence.show", "smart.shadow", "smart.apply", "smart.continuity", "smart.continuity.apply", "profile.import", "profile.subscribe", "profile.subscription-update", "profile.list", "profile.select", "profile.delete", "policy.list", "policy.select", "policy.probe", "policy.reset", "route.list", "route.bind", "route.remove",
        "engine.status", "engine.start", "engine.stop", "connection.start", "connection.stop", "connection.restart", "service.status", "service.install",
        "service.ping", "service.remove", "proxy.status", "proxy.enable", "proxy.disable", "proxy.recover"
    ]
    private static let autoInvalidatingActions: Set<String> = [
        "smart.apply", "smart.continuity.apply", "policy.select", "policy.reset",
        "profile.import", "profile.subscription-update", "profile.select", "profile.delete",
        "route.bind", "route.remove", "engine.start", "engine.stop", "connection.start", "connection.stop", "connection.restart"
    ]
    private static let argumentFreeActions = Set(commands).subtracting([
        "profile.import", "profile.subscribe", "profile.subscription-update", "profile.select", "profile.delete", "policy.select", "policy.probe", "route.bind", "route.remove"
    ])
}
