package gocore

import (
	"sort"
	"time"
)

// Windows v4.6.18 ranking and custom-exit retry constants.
const (
	// EndpointCacheTTL is how long a measured endpoint ranking stays valid.
	EndpointCacheTTL = 6 * time.Hour
	// SpeedTierRatio: two endpoints whose measured throughput differs by less
	// than this ratio are the same tier; latency and loss decide inside it.
	SpeedTierRatio = 1.5
	// CustomExitProbeBytes / timeout / floor / attempts mirror
	// custom_exit_speed.go on Windows.
	CustomExitProbeBytes   = 512 * 1024
	CustomExitFloorBps     = 384 * 1024
	CustomExitMaxAttempts  = 3
)

// EndpointScore is one measured WARP WireGuard endpoint.
type EndpointScore struct {
	Endpoint   string
	SpeedMbps  float64
	LatencyMs  float64
	Loss       float64
	MeasuredAt time.Time
}

// RankEndpoints drops stale or unmeasured entries, keeps the freshest sample
// per endpoint, then orders by measured throughput tiers: a higher tier comes
// first; inside the same tier lower latency and lower loss win. Mirrors the
// Windows tuning.go speed-tier policy (speedTierRatio = 1.5).
func RankEndpoints(scores []EndpointScore, now time.Time, ttl time.Duration) []EndpointScore {
	if ttl <= 0 {
		ttl = EndpointCacheTTL
	}
	freshest := make(map[string]EndpointScore, len(scores))
	for _, s := range scores {
		if s.Endpoint == "" || s.SpeedMbps <= 0 || s.MeasuredAt.IsZero() {
			continue
		}
		if s.MeasuredAt.After(now) || now.Sub(s.MeasuredAt) >= ttl {
			continue
		}
		if prev, ok := freshest[s.Endpoint]; !ok || s.MeasuredAt.After(prev.MeasuredAt) {
			freshest[s.Endpoint] = s
		}
	}
	out := make([]EndpointScore, 0, len(freshest))
	for _, s := range freshest {
		out = append(out, s)
	}
	sort.SliceStable(out, func(i, j int) bool {
		a, b := out[i], out[j]
		// Same tier when the faster is less than SpeedTierRatio times the other.
		if a.SpeedMbps >= b.SpeedMbps*SpeedTierRatio {
			return true
		}
		if b.SpeedMbps >= a.SpeedMbps*SpeedTierRatio {
			return false
		}
		if a.LatencyMs != b.LatencyMs {
			return a.LatencyMs < b.LatencyMs
		}
		return a.Loss < b.Loss
	})
	return out
}

// CustomExitAttempt is one measured attempt through a custom exit (HTTP or
// SOCKS5) riding a WARP base. OK=false means the attempt failed.
type CustomExitAttempt struct {
	Base    string
	Bps     int64
	OK      bool
}

// CustomExitDecision is the result of ChooseCustomExit.
type CustomExitDecision struct {
	// Attempt is the zero-based index into the attempts slice of the path to
	// commit (the fastest successful attempt).
	Attempt int
	// Retry is true when the best result is still below CustomExitFloorBps and
	// fewer than CustomExitMaxAttempts attempts have been made and more bases
	// remain.
	Retry bool
	Bps   int64
}

// ChooseCustomExit implements the Windows custom-exit policy: a probe at or
// above 384 KiB/s is accepted immediately; a slower one is retried against the
// next fastest WARP base, up to three attempts; after that the fastest
// successful attempt is kept even if it is below the floor.
func ChooseCustomExit(attempts []CustomExitAttempt, basesRemaining int) (CustomExitDecision, bool) {
	best := -1
	var bestBps int64
	okCount := 0
	for i, a := range attempts {
		if !a.OK {
			continue
		}
		okCount++
		if best < 0 || a.Bps > bestBps {
			best, bestBps = i, a.Bps
		}
	}
	if best < 0 {
		return CustomExitDecision{}, false
	}
	retry := bestBps < CustomExitFloorBps && len(attempts) < CustomExitMaxAttempts && basesRemaining > 0
	return CustomExitDecision{Attempt: best, Bps: bestBps, Retry: retry}, true
}
