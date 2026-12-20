# TargetTun

This single-session macOS adapter uses sing-tun, sing and gVisor at the revisions in go.mod. The parent passes an existing utun descriptor as stdout, writes a bounded JSON launch record to stdin and waits for READY on stderr. It then sends one heartbeat byte after each successful lease check. EOF or an expired heartbeat ends the process. There are no command-line secrets or device-creation APIs in the adapter.

Run `go test -race -tags with_gvisor ./...` on macOS. The packet tests join two gVisor stacks in memory and use a synthetic SOCKS service on 127.0.0.1. They require no device, routes, public network access at test time or privileged process.
