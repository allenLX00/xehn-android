package gocore

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"time"
)

// EndpointCacheFile stores the measured WARP WireGuard endpoint ranking in
// the app-private config directory (same 6h TTL as Windows v4.6.18).
const EndpointCacheFile = "warp_wg_speed.json"

type endpointCacheFile struct {
	Version int             `json:"version"`
	SavedAt time.Time       `json:"saved_at"`
	Entries []EndpointScore `json:"entries"`
}

// SaveEndpointCache atomically writes measured scores for later connects.
func SaveEndpointCache(dir string, scores []EndpointScore) error {
	if dir == "" {
		return fmt.Errorf("endpoint cache directory is empty")
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	raw, err := json.Marshal(endpointCacheFile{Version: 1, SavedAt: time.Now().UTC(), Entries: scores})
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".warp-wg-speed-*.tmp")
	if err != nil {
		return err
	}
	name := tmp.Name()
	if _, err := tmp.Write(raw); err != nil {
		_ = tmp.Close()
		_ = os.Remove(name)
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(name)
		return err
	}
	if err := os.Rename(name, filepath.Join(dir, EndpointCacheFile)); err != nil {
		_ = os.Remove(name)
		return err
	}
	return nil
}

// LoadEndpointCache returns fresh, ranked scores. Missing, corrupt, wrong
// version or expired files yield an empty list (caller re-measures).
func LoadEndpointCache(dir string, now time.Time) []EndpointScore {
	if dir == "" {
		return nil
	}
	raw, err := os.ReadFile(filepath.Join(dir, EndpointCacheFile))
	if err != nil {
		return nil
	}
	var file endpointCacheFile
	if json.Unmarshal(raw, &file) != nil || file.Version != 1 {
		return nil
	}
	return RankEndpoints(file.Entries, now, EndpointCacheTTL)
}
