import Foundation

/// A launch-only SOCKS inlet keeps the user's policy, selector and accounting
/// state in one engine. Never admit TUN or a caller-supplied fd from a profile.
struct TunnelPlan: Sendable {
    let uplink: TunnelUplink
    let port: UInt16
    let password: String

    func prepare(_ original: PreparedProfileConfiguration) throws -> PreparedProfileConfiguration {
        guard var root = try JSONSerialization.jsonObject(with: original.data) as? [String: Any],
              var inbounds = root["inbounds"] as? [[String: Any]],
              inbounds.allSatisfy({ inbound in
                  inbound["listen"] as? String == LocalEngineEndpoint.host &&
                  inbound["listen_port"] as? Int != Int(port) &&
                  !["tun", "redirect", "tproxy"].contains((inbound["type"] as? String ?? "").lowercased())
              }),
              original.runtimeControl.port != port, port >= LocalEngineEndpoint.minimumDynamicPort,
              root["endpoints"] == nil, root["services"] == nil,
              !Self.hasCustomBinding(root) else { throw TunnelError.configuration }
        let tag = "target-tun-\(UUID().uuidString)"
        inbounds.append(["type": "socks", "tag": tag, "listen": LocalEngineEndpoint.host,
                         "listen_port": Int(port), "users": [["username": "target", "password": password]]])
        root["inbounds"] = inbounds
        var route = root["route"] as? [String: Any] ?? [:]
        let rules = route["rules"] as? [Any] ?? []
        route["auto_detect_interface"] = false
        route["default_interface"] = uplink.name
        route["rules"] = [
            ["inbound": [tag], "port": 53, "action": "hijack-dns"],
            ["inbound": [tag], "action": "sniff", "timeout": "500ms"]
        ] as [Any] + rules
        // Bootstrap on the pre-tunnel physical resolver. A local/system DNS
        // transport here would feed the tunnel's own DNS queries back into it.
        var dns = root["dns"] as? [String: Any] ?? [:]
        var servers = dns["servers"] as? [[String: Any]] ?? []
        guard servers.allSatisfy({ server in
            guard let type = server["type"] as? String else { return false }
            return ["udp", "tcp", "tls", "https", "quic", "h3", "hosts", "fakeip"].contains(type)
        }) else { throw TunnelError.configuration }
        let bootstrap = "\(tag)-dns"
        servers.append(["type": "udp", "tag": bootstrap, "server": uplink.resolver, "bind_interface": uplink.name])
        dns["servers"] = servers
        dns["reverse_mapping"] = true
        root["dns"] = dns
        if route["default_domain_resolver"] == nil { route["default_domain_resolver"] = bootstrap }
        root["route"] = route
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        return PreparedProfileConfiguration(profileID: original.profileID, profileRevision: original.profileRevision,
            sourceFingerprint: original.sourceFingerprint, configurationFingerprint: TargetConfigurationFingerprint.sha256(data),
            primaryPort: original.primaryPort, runtimeControl: original.runtimeControl, data: data,
            routeBindingsFingerprint: original.routeBindingsFingerprint)
    }

    private static func hasCustomBinding(_ value: Any) -> Bool {
        if let array = value as? [Any] { return array.contains(where: hasCustomBinding) }
        guard let object = value as? [String: Any] else { return false }
        return object.keys.contains("bind_interface") || object.keys.contains("default_interface")
            || object.values.contains(where: hasCustomBinding)
    }
}

protocol TunnelStarting: Sendable {
    func startTunnel(onLoss: @escaping @Sendable (TunnelError) -> Void) async throws -> BackendStatus
}

protocol TunnelTransport: Sendable {
    func prepare() async throws -> FileHandle
    func activate() async throws
    func heartbeat() async throws
    func release() async
}

final class TunnelConnection: TunnelTransport, @unchecked Sendable {
    private let connection: NSXPCConnection

    init(connection: NSXPCConnection = NSXPCConnection(machServiceName: TunnelContract.service, options: .privileged)) {
        self.connection = connection
        connection.remoteObjectInterface = NSXPCInterface(with: TargetTunnelXPC.self)
        connection.resume()
    }

    private func call<T>(_ operation: @escaping (TargetTunnelXPC, XPCReplyOnce<T>) -> Void) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let reply = XPCReplyOnce(continuation)
            reply.armTimeout(after: 5) { [weak self] in self?.connection.invalidate() }
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
                reply.fail(TunnelError.unavailable)
            }) as? TargetTunnelXPC else { reply.fail(TunnelError.unavailable); return }
            operation(proxy, reply)
        }
    }

    func prepare() async throws -> FileHandle {
        try await call { proxy, reply in
            proxy.prepare { handle, code in
                guard let handle, code == 0 else { reply.fail(TunnelError(rawValue: code) ?? .unavailable); return }
                reply.succeed(handle)
            }
        }
    }

    func activate() async throws { try await validate(true) }
    func heartbeat() async throws { try await validate(false) }
    private func validate(_ activate: Bool) async throws {
        let code: Int = try await call { proxy, reply in
            if activate { proxy.activate(withReply: reply.succeed) }
            else { proxy.heartbeat(withReply: reply.succeed) }
        }
        guard code == 0 else { throw TunnelError(rawValue: code) ?? .unavailable }
    }

    func release() async {
        let _: Void? = try? await call { proxy, reply in proxy.releaseTunnel { reply.succeed(()) } }
        connection.invalidate()
    }

    deinit { connection.invalidate() }
}

protocol TunnelForwarding: Sendable {
    func start(device: FileHandle, plan: TunnelPlan) async throws
    func pulse() throws
    func stop() async
}

// Used only by its owning session. Credentials travel over the lifetime pipe.
final class TunnelAdapter: TunnelForwarding, @unchecked Sendable {
    private let child = Process()
    private let input = Pipe()

    func start(device: FileHandle, plan: TunnelPlan) async throws {
        let ready = Pipe()
        let executable = Bundle.main.bundleURL.appending(path: "Contents/MacOS/TargetTun")
        child.executableURL = executable
        child.standardInput = input
        child.standardOutput = device
        child.standardError = ready
        try child.run()
        try device.close()
        let writer = input.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        let launch = try JSONSerialization.data(withJSONObject: ["Port": Int(plan.port), "Password": plan.password])
        try writer.write(contentsOf: launch + Data([10]))
        let reader = ready.fileHandleForReading
        guard fcntl(reader.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw TunnelError.adapter }
        var response = [UInt8]()
        for _ in 0..<100 {
            try Task.checkCancellation()
            guard child.isRunning else { throw TunnelError.adapter }
            var byte: UInt8 = 0
            while response.count < 6 && read(reader.fileDescriptor, &byte, 1) == 1 { response.append(byte) }
            if response.count == 6 {
                guard response == Array("READY\n".utf8) else { throw TunnelError.adapter }
                return
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw TunnelError.adapter
    }

    func pulse() throws {
        guard child.isRunning else { throw TunnelError.adapter }
        try input.fileHandleForWriting.write(contentsOf: Data([1]))
    }

    func stop() async {
        try? input.fileHandleForWriting.close()
        for _ in 0..<40 where child.isRunning { try? await Task.sleep(for: .milliseconds(10)) }
        if child.isRunning { child.terminate() }
    }
}

actor TunnelSession {
    private let transport: any TunnelTransport
    private let adapter: any TunnelForwarding
    private var monitor: Task<Void, Never>?
    private var started = false
    private var cleanup: Task<Void, Never>?
    private let interval: Duration

    init(transport: any TunnelTransport = TunnelConnection(), adapter: any TunnelForwarding = TunnelAdapter(),
         interval: Duration = .seconds(2)) {
        self.interval = interval
        self.transport = transport
        self.adapter = adapter
    }

    func start(_ plan: TunnelPlan, uplink: @escaping @Sendable () throws -> TunnelUplink = { try .current() },
               onLoss: @escaping @Sendable (TunnelError) -> Void) async throws {
        guard !started, cleanup == nil else { throw TunnelError.conflict }
        started = true
        do {
            try Task.checkCancellation()
            let device = try await transport.prepare()
            defer { try? device.close() }
            try Task.checkCancellation()
            guard cleanup == nil else { throw CancellationError() }
            do { try await adapter.start(device: device, plan: plan) }
            catch is CancellationError { throw CancellationError() }
            catch { throw TunnelError.adapter }
            try Task.checkCancellation()
            guard cleanup == nil else { throw CancellationError() }
            guard try uplink() == plan.uplink else { throw TunnelError.networkChanged }
            try await transport.activate()
            try Task.checkCancellation()
            guard cleanup == nil else { throw CancellationError() }
            monitor = Task { [weak self, interval] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: interval)
                        guard let self else { return }
                        try await self.check()
                    } catch {
                        guard !Task.isCancelled else { return }
                        await self?.stop()
                        onLoss(error as? TunnelError ?? .unavailable)
                        return
                    }
                }
            }
        } catch {
            await stop()
            throw error
        }
    }

    private func check() async throws {
        try await transport.heartbeat()
        try Task.checkCancellation()
        try adapter.pulse()
    }

    func stop() async {
        if let cleanup { return await cleanup.value }
        monitor?.cancel()
        monitor = nil
        let task = Task { [transport, adapter] in
            await adapter.stop()
            await transport.release()
        }
        cleanup = task
        await task.value
    }
}
