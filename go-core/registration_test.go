package gocore

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestRegisterWarpAndRenderConfig(t *testing.T) {
	var got regRequest
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/reg" {
			http.NotFound(w, r)
			return
		}
		if err := json.NewDecoder(r.Body).Decode(&got); err != nil {
			t.Errorf("decode reg request: %v", err)
		}
		if got.KeyType != "curve25519" || got.TunnelType != "wireguard" || got.Key == "" {
			t.Errorf("unexpected reg request: %+v", got)
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"id":    "dev-123",
			"token": "secret-token",
			"config": map[string]any{
				"interface": map[string]any{"addresses": map[string]any{"v4": "172.16.0.2", "v6": "2606:4700:110:8a36::1"}},
				"peers": []map[string]any{{
					"public_key": "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=",
					"endpoint":   map[string]any{"host": "engage.cloudflareclient.com", "ports": []int{2408, 500}},
				}},
			},
		})
	}))
	defer server.Close()
	account, err := RegisterWarp(context.Background(), server.Client(), server.URL)
	if err != nil {
		t.Fatalf("RegisterWarp: %v", err)
	}
	if account.PrivateKey == "" || account.PublicKey != got.Key {
		t.Fatalf("account keys invalid: %+v (registered key %q)", account, got.Key)
	}
	if account.PeerPublicKey == "" || account.EndpointPort != 2408 || account.AddressV4 != "172.16.0.2" || account.AddressV6 == "" {
		t.Fatalf("account fields invalid: %+v", account)
	}
	cfg := account.WireGuardConfig()
	for _, want := range []string{"PrivateKey = " + account.PrivateKey, "Address = 172.16.0.2/32, 2606:4700:110:8a36::1/128", "Endpoint = engage.cloudflareclient.com:2408", "AllowedIPs = 0.0.0.0/0, ::/0", "PersistentKeepalive = 25", "MTU = 1280"} {
		if !strings.Contains(cfg, want) {
			t.Fatalf("rendered config missing %q:\n%s", want, cfg)
		}
	}
}

func TestRegisterWarpRejectsBadResponse(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusBadGateway)
	}))
	defer server.Close()
	if _, err := RegisterWarp(context.Background(), server.Client(), server.URL); err == nil {
		t.Fatalf("expected error on HTTP 502")
	}
}
