# Experimental TUN mode on macOS

TUN mode is opt-in at build time and off by default at launch. It uses a native utun device and requires the matching TargetService. It does not require a Network Extension entitlement. Local builds retain their usual network safety restrictions. An unsigned build is useful for compilation checks only.

## Build

Use Xcode with the macOS 15 SDK or newer and Go 1.24.7 or newer. Set the Xcode build setting `TARGET_ENABLE_TUN=YES`. If Go is outside the build environment's search path, set `TARGET_GO` to the absolute path of its executable. Keep the app, helper and embedded TargetTun executable together. Rebuild the entire bundle after changing any component.

## Connect

In a network-enabled test build, select a validated profile, install the engine and approve the matching helper. While disconnected, choose **TUN Mode** on the dashboard, then connect. Disconnect before switching modes. The choice lasts for the current app session. System Proxy and TUN cannot run together. Imported profiles cannot create network interfaces.

The helper creates a single device. A separate unprivileged gVisor process forwards TCP and UDP to an authenticated loopback SOCKS inlet in the same sing-box engine as the profile. Only the launch copy is modified. The helper adds four IPv4/IPv6 half-default routes after the adapter reports ready. It registers a temporary supplemental DNS resolver and monitors the route entries, resolver and engine. Cleanup relies on device and dynamic-store session lifetime. It never issues a route delete or changes persistent service DNS.

## Scope

- The current physical uplink must be Wi-Fi or Ethernet with IPv4 and a usable IPv4 DNS server. Reconnect after switching networks. IPv6-only uplinks are unsupported.
- With no profile DNS servers, DNS uses the physical network's resolver. Bootstrap resolution also uses this resolver by default. This can expose DNS queries to the local network. TUN does not guarantee encrypted DNS.
- Custom interface bindings, system DNS transports, legacy DNS servers, endpoints and services are rejected. Domain matching depends on DNS reverse mapping and protocol sniffing.
- More-specific system routes such as local networks can bypass the tunnel. ICMP forwarding, a kill switch and seamless failover are outside this implementation. On failure traffic can resume over the physical network.
- Real macOS routing, resolver selection, helper authorization, crash recovery and network transitions require isolated integration testing before daily use.
