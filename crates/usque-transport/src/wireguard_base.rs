//! Plain WARP WireGuard base tunnel owned by the platform TUN pump.
//!
//! This runtime is deliberately independent of MASQUE: it races real
//! WireGuard handshakes over protected physical UDP sockets, keeps the
//! boringtun session alive, and exposes plaintext IP packets in both
//! directions. No packet is ever routed through a MASQUE underlay here.
#![cfg(feature = "wireguard")]

use crate::socket::{DirectEgressLease, PhysicalSocketPurpose, SocketProtector};
use crate::warp_wireguard::scanner::{ScannedEndpoint, load_cache, save_cache, scan_endpoints};
use boringtun::noise::{Tunn, TunnResult};
use boringtun::x25519::StaticSecret;
use bytes::Bytes;
use std::net::SocketAddr;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use tokio::net::UdpSocket;
use tokio::sync::{mpsc, watch};
use tokio::time::{Instant, MissedTickBehavior};
use tokio_util::sync::CancellationToken;
use tokio_util::task::AbortOnDropHandle;
use usque_core::chain_exit::WireGuardProfile;

const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(2);
const HANDSHAKE_RETRY: Duration = Duration::from_secs(5);
const RX_STALL_TIMEOUT: Duration = Duration::from_secs(30);
const MAX_CANDIDATES: usize = 96;
const MAX_PACKET: usize = 65535;

#[derive(Debug, Clone)]
pub enum WireGuardBaseHealth {
    Connecting,
    Connected { endpoint: SocketAddr, rtt_ms: u32 },
    Reconnecting { endpoint: SocketAddr, attempt: u32 },
    Failed { message: String },
}

/// A running plain WARP WireGuard session. Dropping the handle cancels the
/// worker and closes its protected UDP socket.
pub struct WireGuardBaseRuntime {
    health: watch::Receiver<WireGuardBaseHealth>,
    incoming: mpsc::Receiver<Bytes>,
    outgoing: mpsc::Sender<Bytes>,
    sent: Arc<AtomicU64>,
    received: Arc<AtomicU64>,
    cancellation: CancellationToken,
    task: Option<AbortOnDropHandle<()>>,
    ipv4: Option<std::net::Ipv4Addr>,
    ipv6: Option<std::net::Ipv6Addr>,
    mtu: usize,
}

impl WireGuardBaseRuntime {
    /// Race real handshakes against cached (or pooled) WARP endpoints, then
    /// start the packet worker. `Err` carries a stable diagnostic code.
    pub async fn start(
        wg: WireGuardProfile,
        protector: Arc<dyn SocketProtector>,
        cache_dir: &Path,
    ) -> Result<Self, String> {
        let cancellation = CancellationToken::new();
        let now = usque_core::speed_gate::now_unix().unwrap_or_default();
        let cached = load_cache(cache_dir, now);
        let measured = if cached.is_empty() {
            let candidates: Vec<SocketAddr> =
                usque_core::warp_wireguard::candidate_endpoints(false, MAX_CANDIDATES);
            let mut results = scan_endpoints(
                &wg,
                &candidates,
                protector.clone(),
                &cancellation,
                32,
                HANDSHAKE_TIMEOUT,
            )
            .await;
            if results.is_empty() {
                return Err("WARP_WIREGUARD_NO_ENDPOINT".into());
            }
            results.sort_by_key(|item| item.rtt_ms);
            results.truncate(32);
            if let Err(error) = save_cache(cache_dir, now, &results) {
                tracing::warn!(%error, "WARP WireGuard endpoint cache write failed");
            }
            results
        } else {
            cached
        };
        let first = measured
            .first()
            .cloned()
            .ok_or_else(|| "WARP_WIREGUARD_NO_ENDPOINT".to_owned())?;
        let endpoints: Vec<SocketAddr> = measured.iter().map(|item| item.endpoint).collect();
        let rtts: Vec<(SocketAddr, u32)> = measured
            .iter()
            .map(|item| (item.endpoint, item.rtt_ms))
            .collect();
        let (health_tx, health_rx) = watch::channel(WireGuardBaseHealth::Connecting);
        let (incoming_tx, incoming_rx) = mpsc::channel::<Bytes>(256);
        let (outgoing_tx, outgoing_rx) = mpsc::channel::<Bytes>(256);
        let sent = Arc::new(AtomicU64::new(0));
        let received = Arc::new(AtomicU64::new(0));
        let task = tokio::spawn(worker(WorkerArgs {
            wg: Some(wg.clone()),
            endpoints,
            rtts,
            first,
            protector,
            cancellation: cancellation.clone(),
            health: health_tx,
            incoming: incoming_tx,
            outgoing: outgoing_rx,
            sent: sent.clone(),
            received: received.clone(),
        }));
        let ipv4 = wg.addresses.iter().find_map(|net| match net.addr() {
            std::net::IpAddr::V4(ip) => Some(ip),
            _ => None,
        });
        let ipv6 = wg.addresses.iter().find_map(|net| match net.addr() {
            std::net::IpAddr::V6(ip) => Some(ip),
            _ => None,
        });
        let mtu = usize::from(wg.mtu.max(1280));
        Ok(Self {
            health: health_rx,
            incoming: incoming_rx,
            outgoing: outgoing_tx,
            sent,
            received,
            cancellation,
            task: Some(AbortOnDropHandle::new(task)),
            ipv4,
            ipv6,
            mtu,
        })
    }

    pub fn ipv4(&self) -> Option<std::net::Ipv4Addr> {
        self.ipv4
    }

    pub fn ipv6(&self) -> Option<std::net::Ipv6Addr> {
        self.ipv6
    }

    pub fn mtu(&self) -> usize {
        self.mtu
    }

    pub fn health(&self) -> WireGuardBaseHealth {
        self.health.borrow().clone()
    }

    pub fn subscribe_health(&self) -> watch::Receiver<WireGuardBaseHealth> {
        self.health.clone()
    }

    /// Cloneable outbound queue handle for the platform TUN pump.
    pub fn sender(&self) -> mpsc::Sender<Bytes> {
        self.outgoing.clone()
    }

    /// Shared plaintext byte counters `(uploaded, downloaded)`.
    pub fn counters(&self) -> (Arc<AtomicU64>, Arc<AtomicU64>) {
        (self.sent.clone(), self.received.clone())
    }

    /// (bytes uploaded, bytes downloaded) in plaintext IP payload.
    pub fn statistics(&self) -> (u64, u64) {
        (
            self.sent.load(Ordering::Relaxed),
            self.received.load(Ordering::Relaxed),
        )
    }

    /// Queue one plaintext IP packet from the TUN. A full queue drops the
    /// packet; TCP recovers and UDP is allowed to drop under backpressure.
    pub fn try_send(&self, packet: Bytes) -> bool {
        self.outgoing.try_send(packet).is_ok()
    }

    /// Next decrypted IP packet destined for the TUN.
    pub async fn receive(&mut self) -> Option<Bytes> {
        self.incoming.recv().await
    }

    pub fn try_receive(&mut self) -> Option<Bytes> {
        self.incoming.try_recv().ok()
    }

    pub fn cancel(&self) {
        self.cancellation.cancel();
    }

    pub async fn shutdown(&mut self) {
        self.cancellation.cancel();
        if let Some(task) = self.task.take() {
            let _ = task.await;
        }
    }
}

impl Drop for WireGuardBaseRuntime {
    fn drop(&mut self) {
        self.cancellation.cancel();
    }
}

struct WorkerArgs {
    wg: Option<WireGuardProfile>,
    endpoints: Vec<SocketAddr>,
    rtts: Vec<(SocketAddr, u32)>,
    first: ScannedEndpoint,
    protector: Arc<dyn SocketProtector>,
    cancellation: CancellationToken,
    health: watch::Sender<WireGuardBaseHealth>,
    incoming: mpsc::Sender<Bytes>,
    outgoing: mpsc::Receiver<Bytes>,
    sent: Arc<AtomicU64>,
    received: Arc<AtomicU64>,
}

fn make_tunnel(wg: &WireGuardProfile) -> Tunn {
    Tunn::new(
        StaticSecret::from(*wg.private_key),
        wg.public_key.into(),
        wg.preshared_key.as_ref().map(|key| **key),
        wg.keepalive,
        1,
        None,
    )
}

async fn open_socket(
    endpoint: SocketAddr,
    protector: &Arc<dyn SocketProtector>,
) -> Option<(UdpSocket, DirectEgressLease)> {
    let generation = protector.network_generation().unwrap_or_default();
    let (std_socket, lease) = protector
        .prepare_udp(endpoint, PhysicalSocketPurpose::Direct, generation)
        .await
        .ok()?;
    std_socket.set_nonblocking(true).ok()?;
    let socket = UdpSocket::from_std(std_socket).ok()?;
    socket.connect(endpoint).await.ok()?;
    Some((socket, lease))
}

async fn worker(args: WorkerArgs) {
    let WorkerArgs {
        wg,
        endpoints,
        rtts,
        first,
        protector,
        cancellation,
        health,
        incoming,
        mut outgoing,
        sent,
        received,
    } = args;
    let Some(wg) = wg else { return };
    let mtu = usize::from(wg.mtu.max(1280));
    let mut out = vec![0u8; MAX_PACKET + 256];
    let mut recv_buf = vec![0u8; MAX_PACKET + 256];
    let mut timer = tokio::time::interval(Duration::from_millis(100));
    timer.set_missed_tick_behavior(MissedTickBehavior::Skip);
    let mut index = endpoints
        .iter()
        .position(|endpoint| *endpoint == first.endpoint)
        .unwrap_or(0);
    let mut attempt = 0u32;
    let mut tunnel = make_tunnel(&wg);
    let mut socket: Option<(UdpSocket, DirectEgressLease)> = None;
    let mut connected = false;
    let mut handshake_started = Instant::now();
    let mut last_rx = Instant::now();
    let mut pending_init: Option<Vec<u8>> = None;

    'session: loop {
        if endpoints.is_empty() {
            break 'session;
        }
        let endpoint = endpoints[index % endpoints.len()];
        let rtt = rtts
            .iter()
            .find(|(candidate, _)| *candidate == endpoint)
            .map(|(_, rtt)| *rtt)
            .unwrap_or(first.rtt_ms);
        if socket.is_none() {
            let opened = tokio::select! {
                biased;
                _ = cancellation.cancelled() => break 'session,
                opened = open_socket(endpoint, &protector) => opened,
            };
            let Some(opened) = opened else {
                index = (index + 1) % endpoints.len();
                attempt = attempt.wrapping_add(1);
                let _ =
                    health.send_replace(WireGuardBaseHealth::Reconnecting { endpoint, attempt });
                tokio::time::sleep(Duration::from_millis(200)).await;
                continue 'session;
            };
            socket = Some(opened);
            connected = false;
            tunnel = make_tunnel(&wg);
            handshake_started = Instant::now();
            pending_init = match tunnel.format_handshake_initiation(&mut out, false) {
                TunnResult::WriteToNetwork(bytes) => Some(bytes.to_vec()),
                _ => None,
            };
            let _ = health.send_replace(WireGuardBaseHealth::Connecting);
        }
        let (udp, _lease) = socket.as_ref().expect("socket opened above");
        if let Some(bytes) = pending_init.take() {
            let failed = udp.send(&bytes).await.is_err();
            if failed {
                socket = None;
                index = (index + 1) % endpoints.len();
                attempt = attempt.wrapping_add(1);
                continue 'session;
            }
            handshake_started = Instant::now();
        }
        let mut rotate = false;
        tokio::select! {
            biased;
            _ = cancellation.cancelled() => break 'session,
            result = udp.recv(&mut recv_buf) => {
                match result {
                    Ok(length) => {
                        last_rx = Instant::now();
                        let outcome = tunnel.decapsulate(Some(endpoint.ip()), &recv_buf[..length], &mut out);
                        match outcome {
                            TunnResult::WriteToNetwork(bytes) => {
                                if udp.send(bytes).await.is_err() {
                                    rotate = true;
                                }
                            }
                            TunnResult::WriteToTunnelV4(bytes, _) | TunnResult::WriteToTunnelV6(bytes, _) => {
                                let length = bytes.len();
                                received.fetch_add(length as u64, Ordering::Relaxed);
                                let _ = incoming.try_send(Bytes::copy_from_slice(bytes));
                            }
                            TunnResult::Err(_) | TunnResult::Done => {}
                        }
                        if !connected && tunnel.time_since_last_handshake().is_some() {
                            connected = true;
                            attempt = 0;
                            let _ = health.send_replace(WireGuardBaseHealth::Connected { endpoint, rtt_ms: rtt });
                        }
                    }
                    Err(_) => rotate = true,
                }
            }
            packet = outgoing.recv() => {
                let Some(packet) = packet else { break 'session; };
                if packet.len() <= mtu {
                    match tunnel.encapsulate(&packet, &mut out) {
                        TunnResult::WriteToNetwork(bytes) => {
                            if udp.send(bytes).await.is_err() {
                                rotate = true;
                            } else {
                                sent.fetch_add(packet.len() as u64, Ordering::Relaxed);
                            }
                        }
                        TunnResult::WriteToTunnelV4(bytes, _) | TunnResult::WriteToTunnelV6(bytes, _) => {
                            let _ = incoming.try_send(Bytes::copy_from_slice(bytes));
                        }
                        TunnResult::Err(_) | TunnResult::Done => {}
                    }
                }
            }
            _ = timer.tick() => {
                let timer_bytes = match tunnel.update_timers(&mut out) {
                    TunnResult::WriteToNetwork(bytes) => Some(bytes),
                    _ => None,
                };
                if let Some(bytes) = timer_bytes
                    && udp.send(bytes).await.is_err()
                {
                    rotate = true;
                }
                let now = Instant::now();
                if (!connected && now.duration_since(handshake_started) >= HANDSHAKE_RETRY)
                    || (connected && now.duration_since(last_rx) >= RX_STALL_TIMEOUT)
                {
                    rotate = true;
                }
            }
        }
        if rotate {
            socket = None;
            index = (index + 1) % endpoints.len();
            attempt = attempt.wrapping_add(1);
        }
    }
    let _ = health.send_replace(WireGuardBaseHealth::Failed {
        message: "WARP WireGuard session stopped".into(),
    });
}
