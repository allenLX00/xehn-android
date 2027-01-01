package gocore

import (
	"context"
	"sort"
	"sync"
	"time"
)

// EndpointRankProbeCount caps how many top latency-ranked candidates receive
// the (more expensive) 4-stream throughput measurement. Matches Windows
// tuning.go endpointRankProbeCount = 4.
const EndpointRankProbeCount = 4

// ProbeFunc checks endpoint liveness (real WireGuard handshake) and returns
// its RTT in milliseconds. ok=false means dead.
type ProbeFunc func(ctx context.Context, endpoint string) (latencyMs float64, ok bool)

// SpeedFunc measures aggregate throughput in Mbps through one endpoint using
// a real tunnel and the 4-stream probe. ok=false means unmeasured.
type SpeedFunc func(ctx context.Context, endpoint string) (mbps float64, ok bool)

// Ranker configures one endpoint preference pass.
type Ranker struct {
	// ProbeCount is the number of fastest latency candidates to speed-test.
	ProbeCount int
	// Concurrency bounds simultaneous handshake probes.
	Concurrency int
	// Now overrides the clock in tests; nil uses time.Now.
	Now func() time.Time
}

// Rank returns the fastest usable endpoints first. Latency is only a filter
// and ordering fallback: every surviving top candidate is measured with the
// 4-stream throughput probe, and endpoints that could not be measured fall
// back behind measured ones ordered by latency. No result is fabricated.
func (r Ranker) Rank(ctx context.Context, candidates []string, probe ProbeFunc, speed SpeedFunc) []EndpointScore {
	if len(candidates) == 0 {
		return nil
	}
	limit := r.Concurrency
	if limit < 1 || limit > 32 {
		limit = 32
	}
	nowFn := r.Now
	if nowFn == nil {
		nowFn = time.Now
	}
	now := nowFn().UTC()
	type pinged struct {
		endpoint  string
		latencyMs float64
	}
	var (
		mu      sync.Mutex
		alive   []pinged
		sem     = make(chan struct{}, limit)
		wg      sync.WaitGroup
	)
	for _, endpoint := range candidates {
		wg.Add(1)
		go func(ep string) {
			defer wg.Done()
			select {
			case sem <- struct{}{}:
			case <-ctx.Done():
				return
			}
			defer func() { <-sem }()
			latency, ok := probe(ctx, ep)
			if !ok || latency <= 0 {
				return
			}
			mu.Lock()
			alive = append(alive, pinged{endpoint: ep, latencyMs: latency})
			mu.Unlock()
		}(endpoint)
	}
	wg.Wait()
	if len(alive) == 0 {
		return nil
	}
	sort.SliceStable(alive, func(i, j int) bool { return alive[i].latencyMs < alive[j].latencyMs })
	count := r.ProbeCount
	if count < 1 {
		count = EndpointRankProbeCount
	}
	if count > len(alive) {
		count = len(alive)
	}
	scores := make([]EndpointScore, 0, len(alive))
	for _, item := range alive[:count] {
		mbps, ok := speed(ctx, item.endpoint)
		scores = append(scores, EndpointScore{
			Endpoint: item.endpoint, SpeedMbps: mbps, LatencyMs: item.latencyMs, MeasuredAt: now,
		})
		_ = ok // unmeasured scores have SpeedMbps 0 and are ordered by latency below.
	}
	var measured, unmeasured []EndpointScore
	for _, s := range scores {
		if s.SpeedMbps > 0 {
			measured = append(measured, s)
		} else {
			unmeasured = append(unmeasured, s)
		}
	}
	ranked := RankEndpoints(measured, now, EndpointCacheTTL)
	sort.SliceStable(unmeasured, func(i, j int) bool { return unmeasured[i].LatencyMs < unmeasured[j].LatencyMs })
	return append(ranked, unmeasured...)
}
