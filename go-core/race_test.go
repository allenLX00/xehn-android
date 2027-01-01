package gocore

import (
	"context"
	"sync/atomic"
	"testing"
	"time"
)

func TestRankerProbesTopFourAndPrefersThroughput(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	latencies := map[string]float64{"dead": 0, "a": 10, "b": 20, "c": 30, "d": 40, "e": 50}
	speeds := map[string]float64{"a": 30, "b": 120, "c": 100, "d": 0}
	var speedCalls atomic.Int32
	probe := func(_ context.Context, ep string) (float64, bool) {
		lat, ok := latencies[ep]
		return lat, ok && lat > 0
	}
	speed := func(_ context.Context, ep string) (float64, bool) {
		speedCalls.Add(1)
		v := speeds[ep]
		return v, v > 0
	}
	r := Ranker{Concurrency: 3, Now: func() time.Time { return now }}
	got := r.Rank(context.Background(), []string{"dead", "a", "b", "c", "d", "e"}, probe, speed)
	if speedCalls.Load() != 4 {
		t.Fatalf("speed calls = %d, want 4 (top latency candidates only)", speedCalls.Load())
	}
	if len(got) != 4 {
		t.Fatalf("ranked len = %d, want 4", len(got))
	}
	// b(120) is >1.5x c(100) and a(30): b first. c and a are within 1.5x of
	// each other? 100 >= 30*1.5, so c before a. d unmeasured falls behind by latency.
	if got[0].Endpoint != "b" || got[1].Endpoint != "c" || got[2].Endpoint != "a" || got[3].Endpoint != "d" {
		t.Fatalf("unexpected ranking: %+v", got)
	}
	if got[3].SpeedMbps != 0 {
		t.Fatalf("unmeasured endpoint must keep zero speed, got %+v", got[3])
	}
	// No alive endpoint -> nil, never fabricated.
	if none := r.Rank(context.Background(), []string{"dead"}, probe, speed); none != nil {
		t.Fatalf("rank with only dead endpoints = %+v, want nil", none)
	}
}
