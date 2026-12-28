//! Native picker shared by the Android editor and reconnects.
use crate::{InternalNetwork, gate_quality};
use serde::{Deserialize, Serialize};
use std::cmp::Reverse;
use std::collections::{BTreeMap, HashSet};
use std::net::{IpAddr, SocketAddr};
use std::path::Path;
use std::sync::{
    Mutex,
    atomic::{AtomicBool, Ordering},
};
use std::time::Duration;
use tokio::task::JoinSet;
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use usque_core::speed_gate::{OPENVPN_MIN_BPS, SpeedMemory, now_unix};
use usque_core::vpngate::{Catalogue, Selection, ServerSummary};

static EARLY: AtomicBool = AtomicBool::new(false);
static HISTORY: Mutex<()> = Mutex::new(());
const FILE: &str = "vpngate_admission.json";
const WEEK: u64 = 7 * 86400;
/// Windows v4.6.10: a relay that recently succeeded on this device keeps a
/// reserved probe slot for two hours, even when its last measured speed was
/// below the floor. History only decides who is measured first; live TCP,
/// quality and speed gates still decide what is admitted.
const RECENT_SUCCESS_TTL: u64 = 2 * 3600;
const RECENT_SUCCESS_RESERVED: usize = 3;
const RECENT_SUCCESS_LIMIT: usize = 500;

pub fn refresh_requested() -> bool {
    EARLY.load(Ordering::Acquire)
}
pub fn request_refresh() {
    EARLY.store(true, Ordering::Release);
}
pub fn refreshed() {
    EARLY.store(false, Ordering::Release);
}

#[derive(Clone, Default, Serialize, Deserialize)]
struct Report {
    fraud: Option<(u64, u8)>,
    level: Option<(u64, String)>,
    home: Option<(u64, bool)>,
    denied: Option<u64>,
}

impl Report {
    fn vetoed(&self) -> bool {
        self.denied.is_some()
            || self.fraud.is_some_and(|(_, v)| v > 10)
            || gate_quality::veto(self.level.as_ref().map(|(_, v)| v.as_str()))
    }
}

#[derive(Default, Serialize, Deserialize)]
struct History {
    last: Option<(u64, String)>,
    failed: BTreeMap<String, u64>,
    reports: BTreeMap<IpAddr, Report>,
    #[serde(default)]
    successes: BTreeMap<String, u64>,
}

fn recent(now: u64, stamp: u64, ttl: u64) -> bool {
    now.checked_sub(stamp).is_some_and(|age| age < ttl)
}

impl History {
    fn load(dir: &Path, now: u64) -> Self {
        let path = dir.join(FILE);
        let mut h: Self = std::fs::metadata(&path)
            .ok()
            .filter(|m| m.len() <= 1024 * 1024)
            .and_then(|_| std::fs::read(path).ok())
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default();
        h.last = h.last.filter(|(stamp, _)| recent(now, *stamp, WEEK));
        h.failed.retain(|_, stamp| recent(now, *stamp, 600));
        h.successes
            .retain(|_, stamp| recent(now, *stamp, RECENT_SUCCESS_TTL));
        h.reports.retain(|_, r| {
            r.fraud = r.fraud.filter(|(stamp, _)| recent(now, *stamp, WEEK));
            r.level = r
                .level
                .take()
                .filter(|(stamp, _)| recent(now, *stamp, WEEK));
            r.home = r.home.filter(|(stamp, _)| recent(now, *stamp, WEEK));
            r.denied = r.denied.filter(|stamp| recent(now, *stamp, 600));
            r.home.is_some() || r.fraud.is_some() || r.level.is_some() || r.denied.is_some()
        });
        h
    }

    fn update(dir: &Path, edit: impl FnOnce(&mut Self, u64)) {
        let Ok(_guard) = HISTORY.lock() else { return };
        let Some(now) = now_unix() else { return };
        let mut h = Self::load(dir, now);
        edit(&mut h, now);
        while h.successes.len() > RECENT_SUCCESS_LIMIT {
            let oldest = h
                .successes
                .iter()
                .min_by_key(|(_, stamp)| **stamp)
                .map(|(id, _)| id.clone());
            if let Some(id) = oldest {
                h.successes.remove(&id);
            } else {
                break;
            }
        }
        while h.reports.len() > 2000 {
            let oldest = h
                .reports
                .iter()
                .min_by_key(|(_, r)| {
                    [
                        r.fraud.map(|v| v.0),
                        r.level.as_ref().map(|v| v.0),
                        r.home.map(|v| v.0),
                        r.denied,
                    ]
                    .into_iter()
                    .flatten()
                    .max()
                })
                .map(|(ip, _)| *ip);
            if let Some(ip) = oldest {
                h.reports.remove(&ip);
            } else {
                break;
            }
        }
        let tmp = dir.join("vpngate_admission.tmp");
        match serde_json::to_vec(&h) {
            Ok(bytes) => {
                if let Err(error) = std::fs::write(&tmp, bytes) {
                    tracing::warn!(%error, "VPN Gate admission cache write failed");
                } else if let Err(error) = std::fs::rename(&tmp, dir.join(FILE)) {
                    tracing::warn!(%error, "VPN Gate admission cache rename failed");
                    let _ = std::fs::remove_file(&tmp);
                }
            }
            Err(error) => tracing::warn!(%error, "VPN Gate admission cache encode failed"),
        }
    }
}

pub(crate) fn outcome(dir: &Path, node: &ServerSummary, reason: Option<&str>) {
    History::update(dir, |h, now| {
        if let Some(reason) = reason {
            h.failed.insert(node.id.clone(), now);
            h.successes.remove(&node.id);
            if matches!(
                reason,
                "IPPure score"
                    | "IPPure residential"
                    | "IPPure broadcast"
                    | "FFraud score"
                    | "IPure risk"
                    | "Ping0 sharing > 10"
            ) {
                let report = h.reports.entry(node.ip).or_default();
                report.denied = Some(now);
                if reason == "IPPure residential" {
                    report.home = Some((now, false));
                }
            }
        } else {
            h.failed.remove(&node.id);
            h.last = Some((now, node.id.clone()));
            h.successes.insert(node.id.clone(), now);
            let report = h.reports.entry(node.ip).or_default();
            report.home = Some((now, true));
            report.denied = None;
        }
    });
}

pub(crate) fn speed(dir: &Path, node: &ServerSummary, bps: u64) {
    if let Some(now) = now_unix() {
        let mut memory = SpeedMemory::load(dir);
        memory.record(&node.id, Some(node.ip), bps, now);
        if let Err(error) = memory.save(dir) {
            tracing::warn!(%error, node = %node.id, "VPN Gate speed cache write failed");
        }
    }
}

#[derive(Clone)]
pub struct Pick {
    pub server: ServerSummary,
    pub latency: u64,
    pub fraud: Option<u8>,
    pub level: Option<String>,
    cooling: bool,
    class: u8,
    last: bool,
    bps: u64,
    recent_success: Option<u64>,
}

impl Pick {
    pub fn selection(&self) -> Selection {
        Selection {
            server_id: self.server.id.clone(),
            config_sha256: self.server.config_sha256.clone(),
        }
    }
    fn key(&self) -> (bool, u8, u8, u8, bool, Reverse<u64>, u64, &str) {
        let tier = if self.bps >= OPENVPN_MIN_BPS {
            0
        } else if self.bps == 0 {
            1
        } else {
            2
        };
        (
            self.cooling,
            self.class,
            u8::from(self.fraud.is_none()),
            tier,
            !self.last,
            Reverse(self.bps),
            self.latency,
            &self.server.id,
        )
    }
}

fn batch(pool: &mut Vec<Pick>) -> Vec<Pick> {
    let mut group = Vec::new();
    if let Some(i) = pool.iter().position(|p| p.last && !p.cooling) {
        group.push(pool.remove(i));
    }
    let mut fast: Vec<_> = pool
        .iter()
        .filter(|p| !p.cooling && p.class < 2 && p.bps >= OPENVPN_MIN_BPS)
        .cloned()
        .collect();
    fast.sort_by_key(|p| Reverse(p.bps));
    group.extend(fast.into_iter().take(5));
    pool.retain(|p| !group.iter().any(|q| q.server.id == p.server.id));
    // Reserve up to three slots for relays that recently succeeded here,
    // even when their cached speed is below the floor (Windows v4.6.10
    // `r11SampleWithEvidence`). The reservation only changes probe order.
    let mut recent: Vec<_> = pool
        .iter()
        .filter(|p| !p.cooling && p.recent_success.is_some())
        .cloned()
        .collect();
    recent.sort_by_key(|p| Reverse(p.recent_success));
    for p in recent.into_iter().take(RECENT_SUCCESS_RESERVED) {
        if group.len() >= 20 {
            break;
        }
        if let Some(i) = pool.iter().position(|q| q.server.id == p.server.id) {
            group.push(pool.remove(i));
        }
    }
    pool.sort_by_key(|p| (p.cooling, p.class));
    while group.len() < 20 && !pool.is_empty() {
        let count = pool
            .iter()
            .take_while(|p| (p.cooling, p.class) == (pool[0].cooling, pool[0].class))
            .count();
        let take = count.min(20 - group.len());
        let mut tier = Vec::new();
        for i in (0..take).rev() {
            tier.push(pool.remove(i * count / take));
        }
        group.extend(tier.into_iter().rev());
    }
    group
}

async fn tcp(
    net: &InternalNetwork,
    group: Vec<Pick>,
    deadline: Option<Instant>,
    token: &CancellationToken,
) -> Vec<Pick> {
    let mut tasks = JoinSet::new();
    let mut live = Vec::new();
    let mut remaining = group.into_iter();
    loop {
        while tasks.len() < 8
            && !token.is_cancelled()
            && deadline.is_none_or(|t| Instant::now() < t)
        {
            let Some(mut item) = remaining.next() else {
                break;
            };
            let Some(port) = item.server.tcp_probe_port else {
                continue;
            };
            let addr = SocketAddr::new(item.server.ip, port);
            let net = net.clone();
            tasks.spawn(async move {
                item.latency = net.probe_vpn_gate_tcp(addr).await?;
                Some(item)
            });
        }
        if tasks.is_empty() {
            break;
        }
        tokio::select! {
            biased;
            _ = token.cancelled()=>break,
            _ = async { if let Some(end)=deadline {tokio::time::sleep_until(end).await} else {std::future::pending::<()>().await} } => break,
            done=tasks.join_next()=>if let Some(Ok(Some(item)))=done {live.push(item);},
        }
    }
    tasks.shutdown().await;
    live
}

async fn screen(
    net: &InternalNetwork,
    live: &mut [Pick],
    deadline: Instant,
    token: &CancellationToken,
) {
    let mut seen = HashSet::new();
    let mut tasks = JoinSet::new();
    let slots = std::sync::Arc::new(tokio::sync::Semaphore::new(8));
    for p in live.iter() {
        let ip = p.server.ip;
        if token.is_cancelled() || Instant::now() >= deadline {
            break;
        }
        if !seen.insert(ip) {
            continue;
        }
        for is_level in [false, true] {
            if (is_level && p.level.is_some()) || (!is_level && p.fraud.is_some()) {
                continue;
            }
            let net = net.clone();
            let slots = slots.clone();
            let token = token.clone();
            tasks.spawn(async move {
                let _permit = slots.acquire_owned().await.ok()?;
                if is_level {
                    Some((ip, None, gate_quality::level(&net, ip, &token).await))
                } else {
                    Some((ip, gate_quality::fraud(&net, ip, &token).await, None))
                }
            });
        }
    }
    while !tasks.is_empty() {
        tokio::select! {
            biased;
            _=token.cancelled()=>break,
            _=tokio::time::sleep_until(deadline)=>break,
            done=tasks.join_next()=>if let Some(Ok(Some((ip,ff,level))))=done {
                for p in live.iter_mut().filter(|p|p.server.ip==ip) {
                    if ff.is_some(){p.fraud=ff;}
                    if level.is_some(){p.level=level.clone();}
                }
            }
        }
    }
    tasks.shutdown().await;
}

/// Editor hints can only filter or reorder the locally validated catalogue.
/// They cannot add an address or satisfy an exit admission check.
#[derive(Default, Deserialize)]
#[serde(default)]
pub struct Hints {
    last: String,
    denied: HashSet<String>,
    home: HashSet<String>,
    hosting: HashSet<String>,
    cooling: HashSet<String>,
}

pub async fn shortlist(
    net: &InternalNetwork,
    dir: &Path,
    (catalogue, fetched): (&Catalogue, u64),
    country: &str,
    token: &CancellationToken,
    hints: &Hints,
) -> Vec<Pick> {
    let start = Instant::now();
    let Some(now) = now_unix() else {
        return Vec::new();
    };
    let Some(epoch) = net.picker_epoch() else {
        return Vec::new();
    };
    let history = History::load(dir, now);
    let speed = SpeedMemory::load(dir);
    let mut seen = HashSet::new();
    let mut pool: Vec<_> = catalogue
        .regional_tcp(
            country,
            now.saturating_mul(1000).saturating_add(999),
            fetched,
        )
        .into_iter()
        .filter(|s| seen.insert((s.ip, s.tcp_probe_port)))
        .filter_map(|s| {
            let r = history.reports.get(&s.ip).cloned().unwrap_or_default();
            let ip = s.ip.to_string();
            if r.vetoed() || hints.denied.contains(&ip) {
                return None;
            }
            Some(Pick {
                cooling: history.failed.contains_key(&s.id) || hints.cooling.contains(&s.id),
                last: history
                    .last
                    .as_ref()
                    .map_or_else(|| hints.last == s.id, |(_, id)| id == &s.id),
                class: match r.home {
                    Some((_, true)) => 0,
                    None if hints.home.contains(&ip) => 0,
                    None if hints.hosting.contains(&ip) => 2,
                    None => 1,
                    Some((_, false)) => 2,
                },
                bps: speed.bps_for(&s.id).unwrap_or_default(),
                recent_success: history
                    .successes
                    .get(&s.id)
                    .copied()
                    .filter(|stamp| recent(now, *stamp, RECENT_SUCCESS_TTL)),
                server: s,
                latency: 0,
                fraud: r.fraud.map(|v| v.1),
                level: r.level.map(|v| v.1),
            })
        })
        .collect();
    let mut keep = Vec::new();
    let mut end = None;
    let mut fresh = BTreeMap::new();
    for round in 1..=3 {
        if token.is_cancelled()
            || pool.is_empty()
            || keep.len() >= 6
            || end.is_some_and(|t| Instant::now() >= t)
        {
            break;
        }
        let group = batch(&mut pool);
        let mut live = tcp(net, group, end, token).await;
        if token.is_cancelled() {
            return Vec::new();
        }
        let deadline = *end.get_or_insert_with(|| Instant::now() + Duration::from_secs(20));
        screen(net, &mut live, deadline, token).await;
        if token.is_cancelled() {
            return Vec::new();
        }
        for p in live {
            let old = history.reports.get(&p.server.ip);
            let ff = p.fraud.filter(|_| old.is_none_or(|r| r.fraud.is_none()));
            let level = p
                .level
                .clone()
                .filter(|_| old.is_none_or(|r| r.level.is_none()));
            if ff.is_some() || level.is_some() {
                fresh.insert(p.server.ip, (ff, level));
            }
            let allowed =
                p.fraud.is_none_or(|v| v <= 10) && !gate_quality::veto(p.level.as_deref());
            // Other ports on this IP share the report, never the TCP measurement.
            pool.retain_mut(|other| {
                if other.server.ip != p.server.ip {
                    return true;
                }
                other.fraud = p.fraud;
                other.level = p.level.clone();
                allowed
            });
            if allowed {
                keep.push(p);
            } else {
                keep.retain(|other| other.server.ip != p.server.ip);
            }
        }
        tracing::info!(
            round,
            candidates = keep.len(),
            elapsed_ms = start.elapsed().as_millis() as u64,
            "VPN Gate prescreen"
        );
        if !keep.is_empty() {
            end = Some(deadline.min(Instant::now() + Duration::from_secs(3)));
        }
    }
    if token.is_cancelled() || net.picker_epoch() != Some(epoch) {
        return Vec::new();
    }
    if !fresh.is_empty() {
        History::update(dir, |h, stamp| {
            for (ip, (ff, level)) in fresh {
                let r = h.reports.entry(ip).or_default();
                if let Some(v) = ff {
                    r.fraud = Some((stamp, v));
                }
                if let Some(v) = level {
                    r.level = Some((stamp, v));
                }
            }
        });
    }
    keep.sort_by(|a, b| a.key().cmp(&b.key()));
    keep.truncate(16);
    if keep.len() < 6 {
        request_refresh();
    }
    keep
}

struct Preview {
    net: InternalNetwork,
    fetched: u64,
    started: std::time::Instant,
    epoch: (u64, Option<u64>),
    picks: Vec<Pick>,
}
static PREVIEW: Mutex<Option<Preview>> = Mutex::new(None);

pub fn remember_preview(net: &InternalNetwork, fetched: u64, picks: Vec<Pick>) {
    if let Some(epoch) = net.picker_epoch()
        && !picks.is_empty()
        && let Ok(mut slot) = PREVIEW.lock()
    {
        *slot = Some(Preview {
            net: net.clone(),
            fetched,
            started: std::time::Instant::now(),
            epoch,
            picks,
        });
    }
}
pub fn forget_preview() {
    if let Ok(mut slot) = PREVIEW.lock() {
        *slot = None;
    }
}
pub(crate) fn take_preview(
    net: &InternalNetwork,
    node: &ServerSummary,
    fetched: u64,
) -> Option<Vec<Pick>> {
    let preview = PREVIEW.lock().ok()?.take()?;
    let first = preview.picks.first()?;
    (net.same_session(&preview.net)
        && Some(preview.epoch) == net.picker_epoch()
        && preview.started.elapsed() < Duration::from_secs(30)
        && preview.fetched == fetched
        && first.server.id == node.id
        && first.server.config_sha256 == node.config_sha256
        && first.server.country_code == node.country_code)
        .then_some(preview.picks)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn item(n: u8) -> Pick {
        Pick {
            server: ServerSummary {
                id: n.to_string(),
                hostname: "example".into(),
                ip: std::net::Ipv4Addr::new(8, 8, 8, n).into(),
                country_code: Some("JP".into()),
                country_name: None,
                score: None,
                ping_ms: None,
                speed_bps: None,
                num_vpn_sessions: None,
                tcp_probe_port: Some(443),
                config_sha256: "0".repeat(64),
                unsupported_reason: None,
                pool: None,
                favorite: None,
            },
            latency: 30,
            fraud: None,
            level: None,
            cooling: false,
            class: 1,
            last: false,
            bps: 0,
            recent_success: None,
        }
    }
    #[test]
    fn sample_three_disjoint_batches_with_reserved_positions() {
        let mut pool: Vec<_> = (1..=62).map(item).collect();
        pool[61].last = true;
        for row in &mut pool[50..60] {
            row.bps = OPENVPN_MIN_BPS;
        }
        pool[50].class = 2;
        pool[51].cooling = true;
        let first = batch(&mut pool);
        assert!(first[0].last);
        assert!(
            first[1..6]
                .iter()
                .all(|p| p.bps >= OPENVPN_MIN_BPS && p.class < 2 && !p.cooling)
        );
        let mut ips = HashSet::new();
        for group in [first, batch(&mut pool), batch(&mut pool)] {
            assert_eq!(group.len(), 20);
            for row in group {
                assert!(ips.insert(row.server.ip));
            }
        }
        assert_eq!(ips.len(), 60);
    }

    #[test]
    fn recent_success_reserves_a_probe_slot_below_speed_floor() {
        let mut pool: Vec<_> = (1..=30).map(item).collect();
        for row in &mut pool {
            row.class = 0;
            row.bps = OPENVPN_MIN_BPS + 1000;
        }
        // The recently successful relay sits in the slowest class and below
        // the speed floor: without the reservation it misses the 20-slot
        // batch behind 25 faster class-0 relays.
        pool[25].class = 2;
        pool[25].bps = 10 * 1024;
        pool[25].recent_success = Some(1_800_000_000);
        let first = batch(&mut pool);
        assert_eq!(first.len(), 20);
        assert!(first.iter().any(|p| p.server.id == "26"));
    }

    #[test]
    fn cache_expiry_and_sort_order() {
        let missing = Report::default();
        assert!(!missing.vetoed());
        assert!(
            Report {
                fraud: Some((25, 11)),
                ..Default::default()
            }
            .vetoed()
        );
        assert!(!recent(WEEK + 1, 1, WEEK));
        assert!(!recent(1, 2, WEEK));
        let mut fast = item(1);
        let mut other = item(2);
        fast.bps = OPENVPN_MIN_BPS;
        other.latency = 1;
        assert!(fast.key() < other.key());
        other.bps = OPENVPN_MIN_BPS;
        fast.last = true;
        assert!(fast.key() < other.key());
        fast.cooling = true;
        assert!(other.key() < fast.key());
    }
}
