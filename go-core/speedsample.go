// Package gocore is the Android port of the Windows v4.6.18 Go WARP core.
//
// The throughput measurement rules below are kept identical to the Windows
// client: a ranking number must describe the steady state of a tunnel, not
// the luck of its first second. Every measurement drops a warmup prefix,
// buckets the remainder into fixed segments and reports the median segment.
package gocore

import (
	"io"
	"sort"
	"time"
)

const (
	// RankStreams is how many concurrent downloads the ranking probe opens.
	RankStreams = 4
	// RankSeg is the segment width used for steady-state sampling.
	RankSeg = 500 * time.Millisecond
	// RankWarmup is the prefix discarded before sampling begins.
	RankWarmup = 1 * time.Second
	// RankWindow is how long steady-state sampling runs after warmup.
	RankWindow = 2 * time.Second
)

// CollectSegments reads body, discards everything received during warmup,
// then buckets the following bytes into seg-wide windows and returns each
// window's throughput in Mbit/s. Sampling stops once window has elapsed
// after warmup, or at EOF. The final partial window is included when it
// carries data so a short transfer still yields a sample. A reader that
// never warms up (stalled tunnel) returns no segments, which the caller
// reads as "unmeasured", never as zero capacity proven.
func CollectSegments(body io.Reader, warmup, seg, window time.Duration) []float64 {
	buf := make([]byte, 64<<10)
	start := time.Now()
	var (
		segs     []float64
		segBytes int64
		segStart time.Time
		warmed   bool
	)
	flush := func(now time.Time) {
		if segBytes > 0 && !segStart.IsZero() {
			if d := now.Sub(segStart); d > 0 {
				segs = append(segs, mbits(segBytes, d))
			}
		}
		segBytes, segStart = 0, now
	}
	for {
		n, err := body.Read(buf)
		now := time.Now()
		if !warmed {
			if now.Sub(start) >= warmup {
				warmed = true
				segStart = now
			}
		} else {
			segBytes += int64(n)
			if now.Sub(segStart) >= seg {
				flush(now)
				if now.Sub(start) >= warmup+window {
					break
				}
			}
		}
		if err != nil {
			if warmed {
				flush(time.Now())
			}
			break
		}
	}
	return segs
}

// MedianMbps returns the median of the segment samples, or 0 when there
// are none. The median, not the mean: a ranking must not be decided by a
// single stalled or bursty segment.
func MedianMbps(segs []float64) float64 {
	if len(segs) == 0 {
		return 0
	}
	s := append([]float64(nil), segs...)
	sort.Float64s(s)
	mid := len(s) / 2
	if len(s)%2 == 1 {
		return s[mid]
	}
	return (s[mid-1] + s[mid]) / 2
}

// AggregateStreamMbps converts the median per-stream sample from the
// multi-stream ranking probe into the aggregate capacity of those streams.
func AggregateStreamMbps(perStream float64, streams int) float64 {
	if perStream <= 0 {
		return 0
	}
	if streams < 1 {
		streams = 1
	}
	return perStream * float64(streams)
}

func mbits(n int64, d time.Duration) float64 {
	if d <= 0 {
		return 0
	}
	return float64(n) * 8 / d.Seconds() / 1e6
}
