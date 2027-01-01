package gocore

import "context"

// DialFor returns a DialContext bound to one WARP endpoint's tunnel (on
// Android this is amneziawg-go netstack's DialContext after IpcSet/Up).
type DialFor func(ctx context.Context, endpoint string) (DialContext, error)

// SpeedFuncFor adapts per-endpoint tunnels to the SpeedFunc consumed by
// Ranker.Rank: each endpoint gets the Windows-style 4-stream steady-state
// download probe (RankWarmup / RankSeg / RankWindow). A tunnel that cannot be
// established or warmed up reports ok=false (unmeasured), never zero capacity.
func SpeedFuncFor(dialFor DialFor) SpeedFunc {
	return func(ctx context.Context, endpoint string) (float64, bool) {
		if dialFor == nil {
			return 0, false
		}
		dial, err := dialFor(ctx, endpoint)
		if err != nil || dial == nil {
			return 0, false
		}
		return SpeedTest(ctx, dial, SpeedTestURL, RankStreams)
	}
}
