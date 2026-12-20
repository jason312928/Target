import Foundation
import SystemConfiguration

@objc(TargetTunnelV1)
protocol TargetTunnelXPC: NSObjectProtocol {
    func prepare(withReply reply: @escaping (FileHandle?, Int) -> Void)
    func activate(withReply reply: @escaping (Int) -> Void)
    func heartbeat(withReply reply: @escaping (Int) -> Void)
    func releaseTunnel(withReply reply: @escaping () -> Void)
}

enum TunnelError: Int, Error, Sendable {
    case unavailable = 1, conflict, networkChanged, device, routes, dns, adapter, configuration, engine
    var key: String { "tun.error.\(self)" }
}

enum TunnelContract {
    static let service = "com.jason312928.Target.TargetService.tun.v1"
    static let resolver = "198.18.0.2"
    static var supported: Bool {
        #if TARGET_NATIVE_TUN
        true
        #else
        false
        #endif
    }

    static func check(safety: HostNetworkSafetyMode, environment: HostNetworkEnvironmentStatus,
                      proxy: SystemProxyStatus) throws {
        guard safety.permitsNetworkWrites else { throw TunnelError.unavailable }
        guard environment.mayTakeOverNetwork, proxy.state == .disabled, proxy.error == nil,
              !proxy.hasRecoverySnapshot else { throw TunnelError.conflict }
    }
}

struct TunnelUplink: Equatable, Sendable {
    let name: String
    let resolver: String

    static func current() throws -> Self {
        func value(_ key: String) -> [String: Any]? {
            SCDynamicStoreCopyValue(nil, key as CFString) as? [String: Any]
        }
        guard let primary = value("State:/Network/Global/IPv4"),
              let name = primary["PrimaryInterface"] as? String,
              name.range(of: "^en[0-9]+$", options: .regularExpression) != nil,
              if_nametoindex(name) != 0,
              let service = primary["PrimaryService"] as? String,
              let addresses = (value("Setup:/Network/Service/\(service)/DNS")?["ServerAddresses"]
                ?? value("State:/Network/Service/\(service)/DNS")?["ServerAddresses"]) as? [String],
              let resolver = addresses.first(where: { address in
                  var ip = in_addr()
                  return inet_pton(AF_INET, address, &ip) == 1 && !address.hasPrefix("127.")
                      && !address.hasPrefix("198.18.0.") && address != "0.0.0.0"
              }) else { throw TunnelError.networkChanged }
        return Self(name: name, resolver: resolver)
    }
}
