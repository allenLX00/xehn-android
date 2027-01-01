package gocore

import (
	"math"
	"testing"
	"time"
)

func TestAggregateStreamMbps(t *testing.T) {
	if got := AggregateStreamMbps(2.5, 4); got != 10 {
		t.Fatalf("AggregateStreamMbps(2.5, 4) = %v, want 10", got)
	}
	if got := AggregateStreamMbps(2.5, 0); got != 2.5 {
		t.Fatalf("AggregateStreamMbps with <1 stream = %v, want 2.5", got)
	}
	if got := AggregateStreamMbps(-1, 4); got != 0 {
		t.Fatalf("AggregateStreamMbps(-1, 4) = %v, want 0", got)
	}
}

func TestMedianMbps(t *testing.T) {
	if got := MedianMbps(nil); got != 0 {
		t.Fatalf("MedianMbps(nil) = %v, want 0", got)
	}
	if got := MedianMbps([]float64{1, 100, 3}); got != 3 {
		t.Fatalf("MedianMbps odd = %v, want 3", got)
	}
	if got := MedianMbps([]float64{40, 10, 30, 20}); got != 25 {
		t.Fatalf("MedianMbps even = %v, want 25", got)
	}
}

func TestCandidateEndpointsBoundedAndOrdered(t *testing.T) {
	all := CandidateEndpoints(false, 64)
	if len(all) != 64 {
		t.Fatalf("primary candidates = %d, want 64", len(all))
	}
	if all[0].Port() != PrimaryWarpPorts[0] || all[0].Addr().String() != "162.159.192.1" {
		t.Fatalf("first candidate = %v, want 162.159.192.1:2408", all[0])
	}
	extra := CandidateEndpoints(true, 5000)
	for _, item := range extra {
		if !item.IsValid() {
			t.Fatalf("invalid candidate %v", item)
		}
	}
	if len(extra) <= len(CandidateEndpoints(true, len(PrimaryWarpPorts)*8*len(WarpPrefixes))) {
		t.Fatalf("extended pool did not grow")
	}
	// Every candidate stays inside one of the documented WARP prefixes.
	for _, item := range all {
		ok := false
		for _, prefix := range WarpPrefixes {
			if prefix.Contains(item.Addr()) {
				ok = true
				break
			}
		}
		if !ok {
			t.Fatalf("candidate %v outside WARP prefixes", item)
		}
	}
}

func TestCollectSegmentsIsFiniteAndNonNegative(t *testing.T) {
	segs := CollectSegments(slowReader{}, 5*time.Millisecond, 10*time.Millisecond, 25*time.Millisecond)
	for _, v := range segs {
		if v < 0 || math.IsNaN(v) || math.IsInf(v, 0) {
			t.Fatalf("invalid segment %v", v)
		}
	}
}

type slowReader struct{}

func (slowReader) Read(p []byte) (int, error) {
	time.Sleep(2 * time.Millisecond)
	for i := range p {
		p[i] = 0
	}
	return len(p), nil
}
