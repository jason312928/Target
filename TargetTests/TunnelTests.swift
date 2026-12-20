import Foundation
import XCTest
@testable import Target

final class TunnelTests: XCTestCase {
    private let plan = TunnelPlan(uplink: TunnelUplink(name: "en0", resolver: "192.0.2.53"),
                                  port: 55123, password: String(repeating: "x", count: 43))

    private func original(extra: [String: Any] = [:]) throws -> PreparedProfileConfiguration {
        var root: [String: Any] = [
            "inbounds": [["type": "mixed", "listen": "127.0.0.1", "listen_port": 55121]],
            "outbounds": [["type": "direct", "tag": "direct"]],
            "route": ["rules": [["domain": ["example.test"], "outbound": "direct"]], "final": "direct"]
        ]
        root.merge(extra) { _, new in new }
        let data = try JSONSerialization.data(withJSONObject: root)
        return PreparedProfileConfiguration(profileID: UUID(), profileRevision: 1, sourceFingerprint: "original",
            configurationFingerprint: TargetConfigurationFingerprint.sha256(data), primaryPort: 55121,
            runtimeControl: .init(host: "127.0.0.1", port: 55122, secret: "synthetic"), data: data)
    }

    func testEphemeralLaunchPreservesRoutingAndPinsEgress() throws {
        let source = try original()
        let result = try plan.prepare(source)
        XCTAssertEqual(result.sourceFingerprint, source.sourceFingerprint)
        XCTAssertNotEqual(result.configurationFingerprint, source.configurationFingerprint)
        XCTAssertEqual(result.configurationFingerprint, TargetConfigurationFingerprint.sha256(result.data))
        XCTAssertNil(source.data.range(of: Data(plan.password.utf8)))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: result.data) as? [String: Any])
        let inbounds = try XCTUnwrap(root["inbounds"] as? [[String: Any]])
        XCTAssertEqual(inbounds.compactMap { $0["type"] as? String }, ["mixed", "socks"])
        XCTAssertEqual(inbounds.last?["listen"] as? String, "127.0.0.1")
        XCTAssertEqual((inbounds.last?["users"] as? [[String: String]])?.first?["password"], plan.password)
        let route = try XCTUnwrap(root["route"] as? [String: Any])
        XCTAssertEqual(route["default_interface"] as? String, "en0")
        XCTAssertEqual(route["final"] as? String, "direct")
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.first?["action"] as? String, "hijack-dns")
        XCTAssertEqual(rules.first?["inbound"] as? [String], [try XCTUnwrap(inbounds.last?["tag"] as? String)])
        XCTAssertEqual(rules.last?["domain"] as? [String], ["example.test"])
        let dns = try XCTUnwrap(root["dns"] as? [String: Any])
        XCTAssertEqual((dns["servers"] as? [[String: String]])?.last?["server"], plan.uplink.resolver)
        if let checker = ProcessInfo.processInfo.environment["TARGET_TUN_CHECKER"] {
            let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".json")
            defer { try? FileManager.default.removeItem(at: file) }
            try result.data.write(to: file, options: .withoutOverwriting)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: checker)
            process.arguments = ["check", "-c", file.path]
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
    }

    func testRejectsUnsafeResolverOverridesAndCollisions() throws {
        for extra: [String: Any] in [
            ["dns": ["servers": [["type": "local"]]]],
            ["outbounds": [["type": "direct", "bind_interface": "utun1"]]],
            ["route": ["default_interface": "utun9"]],
            ["inbounds": [["type": "mixed", "listen_port": 55123]]],
            ["endpoints": [["type": "wireguard"]]]
        ] {
            XCTAssertThrowsError(try plan.prepare(original(extra: extra)))
        }
    }

    func testHostGuardsAreIndependent() throws {
        let clean = HostNetworkEnvironmentStatus(hasConfiguredSystemProxy: false, hasRunningProxyApplication: false)
        XCTAssertThrowsError(try TunnelContract.check(safety: .safe, environment: clean, proxy: .disabled))
        for env in [HostNetworkEnvironmentStatus(hasConfiguredSystemProxy: true, hasRunningProxyApplication: false),
                    HostNetworkEnvironmentStatus(hasConfiguredSystemProxy: false, hasRunningProxyApplication: true)] {
            XCTAssertThrowsError(try TunnelContract.check(safety: .normalUser, environment: env, proxy: .disabled))
        }
        var snapshot = SystemProxyStatus.disabled
        snapshot.hasRecoverySnapshot = true
        XCTAssertThrowsError(try TunnelContract.check(safety: .normalUser, environment: clean, proxy: snapshot))
        try TunnelContract.check(safety: .normalUser, environment: clean, proxy: .disabled)
    }

    func testLeaseExcludesOtherOwnersProxyAndServiceRemoval() async throws {
        let barrier = TargetServiceRemovalBarrier()
        let owner = UUID()
        try await barrier.reserveTunnel(owner)
        await barrier.releaseTunnel(UUID())
        do { try await barrier.reserveTunnel(UUID()); XCTFail() } catch {}
        do { try await barrier.beginEnable(); XCTFail() } catch {}
        do { _ = try await barrier.prepare(sessionID: UUID()) { .disabled }; XCTFail() } catch {}
        await barrier.releaseTunnel(owner)
        try await barrier.beginEnable()
        do { try await barrier.reserveTunnel(owner); XCTFail() } catch {}
        await barrier.endEnable()
        try await barrier.reserveTunnel(owner)
    }

    func testActivationIsLastAndCleanupIsIdempotent() async throws {
        let fake = FakeTunnel()
        let session = TunnelSession(transport: fake, adapter: fake)
        let uplink = plan.uplink
        try await session.start(plan, uplink: { uplink }, onLoss: { _ in XCTFail() })
        await session.stop()
        await session.stop()
        XCTAssertEqual(fake.events, ["prepare", "ready", "activate", "stop", "release"])
    }

    func testHeartbeatLossReleasesSessionAndNotifiesOnce() async throws {
        let fake = FakeTunnel("heartbeat")
        let session = TunnelSession(transport: fake, adapter: fake, interval: .milliseconds(5))
        let loss = expectation(description: "lease lost")
        loss.assertForOverFulfill = true
        let uplink = plan.uplink
        try await session.start(plan, uplink: { uplink }, onLoss: { _ in loss.fulfill() })
        await fulfillment(of: [loss], timeout: 2)
        await session.stop()
        XCTAssertEqual(fake.events, ["prepare", "ready", "activate", "heartbeat", "stop", "release"])
        do {
            try await session.start(plan, uplink: { uplink }, onLoss: { _ in XCTFail() })
            XCTFail("A closed connection must not be reused")
        } catch { XCTAssertEqual(error as? TunnelError, .conflict) }
    }

    func testFailuresRollbackWithoutActivatingPrematurely() async {
        for fail in ["prepare", "ready", "activate", "uplink"] {
            let fake = FakeTunnel(fail)
            let session = TunnelSession(transport: fake, adapter: fake)
            let uplink = plan.uplink
            do {
                try await session.start(plan, uplink: {
                    if fail == "uplink" { throw TunnelError.networkChanged }
                    return uplink
                }, onLoss: { _ in XCTFail() })
                XCTFail()
            } catch {}
            XCTAssertEqual(fake.events.suffix(2), ["stop", "release"])
            XCTAssertEqual(fake.events.contains("activate"), fail == "activate")
        }
    }
}

private final class FakeTunnel: TunnelTransport, TunnelForwarding, @unchecked Sendable {
    private let lock = NSLock()
    private var log = [String]()
    private let failure: String
    init(_ failure: String = "") { self.failure = failure }
    var events: [String] { lock.withLock { log } }
    private func add(_ event: String) throws {
        lock.withLock { log.append(event) }
        if failure == event { throw TunnelError.device }
    }
    func prepare() async throws -> FileHandle {
        try add("prepare")
        return Pipe().fileHandleForReading
    }
    func start(device: FileHandle, plan: TunnelPlan) async throws { try add("ready") }
    func pulse() throws { try add("pulse") }
    func activate() async throws { try add("activate") }
    func heartbeat() async throws { try add("heartbeat") }
    func stop() async { try? add("stop") }
    func release() async { try? add("release") }
}

private final class PipeBroker: NSObject, TargetTunnelXPC, NSXPCListenerDelegate, @unchecked Sendable {
    let pipe = Pipe()

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: TargetTunnelXPC.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func prepare(withReply reply: @escaping (FileHandle?, Int) -> Void) {
        reply(pipe.fileHandleForReading, 0)
    }

    func activate(withReply reply: @escaping (Int) -> Void) { reply(0) }
    func heartbeat(withReply reply: @escaping (Int) -> Void) { reply(TunnelError.routes.rawValue) }
    func releaseTunnel(withReply reply: @escaping () -> Void) { reply() }
}

extension TunnelTests {
    func testAnonymousXPCTransfersAnIndependentDescriptor() async throws {
        let broker = PipeBroker()
        let listener = NSXPCListener.anonymous()
        listener.delegate = broker
        listener.resume()
        defer { listener.invalidate() }
        let client = TunnelConnection(connection: NSXPCConnection(listenerEndpoint: listener.endpoint))
        let handle = try await client.prepare()
        try broker.pipe.fileHandleForReading.close()
        try broker.pipe.fileHandleForWriting.write(contentsOf: Data([42]))
        try broker.pipe.fileHandleForWriting.close()
        XCTAssertEqual(try handle.readToEnd(), Data([42]))
        try handle.close()
        try await client.activate()
        do {
            try await client.heartbeat()
            XCTFail("A failed route check must propagate across XPC")
        } catch { XCTAssertEqual(error as? TunnelError, .routes) }
        await client.release()
    }
}

private actor DashboardTunnelBackend: EngineBackend, TunnelStarting {
    private var status = BackendStatus(serviceInstallation: .enabled, engineState: .stopped,
                                       engineInstallation: .installed, hasSelectedValidProfile: true)
    func queryStatus() async throws -> BackendStatus { status }
    func startTunnel(onLoss: @escaping @Sendable (TunnelError) -> Void) async throws -> BackendStatus {
        status.engineState = .running
        status.tunnelActive = true
        return status
    }
    func startEngine() async throws -> BackendStatus { XCTFail("Unexpected system-proxy launch"); return status }
    func stopEngine() async throws -> BackendStatus {
        status.engineState = .stopped
        status.tunnelActive = false
        return status
    }
    func validateConfiguration(_ request: XPCConfigurationRequest) async throws {}
}

private struct DisabledProxy: TargetSystemProxyOperating {
    func queryStatus() async throws -> SystemProxyStatus { .disabled }
    func enable() async throws -> SystemProxyStatus { XCTFail("Unexpected proxy enable"); return .disabled }
    func disable() async throws -> SystemProxyStatus { XCTFail("Unexpected proxy disable"); return .disabled }
    func recover() async throws -> SystemProxyStatus { XCTFail("Unexpected proxy recovery"); return .disabled }
}

extension TunnelTests {
    @MainActor
    func testDashboardUsesOnlyTheSelectedConnectionMode() async throws {
        let backend = DashboardTunnelBackend()
        let model = BackendLifecycleModel(backend: backend, systemProxyOperations: DisabledProxy(),
                                          hostNetworkSafetyMode: .normalUser,
                                          serviceRegistrationStatusProvider: { .enabled })
        model.applyAutomationEngineStatus(try await backend.queryStatus())
        XCTAssertFalse(model.tunnelSelected)
        model.selectTunnel(true)
        model.start()
        for _ in 0..<100 where model.isBusy { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(model.status.tunnelActive)
        XCTAssertFalse(model.canEnableSystemProxy)
        XCTAssertFalse(model.canRemoveService)
        XCTAssertFalse(model.canSelectTunnel)
        model.stop()
        for _ in 0..<100 where model.isBusy { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(model.status.tunnelActive)
        XCTAssertTrue(model.canSelectTunnel)
        let safe = BackendLifecycleModel(backend: backend, systemProxyOperations: DisabledProxy(),
                                         hostNetworkSafetyMode: .safe,
                                         serviceRegistrationStatusProvider: { .enabled })
        safe.selectTunnel(true)
        XCTAssertFalse(safe.tunnelSelected)
    }
}
