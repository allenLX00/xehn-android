package gocore

import (
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"strings"
)

// UAPI renders the WireGuard configuration consumed by amneziawg-go's
// device.IpcSet: base64 keys become lowercase hex, the peer endpoint and
// allowed IPs are rendered with defensive prefixes (same role as Windows
// tunnel.go's IpcSet calls).
func (a *Account) UAPI() (string, error) {
	priv, err := base64ToHex(a.PrivateKey)
	if err != nil {
		return "", fmt.Errorf("private key: %w", err)
	}
	peer, err := base64ToHex(a.PeerPublicKey)
	if err != nil {
		return "", fmt.Errorf("peer public key: %w", err)
	}
	if a.EndpointHost == "" || a.EndpointPort < 1 || a.EndpointPort > 65535 {
		return "", fmt.Errorf("endpoint is invalid")
	}
	host := a.EndpointHost
	if strings.Contains(host, ":") && !strings.HasPrefix(host, "[") {
		host = "[" + host + "]"
	}
	var b strings.Builder
	// IpcSet requires the device to be down before replacing keys; Up() is
	// called by the device owner after IpcSet succeeds.
	fmt.Fprintf(&b, "private_key=%s\n", priv)
	fmt.Fprintf(&b, "public_key=%s\n", peer)
	fmt.Fprintf(&b, "endpoint=%s:%d\n", host, a.EndpointPort)
	b.WriteString("allowed_ip=0.0.0.0/0\n")
	if a.AddressV6 != "" {
		b.WriteString("allowed_ip=::/0\n")
	}
	b.WriteString("persistent_keepalive_interval=25\n")
	return b.String(), nil
}

func base64ToHex(value string) (string, error) {
	raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(value))
	if err != nil {
		return "", err
	}
	if len(raw) != 32 {
		return "", fmt.Errorf("want 32 key bytes, got %d", len(raw))
	}
	return hex.EncodeToString(raw), nil
}
