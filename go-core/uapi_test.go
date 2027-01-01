package gocore

import (
	"encoding/base64"
	"strings"
	"testing"
)

func TestAccountUAPIRendering(t *testing.T) {
	key := base64.StdEncoding.EncodeToString([]byte("0123456789abcdef0123456789abcdef"))
	peer := base64.StdEncoding.EncodeToString([]byte("fedcba9876543210fedcba9876543210"))
	account := &Account{
		PrivateKey:    key,
		PeerPublicKey: peer,
		EndpointHost:  "engage.cloudflareclient.com",
		EndpointPort:  2408,
		AddressV4:     "172.16.0.2",
		AddressV6:     "2606:4700:110:8a36::1",
		MTU:           1280,
	}
	uapi, err := account.UAPI()
	if err != nil {
		t.Fatalf("UAPI: %v", err)
	}
	for _, want := range []string{
		"private_key=3031323334353637383961626364656630313233343536373839616263646566",
		"public_key=6665646362613938373635343332313066656463626139383736353433323130",
		"endpoint=engage.cloudflareclient.com:2408",
		"allowed_ip=0.0.0.0/0",
		"allowed_ip=::/0",
		"persistent_keepalive_interval=25",
	} {
		if !strings.Contains(uapi, want+"\n") {
			t.Fatalf("UAPI missing %q:\n%s", want, uapi)
		}
	}
	// IPv6 literal endpoints need brackets.
	account.EndpointHost = "2606:4700:103::2"
	uapi, err = account.UAPI()
	if err != nil || !strings.Contains(uapi, "endpoint=[2606:4700:103::2]:2408") {
		t.Fatalf("IPv6 endpoint render = %q err=%v", uapi, err)
	}
	// IPv4-only accounts omit ::/0.
	account.AddressV6 = ""
	uapi, _ = account.UAPI()
	if strings.Contains(uapi, "allowed_ip=::/0") {
		t.Fatalf("IPv4-only account must not route ::/0:\n%s", uapi)
	}
	// Invalid keys and endpoints are rejected.
	bad := *account
	bad.PrivateKey = "short"
	if _, err := bad.UAPI(); err == nil {
		t.Fatalf("expected error for short key")
	}
	bad = *account
	bad.EndpointPort = 0
	if _, err := bad.UAPI(); err == nil {
		t.Fatalf("expected error for invalid port")
	}
}
