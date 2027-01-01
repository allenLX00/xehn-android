package gocore

import (
	"testing"
	"time"
)

func TestRankEndpointsTiersAndFreshness(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	fresh := now.Add(-time.Hour)
	stale := now.Add(-7 * time.Hour)
	scores := []EndpointScore{
		{Endpoint: "slow", SpeedMbps: 30, LatencyMs: 20, MeasuredAt: fresh},
		{Endpoint: "fast-bad-latency", SpeedMbps: 100, LatencyMs: 180, MeasuredAt: fresh},
		{Endpoint: "fast-good-latency", SpeedMbps: 100, LatencyMs: 50, MeasuredAt: fresh},
		{Endpoint: "stale", SpeedMbps: 500, LatencyMs: 1, MeasuredAt: stale},
		{Endpoint: "unmeasured", SpeedMbps: 0, LatencyMs: 1, MeasuredAt: fresh},
	}
	got := RankEndpoints(scores, now, EndpointCacheTTL)
	if len(got) != 3 {
		t.Fatalf("ranked len = %d (%v), want 3 fresh scorable endpoints", len(got), got)
	}
	// The two 100 Mbps endpoints are one tier: latency decides. "slow" is a
	// lower tier and comes last.
	last := got[len(got)-1]
	if last.Endpoint != "slow" {
		t.Fatalf("lowest tier last = %q, want slow (got %v)", last.Endpoint, got)
	}
	if got[0].Endpoint != "fast-good-latency" {
		t.Fatalf("first = %q, want fast-good-latency (got %v)", got[0].Endpoint, got)
	}
}

func TestChooseCustomExitPolicy(t *testing.T) {
	ok := func(bps int64) CustomExitAttempt { return CustomExitAttempt{Bps: bps, OK: true} }
	fail := CustomExitAttempt{Base: "x"}
	// Fast enough: accept immediately, no retry.
	d, found := ChooseCustomExit([]CustomExitAttempt{ok(500 * 1024)}, 5)
	if !found || d.Retry || d.Attempt != 0 || d.Bps != 500*1024 {
		t.Fatalf("fast attempt decision = %+v found=%v", d, found)
	}
	// Slow first attempt: retry while budget and bases remain.
	d, _ = ChooseCustomExit([]CustomExitAttempt{ok(100 * 1024)}, 2)
	if !d.Retry {
		t.Fatalf("slow first attempt must retry: %+v", d)
	}
	// Second attempt slower than first: keep the first as best but retry.
	d, _ = ChooseCustomExit([]CustomExitAttempt{ok(120 * 1024), ok(90 * 1024)}, 3)
	if d.Attempt != 0 || !d.Retry {
		t.Fatalf("best-of-two decision = %+v", d)
	}
	// Three attempts all slow: stop retrying and keep the fastest.
	d, _ = ChooseCustomExit([]CustomExitAttempt{ok(120 * 1024), ok(200 * 1024), fail}, 10)
	if d.Retry || d.Attempt != 1 || d.Bps != 200*1024 {
		t.Fatalf("exhausted attempt decision = %+v", d)
	}
	// No bases left: accept the best even below floor.
	d, _ = ChooseCustomExit([]CustomExitAttempt{ok(50 * 1024)}, 0)
	if d.Retry || d.Attempt != 0 {
		t.Fatalf("no bases left decision = %+v", d)
	}
	// All failed: not found.
	if _, found := ChooseCustomExit([]CustomExitAttempt{fail, fail}, 3); found {
		t.Fatalf("all failed must not yield a decision")
	}
}
