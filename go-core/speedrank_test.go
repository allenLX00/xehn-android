package gocore

import (
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func TestSpeedTestAggregatesStreams(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/octet-stream")
		buf := make([]byte, 32<<10)
		for i := 0; i < 400; i++ {
			if _, err := w.Write(buf); err != nil {
				return
			}
			if flusher, ok := w.(http.Flusher); ok {
				flusher.Flush()
			}
			time.Sleep(1 * time.Millisecond)
		}
	}))
	defer server.Close()
	dial := func(ctx context.Context, network, addr string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, addr)
	}
	mbps, ok := speedTest(context.Background(), dial, server.URL, 4, 30*time.Millisecond, 50*time.Millisecond, 120*time.Millisecond)
	if !ok || mbps <= 0 {
		t.Fatalf("speedTest = %v ok=%v, want positive aggregate", mbps, ok)
	}
}

func TestSpeedTestFailureIsNotMeasured(t *testing.T) {
	dial := func(ctx context.Context, network, addr string) (net.Conn, error) {
		return nil, &net.OpError{Op: "dial", Net: network, Err: context.DeadlineExceeded}
	}
	if _, ok := speedTest(context.Background(), dial, "http://example.invalid/", 4, 10*time.Millisecond, 10*time.Millisecond, 20*time.Millisecond); ok {
		t.Fatalf("failed dial must report unmeasured, not zero capacity")
	}
}
