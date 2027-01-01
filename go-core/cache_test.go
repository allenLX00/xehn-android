package gocore

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestEndpointCacheRoundTripAndExpiry(t *testing.T) {
	dir := t.TempDir()
	now := time.Now().UTC()
	scores := []EndpointScore{
		{Endpoint: "162.159.192.1:2408", SpeedMbps: 40, LatencyMs: 90, MeasuredAt: now},
		{Endpoint: "162.159.192.2:2408", SpeedMbps: 120, LatencyMs: 70, MeasuredAt: now},
	}
	if err := SaveEndpointCache(dir, scores); err != nil {
		t.Fatalf("SaveEndpointCache: %v", err)
	}
	loaded := LoadEndpointCache(dir, now.Add(time.Hour))
	if len(loaded) != 2 || loaded[0].Endpoint != "162.159.192.2:2408" {
		t.Fatalf("loaded cache = %+v, want fastest first", loaded)
	}
	if got := LoadEndpointCache(dir, now.Add(EndpointCacheTTL+time.Minute)); len(got) != 0 {
		t.Fatalf("expired cache still returned %d entries", len(got))
	}
	if got := LoadEndpointCache(t.TempDir(), now); len(got) != 0 {
		t.Fatalf("missing cache returned %d entries", len(got))
	}
	corrupt := t.TempDir()
	if err := os.WriteFile(filepath.Join(corrupt, EndpointCacheFile), []byte("{not json"), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := LoadEndpointCache(corrupt, now); len(got) != 0 {
		t.Fatalf("corrupt cache returned %d entries", len(got))
	}
}
