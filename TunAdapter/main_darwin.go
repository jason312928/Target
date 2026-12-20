// One unprivileged process per tunnel. No device creation, routes or DNS writes.
package main

import (
	stdbuf "bufio"
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"os"
	"time"

	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing/common/bufio"
	"github.com/sagernet/sing/common/logger"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/protocol/socks"
	"golang.org/x/sys/unix"
)

type config struct {
	Port     uint16
	Password string
}

func readConfig(r *stdbuf.Reader) (config, error) {
	var c config
	line, err := r.ReadSlice('\n')
	if err != nil || json.Unmarshal(line, &c) != nil || c.Port < 49152 || len(c.Password) != 43 {
		return config{}, errors.New("invalid launch parameters")
	}
	return c, nil
}

// Limit both the SOCKS control connection and its UDP relay to loopback.
type localDialer struct{ N.Dialer }

func (l localDialer) DialContext(ctx context.Context, network string, addr M.Socksaddr) (net.Conn, error) {
	if addr.Addr != netip.MustParseAddr("127.0.0.1") || addr.Port == 0 {
		return nil, tun.ErrDrop
	}
	c, err := l.Dialer.DialContext(ctx, network, addr)
	if err == nil && network == N.NetworkTCP {
		c.SetDeadline(time.Now().Add(10 * time.Second))
	}
	return c, err
}

type relay struct{ client *socks.Client }

func (h relay) PrepareConnection(network string, _ M.Socksaddr, dst M.Socksaddr, _ tun.DirectRouteContext, _ time.Duration) (tun.DirectRouteDestination, error) {
	if (network != N.NetworkTCP && network != N.NetworkUDP) || !dst.Addr.IsGlobalUnicast() || dst.Port == 0 {
		return nil, tun.ErrDrop
	}
	return nil, nil
}
func (h relay) NewConnectionEx(ctx context.Context, src net.Conn, _ M.Socksaddr, dst M.Socksaddr, done N.CloseHandlerFunc) {
	out, err := h.client.DialContext(ctx, N.NetworkTCP, dst)
	if err != nil {
		N.CloseOnHandshakeFailure(src, done, err)
		return
	}
	defer out.Close()
	defer src.Close()
	out.SetDeadline(time.Time{})
	if err = N.ReportConnHandshakeSuccess(src, out); err == nil {
		err = bufio.CopyConn(ctx, src, out)
	}
	if done != nil {
		done(err)
	}
}
func (h relay) NewPacketConnectionEx(ctx context.Context, src N.PacketConn, _ M.Socksaddr, dst M.Socksaddr, done N.CloseHandlerFunc) {
	out, err := h.client.ListenPacket(ctx, dst)
	if err != nil {
		N.CloseOnHandshakeFailure(src, done, err)
		return
	}
	defer out.Close()
	defer src.Close()
	if err = N.ReportPacketConnHandshakeSuccess(src, out); err == nil {
		err = bufio.CopyPacketConn(ctx, src, bufio.NewPacketConn(out))
	}
	if done != nil {
		done(err)
	}
}

func main() {
	if os.Geteuid() == 0 {
		os.Exit(1)
	}
	input := stdbuf.NewReaderSize(os.Stdin, 512)
	c, err := readConfig(input)
	if err != nil {
		os.Exit(1)
	}
	// Process passes the device as stdout. Retain a private fd and never log to it.
	fd, err := unix.Dup(1)
	if err != nil || fd < 3 {
		os.Exit(1)
	}
	if unix.Dup2(2, 1) != nil {
		os.Exit(1)
	}
	name, err := unix.GetsockoptString(fd, 2, 2) // SYSPROTO_CONTROL, UTUN_OPT_IFNAME
	if err != nil || len(name) < 5 || name[:4] != "utun" {
		os.Exit(1)
	}
	options := tun.Options{Name: name, FileDescriptor: fd, EXP_ExternalConfiguration: true, MTU: 1500,
		Inet4Address: []netip.Prefix{netip.MustParsePrefix("198.18.0.1/30")},
		Inet6Address: []netip.Prefix{netip.MustParsePrefix("fdfe:dcba:9876::1/126")}, Logger: logger.NOP()}
	device, err := tun.New(options)
	if err != nil {
		os.Exit(1)
	}
	server := M.Socksaddr{Addr: netip.MustParseAddr("127.0.0.1"), Port: c.Port}
	handler := relay{socks.NewClient(localDialer{N.SystemDialer}, server, socks.Version5, "target", c.Password)}
	stack, err := tun.NewStack("gvisor", tun.StackOptions{Context: context.Background(), Tun: device, TunOptions: options,
		UDPTimeout: 2 * time.Minute, ICMPTimeout: 10 * time.Second, Handler: handler, Logger: logger.NOP()})
	if err != nil || stack.Start() != nil || device.Start() != nil {
		os.Exit(1)
	}
	if _, err = os.Stderr.WriteString("READY\n"); err != nil {
		os.Exit(1)
	}
	// EOF on parent death or an explicit stop ends all flows and releases every FD.
	watchdog := time.AfterFunc(12*time.Second, func() { os.Exit(1) })
	defer watchdog.Stop()
	for {
		pulse, err := input.ReadByte()
		if err != nil || pulse != 1 {
			return
		}
		watchdog.Reset(12 * time.Second)
	}
}
