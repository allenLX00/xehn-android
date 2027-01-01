package gocore

import (
	"context"
	"io"
	"net"
	"net/http"
	"sync"
	"time"
)

// DialContext matches netstack.Net.DialContext and net.Dialer.DialContext,
// so the same speed ranking works over an Android TUN stack or a test dialer.
type DialContext func(ctx context.Context, network, addr string) (net.Conn, error)

// SpeedTestURL is the Windows-style bulk download target used for WARP
// endpoint ranking.
const SpeedTestURL = "https://speed.cloudflare.com/__down?bytes=100000000"

// SpeedTest measures aggregate steady-state download throughput over streams
// concurrent HTTP GETs through dial. It mirrors the Windows ranking probe:
// each stream slides a 1s warmup, then samples 500ms segments over a 2s
// window; the median of all segment samples is scaled by the stream count.
func SpeedTest(ctx context.Context, dial DialContext, url string, streams int) (float64, bool) {
	return speedTest(ctx, dial, url, streams, RankWarmup, RankSeg, RankWindow)
}

func speedTest(ctx context.Context, dial DialContext, url string, streams int, warmup, seg, window time.Duration) (float64, bool) {
	if streams < 1 {
		streams = 1
	}
	if url == "" {
		url = SpeedTestURL
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	runCtx, _ := context.WithTimeout(ctx, warmup+window+30*time.Second)
	_ = runCtx
	type result struct {
		segs []float64
	}
	results := make(chan result, streams)
	var wg sync.WaitGroup
	for i := 0; i < streams; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			client := &http.Client{Transport: &http.Transport{
				DialContext:       func(c context.Context, network, addr string) (net.Conn, error) { return dial(c, network, addr) },
				DisableKeepAlives: false,
			}}
			reqCtx, reqCancel := context.WithTimeout(ctx, warmup+window+30*time.Second)
			defer reqCancel()
			req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, url, nil)
			if err != nil {
				results <- result{}
				return
			}
			resp, err := client.Do(req)
			if err != nil || resp.StatusCode != http.StatusOK {
				if resp != nil {
					_ = resp.Body.Close()
				}
				results <- result{}
				return
			}
			segs := CollectSegments(io.LimitReader(resp.Body, 256<<20), warmup, seg, window)
			_ = resp.Body.Close()
			results <- result{segs: segs}
		}()
	}
	wg.Wait()
	close(results)
	var all []float64
	for r := range results {
		all = append(all, r.segs...)
	}
	median := MedianMbps(all)
	if median <= 0 {
		return 0, false
	}
	return AggregateStreamMbps(median, streams), true
}
