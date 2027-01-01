//! Real WireGuard-handshake endpoint scanner for WARP WireGuard.
//!
//! Each candidate gets its own protected physical UDP socket. A real
//! `Handshake Initiation` is sent with the saved WARP identity; only a
//! matching `Handshake Response` (message type 2) within the timeout counts
//! as a live endpoint. No TCP ping or ICMP shortcut is used.
use super::*;
use crate::socket::{PhysicalSocketPurpose, SocketProtector};
use boringtun::noise::{Tunn, TunnResult};
use boringtun::x25519::StaticSecret;
use p256::elliptic_curve::Generate;
use serde::{Deserialize, Serialize};
use std::net::SocketAddr;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::Semaphore;
use tokio::task::JoinSet;
use tokio_util::sync::CancellationToken;

/// Cache lifetime for measured WARP WireGuard endpoint latency.
pub const ENDPOINT_SCAN_TTL: Duration = Duration::from_secs(6 * 60 * 60);
pub const ENDPOINT_SCAN_CACHE_FILE: &str = "warp_wg_endpoints.json";
const MAX_SCAN_RESULTS: usize = 64;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ScannedEndpoint {
    pub endpoint: SocketAddr,
    pub rtt_ms: u32,
    pub measured_at_unix: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct ScanCacheFile {
    #[serde(default)]
    version: u32,
    #[serde(default)]
    measured_at_unix: u64,
    #[serde(default)]
    endpoints: Vec<ScannedEndpoint>,
}

/// Read a fresh cached endpoint ranking. Expired, missing or corrupt files
/// return an empty list; the caller then runs a new scan.
pub fn load_cache(dir: &Path, now_unix: u64) -> Vec<ScannedEndpoint> {
    let Ok(bytes) = std::fs::read(dir.join(ENDPOINT_SCAN_CACHE_FILE)) else {
        return Vec::new();
    };
    let Ok(file) = serde_json::from_slice::<ScanCacheFile>(&bytes) else {
        return Vec::new();
    };
    if file.version != 1
        || now_unix.saturating_sub(file.measured_at_unix) >= ENDPOINT_SCAN_TTL.as_secs()
    {
        return Vec::new();
    }
    let mut endpoints = file.endpoints;
    endpoints.retain(|item| item.rtt_ms > 0);
    endpoints.sort_by_key(|item| item.rtt_ms);
    endpoints.truncate(MAX_SCAN_RESULTS);
    endpoints
}

pub fn save_cache(
    dir: &Path,
    measured_at_unix: u64,
    endpoints: &[ScannedEndpoint],
) -> std::io::Result<()> {
    let file = ScanCacheFile {
        version: 1,
        measured_at_unix,
        endpoints: endpoints.iter().take(MAX_SCAN_RESULTS).cloned().collect(),
    };
    let bytes = serde_json::to_vec(&file)
        .map_err(|error| std::io::Error::new(std::io::ErrorKind::InvalidData, error))?;
    let tmp = dir.join(format!(
        "{ENDPOINT_SCAN_CACHE_FILE}.tmp-{}",
        std::process::id()
    ));
    std::fs::write(&tmp, bytes)?;
    std::fs::rename(&tmp, dir.join(ENDPOINT_SCAN_CACHE_FILE)).inspect_err(|_| {
        let _ = std::fs::remove_file(&tmp);
    })
}

async fn probe_one(
    profile: &WireGuardProfile,
    endpoint: SocketAddr,
    protector: Arc<dyn SocketProtector>,
    timeout_duration: Duration,
) -> Option<u32> {
    let generation = protector.network_generation().unwrap_or_default();
    let (std_socket, _lease) = protector
        .prepare_udp(endpoint, PhysicalSocketPurpose::Direct, generation)
        .await
        .ok()?;
    std_socket.set_nonblocking(true).ok()?;
    let socket = tokio::net::UdpSocket::from_std(std_socket).ok()?;
    socket.connect(endpoint).await.ok()?;

    let mut tunnel = Tunn::new(
        StaticSecret::from(*profile.private_key),
        profile.public_key.into(),
        None,
        profile.keepalive,
        1,
        None,
    );
    let mut output = vec![0u8; 2048];
    let initiated = match tunnel.format_handshake_initiation(&mut output, false) {
        TunnResult::WriteToNetwork(bytes) => bytes.to_vec(),
        _ => return None,
    };
    let started = std::time::Instant::now();
    socket.send(&initiated).await.ok()?;
    let mut response = [0u8; 2048];
    let received = tokio::time::timeout(timeout_duration, socket.recv(&mut response))
        .await
        .ok()?
        .ok()?;
    // WireGuard message type 2 is a Handshake Response. A genuine response
    // must also be at least a 32-byte header plus sender index (60 bytes is
    // the standard response size); reject unrelated UDP traffic.
    if received < 60 || response[0] != 2 {
        return None;
    }
    Some(started.elapsed().as_millis().clamp(1, u32::MAX as u128) as u32)
}

/// Scan candidates with bounded concurrency and return the fastest live
/// endpoints first. The caller supplies the already-enrolled WireGuard
/// profile; no private key leaves this function.
pub async fn scan_endpoints(
    profile: &WireGuardProfile,
    candidates: &[SocketAddr],
    protector: Arc<dyn SocketProtector>,
    cancellation: &CancellationToken,
    concurrency: usize,
    timeout_duration: Duration,
) -> Vec<ScannedEndpoint> {
    let now = usque_core::speed_gate::now_unix().unwrap_or_default();
    let permits = Arc::new(Semaphore::new(concurrency.clamp(1, 32)));
    let mut tasks = JoinSet::new();
    for endpoint in candidates.iter().copied() {
        let profile = profile.clone();
        let protector = protector.clone();
        let permits = permits.clone();
        let cancel = cancellation.clone();
        tasks.spawn(async move {
            if cancel.is_cancelled() {
                return None;
            }
            let _permit = permits.acquire_owned().await.ok()?;
            tokio::select! {
                biased;
                _ = cancel.cancelled() => None,
                rtt = probe_one(&profile, endpoint, protector, timeout_duration) => {
                    rtt.map(|rtt_ms| ScannedEndpoint { endpoint, rtt_ms, measured_at_unix: now })
                }
            }
        });
    }
    let mut results = Vec::new();
    while let Some(joined) = tasks.join_next().await {
        if let Ok(Some(item)) = joined {
            results.push(item);
        }
    }
    results.sort_by_key(|item| item.rtt_ms);
    results.truncate(MAX_SCAN_RESULTS);
    results
}

async fn probe_direct(endpoint: SocketAddr, timeout_duration: Duration) -> Option<u32> {
    let private = StaticSecret::from(<[u8; 32]>::generate());
    let peer = boringtun::x25519::PublicKey::from(&private);
    let std_socket = std::net::UdpSocket::bind("0.0.0.0:0").ok()?;
    std_socket.set_nonblocking(true).ok()?;
    let socket = tokio::net::UdpSocket::from_std(std_socket).ok()?;
    socket.connect(endpoint).await.ok()?;
    let mut tunnel = Tunn::new(private, peer, None, Some(25), 1, None);
    let mut output = vec![0u8; 2048];
    let initiated = match tunnel.format_handshake_initiation(&mut output, false) {
        TunnResult::WriteToNetwork(bytes) => bytes.to_vec(),
        _ => return None,
    };
    let started = std::time::Instant::now();
    socket.send(&initiated).await.ok()?;
    let mut response = [0u8; 2048];
    let received = tokio::time::timeout(timeout_duration, socket.recv(&mut response))
        .await
        .ok()?
        .ok()?;
    if received < 60 || response[0] != 2 {
        return None;
    }
    Some(started.elapsed().as_millis().clamp(1, u32::MAX as u128) as u32)
}

/// Pre-connect scan that needs no enrolled profile: an ephemeral WireGuard
/// keypair sends real Handshake Initiations from an unprotected physical UDP
/// socket. Run while the VPN is disconnected so the socket cannot loop into
/// the tunnel. Results use the same `ScannedEndpoint` ranking format.
pub async fn scan_endpoints_direct(
    candidates: &[SocketAddr],
    timeout_duration: Duration,
    concurrency: usize,
) -> Vec<ScannedEndpoint> {
    let now = usque_core::speed_gate::now_unix().unwrap_or_default();
    let permits = Arc::new(Semaphore::new(concurrency.clamp(1, 32)));
    let mut tasks = JoinSet::new();
    for endpoint in candidates.iter().copied() {
        let permits = permits.clone();
        tasks.spawn(async move {
            let _permit = permits.acquire_owned().await.ok()?;
            probe_direct(endpoint, timeout_duration)
                .await
                .map(|rtt_ms| ScannedEndpoint {
                    endpoint,
                    rtt_ms,
                    measured_at_unix: now,
                })
        });
    }
    let mut results = Vec::new();
    while let Some(joined) = tasks.join_next().await {
        if let Ok(Some(item)) = joined {
            results.push(item);
        }
    }
    results.sort_by_key(|item| item.rtt_ms);
    results.truncate(MAX_SCAN_RESULTS);
    results
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cache_is_bounded_and_expires_after_six_hours() {
        let dir = tempfile::tempdir().unwrap();
        let now = 1_800_000_000;
        let mut endpoints: Vec<_> = (0..80)
            .map(|i| ScannedEndpoint {
                endpoint: format!("162.159.192.{}:2408", i + 1).parse().unwrap(),
                rtt_ms: 200 - i as u32,
                measured_at_unix: now,
            })
            .collect();
        endpoints.reverse();
        save_cache(dir.path(), now, &endpoints).unwrap();
        let loaded = load_cache(dir.path(), now + 60);
        assert_eq!(loaded.len(), MAX_SCAN_RESULTS);
        assert!(
            loaded
                .windows(2)
                .all(|pair| pair[0].rtt_ms <= pair[1].rtt_ms)
        );
        assert!(load_cache(dir.path(), now + ENDPOINT_SCAN_TTL.as_secs() + 1).is_empty());
        assert!(load_cache(dir.path(), now - 1).len() == MAX_SCAN_RESULTS);
    }
}
