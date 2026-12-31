//! M6-R9: post-connect speed gate, ported from the Windows client
//! (`verifyTunnel`, client.go:1229; `startAndVerify`, connect.go:1366).
//!
//! The gate is deliberately split in two:
//!
//! * This module is pure and reusable: named constants, the
//!   parameterised [`SpeedGateConfig`], the [`decide`] decision function
//!   (the exact Windows semantics), the throughput arithmetic
//!   ([`throughput_bps`]) and the persistent [`SpeedMemory`]. It knows
//!   nothing about tunnels, HTTP clients or the UI, so the Psiphon gate
//!   (wired later) and the WARP gate reuse it by passing a different
//!   config — never by copying the logic.
//! * The tunnel measurement lives in `usque-transport`
//!   (`InternalNetwork::measure_download_bps`, same BoringSSL HTTPS path
//!   as the exit probe) and the wiring lives in `usque-android`
//!   (`spawn_exit_probe` in `android_runtime.rs`). Those layers own the
//!   session context (which node, whether a failover session is active)
//!   that this module must never guess.
//!
//! Honesty rules, inherited from the exit probe: a missing measurement
//! is "unknown" (`None`), never a fabricated zero — except the one case
//! Windows defines explicitly, a pinned node whose throughput probe
//! timed out after the small HTTPS probe already proved the tunnel
//! carries data, which reports 0 via
//! [`SpeedGateDecision::KeepPinnedTimeout`].

use std::io;
use std::net::IpAddr;
use std::path::Path;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

/// Retry delay between the two tunnel probes: the first request races
/// the handshake, so one retry absorbs a healthy-but-slow endpoint
/// (Windows `verifyRetryDelay`).
pub const VERIFY_RETRY_DELAY: Duration = Duration::from_secs(2);

/// Throughput probe payload for an OpenVPN / VPN Gate exit (Windows
/// `openvpnSpeedProbeBytes`).
pub const OPENVPN_SPEED_PROBE_BYTES: usize = 256 * 1024;
/// Throughput probe budget for an OpenVPN / VPN Gate exit (Windows
/// `openvpnSpeedProbeTimeout`).
pub const OPENVPN_SPEED_PROBE_TIMEOUT: Duration = Duration::from_secs(20);
/// Usable-speed floor for a VPN Gate relay (Windows `openvpnMinBps`).
/// Relays below it make every page crawl.
pub const OPENVPN_MIN_BPS: u64 = 150 * 1024;
/// How many slow relays the connect loop rotates past before keeping
/// the next working relay anyway (Windows `openvpnSpeedRetries`).
/// Slow beats nothing.
pub const OPENVPN_SPEED_RETRIES: u8 = 2;

/// Throughput probe payload for the generic (non-OpenVPN) gate
/// (Windows `verifyPayloadBytes`).
pub const GENERIC_SPEED_PROBE_BYTES: usize = 128 * 1024;
/// Throughput probe budget for the generic gate (Windows
/// `verifyPayloadTimeout`).
pub const GENERIC_SPEED_PROBE_TIMEOUT: Duration = Duration::from_secs(12);

/// WARP downlink floor (Windows `warpMinBps`). The WARP gate is NOT
/// implemented in M6-R9; this constant exists so a follow-up wires the
/// same module instead of inventing a second floor.
pub const WARP_MIN_BPS: u64 = 64 * 1024;
/// WARP confirmation re-measure payload (Windows `warpConfirmBytes`):
/// a 128 KiB probe sits inside TCP slow start and can make a healthy
/// endpoint look slow.
pub const WARP_CONFIRM_BYTES: usize = 512 * 1024;
/// WARP confirmation re-measure budget (Windows `warpConfirmTimeout`).
pub const WARP_CONFIRM_TIMEOUT: Duration = Duration::from_secs(15);

/// Number of concurrent downloads in the WARP aggregate speed probe
/// (Windows v4.6.14 `rankStreams = 4`).
pub const WARP_SPEED_STREAMS: usize = 4;
/// Payload per stream for the WARP aggregate probe. Every stream downloads
/// this many bytes through the same tunnel; the probe reports the aggregate
/// capacity of the concurrent streams, not one stream's rate.
pub const WARP_SPEED_PROBE_BYTES: usize = 256 * 1024;
/// Whole-probe budget for the WARP aggregate speed probe.
pub const WARP_SPEED_PROBE_TIMEOUT: Duration = Duration::from_secs(20);

/// Windows v4.6.15 custom-exit verification payload and timeout.
pub const CUSTOM_EXIT_SPEED_PROBE_BYTES: usize = 512 * 1024;
pub const CUSTOM_EXIT_SPEED_PROBE_TIMEOUT: Duration = Duration::from_secs(25);
/// A custom exit below this rate is usable but gets re-tested against the
/// fastest WARP fronts; the best successful attempt is always kept.
pub const CUSTOM_EXIT_MIN_BPS: u64 = 384 * 1024;
pub const CUSTOM_EXIT_MAX_ATTEMPTS: usize = 3;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CustomExitDecision {
    /// First/second attempt was below the threshold; try the next fastest
    /// WARP front before committing the system tunnel.
    Retry,
    /// Commit the best measured attempt (fast enough, or the retry budget
    /// is exhausted). `attempt` is zero-based into the attempts slice.
    Accept { attempt: usize, bps: u64 },
}

/// Decide whether a custom exit needs another attempt. Measurements are
/// appended after each successful verification; failed attempts are simply
/// not appended. A fast latest attempt is accepted immediately; otherwise
/// up to `CUSTOM_EXIT_MAX_ATTEMPTS` probes are tried and the fastest one is
/// kept, even if the final attempt was slower or failed.
pub fn choose_custom_exit(attempts: &[u64]) -> Option<CustomExitDecision> {
    let (fastest_index, fastest_bps) = attempts
        .iter()
        .copied()
        .enumerate()
        .max_by_key(|(_, bps)| *bps)?;
    if attempts.last().copied().unwrap_or(0) >= CUSTOM_EXIT_MIN_BPS
        || attempts.len() >= CUSTOM_EXIT_MAX_ATTEMPTS
    {
        Some(CustomExitDecision::Accept {
            attempt: fastest_index,
            bps: fastest_bps,
        })
    } else {
        Some(CustomExitDecision::Retry)
    }
}

/// Convert a median per-stream sample into the aggregate capacity of the
/// concurrent streams (Windows v4.6.14 `aggregateStreamMbps`). A non-positive
/// or non-finite sample stays zero; a non-positive stream count is treated as
/// one stream.
pub fn aggregate_stream_mbps(per_stream_mbps: f64, streams: usize) -> f64 {
    if !per_stream_mbps.is_finite() || per_stream_mbps <= 0.0 {
        return 0.0;
    }
    per_stream_mbps * streams.max(1) as f64
}

/// Integer form used by the tunnel probe, which measures bytes per second.
pub fn aggregate_stream_bps(per_stream_bps: u64, streams: usize) -> u64 {
    per_stream_bps.saturating_mul(streams.max(1) as u64)
}

/// Median of the per-stream throughput samples (bytes per second), or 0 when
/// no stream produced a sample. The median, not the mean: one stalled or
/// bursty stream must not decide the capacity estimate.
pub fn median_bps(samples: &[u64]) -> u64 {
    if samples.is_empty() {
        return 0;
    }
    let mut sorted = samples.to_vec();
    sorted.sort_unstable();
    let mid = sorted.len() / 2;
    if sorted.len() % 2 == 1 {
        sorted[mid]
    } else {
        ((u128::from(sorted[mid - 1]) + u128::from(sorted[mid])) / 2) as u64
    }
}

/// Psiphon probe preset. CORRECTION (M6-R9 integration, per the user's
/// explicit instruction): Psiphon mirrors the OpenVPN gate, NOT the Windows
/// Psiphon constants the speed-gate agent pre-set (3 MiB / 10 s). The probe
/// is 256 KiB over 20 s with the 150 KB/s floor, bounded rotation, and
/// keep-current-if-all-slow — the same numbers as
/// [`OPENVPN_SPEED_PROBE_BYTES`] / [`OPENVPN_SPEED_PROBE_TIMEOUT`] /
/// [`OPENVPN_MIN_BPS`]. `PSIPHON_SPEED_RETRIES` keeps the Windows Psiphon
/// value (1): the correction named only the probe and the floor, and one
/// bounded restart is the rotation budget for a tunnel that has no
/// candidate list to rotate across (a restart re-dials for a new server
/// under the same region preference).
pub const PSIPHON_SPEED_PROBE_BYTES: usize = 256 * 1024;
pub const PSIPHON_SPEED_PROBE_TIMEOUT: Duration = Duration::from_secs(20);
pub const PSIPHON_MIN_BPS: u64 = 150 * 1024;
pub const PSIPHON_SPEED_RETRIES: u8 = 1;

/// Throughput probe endpoint (Windows `probeThroughput` /
/// `measureDownBps`). The byte count is appended by the caller.
pub const SPEED_PROBE_URL_PREFIX: &str = "https://speed.cloudflare.com/__down?bytes=";

/// Build the probe URL for a byte count.
pub fn speed_probe_url(bytes: usize) -> String {
    format!("{SPEED_PROBE_URL_PREFIX}{bytes}")
}

/// How long a measured speed stays usable for ranking
/// (mirrors the 7-day FFraud / IPPure caches).
pub const SPEED_CACHE_TTL: Duration = Duration::from_secs(7 * 24 * 60 * 60);
/// Maximum measured nodes retained (mirrors the 500-entry Dart purity
/// cache).
pub const SPEED_CACHE_MAX_ENTRIES: usize = 500;
/// Speed-memory file name inside the cache directory (next to the VPN
/// Gate catalogue store). Never contains credentials.
pub const SPEED_CACHE_FILE: &str = "vpngate_speed_cache.json";
const SPEED_CACHE_VERSION: u32 = 1;

/// Parameterised gate. Every number the gate compares against comes
/// from here — no magic numbers at the call sites.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SpeedGateConfig {
    /// Payload bytes for the throughput probe.
    pub probe_bytes: usize,
    /// Budget for the throughput probe.
    pub probe_timeout: Duration,
    /// Below this measured throughput the relay is unusable.
    pub min_bps: u64,
    /// How many slow relays to rotate past before keeping one.
    pub max_slow_rotations: u8,
    /// Delay before the single HTTPS-probe retry.
    pub verify_retry_delay: Duration,
}

impl SpeedGateConfig {
    /// VPN Gate / OpenVPN exit (Windows `startAndVerify`).
    pub const fn vpn_gate() -> Self {
        Self {
            probe_bytes: OPENVPN_SPEED_PROBE_BYTES,
            probe_timeout: OPENVPN_SPEED_PROBE_TIMEOUT,
            min_bps: OPENVPN_MIN_BPS,
            max_slow_rotations: OPENVPN_SPEED_RETRIES,
            verify_retry_delay: VERIFY_RETRY_DELAY,
        }
    }

    /// Generic (non-OpenVPN, non-Psiphon) gate (Windows `verifyTunnel`).
    pub const fn generic() -> Self {
        Self {
            probe_bytes: GENERIC_SPEED_PROBE_BYTES,
            probe_timeout: GENERIC_SPEED_PROBE_TIMEOUT,
            // The generic gate has no floor of its own: any completed
            // transfer proves the tunnel carries data. Callers that need
            // a floor use `vpn_gate()` or `warp()`.
            min_bps: 0,
            max_slow_rotations: 0,
            verify_retry_delay: VERIFY_RETRY_DELAY,
        }
    }

    /// Psiphon exit. Mirrors the OpenVPN gate (256 KiB / 20 s probe,
    /// 150 KB/s floor); see the correction note on
    /// [`PSIPHON_SPEED_PROBE_BYTES`].
    pub const fn psiphon() -> Self {
        Self {
            probe_bytes: PSIPHON_SPEED_PROBE_BYTES,
            probe_timeout: PSIPHON_SPEED_PROBE_TIMEOUT,
            min_bps: PSIPHON_MIN_BPS,
            max_slow_rotations: PSIPHON_SPEED_RETRIES,
            verify_retry_delay: VERIFY_RETRY_DELAY,
        }
    }
}

/// Outcome of the gate for one measured (or unmeasured) node.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SpeedGateDecision {
    /// Keep the current connection and report this speed.
    Keep { bps: u64 },
    /// Measured below the floor and rotations remain: stop this
    /// candidate and try the next one. The relay works, so it is not
    /// blacklisted — the speed memory already ranks it behind
    /// everything else.
    RotateSlow { bps: u64 },
    /// Measured below the floor but the slow-rotation budget is spent:
    /// keep the current connection instead of failing. Slow beats
    /// nothing.
    KeepSlowExhausted { bps: u64 },
    /// A pinned node measured below the floor: report its speed, never
    /// rotate away from it on speed alone.
    KeepPinned { bps: u64 },
    /// A pinned node whose throughput probe timed out. The small HTTPS
    /// probe already proved the tunnel carries data, so keep the relay
    /// and report 0 — never rotate a user-chosen node for a timed-out
    /// bulk transfer.
    KeepPinnedTimeout,
    /// No throughput could be measured at all (probe timed out or
    /// failed) on a node that is not pinned. The tunnel carries small
    /// requests but no bulk transfer, so the candidate is dead for
    /// practical purposes: rotate, without spending the slow budget
    /// (this is not a measured slow relay).
    FailNoThroughput,
}

impl SpeedGateDecision {
    /// True exactly when the caller should rotate to the next candidate.
    pub fn should_rotate(self) -> bool {
        matches!(self, Self::RotateSlow { .. } | Self::FailNoThroughput)
    }

    /// The speed to report for this decision. `None` only for
    /// [`SpeedGateDecision::FailNoThroughput`], where nothing was
    /// measured and nothing should be displayed as a speed.
    pub fn reported_bps(self) -> Option<u64> {
        match self {
            Self::Keep { bps }
            | Self::RotateSlow { bps }
            | Self::KeepSlowExhausted { bps }
            | Self::KeepPinned { bps } => Some(bps),
            Self::KeepPinnedTimeout => Some(0),
            Self::FailNoThroughput => None,
        }
    }
}

/// The gate decision for one node, mirroring Windows `startAndVerify`.
///
/// * `measured_bps` — `Some(bps)` when the throughput probe completed,
///   `None` when it timed out or failed (unknown, never a guessed 0).
/// * `pinned` — the user explicitly chose this exact node.
/// * `slow_rotations_used` — how many slow relays this connect burst
///   has already rotated past.
/// * `config` — the parameterised gate (VPN Gate, Psiphon, …).
pub fn decide(
    measured_bps: Option<u64>,
    pinned: bool,
    slow_rotations_used: u8,
    config: &SpeedGateConfig,
) -> SpeedGateDecision {
    match measured_bps {
        // No throughput measurement at all. The small HTTPS probe already
        // proved the tunnel carries data; a pinned relay is the user's
        // choice and stays, reporting 0. An unpinned candidate carries
        // no bulk transfer, so it rotates as a dead candidate — without
        // spending the slow budget, because nothing was measured slow.
        None => {
            if pinned {
                SpeedGateDecision::KeepPinnedTimeout
            } else {
                SpeedGateDecision::FailNoThroughput
            }
        }
        Some(bps) => {
            // A pinned relay is the user's explicit choice: report its
            // speed, never rotate away from it on speed alone.
            if pinned {
                return SpeedGateDecision::KeepPinned { bps };
            }
            if bps >= config.min_bps {
                return SpeedGateDecision::Keep { bps };
            }
            // Below the floor: rotate while the budget remains, then keep
            // the next working relay anyway — slow beats nothing.
            if slow_rotations_used < config.max_slow_rotations {
                SpeedGateDecision::RotateSlow { bps }
            } else {
                SpeedGateDecision::KeepSlowExhausted { bps }
            }
        }
    }
}

/// Error from the throughput arithmetic: the transfer did not deliver
/// a measurable payload.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ThroughputError {
    /// Fewer bytes arrived than requested; the data plane stalled
    /// mid-transfer (Windows: "仅收到 n/N 字节").
    Short { received: usize, want: usize },
    /// No usable elapsed time was measured.
    NoElapsed,
}

impl std::fmt::Display for ThroughputError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Short { received, want } => {
                write!(f, "only received {received}/{want} bytes")
            }
            Self::NoElapsed => write!(f, "no elapsed time measured"),
        }
    }
}

impl std::error::Error for ThroughputError {}

/// Bytes-per-second for a completed throughput transfer, mirroring
/// Windows `probeThroughput`: `bps = bytes / elapsed`, over the body
/// transfer. The caller must have received exactly `want_bytes`;
/// a short transfer is an error, not a slower speed.
pub fn throughput_bps(
    want_bytes: usize,
    received_bytes: usize,
    elapsed: Duration,
) -> Result<u64, ThroughputError> {
    if received_bytes < want_bytes {
        return Err(ThroughputError::Short {
            received: received_bytes,
            want: want_bytes,
        });
    }
    if elapsed.is_zero() {
        return Err(ThroughputError::NoElapsed);
    }
    Ok((received_bytes as f64 / elapsed.as_secs_f64()) as u64)
}

/// One measured node speed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SpeedEntry {
    /// VPN Gate server id (opaque; the same key the catalogue uses).
    pub node_id: String,
    /// Exit IP at measurement time, for debugging only.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ip: Option<String>,
    /// Measured downstream bytes per second.
    pub bps: u64,
    /// Unix seconds when the measurement was taken.
    pub measured_at_unix: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct SpeedCacheFile {
    #[serde(default)]
    version: u32,
    #[serde(default)]
    entries: Vec<SpeedEntry>,
}

/// Persistent measured speeds, mirroring Windows `rememberVPNGateSpeed`
/// and `writeSpeedCache`: candidates are ranked by measured speed first,
/// and the cache survives restarts. A missing, corrupt or
/// wrong-version file loads as empty — never a failure, never invented
/// data.
#[derive(Debug, Clone, Default)]
pub struct SpeedMemory {
    entries: Vec<SpeedEntry>,
}

impl SpeedMemory {
    pub fn new() -> Self {
        Self::default()
    }

    /// Load from `<dir>/vpngate_speed_cache.json`, pruning entries
    /// older than [`SPEED_CACHE_TTL`]. Any read/parse problem loads as
    /// empty.
    pub fn load(dir: &Path) -> Self {
        let Ok(bytes) = std::fs::read(dir.join(SPEED_CACHE_FILE)) else {
            return Self::default();
        };
        let Ok(file) = serde_json::from_slice::<SpeedCacheFile>(&bytes) else {
            return Self::default();
        };
        if file.version != SPEED_CACHE_VERSION {
            return Self::default();
        }
        let mut memory = Self {
            entries: file.entries,
        };
        if let Some(now) = now_unix() {
            memory.prune(now);
        }
        memory
    }

    /// Persist to `<dir>/vpngate_speed_cache.json` (write-temp-then-
    /// rename). Callers ignore the error: a lost speed cache only
    /// costs a re-measurement.
    pub fn save(&self, dir: &Path) -> io::Result<()> {
        let file = SpeedCacheFile {
            version: SPEED_CACHE_VERSION,
            entries: self.entries.clone(),
        };
        let bytes = serde_json::to_vec(&file)
            .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?;
        let path = dir.join(SPEED_CACHE_FILE);
        let tmp = dir.join(format!("{SPEED_CACHE_FILE}.tmp-{}", std::process::id()));
        std::fs::write(&tmp, bytes)?;
        std::fs::rename(&tmp, path).inspect_err(|_| {
            let _ = std::fs::remove_file(&tmp);
        })
    }

    /// Record a measurement, replacing any previous entry for the same
    /// node. Expired entries are pruned and the oldest entries are
    /// evicted past [`SPEED_CACHE_MAX_ENTRIES`].
    pub fn record(&mut self, node_id: &str, ip: Option<IpAddr>, bps: u64, now_unix: u64) {
        self.prune(now_unix);
        self.entries.retain(|entry| entry.node_id != node_id);
        self.entries.push(SpeedEntry {
            node_id: node_id.to_owned(),
            ip: ip.map(|address| address.to_string()),
            bps,
            measured_at_unix: now_unix,
        });
        if self.entries.len() > SPEED_CACHE_MAX_ENTRIES {
            // Evict the oldest measurements first.
            self.entries.sort_by_key(|entry| entry.measured_at_unix);
            let excess = self.entries.len() - SPEED_CACHE_MAX_ENTRIES;
            self.entries.drain(..excess);
        }
    }

    /// Measured speed for a node, if present and fresh.
    pub fn bps_for(&self, node_id: &str) -> Option<u64> {
        self.entries
            .iter()
            .find(|entry| entry.node_id == node_id)
            .map(|entry| entry.bps)
    }

    /// Number of retained entries (for tests).
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Rank candidate node ids by measured speed first (fastest first),
    /// mirroring Windows `rankEndpointsBySpeed` / `sortCachedByRank`.
    /// Unmeasured candidates keep their relative input order after all
    /// measured ones (stable); measured-but-stale entries are ignored
    /// because [`SpeedMemory::load`] / [`SpeedMemory::record`] prune
    /// them. Unknown ids are treated as unmeasured, never excluded.
    pub fn rank<'a>(&self, node_ids: &[&'a str]) -> Vec<&'a str> {
        let mut measured: Vec<(usize, &'a str, u64)> = Vec::new();
        let mut unmeasured: Vec<&'a str> = Vec::new();
        for (index, id) in node_ids.iter().enumerate() {
            match self.bps_for(id) {
                Some(bps) => measured.push((index, id, bps)),
                None => unmeasured.push(id),
            }
        }
        // Fastest first; the stable sort keeps input order on ties.
        measured.sort_by_key(|(_, _, bps)| std::cmp::Reverse(*bps));
        let mut ranked: Vec<&'a str> = measured.into_iter().map(|(_, id, _)| id).collect();
        ranked.extend(unmeasured);
        ranked
    }

    fn prune(&mut self, now_unix: u64) {
        let ttl = SPEED_CACHE_TTL.as_secs();
        self.entries
            .retain(|entry| now_unix.saturating_sub(entry.measured_at_unix) <= ttl);
    }
}

/// Current Unix time in seconds. `None` only before the epoch.
pub fn now_unix() -> Option<u64> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()
        .map(|d| d.as_secs())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    fn gate() -> SpeedGateConfig {
        SpeedGateConfig::vpn_gate()
    }

    // --- decide() ---

    #[test]
    fn slow_node_rotates_to_next_candidate() {
        // Device shape: a relay that handshakes and passes the small
        // HTTPS probe but delivers ~100 KB/s — below the 150 KB/s floor.
        let decision = decide(Some(100 * 1024), false, 0, &gate());
        assert_eq!(decision, SpeedGateDecision::RotateSlow { bps: 100 * 1024 });
        assert!(decision.should_rotate());
    }

    #[test]
    fn fast_node_is_kept() {
        let decision = decide(Some(700 * 1024), false, 0, &gate());
        assert_eq!(decision, SpeedGateDecision::Keep { bps: 700 * 1024 });
        assert!(!decision.should_rotate());
    }

    #[test]
    fn exactly_at_the_floor_is_kept() {
        let decision = decide(Some(OPENVPN_MIN_BPS), false, 0, &gate());
        assert_eq!(
            decision,
            SpeedGateDecision::Keep {
                bps: OPENVPN_MIN_BPS
            }
        );
    }

    #[test]
    fn all_slow_keeps_current_after_two_rotations() {
        // Windows openvpnSpeedRetries = 2: the 1st and 2nd slow relays
        // rotate; the 3rd slow relay is kept (slow beats nothing).
        assert_eq!(
            decide(Some(100 * 1024), false, 0, &gate()),
            SpeedGateDecision::RotateSlow { bps: 100 * 1024 }
        );
        assert_eq!(
            decide(Some(90 * 1024), false, 1, &gate()),
            SpeedGateDecision::RotateSlow { bps: 90 * 1024 }
        );
        let decision = decide(Some(80 * 1024), false, 2, &gate());
        assert_eq!(
            decision,
            SpeedGateDecision::KeepSlowExhausted { bps: 80 * 1024 }
        );
        assert!(!decision.should_rotate());
    }

    #[test]
    fn pinned_node_never_rotates_on_speed_alone() {
        let decision = decide(Some(50 * 1024), true, 0, &gate());
        assert_eq!(decision, SpeedGateDecision::KeepPinned { bps: 50 * 1024 });
        assert!(!decision.should_rotate());
    }

    #[test]
    fn throughput_timeout_on_pinned_node_keeps_relay_and_reports_zero() {
        // The small HTTPS probe already proved the tunnel carries data;
        // a pinned relay is the user's choice, so keep it and report 0.
        let decision = decide(None, true, 0, &gate());
        assert_eq!(decision, SpeedGateDecision::KeepPinnedTimeout);
        assert_eq!(decision.reported_bps(), Some(0));
        assert!(!decision.should_rotate());
    }

    #[test]
    fn throughput_timeout_on_unpinned_node_fails_the_candidate() {
        // Not a measured slow relay: the candidate carries no bulk
        // transfer, so rotate without spending the slow budget.
        let decision = decide(None, false, 0, &gate());
        assert_eq!(decision, SpeedGateDecision::FailNoThroughput);
        assert_eq!(decision.reported_bps(), None);
        assert!(decision.should_rotate());
    }

    #[test]
    fn psiphon_gate_mirrors_the_openvpn_gate() {
        // M6-R9 integration correction (user instruction): Psiphon uses
        // the OpenVPN probe and floor, not the Windows Psiphon preset
        // (3 MiB / 10 s) the speed-gate agent pre-set.
        let config = SpeedGateConfig::psiphon();
        assert_eq!(config.probe_bytes, OPENVPN_SPEED_PROBE_BYTES);
        assert_eq!(config.probe_bytes, 256 * 1024);
        assert_eq!(config.probe_timeout, OPENVPN_SPEED_PROBE_TIMEOUT);
        assert_eq!(config.probe_timeout, Duration::from_secs(20));
        assert_eq!(config.min_bps, OPENVPN_MIN_BPS);
        assert_eq!(config.min_bps, 150 * 1024);
        // The rotation budget keeps the Windows Psiphon value (1): a
        // Psiphon restart re-dials for a new server under the same region;
        // there is no candidate list to rotate across.
        assert_eq!(config.max_slow_rotations, PSIPHON_SPEED_RETRIES);
        assert_eq!(config.max_slow_rotations, 1);
    }

    #[test]
    fn psiphon_slow_tunnel_rotates_once_then_keeps_current() {
        let config = SpeedGateConfig::psiphon();
        assert_eq!(
            decide(Some(100 * 1024), false, 0, &config),
            SpeedGateDecision::RotateSlow { bps: 100 * 1024 }
        );
        assert_eq!(
            decide(Some(90 * 1024), false, 1, &config),
            SpeedGateDecision::KeepSlowExhausted { bps: 90 * 1024 }
        );
    }

    // --- throughput_bps() ---

    #[test]
    fn throughput_bps_is_bytes_over_elapsed() {
        // 256 KiB in 2 s = 128 KiB/s.
        let bps = throughput_bps(256 * 1024, 256 * 1024, Duration::from_secs(2)).unwrap();
        assert_eq!(bps, 128 * 1024);
    }

    #[test]
    fn short_transfer_is_an_error_not_a_slower_speed() {
        let err = throughput_bps(256 * 1024, 100 * 1024, Duration::from_secs(2)).unwrap_err();
        assert_eq!(
            err,
            ThroughputError::Short {
                received: 100 * 1024,
                want: 256 * 1024
            }
        );
    }

    #[test]
    fn zero_elapsed_is_an_error() {
        assert_eq!(
            throughput_bps(256 * 1024, 256 * 1024, Duration::ZERO).unwrap_err(),
            ThroughputError::NoElapsed
        );
    }

    // --- SpeedMemory ---

    #[test]
    fn speed_memory_ranks_faster_first() {
        let mut memory = SpeedMemory::new();
        let now = 1_800_000_000;
        memory.record("slow-node", None, 100 * 1024, now);
        memory.record("fast-node", None, 700 * 1024, now);
        memory.record("mid-node", None, 300 * 1024, now);
        // Unmeasured nodes stay after all measured ones, in input order.
        assert_eq!(
            memory.rank(&[
                "slow-node",
                "unknown-a",
                "fast-node",
                "mid-node",
                "unknown-b"
            ]),
            vec![
                "fast-node",
                "mid-node",
                "slow-node",
                "unknown-a",
                "unknown-b"
            ]
        );
    }

    #[test]
    fn speed_memory_re_records_replace_the_old_measurement() {
        let mut memory = SpeedMemory::new();
        memory.record("node", None, 100 * 1024, 1_800_000_000);
        memory.record("node", None, 600 * 1024, 1_800_000_100);
        assert_eq!(memory.bps_for("node"), Some(600 * 1024));
        assert_eq!(memory.len(), 1);
    }

    #[test]
    fn speed_memory_prunes_entries_older_than_seven_days() {
        let mut memory = SpeedMemory::new();
        let now = 1_800_000_000;
        memory.record(
            "old-node",
            None,
            900 * 1024,
            now - SPEED_CACHE_TTL.as_secs() - 1,
        );
        memory.record("fresh-node", None, 100 * 1024, now);
        memory.record(
            "edge-node",
            None,
            200 * 1024,
            now - SPEED_CACHE_TTL.as_secs() + 60,
        );
        // Pruning happens on record: the stale 900 KB/s entry must not
        // outrank the fresh ones.
        assert_eq!(memory.bps_for("old-node"), None);
        assert_eq!(
            memory.rank(&["old-node", "fresh-node", "edge-node"]),
            vec!["edge-node", "fresh-node", "old-node"]
        );
    }

    #[test]
    fn speed_memory_survives_a_restart_via_disk() {
        let dir = tempfile::tempdir().unwrap();
        let mut memory = SpeedMemory::new();
        memory.record(
            "node-a",
            Some("203.0.113.7".parse().unwrap()),
            500 * 1024,
            1_800_000_000,
        );
        memory.save(dir.path()).unwrap();
        let loaded = SpeedMemory::load(dir.path());
        assert_eq!(loaded.bps_for("node-a"), Some(500 * 1024));
        assert_eq!(loaded.len(), 1);
    }

    #[test]
    fn speed_memory_load_of_missing_or_corrupt_file_is_empty_not_an_error() {
        let dir = tempfile::tempdir().unwrap();
        assert!(SpeedMemory::load(dir.path()).is_empty());
        std::fs::write(dir.path().join(SPEED_CACHE_FILE), b"{not json").unwrap();
        assert!(SpeedMemory::load(dir.path()).is_empty());
        std::fs::write(
            dir.path().join(SPEED_CACHE_FILE),
            br#"{"version":99,"entries":[]}"#,
        )
        .unwrap();
        assert!(SpeedMemory::load(dir.path()).is_empty());
    }

    #[test]
    fn speed_memory_caps_at_500_entries() {
        let mut memory = SpeedMemory::new();
        for i in 0..(SPEED_CACHE_MAX_ENTRIES + 50) {
            memory.record(
                &format!("node-{i:04}"),
                None,
                100 * 1024,
                1_800_000_000 + i as u64,
            );
        }
        assert_eq!(memory.len(), SPEED_CACHE_MAX_ENTRIES);
        // The newest entries survive; the oldest are evicted.
        assert!(memory.bps_for("node-0000").is_none());
        assert!(
            memory
                .bps_for(&format!("node-{:04}", SPEED_CACHE_MAX_ENTRIES + 49))
                .is_some()
        );
    }

    #[test]
    fn warp_aggregate_speed_uses_stream_count() {
        assert_eq!(aggregate_stream_mbps(2.5, 4), 10.0);
        assert_eq!(aggregate_stream_mbps(0.0, 4), 0.0);
        assert_eq!(aggregate_stream_mbps(-1.0, 4), 0.0);
        assert_eq!(aggregate_stream_mbps(f64::NAN, 4), 0.0);
        assert_eq!(aggregate_stream_mbps(3.0, 0), 3.0);
        assert_eq!(aggregate_stream_bps(2_500_000, 4), 10_000_000);
        assert_eq!(aggregate_stream_bps(3, 0), 3);
        assert_eq!(aggregate_stream_bps(3, 1), 3);
        assert_eq!(aggregate_stream_bps(3, usize::MAX), u64::MAX);
    }

    #[test]
    fn warp_speed_median_ignores_order_and_handles_even_counts() {
        assert_eq!(median_bps(&[]), 0);
        assert_eq!(median_bps(&[5]), 5);
        assert_eq!(median_bps(&[1, 9, 5]), 5);
        assert_eq!(median_bps(&[4, 1, 3, 2]), 2);
        assert_eq!(median_bps(&[u64::MAX, u64::MAX]), u64::MAX);
    }

    #[test]
    fn custom_exit_is_fast_enough_or_retries_best_of_three() {
        assert_eq!(choose_custom_exit(&[]), None);
        assert_eq!(
            choose_custom_exit(&[CUSTOM_EXIT_MIN_BPS]),
            Some(CustomExitDecision::Accept {
                attempt: 0,
                bps: CUSTOM_EXIT_MIN_BPS
            })
        );
        assert_eq!(
            choose_custom_exit(&[71 * 1024]),
            Some(CustomExitDecision::Retry)
        );
        assert_eq!(
            choose_custom_exit(&[71 * 1024, 95 * 1024]),
            Some(CustomExitDecision::Retry)
        );
        // Third attempt is slower: keep the best earlier attempt (95 KB/s).
        assert_eq!(
            choose_custom_exit(&[71 * 1024, 95 * 1024, 50 * 1024]),
            Some(CustomExitDecision::Accept {
                attempt: 1,
                bps: 95 * 1024
            })
        );
        // A later fast attempt stops retrying immediately.
        assert_eq!(
            choose_custom_exit(&[71 * 1024, 489 * 1024]),
            Some(CustomExitDecision::Accept {
                attempt: 1,
                bps: 489 * 1024
            })
        );
    }
}
