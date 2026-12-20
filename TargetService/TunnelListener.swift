import Foundation
import Security
import SystemConfiguration

final class TunnelListener: NSObject, NSXPCListenerDelegate {
    private let listener = NSXPCListener(machServiceName: TunnelContract.service)
    private let barrier: TargetServiceRemovalBarrier

    init(barrier: TargetServiceRemovalBarrier) { self.barrier = barrier }

    func run() {
        // Pin the running client's code to the containing app at service startup.
        // This also supports locally signed test builds without a paid team.
        guard let executable = Bundle.main.executableURL else { return }
        let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard app.pathExtension == "app" else { return }
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
              let values = info as? [String: Any],
              values[kSecCodeInfoIdentifier as String] as? String == "com.jason312928.Target",
              let hash = values[kSecCodeInfoUnique as String] as? Data, hash.count == 20 else { return }
        let hex = hash.map { String(format: "%02x", $0) }.joined()
        listener.setConnectionCodeSigningRequirement("cdhash H\"\(hex)\"")
        listener.delegate = self
        listener.resume()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let uid = connection.effectiveUserIdentifier
        guard Self.authorized(uid), let store = UserEngineRuntimeStore(uid: uid) else { return false }
        let lease = TunnelLease(uid: uid, ownership: EngineRuntimeOwnership(store: store), barrier: barrier)
        connection.exportedInterface = NSXPCInterface(with: TargetTunnelXPC.self)
        connection.exportedObject = TunnelEndpoint(lease)
        connection.invalidationHandler = { Task { await lease.stop() } }
        connection.interruptionHandler = { Task { await lease.stop() } }
        connection.resume()
        return true
    }

    static func authorized(_ uid: uid_t) -> Bool {
        var console: uid_t = 0
        return SCDynamicStoreCopyConsoleUser(nil, &console, nil) != nil
            && TargetServicePeerAuthorization.allows(peerUID: uid, consoleUID: console)
    }
}

private final class TunnelEndpoint: NSObject, TargetTunnelXPC {
    let lease: TunnelLease
    init(_ lease: TunnelLease) { self.lease = lease }

    func prepare(withReply reply: @escaping (FileHandle?, Int) -> Void) {
        Task {
            do { reply(try await lease.prepare(), 0) }
            catch { await lease.stop(); reply(nil, (error as? TunnelError ?? .unavailable).rawValue) }
        }
    }

    func activate(withReply reply: @escaping (Int) -> Void) { validate(true, reply) }
    func heartbeat(withReply reply: @escaping (Int) -> Void) { validate(false, reply) }

    private func validate(_ activate: Bool, _ reply: @escaping (Int) -> Void) {
        Task {
            do { try await lease.validate(activate: activate); reply(0) }
            catch { await lease.stop(); reply((error as? TunnelError ?? .unavailable).rawValue) }
        }
    }

    func releaseTunnel(withReply reply: @escaping () -> Void) {
        Task { await lease.stop(); reply() }
    }
}

private actor TunnelLease {
    let id = UUID()
    let uid: uid_t
    let ownership: EngineRuntimeOwnership
    let barrier: TargetServiceRemovalBarrier
    private var started = false
    private var stopped = false
    private var record: EngineRuntimeRecord?
    private var uplink: TunnelUplink?
    private var device: FileHandle?
    private var dns: SCDynamicStore?
    private var expiry: Task<Void, Never>?

    init(uid: uid_t, ownership: EngineRuntimeOwnership, barrier: TargetServiceRemovalBarrier) {
        self.uid = uid
        self.ownership = ownership
        self.barrier = barrier
    }

    private func check() async throws -> EngineRuntimeRecord {
        guard let current = await ownership.ownedRecord(), !stopped, TunnelListener.authorized(uid) else {
            throw TunnelError.engine
        }
        guard try UserDefaultsSystemProxyRecoveryStore().load() == nil else { throw TunnelError.conflict }
        try TunnelContract.check(safety: TargetValidationPolicy.hostNetworkSafetyMode,
                                 environment: HostNetworkEnvironmentProbe().inspect(), proxy: .disabled)
        return current
    }

    func prepare() async throws -> FileHandle {
        guard !started, !stopped else { throw TunnelError.conflict }
        started = true
        try await barrier.reserveTunnel(id)
        record = try await check()
        uplink = try TunnelUplink.current()
        let fd = target_open_tun()
        guard fd >= 0 else { throw TunnelError.device }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        device = handle
        renew()
        return handle
    }

    func validate(activate: Bool) async throws {
        guard try await check() == record, let device, try TunnelUplink.current() == uplink else {
            throw TunnelError.networkChanged
        }
        if activate {
            guard dns == nil, target_activate_tun(device.fileDescriptor) == 0 else { throw TunnelError.routes }
        }
        guard target_verify_tun(device.fileDescriptor) == 0 else { throw TunnelError.routes }
        if activate {
            guard let session = SCDynamicStoreCreate(nil, "Target TUN" as CFString, nil, nil) else { throw TunnelError.dns }
            guard SCDynamicStoreAddTemporaryValue(session, dnsKey, dnsSettings) else { throw TunnelError.dns }
            dns = session
        }
        guard let dns, let value = SCDynamicStoreCopyValue(dns, dnsKey) as? [String: Any],
              dnsSettings.isEqual(to: value) else { throw TunnelError.dns }
        renew()
    }

    private var dnsSettings: NSDictionary {
        ["ServerAddresses": [TunnelContract.resolver], "SupplementalMatchDomains": [""], "SearchOrder": 1]
    }

    private var dnsKey: CFString { "State:/Network/Service/\(id.uuidString)/DNS" as CFString }

    private func renew() {
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            await self?.stop()
        }
    }

    func stop() async {
        stopped = true
        expiry?.cancel()
        dns = nil
        try? device?.close()
        device = nil
        await barrier.releaseTunnel(id)
    }
}
