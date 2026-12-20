package main

import (
	stdbuf "bufio"
	"context"
	"github.com/sagernet/gvisor/pkg/tcpip"
	"github.com/sagernet/gvisor/pkg/tcpip/adapters/gonet"
	"github.com/sagernet/gvisor/pkg/tcpip/header"
	"github.com/sagernet/gvisor/pkg/tcpip/link/channel"
	"github.com/sagernet/gvisor/pkg/tcpip/stack"
	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing/common/logger"
	"io"
	"net"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"

	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/protocol/socks"
	S "github.com/sagernet/sing/protocol/socks/socks5"
)

func TestLaunchInput(t *testing.T) {
	for _, input := range []string{"", "{}\n", strings.Repeat("x", 600) + "\n", "{\"Port\":80}\n"} {
		if _, err := readConfig(stdbuf.NewReaderSize(strings.NewReader(input), 512)); err == nil {
			t.Fatal("accepted malformed input")
		}
	}
	valid := "{\"Port\":50000,\"Password\":\"" + strings.Repeat("x", 43) + "\"}\n"
	if _, err := readConfig(stdbuf.NewReader(strings.NewReader(valid))); err != nil {
		t.Fatal(err)
	}
}

func TestLoopAndRelayGuards(t *testing.T) {
	if _, err := (localDialer{}).DialContext(context.Background(), "tcp", M.ParseSocksaddr("192.0.2.1:53")); err == nil {
		t.Fatal("non-local relay accepted")
	}
	for _, s := range []string{"127.0.0.1:53", "[::1]:80", "224.0.0.1:123", "0.0.0.0:53"} {
		if _, err := (relay{}).PrepareConnection("udp", M.Socksaddr{}, M.ParseSocksaddr(s), nil, 0); err == nil {
			t.Fatal(s)
		}
	}
}

// An authenticated, in-memory echo destination behind a local SOCKS server.
// The documentation addresses are only serialized into SOCKS requests.
func TestSOCKSForwarding(t *testing.T) {
	for _, network := range []string{"tcp", "udp"} {
		for _, target := range []string{"192.0.2.1:53", "[2001:db8::1]:443"} {
			t.Run(network+"/"+target, func(t *testing.T) {
				tcp, err := net.Listen("tcp4", "127.0.0.1:0")
				if err != nil {
					t.Fatal(err)
				}
				defer tcp.Close()
				udp, err := net.ListenPacket("udp4", "127.0.0.1:0")
				if err != nil {
					t.Fatal(err)
				}
				defer udp.Close()
				deadline := time.Now().Add(3 * time.Second)
				udp.SetDeadline(deadline)
				dst := M.ParseSocksaddr(target)
				client := socks.NewClient(localDialer{N.SystemDialer}, M.SocksaddrFromNet(tcp.Addr()), socks.Version5, "target", "test")
				ctx, cancel := context.WithDeadline(context.Background(), deadline)
				defer cancel()
				result := make(chan error, 1)
				go func() {
					conn, err := tcp.Accept()
					if err != nil {
						result <- err
						return
					}
					defer conn.Close()
					conn.SetDeadline(deadline)
					r := stdbuf.NewReader(conn)
					if _, err = S.ReadAuthRequest(r); err != nil {
						result <- err
						return
					}
					S.WriteAuthResponse(conn, S.AuthResponse{Method: S.AuthTypeUsernamePassword})
					auth, err := S.ReadUsernamePasswordAuthRequest(r)
					if err != nil || auth.Username != "target" || auth.Password != "test" {
						result <- io.ErrUnexpectedEOF
						return
					}
					S.WriteUsernamePasswordAuthResponse(conn, S.UsernamePasswordAuthResponse{})
					req, err := S.ReadRequest(r)
					if err != nil || (network == "tcp" && req.Destination != dst) || (network == "udp" && req.Command != S.CommandUDPAssociate) {
						result <- io.ErrUnexpectedEOF
						return
					}
					S.WriteResponse(conn, S.Response{Bind: M.SocksaddrFromNet(udp.LocalAddr())})
					if network == "tcp" {
						_, err = io.CopyN(conn, r, 4)
					} else {
						packet := make([]byte, 1024)
						n, peer, e := udp.ReadFrom(packet)
						if e != nil {
							result <- e
							return
						}
						_, err = udp.WriteTo(packet[:n], peer)
					}
					result <- err
				}()
				left, right := channel.New(32, 1500, ""), channel.New(32, 1500, "")
				host, err := tun.NewGVisorStack(left)
				if err != nil {
					t.Fatal(err)
				}

				peer, err := tun.NewStack("gvisor", tun.StackOptions{
					Context: ctx, Tun: memoryDevice{endpoint: right}, Logger: logger.NOP(), Handler: relay{client},
					TunOptions: tun.Options{Inet4Address: []netip.Prefix{netip.MustParsePrefix("198.18.0.1/30")}},
					UDPTimeout: time.Second, ICMPTimeout: time.Second,
				})
				if err != nil {
					t.Fatal(err)
				}
				if err = peer.Start(); err != nil {
					t.Fatal(err)
				}
				var pumps sync.WaitGroup
				pump := func(from, to *channel.Endpoint) {
					defer pumps.Done()
					for {
						pkt := from.ReadContext(ctx)
						if pkt == nil {
							return
						}
						wire := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: pkt.ToBuffer()})
						to.InjectInbound(pkt.NetworkProtocolNumber, wire)
						wire.DecRef()
						pkt.DecRef()
					}
				}
				pumps.Add(2)
				go pump(left, right)
				go pump(right, left)
				defer func() {
					cancel()
					pumps.Wait()
					host.Close()
					peer.Close()
					left.Close()
					right.Close()
				}()
				networkID := header.IPv4ProtocolNumber
				local := netip.MustParseAddr("198.18.0.1")
				if dst.Addr.Is6() {
					networkID = header.IPv6ProtocolNumber
					local = netip.MustParseAddr("fdfe:dcba:9876::1")
				}
				if e := host.AddProtocolAddress(tun.DefaultNIC, tcpip.ProtocolAddress{Protocol: networkID, AddressWithPrefix: tun.AddressFromAddr(local).WithPrefix()}, stack.AddressProperties{}); e != nil {
					t.Fatal(e)
				}
				remote := tcpip.FullAddress{NIC: tun.DefaultNIC, Addr: tun.AddressFromAddr(dst.Addr), Port: dst.Port}
				var app net.Conn
				if network == "tcp" {
					app, err = gonet.DialContextTCP(ctx, host, remote, networkID)
				} else {
					app, err = gonet.DialUDP(host, nil, &remote, networkID)
				}
				if err != nil {
					t.Fatal(err)
				}
				defer app.Close()
				app.SetDeadline(deadline)
				if _, err = app.Write([]byte("echo")); err != nil {
					t.Fatal(err)
				}
				data := make([]byte, 1024)
				n, err := app.Read(data)
				if err != nil || string(data[:n]) != "echo" {
					t.Fatalf("echo failed: %v", err)
				}
				if err = <-result; err != nil {
					t.Fatal(err)
				}
			})
		}
	}
}

// Two gVisor stacks connected only by an in-memory link.
type memoryDevice struct {
	tun.GVisorTun
	endpoint stack.LinkEndpoint
}

func (d memoryDevice) NewEndpoint() (stack.LinkEndpoint, stack.NICOptions, error) {
	return d.endpoint, stack.NICOptions{}, nil
}
