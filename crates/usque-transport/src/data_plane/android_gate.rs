//! Android VPN Gate: a single owner for candidate selection, private
//! verification, cleanup, and handoff to Android's existing TUN/proxy lifecycle.
use super::*;
use crate::{gate_pick, gate_quality};
use usque_core::vpngate::{CatalogueStore, GateStage, OFFICIAL_URL, Selection};

pub(super) struct Base {
    pub identity: MasqueTlsIdentity,
    pub refresher: Option<Arc<dyn EndpointPinRefresher>>,
}

pub(super) struct Evidence {
    pub exit: usque_core::ExitInfo,
    pub quality: usque_core::vpngate::GateExitQuality,
    pub bps: Option<u64>,
    pub since: Instant,
    pub dir: std::path::PathBuf,
    pub pending: bool,
    pub generation: u64,
    pub cancellation: CancellationToken,
}

fn pairs(bases: usize, count: usize, fixed: bool) -> Vec<(usize, usize)> {
    let mut out = Vec::new();
    if bases == 0 {
        return out;
    }
    if fixed {
        for relay in 0..count {
            for base in 0..bases {
                out.push((base, relay));
            }
        }
    } else {
        for pass in 0..bases {
            for relay in 0..count {
                out.push(((pass + relay / 3) % bases, relay));
            }
        }
    }
    out
}

impl DataPlaneRuntime {
    pub fn verified_gate(&self) -> Option<(usque_core::ExitInfo, Option<u64>)> {
        let proof = self.evidence.as_ref()?;
        let current = self.gate_status();
        (!proof.pending
            && !self.final_blocked
            && current.stage == GateStage::Connected
            && current.generation == proof.generation)
            .then(|| (proof.exit.clone(), proof.bps))
    }

    fn alternate_profile(&self, profile: &Profile) -> Option<Profile> {
        if self.android_base.is_none()
            || profile.endpoint.selection != usque_core::EndpointSelection::Automatic
            || profile.endpoint.is_zero_trust_managed()
            || profile.endpoint.preset_region.is_some()
        {
            return None;
        }
        let mut next = Self::headless_profile(profile);
        let policy = usque_core::AutomaticEndpointPolicy::for_profile(profile, self.endpoint_pool);
        let mut addresses = policy.h3_candidates();
        if addresses.is_empty() {
            addresses = policy.h2_ipv4_candidates();
        }
        let mut changed = false;
        for address in addresses.into_iter().rev() {
            match address.ip() {
                IpAddr::V4(ip)
                    if ip != profile.endpoint.ipv4
                        && next.endpoint.ipv4 == profile.endpoint.ipv4 =>
                {
                    next.endpoint.ipv4 = ip;
                    changed = true;
                }
                IpAddr::V6(ip)
                    if ip != profile.endpoint.ipv6
                        && next.endpoint.ipv6 == profile.endpoint.ipv6 =>
                {
                    next.endpoint.ipv6 = ip;
                    changed = true;
                }
                _ => {}
            }
        }
        next.endpoint.selection = usque_core::EndpointSelection::Custom;
        next.mtu = crate::chain_mss::WARP_MTU;
        if next.proxy.dns_mode == usque_core::ProxyDnsMode::EdgeResolved {
            next.proxy.dns_mode = usque_core::ProxyDnsMode::Remote;
        }
        changed.then_some(next)
    }

    async fn retire_candidate(&mut self) -> Result<(), TransportError> {
        self.final_blocked = true;
        self.evidence = None;
        if let Some(mut gate) = self.gate.take() {
            gate.driver.cancel();
            gate.frontend.shutdown().await;
            if !gate.driver.shutdown().await {
                return Err(TransportError::VpnGate(GateFailure::Cleanup));
            }
        }
        Ok(())
    }

    pub(super) async fn install_gate(
        &mut self,
        profile: &Profile,
        protector: Arc<dyn SocketProtector>,
        policy: Arc<GeoDirectPolicy>,
        mut gate: VpnGateStart,
    ) -> Result<(), TransportError> {
        self.evidence = None;
        let Some((dir, automatic)) = gate
            .selected
            .as_ref()
            .and_then(|(_, p)| p.android_gate.clone())
        else {
            return self.install_one(profile, protector, policy, gate).await;
        };
        let invalid = || TransportError::VpnGate(GateFailure::Configuration);
        let pinned = gate.selected.take().ok_or_else(invalid)?;
        if profile.custom_chain().is_some()
            || !profile.vpn_gate.selection.as_ref().is_some_and(|s| {
                s.server_id == pinned.0.id && s.config_sha256 == pinned.0.config_sha256
            })
        {
            return Err(invalid());
        }
        let deadline = gate
            .deadline
            .unwrap_or_else(|| Instant::now() + Duration::from_secs(180));
        let cancel = &gate.cancellation;
        let warp = self.warp_internal_network();
        let mut candidates = Vec::new();
        if !automatic {
            candidates.push(pinned.clone());
        }
        let mut measured = false;
        if let Some(country) = pinned.0.country_code.as_deref()
            && let Ok(Some((catalogue, fetched, source))) = CatalogueStore::new(&dir).load()
            && source == OFFICIAL_URL
        {
            let picks = if automatic {
                if let Some(selected) = gate_pick::take_preview(&warp, &pinned.0, fetched) {
                    selected
                } else {
                    gate_pick::shortlist(
                        &warp,
                        &dir,
                        (&catalogue, fetched),
                        country,
                        cancel,
                        &gate_pick::Hints::default(),
                    )
                    .await
                }
            } else {
                // A fixed server gets all available paths first. Its backups
                // are validated configurations, not an automatic country pick.
                Vec::new()
            };
            measured = !picks.is_empty();
            let selections: Vec<_> = if automatic {
                picks.iter().map(gate_pick::Pick::selection).collect()
            } else {
                let now = usque_core::speed_gate::now_unix()
                    .unwrap_or_default()
                    .saturating_mul(1000)
                    .saturating_add(999);
                catalogue
                    .regional_tcp(country, now, fetched)
                    .into_iter()
                    .filter(|s| s.ip != pinned.0.ip)
                    .take(7)
                    .map(|s| Selection {
                        server_id: s.id,
                        config_sha256: s.config_sha256,
                    })
                    .collect()
            };
            for s in selections {
                if let Ok(pair) = catalogue.prepare(&s)
                    && pair.0.country_code.as_deref() == Some(country)
                {
                    candidates.push(pair);
                }
            }
        }
        if cancel.is_cancelled() {
            return Err(TransportError::TunnelClosed);
        }
        if candidates.is_empty() {
            gate_pick::request_refresh();
            return Err(TransportError::VpnGate(GateFailure::Transport));
        }
        let alternate = self.alternate_profile(profile);
        let schedule = pairs(
            if alternate.is_some() { 2 } else { 1 },
            candidates.len(),
            !automatic,
        );
        let mut standby: Option<Box<Self>> = None;
        let mut active = 0;
        let mut unavailable = false;
        let mut skipped = std::collections::HashSet::new();
        let mut verified = [
            measured || matches!(warp.health_snapshot(), RuntimeHealth::Connected { .. }),
            false,
        ];
        let mut slow = 0;
        let mut timeouts = 0;
        let mut tries = 0_u32;
        let limit = if automatic { 6 } else { 8 };
        let mut attempted = std::collections::HashSet::new();
        let mut last = TransportError::VpnGate(GateFailure::Transport);
        let attempts = async {
            for (base, relay) in schedule {
                if cancel.is_cancelled() {
                    return Err(TransportError::TunnelClosed);
                }
                if tries >= limit || Instant::now() >= deadline {
                    break;
                }
                let (server, mut prepared) = candidates[relay].clone();
                if skipped.contains(&prepared.remote) {
                    continue;
                }
                if base != active && !unavailable {
                    if standby.is_none()
                        && let (Some(seed), Some(next)) = (&self.android_base, &alternate)
                    {
                        let context = StartupContext {
                            telemetry: crate::ConnectionTelemetry::default(),
                            cancellation: cancel.clone(),
                            deadline: Some(deadline.min(Instant::now() + Duration::from_secs(14))),
                        };
                        match Box::pin(Self::start_cancellable(
                            next,
                            seed.identity.clone(),
                            protector.clone(),
                            seed.refresher.clone(),
                            policy.clone(),
                            context,
                        ))
                        .await
                        {
                            Ok(other) => standby = Some(Box::new(other)),
                            Err(TransportError::EndpointPinMismatch) => {
                                return Err(TransportError::EndpointPinMismatch);
                            }
                            Err(error) => {
                                tracing::warn!(%error,"VPN Gate alternate WARP unavailable");
                                unavailable = true;
                            }
                        }
                    }
                    if let Some(other) = standby.as_mut() {
                        std::mem::swap(&mut self.inner, &mut other.inner);
                        std::mem::swap(&mut self.warp_network, &mut other.warp_network);
                        active = base;
                    }
                }
                if !attempted.insert((active, prepared.remote)) {
                    continue;
                }
                if cancel.is_cancelled() {
                    return Err(TransportError::TunnelClosed);
                }
                tries += 1;
                let fixed = !automatic && relay == 0;
                let window = Duration::from_secs(if verified[active] { 14 } else { 32 });
                prepared.handshake_window = Some(window);
                let mut next = profile.clone();
                next.vpn_gate.selection = Some(Selection {
                    server_id: server.id.clone(),
                    config_sha256: server.config_sha256.clone(),
                });
                // No public listener and no Android TUN are attached while the
                // candidate is carrying only internal diagnostic traffic.
                next.frontends.socks5 = false;
                next.frontends.http = false;
                next.proxy.system_proxy = false;
                let pending = GateStatus {
                    stage: GateStage::ConnectingServer,
                    current_server: Some(server.clone()),
                    attempt_count: tries,
                    candidate_count: candidates.len() as u32,
                    ..Default::default()
                };
                if let Some(status) = &gate.status {
                    status.send_replace(pending.clone());
                }
                let private = watch::channel(pending).0;
                let started = Instant::now();
                tracing::info!(
                    tries,
                    active,
                    window_s = window.as_secs(),
                    "VPN Gate handshake"
                );
                let attempt = VpnGateStart {
                    continuous: false,
                    selected: Some((server.clone(), prepared.clone())),
                    status: Some(private),
                    cancellation: cancel.clone(),
                    deadline: Some(deadline),
                };
                let result =
                    Box::pin(self.install_one(&next, protector.clone(), policy.clone(), attempt))
                        .await;
                if let Err(error) = result {
                    if cancel.is_cancelled() {
                        return Err(TransportError::TunnelClosed);
                    }
                    match &error {
                        TransportError::VpnGate(
                            GateFailure::Configuration | GateFailure::Cleanup,
                        ) => return Err(error),
                        TransportError::VpnGate(
                            GateFailure::Authentication | GateFailure::Certificate,
                        ) => {
                            skipped.insert(prepared.remote);
                        }
                        TransportError::VpnGate(_) => {}
                        _ => return Err(error),
                    }
                    if matches!(error, TransportError::VpnGate(GateFailure::Transport))
                        && started.elapsed() >= window
                    {
                        timeouts += 1;
                        if timeouts >= 3 {
                            gate_pick::request_refresh();
                        }
                    } else {
                        timeouts = 0;
                    }
                    tracing::warn!(tries,%error,elapsed_ms=started.elapsed().as_millis() as u64,"VPN Gate handshake failed");
                    gate_pick::outcome(&dir, &server, Some("handshake"));
                    last = error;
                    continue;
                }
                timeouts = 0;
                let since = Instant::now();
                tracing::info!(
                    tries,
                    elapsed_ms = started.elapsed().as_millis() as u64,
                    "VPN Gate handshake passed"
                );
                verified[active] = true;
                let candidate = self.gate.as_ref().ok_or_else(invalid)?;
                let network = candidate.frontend.internal_network();
                let mut state = candidate.driver.status();
                let generation = state.borrow().generation;
                // The driver is private to this attempt. Only the diagnostic
                // stack is attached, and the platform sees ConnectingServer.
                candidate.driver.admit();
                let check = async {
                    {
                        let current = state
                            .wait_for(|s| {
                                s.generation != generation
                                    || matches!(s.stage, GateStage::Connected | GateStage::Error)
                            })
                            .await
                            .map_err(|_| "driver closed")?;
                        if current.generation != generation || current.stage != GateStage::Connected
                        {
                            return Err("driver failure");
                        }
                    }
                    tokio::select! {
                        biased;
                        _ = async {
                            let _ = state.wait_for(|s| s.generation != generation || s.stage != GateStage::Connected).await;
                        } => Err("driver changed"),
                        value = gate_quality::verify(&network, cancel, fixed, slow, |bps| {
                            gate_pick::speed(&dir, &server, bps)
                        }) => value,
                    }
                };
                let checked = tokio::select! {
                    biased;
                    _=cancel.cancelled()=>Err("cancelled"),
                    _=tokio::time::sleep_until(deadline)=>Err("deadline"),
                    value=check=>value,
                };
                if cancel.is_cancelled() {
                    return Err(TransportError::TunnelClosed);
                }
                let still_connected = {
                    let current = state.borrow();
                    current.stage == GateStage::Connected && current.generation == generation
                };
                match checked {
                    Ok((exit, bps, quality)) if still_connected => {
                        self.evidence = Some(Evidence {
                            quality,
                            exit,
                            bps,
                            since,
                            dir: dir.clone(),
                            pending: true,
                            generation,
                            cancellation: cancel.clone(),
                        });
                        if !profile.frontends.tunnel {
                            self.reconfigure_frontends(profile).await?;
                        }
                        if let Some(status) = &gate.status {
                            status.send_replace(self.gate_status());
                        }
                        return Ok(());
                    }
                    rejected => {
                        let reason = rejected.err().unwrap_or("driver changed");
                        tracing::warn!(
                            tries,
                            reason,
                            elapsed_ms = since.elapsed().as_millis() as u64,
                            "VPN Gate rejected"
                        );
                        if reason == "slow" {
                            slow += 1;
                        }
                        skipped.insert(prepared.remote);
                        gate_pick::outcome(&dir, &server, Some(reason));
                        self.retire_candidate().await?;
                        last = TransportError::VpnGate(GateFailure::Protocol);
                    }
                }
            }
            Err(last)
        };
        let result = Box::pin(attempts).await;
        if let Some(mut other) = standby {
            other.shutdown().await;
        }
        if cancel.is_cancelled() {
            self.retire_candidate().await?;
            return Err(TransportError::TunnelClosed);
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn distinct_exits_first_and_fixed_across_bases() {
        assert_eq!(
            &pairs(2, 7, false)[..6],
            &[(0, 0), (0, 1), (0, 2), (1, 3), (1, 4), (1, 5)]
        );
        assert_eq!(pairs(2, 2, true), vec![(0, 0), (1, 0), (0, 1), (1, 1)]);
        assert_eq!(pairs(2, 2, false), vec![(0, 0), (0, 1), (1, 0), (1, 1)]);
        assert!(pairs(0, 2, true).is_empty());
    }
}
