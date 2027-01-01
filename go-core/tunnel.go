package gocore

import (
	"context"
	"fmt"
	"net"
	"net/netip"
	"time"

	awgconn "github.com/amnezia-vpn/amneziawg-go/conn"
	"github.com/amnezia-vpn/amneziawg-go/device"
	"github.com/amnezia-vpn/amneziawg-go/tun/netstack"
)

// NetstackTunnel is one real WARP WireGuard tunnel built on amneziawg-go's
// userspace netstack. It is the Android counterpart of the Windows core's
// per-endpoint carrier: the same device.NewDevice + IpcSet(UAPI) + Up flow,
// with an in-memory TUN so handshake/throughput probes never touch the system
// default route.
type NetstackTunnel struct {
	dev      *device.Device
	net      *netstack.Net
	endpoint string
}

// StartNetstackTunnel brings up a WireGuard tunnel to endpoint (host:port).
// When endpoint is empty the account's registered endpoint is used.
func StartNetstackTunnel(account *Account, endpoint string) (*NetstackTunnel, error) {
	if account == nil {
		return nil, fmt.Errorf("nil WARP account")
	}
	acct := *account
	if endpoint != "" {
		host, portStr, err := net.SplitHostPort(endpoint)
		if err != nil {
			return nil, fmt.Errorf("endpoint %q: %w", endpoint, err)
		}
		port, err := net.LookupPort("udp", portStr)
		if err != nil {
			return nil, fmt.Errorf("endpoint port %q: %w", portStr, err)
		}
		acct.EndpointHost, acct.EndpointPort = host, port
	}
	uapi, err := acct.UAPI()
	if err != nil {
		return nil, err
	}
	local, err := netip.ParseAddr(account.AddressV4)
	if err != nil {
		return nil, fmt.Errorf("WARP address: %w", err)
	}
	dns := netip.MustParseAddr("1.1.1.1")
	mtu := account.MTU
	if mtu < 1280 {
		mtu = 1280
	}
	tunDev, tnet, err := netstack.CreateNetTUN([]netip.Addr{local}, []netip.Addr{dns}, mtu)
	if err != nil {
		return nil, err
	}
	dev := device.NewDevice(tunDev, awgconn.NewDefaultBind(), device.NewLogger(device.LogLevelError, ""))
	if err := dev.IpcSet(uapi); err != nil {
		dev.Close()
		return nil, err
	}
	if err := dev.Up(); err != nil {
		dev.Close()
		return nil, err
	}
	return &NetstackTunnel{dev: dev, net: tnet, endpoint: endpoint}, nil
}

// DialContext dials through the WireGuard tunnel (same signature as
// netstack.Net.DialContext and net.Dialer.DialContext).
func (t *NetstackTunnel) DialContext(ctx context.Context, network, addr string) (net.Conn, error) {
	return t.net.DialContext(ctx, network, addr)
}

// Close tears down the device and its in-memory TUN.
func (t *NetstackTunnel) Close() {
	if t != nil && t.dev != nil {
		t.dev.Close()
	}
}

// NetstackProbeFactory returns a ranker ProbeFunc that proves an endpoint end
// to end: it brings up a real WireGuard tunnel to the endpoint and measures
// the time to complete a TCP connect through it. Dead endpoints fail.
func NetstackProbeFactory(account *Account) ProbeFunc {
	return func(ctx context.Context, endpoint string) (float64, bool) {
		started := time.Now()
		tunnel, err := StartNetstackTunnel(account, endpoint)
		if err != nil {
			return 0, false
		}
		defer tunnel.Close()
		dialCtx, cancel := context.WithTimeout(ctx, 6*time.Second)
		defer cancel()
		conn, err := tunnel.DialContext(dialCtx, "tcp", "1.1.1.1:443")
		if err != nil {
			return 0, false
		}
		_ = conn.Close()
		return float64(time.Since(started).Milliseconds()), true
	}
}

// NetstackSpeedFactory returns the SpeedFunc consumed by Ranker: for each
// endpoint it raises a real WireGuard tunnel and runs the Windows-style
// 4-stream steady-state download probe through it.
func NetstackSpeedFactory(account *Account) SpeedFunc {
	return SpeedFuncFor(func(ctx context.Context, endpoint string) (DialContext, error) {
		tunnel, err := StartNetstackTunnel(account, endpoint)
		if err != nil {
			return nil, err
		}
		return func(c context.Context, network, addr string) (net.Conn, error) {
			return tunnel.DialContext(c, network, addr)
		}, nil
	})
}
