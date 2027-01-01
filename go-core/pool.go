package gocore

import "net/netip"

// WARP WireGuard endpoint pool, identical to the Windows v4.6.18 client
// (warp.go) and the Rust scanner already shipped in this repository.
var (
	// PrimaryWarpPorts are tried first.
	PrimaryWarpPorts = []uint16{2408, 500, 1701, 4500}
	// ExtendedWarpPorts are only swept when no primary port answers.
	ExtendedWarpPorts = []uint16{
		854, 859, 864, 878, 880, 890, 891, 894, 903, 908, 2371, 2506, 3138,
		3476, 3581, 3854, 4177, 4198, 4233, 5279,
	}
	// WarpPrefixes are the IPv4 /24 networks that host WARP WireGuard.
	WarpPrefixes = []netip.Prefix{
		netip.MustParsePrefix("162.159.192.0/24"),
		netip.MustParsePrefix("162.159.193.0/24"),
		netip.MustParsePrefix("162.159.195.0/24"),
		netip.MustParsePrefix("188.114.96.0/24"),
		netip.MustParsePrefix("188.114.97.0/24"),
		netip.MustParsePrefix("188.114.98.0/24"),
		netip.MustParsePrefix("188.114.99.0/24"),
		netip.MustParsePrefix("8.35.211.0/24"),
		netip.MustParsePrefix("8.39.125.0/24"),
		netip.MustParsePrefix("8.39.204.0/24"),
		netip.MustParsePrefix("8.39.214.0/24"),
	}
)

// CandidateEndpoints returns a deterministic bounded list of WARP endpoints:
// host octets .1..8 of each prefix, primary ports first and extended ports
// only when includeExtra is true.
func CandidateEndpoints(includeExtra bool, max int) []netip.AddrPort {
	if max <= 0 {
		return nil
	}
	ports := append([]uint16(nil), PrimaryWarpPorts...)
	if includeExtra {
		ports = append(ports, ExtendedWarpPorts...)
	}
	out := make([]netip.AddrPort, 0, max)
	for _, prefix := range WarpPrefixes {
		base := prefix.Masked().Addr().As4()
		for host := byte(1); host <= 8; host++ {
			base[3] = host
			ip := netip.AddrFrom4(base)
			for _, port := range ports {
				out = append(out, netip.AddrPortFrom(ip, port))
				if len(out) >= max {
					return out
				}
			}
		}
	}
	return out
}
