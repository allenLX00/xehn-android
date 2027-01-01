package gocore

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

// DefaultRegistrationAPI is the WARP consumer registration endpoint used by
// Windows v4.6.18 / wgcf. Android calls it directly over a protected physical
// socket before any tunnel exists, so no MASQUE bootstrap is required.
const DefaultRegistrationAPI = "https://api.cloudflareclient.com/v0a5641"

// Account is a registered free WARP WireGuard identity.
type Account struct {
	PrivateKey    string
	PublicKey     string
	PeerPublicKey string
	EndpointHost  string
	EndpointPort  int
	AddressV4     string
	AddressV6     string
	MTU           int
}

type regRequest struct {
	Key        string `json:"key"`
	KeyType    string `json:"key_type"`
	TunnelType string `json:"tunnel_type"`
	TOS        string `json:"tos"`
}

type regEndpoint struct {
	Host  string `json:"host"`
	V4    string `json:"v4"`
	V6    string `json:"v6"`
	Ports []int  `json:"ports"`
}

type regPeer struct {
	PublicKey string      `json:"public_key"`
	Endpoint  regEndpoint `json:"endpoint"`
}

type regAddresses struct {
	V4 string `json:"v4"`
	V6 string `json:"v6"`
}

type regInterface struct {
	Addresses regAddresses `json:"addresses"`
}

type regConfig struct {
	Peers     []regPeer    `json:"peers"`
	Interface regInterface `json:"interface"`
}

type regResponse struct {
	ID     string    `json:"id"`
	Token  string    `json:"token"`
	Config regConfig `json:"config"`
}

func regHeaders(token string) map[string]string {
	h := map[string]string{
		"Content-Type":      "application/json; charset=UTF-8",
		"User-Agent":        "1.1.1.1/6.38.9-5641 (Android 16.0.0)",
		"CF-Client-Version": "a-6.38.9-5641",
	}
	if token != "" {
		h["Authorization"] = "Bearer " + token
	}
	return h
}

func regDo(ctx context.Context, client *http.Client, method, url string, token string, body []byte) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, method, url, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	for k, v := range regHeaders(token) {
		req.Header.Set(k, v)
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, 128<<10))
	if err != nil {
		return nil, err
	}
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		return nil, fmt.Errorf("warp registration HTTP %d", resp.StatusCode)
	}
	return data, nil
}

// RegisterWarp creates a fresh WARP device and returns its WireGuard identity.
// baseURL may be empty to use DefaultRegistrationAPI.
func RegisterWarp(ctx context.Context, client *http.Client, baseURL string) (*Account, error) {
	if client == nil {
		client = &http.Client{Timeout: 15 * time.Second}
	}
	if baseURL == "" {
		baseURL = DefaultRegistrationAPI
	}
	baseURL = strings.TrimRight(baseURL, "/")
	key, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	pub := base64.StdEncoding.EncodeToString(key.PublicKey().Bytes())
	body, _ := json.Marshal(regRequest{Key: pub, KeyType: "curve25519", TunnelType: "wireguard", TOS: time.Now().UTC().Format(time.RFC3339)})
	raw, err := regDo(ctx, client, http.MethodPost, baseURL+"/reg", "", body)
	if err != nil {
		return nil, err
	}
	var reg regResponse
	if err := json.Unmarshal(raw, &reg); err != nil {
		return nil, fmt.Errorf("warp registration response: %w", err)
	}
	if reg.ID == "" || len(reg.Config.Peers) == 0 || reg.Config.Peers[0].PublicKey == "" {
		if reg.ID == "" || reg.Token == "" {
			return nil, errors.New("warp registration response invalid")
		}
		// Some responses omit config: fetch the device like wgcf.
		devRaw, err := regDo(ctx, client, http.MethodGet, baseURL+"/reg/"+reg.ID, reg.Token, nil)
		if err != nil {
			return nil, err
		}
		var dev regResponse
		if err := json.Unmarshal(devRaw, &dev); err != nil {
			return nil, fmt.Errorf("warp device response: %w", err)
		}
		if dev.ID != "" && dev.ID != reg.ID {
			return nil, errors.New("warp device id mismatch")
		}
		reg.Config = dev.Config
	}
	if reg.Config.Peers[0].PublicKey == "" || reg.Config.Interface.Addresses.V4 == "" {
		return nil, errors.New("warp registration response invalid")
	}
	peer := reg.Config.Peers[0]
	host := peer.Endpoint.Host
	if host == "" {
		host = peer.Endpoint.V4
	}
	if host == "" {
		return nil, errors.New("warp registration endpoint missing")
	}
	port := 2408
	if len(peer.Endpoint.Ports) > 0 && peer.Endpoint.Ports[0] > 0 {
		port = peer.Endpoint.Ports[0]
	}
	return &Account{
		PrivateKey:    base64.StdEncoding.EncodeToString(key.Bytes()),
		PublicKey:     pub,
		PeerPublicKey: peer.PublicKey,
		EndpointHost:  host,
		EndpointPort:  port,
		AddressV4:     reg.Config.Interface.Addresses.V4,
		AddressV6:     reg.Config.Interface.Addresses.V6,
		MTU:           1280,
	}, nil
}

// WireGuardConfig renders an INI profile (same shape as wgcf / Windows).
func (a *Account) WireGuardConfig() string {
	addr := a.AddressV4 + "/32"
	allowed := "0.0.0.0/0"
	if a.AddressV6 != "" {
		addr += ", " + a.AddressV6 + "/128"
		allowed += ", ::/0"
	}
	host := a.EndpointHost
	if strings.Contains(host, ":") && !strings.HasPrefix(host, "[") {
		host = "[" + host + "]"
	}
	return fmt.Sprintf("[Interface]\nPrivateKey = %s\nAddress = %s\nDNS = 1.1.1.1, 1.0.0.1\nMTU = %d\n\n[Peer]\nPublicKey = %s\nEndpoint = %s:%d\nAllowedIPs = %s\nPersistentKeepalive = 25\n",
		a.PrivateKey, addr, a.MTU, a.PeerPublicKey, host, a.EndpointPort, allowed)
}
