//! Catalogue jobs belong to the VpnService process. No TUN, proxy listener,
//! or system setting is created for a temporary download session.
use serde::Deserialize;
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::Duration;
use tokio_util::sync::CancellationToken;
use usque_core::{Profile, WarpIdentity, storage::ConfigStore, vpngate::*};
use usque_transport::{
    DataPlaneRuntime, GeoDirectPolicy, InternalNetwork, MasqueTlsIdentity, RuntimeHealth,
    SocketProtector,
};

#[cfg(test)]
mod epoch_tests;
mod picker;

static CATALOGUE: OnceLock<Mutex<Option<Controller>>> = OnceLock::new();
struct Controller {
    path: PathBuf,
    downloader: Arc<DirectoryDownloader>,
    job: Option<Job>,
}
struct Job {
    cancellation: CancellationToken,
    done: Arc<(Mutex<bool>, Condvar)>,
    thread: Option<std::thread::JoinHandle<()>>,
}
impl Job {
    fn finished(&self) -> bool {
        *self.done.0.lock().unwrap_or_else(|e| e.into_inner())
    }
    fn stop(&mut self) -> bool {
        self.cancellation.cancel();
        let done = self.done.0.lock().unwrap_or_else(|e| e.into_inner());
        let (done, _) = self
            .done
            .1
            .wait_timeout_while(done, Duration::from_secs(45), |done| !*done)
            .unwrap_or_else(|e| e.into_inner());
        if !*done {
            return false;
        }
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
        true
    }
}

pub(crate) fn cancel_refresh() -> bool {
    picker::stop();
    #[cfg(feature = "wireguard")]
    if !crate::warp_wireguard::stop() || !crate::proton_vpn::stop() {
        return false;
    }
    let Some(controller) = CATALOGUE.get() else {
        return true;
    };
    let Ok(mut controller) = controller.lock() else {
        return false;
    };
    let Some(controller) = controller.as_mut() else {
        return true;
    };
    if let Some(job) = &mut controller.job
        && !job.stop()
    {
        return false;
    }
    controller.job = None;
    true
}

pub(crate) fn signal_cancel() {
    picker::signal();
    #[cfg(feature = "wireguard")]
    crate::warp_wireguard::signal_stop();
    crate::proton_vpn::signal_stop();
    if let Some(controller) = CATALOGUE.get()
        && let Ok(controller) = controller.try_lock()
        && let Some(controller) = controller.as_ref()
        && let Some(job) = &controller.job
    {
        job.cancellation.cancel();
    }
}

#[derive(Deserialize)]
pub(crate) struct Request {
    pub command: String,
    pub chain_profile: Option<usque_core::chain_exit::ChainProfileRequest>,
    pub warp_wireguard: Option<usque_core::warp_wireguard::Request>,
    #[serde(default)]
    pub cancel: bool,
    #[serde(default)]
    expected_source_epoch: String,
    #[serde(default)]
    probe_ids: Vec<Selection>,
    #[serde(default)]
    pick_action: String,
    #[serde(default)]
    pick_id: String,
    #[serde(default)]
    pick_hints: usque_transport::gate_pick::Hints,
    #[serde(default)]
    probe_country: String,
    #[serde(flatten)]
    query: ListQuery,
    #[serde(flatten)]
    node: NodeRequest,
}
impl Request {
    fn expected_epoch(&self) -> Result<Option<uuid::Uuid>, String> {
        if self.command != "node" || self.expected_source_epoch.is_empty() {
            return Ok(None);
        }
        uuid::Uuid::parse_str(&self.expected_source_epoch)
            .map(Some)
            .map_err(|_| "VPN_GATE_REQUEST_INVALID".into())
    }

    pub fn needs_fetch(&self) -> bool {
        (self.command == "probe" && matches!(self.pick_action.as_str(), "" | "start"))
            || (self.command == "warp_wireguard"
                && self
                    .warp_wireguard
                    .as_ref()
                    .is_some_and(|r| r.needs_network()))
            || (self.command == "refresh" && !self.cancel)
            || (self.command == "node"
                && matches!(
                    self.node.action,
                    NodeAction::Prepare | NodeAction::Favorite | NodeAction::UpdateFavorite
                ))
    }
}
pub(crate) fn parse_request(json: &str) -> Result<Request, String> {
    if json.len() > 256 * 1024 {
        return Err("VPN_GATE_REQUEST_INVALID".into());
    }
    let mut request: Request =
        serde_json::from_str(json).map_err(|_| "VPN_GATE_REQUEST_INVALID")?;
    if request.command == "warp_wireguard" {
        let value: serde_json::Value =
            serde_json::from_str(json).map_err(|_| "VPN_GATE_REQUEST_INVALID")?;
        request.warp_wireguard = Some(
            usque_core::warp_wireguard::Request::parse(&value["warp_wireguard"].to_string())
                .map_err(|_| "VPN_GATE_REQUEST_INVALID")?,
        );
    }
    if request.command != "chain_profile" && json.len() > 4096 {
        return Err("VPN_GATE_REQUEST_INVALID".into());
    }
    if request.command == "node" {
        request.expected_epoch()?;
        request
            .node
            .validate()
            .map_err(|_| "VPN_GATE_REQUEST_INVALID")?;
    }
    Ok(request)
}

pub(crate) struct FetchContext {
    pub identity: Option<WarpIdentity>,
    pub protector: Arc<dyn SocketProtector>,
    pub networks: Option<(InternalNetwork, InternalNetwork)>,
    pub allow_physical: bool,
    pub refresher: Option<Arc<dyn usque_transport::EndpointPinRefresher>>,
}

/// M6-R6: failure lines carry the stage, the URL and the elapsed ms, so the
/// chain-proxy banner can name which step timed out and how long it took:
/// `WarpRaw: https://www.vpngate.net/api/iphone/: VPN Gate directory request
/// timed out (15012 ms)`.
fn format_failure(failure: &StageFailure) -> String {
    match failure.elapsed_ms {
        Some(ms) => format!(
            "{:?}: {}: {} ({} ms)",
            failure.stage,
            failure.source_url.as_deref().unwrap_or("WARP"),
            failure.error,
            ms
        ),
        None => format!(
            "{:?}: {}: {}",
            failure.stage,
            failure.source_url.as_deref().unwrap_or("WARP"),
            failure.error
        ),
    }
}

pub(crate) fn command(
    path: &Path,
    request: Request,
    fetch: Option<FetchContext>,
    status: GateStatus,
) -> Result<String, String> {
    if !path.is_absolute() || path.file_name().and_then(|s| s.to_str()) != Some("profiles-v2.json")
    {
        return Err("VPN_GATE_REQUEST_INVALID".into());
    }
    let _epoch_guard = request
        .expected_epoch()?
        .map(crate::network_settings::vpn_gate_epoch_guard)
        .transpose()?;
    if request.cancel && !cancel_refresh() {
        return Err("VPN_GATE_CLEANUP_PENDING".into());
    }
    let cache = path.parent().ok_or("VPN_GATE_REQUEST_INVALID")?;
    if request.command == "probe" {
        if !request.pick_action.is_empty() {
            return picker::command(cache, request, fetch);
        }
        return probe_official_nodes(cache, request, fetch);
    }
    if request.command == "warp_wireguard" {
        #[cfg(feature = "wireguard")]
        return crate::warp_wireguard::command(
            path,
            request.warp_wireguard.ok_or("WARP_GENERATION_INVALID")?,
            fetch,
        );
        #[cfg(not(feature = "wireguard"))]
        return Err("WARP_GENERATION_UNAVAILABLE".into());
    }
    if request.command == "chain_profile" {
        return crate::chain_exit::command(
            path,
            request.chain_profile.ok_or("CHAIN_REQUEST_INVALID")?,
            &status,
        );
    }
    let mut slot = CATALOGUE
        .get_or_init(|| Mutex::new(None))
        .lock()
        .map_err(|_| "VPN_GATE_UNAVAILABLE")?;
    if slot.is_none() {
        let config = ConfigStore::new(path)
            .load()
            .map_err(|_| "VPN_GATE_UNAVAILABLE")?;
        let mut retained = usque_core::scenarios::retained_vpn_gate_selections(&config);
        if let Some(server) = &status.current_server {
            retained.push(Selection {
                server_id: server.id.clone(),
                config_sha256: server.config_sha256.clone(),
            });
        }
        let _ = CatalogueStore::new(cache).recover_references(&retained);
        *slot = Some(Controller {
            path: path.into(),
            downloader: Arc::new(DirectoryDownloader::new(CatalogueStore::new(cache))),
            job: None,
        });
    }
    let controller = slot.as_mut().ok_or("VPN_GATE_UNAVAILABLE")?;
    if controller.path != path {
        return Err("VPN_GATE_REQUEST_INVALID".into());
    }
    if request.command == "node" {
        match request.node.action {
            NodeAction::Cancel => controller
                .downloader
                .cancel_node(&request.node.operation_id),
            NodeAction::Release => {
                CatalogueStore::new(cache).release_prepared(&request.node.selection());
            }
            NodeAction::RemoveFavorite => {
                controller
                    .downloader
                    .cancel_node_for(&request.node.server_id);
                let config = ConfigStore::new(path)
                    .load()
                    .map_err(|_| "VPN_GATE_UNAVAILABLE")?;
                let mut retained = usque_core::scenarios::retained_vpn_gate_selections(&config);
                if let Some(server) = &status.current_server {
                    retained.push(Selection {
                        server_id: server.id.clone(),
                        config_sha256: server.config_sha256.clone(),
                    });
                }
                CatalogueStore::new(cache)
                    .remove_favorite(&request.node, &retained)
                    .map_err(|e| e.to_string())?;
            }
            _ => {
                if let Some(mut previous) = controller.job.take()
                    && !previous.stop()
                {
                    controller.job = Some(previous);
                    return Err("VPN_GATE_CLEANUP_PENDING".into());
                }
                controller.downloader.begin_node(&request.node);
            }
        }
    }
    let node_request = (request.command == "node").then(|| request.node.clone());
    match request.command.as_str() {
        "list" => {}
        "refresh" if request.cancel => {}
        "node" if !request.needs_fetch() => {}
        "refresh" | "node" => {
            if !controller.job.as_ref().is_some_and(|job| !job.finished()) {
                if let Some(mut previous) = controller.job.take() {
                    previous.stop();
                }
                let context = fetch.ok_or("VPN_GATE_UNAVAILABLE")?;
                let store = ConfigStore::new(path);
                let config = store
                    .load_or_default()
                    .map_err(|_| "VPN_GATE_UNAVAILABLE")?;
                let profile = config.active_profile().ok_or("VPN_GATE_UNAVAILABLE")?;
                if config
                    .pending_identity_replacements
                    .contains_key(&profile.id)
                {
                    return Err("VPN_GATE_UNAVAILABLE".into());
                }
                let binding = config.identity_bindings.get(&profile.id).cloned();
                let cancellation = CancellationToken::new();
                let done = Arc::new((Mutex::new(false), Condvar::new()));
                let finished = done.clone();
                let cancel = cancellation.clone();
                let downloader = controller.downloader.clone();
                if node_request.is_none() {
                    downloader.begin_refresh();
                }
                let thread = std::thread::Builder::new().name("usque-catalogue".into()).spawn(move || {
                    // Even an unexpected panic must release the lifecycle waiter.
                    struct Complete(Arc<(Mutex<bool>, Condvar)>);
                    impl Drop for Complete {
                        fn drop(&mut self) { *self.0.0.lock().unwrap_or_else(|e| e.into_inner()) = true; self.0.1.notify_all(); }
                    }
                    let _complete = Complete(finished);
                    if let Ok(runtime) = tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build() {
                        runtime.block_on(async move {
                            let live_refresh = node_request.is_none() && context.networks.is_some();
                            let primary_is_warp = live_refresh || context.networks.as_ref().is_some_and(|(_, warp)| matches!(warp.health_snapshot(), RuntimeHealth::Connected { .. }));
                            let primary: Arc<dyn CatalogueHttp> = match &context.networks {
                                Some((network, _)) if live_refresh => Arc::new(network.clone()),
                                Some((_, network)) if matches!(network.health_snapshot(), RuntimeHealth::Connected { .. }) => Arc::new(network.clone()),
                                _ if context.allow_physical => match DirectCatalogueHttp::new() { Ok(http) => Arc::new(http), Err(_) => Arc::new(Unavailable) },
                                _ => Arc::new(Unavailable),
                            };
                            let source = Source { profile: profile.clone(), identity: tokio::sync::Mutex::new(context.identity),
                                protector: context.protector, existing: context.networks.map(|(_, warp)| warp), allow_physical: context.allow_physical, refresher: context.refresher };
                            let watch_cancel = cancel.clone();
                            let _watch = tokio_util::task::AbortOnDropHandle::new(tokio::spawn(async move {
                                loop {
                                    tokio::select! {
                                        _ = watch_cancel.cancelled() => break,
                                        _ = tokio::time::sleep(Duration::from_millis(200)) => {}
                                    }
                                    let store = store.clone();
                                    let current = tokio::task::spawn_blocking(move || store.load()).await;
                                    let same = current.ok().and_then(Result::ok).is_some_and(|config|
                                        config.active_profile().as_ref() == Some(&profile)
                                        && config.identity_bindings.get(&profile.id) == binding.as_ref()
                                        && !config.pending_identity_replacements.contains_key(&profile.id));
                                    if !same { watch_cancel.cancel(); break; }
                                }
                            }));
                            if let Some(request) = node_request {
                                let _ = downloader.node_operation(&request, primary, &source, &cancel).await;
                            } else if downloader.refresh_android(primary, &source, &cancel, primary_is_warp).await.is_ok() {
                                usque_transport::gate_pick::refreshed();
                            }
                        });
                    }
                }).map_err(|_| "VPN_GATE_UNAVAILABLE")?;
                controller.job = Some(Job {
                    cancellation,
                    done,
                    thread: Some(thread),
                });
            }
        }
        _ => return Err("VPN_GATE_REQUEST_INVALID".into()),
    }
    let store = CatalogueStore::new(cache);
    // Node commands acknowledge a local mutation/job dispatch. A corrupt
    // disposable pool cache must not turn that successful command into an error.
    let mut query = request.query;
    if request.command == "refresh" {
        query.status_only = true;
    }
    if request.command == "node" {
        query.favorites_only = true;
        query.limit = 1;
        query.status_only = true;
    }
    let mut list = match store.list(&query) {
        Ok(list) => list,
        Err(_) if request.cancel => Default::default(),
        Err(_) => return Err("VPN_GATE_CACHE_INVALID".into()),
    };
    if !query.favorites_only && (query.country_code.is_some() || query.unknown_country) {
        list.total = list.total.min(1000);
        list.servers
            .truncate(1000usize.saturating_sub(query.offset));
    }
    let mut progress = controller.downloader.progress();
    if request.cancel {
        progress.stage = DownloadStage::Cancelled;
    } else if controller.job.as_ref().is_some_and(Job::finished)
        && !matches!(
            progress.stage,
            DownloadStage::Complete | DownloadStage::Failed | DownloadStage::Cancelled
        )
    {
        progress.stage = if controller
            .job
            .as_ref()
            .is_some_and(|job| job.cancellation.is_cancelled())
        {
            DownloadStage::Cancelled
        } else {
            DownloadStage::Failed
        };
        progress.failures.push(StageFailure {
            stage: progress.stage,
            source_url: None,
            error: "VPN_GATE_UNAVAILABLE".into(),
            elapsed_ms: None,
        });
    }
    let mut value = serde_json::to_value(&list).map_err(|_| "VPN_GATE_UNAVAILABLE")?;
    value["node_progress"] = json!(controller.downloader.node_progress());
    value["refresh_stage"] = json!(progress.stage);
    value["refresh_requested"] = json!(usque_transport::gate_pick::refresh_requested());
    value["refresh_mode"] = json!(progress.refresh_mode);
    value["refresh_diagnostics"] = json!(progress.diagnostics);
    value["refresh_failures"] = json!(
        progress
            .failures
            .iter()
            .map(format_failure)
            .collect::<Vec<_>>()
    );
    value["cached"] = json!(
        list.fetched_at_unix_ms.is_some()
            && (progress.stage != DownloadStage::Complete
                || progress.fetched_at_unix_ms != list.fetched_at_unix_ms)
    );
    value["status"] = serde_json::to_value(status).unwrap_or(Value::Null);
    let saved = if query.status_only {
        None
    } else {
        ConfigStore::new(path)
            .load()
            .ok()
            .and_then(|config| config.network.vpn_gate.selection)
            .and_then(|selection| {
                store
                    .load_selection(&selection)
                    .ok()
                    .map(|(server, _)| server)
            })
    };
    value["saved_server"] = json!(saved);
    serde_json::to_string(&value).map_err(|_| "VPN_GATE_UNAVAILABLE".into())
}

/// Probe through the current WARP control handle, not the final OpenVPN route.
/// Only IDs/hash pairs from the official local catalogue can be probed.
fn probe_official_nodes(
    cache: &Path,
    request: Request,
    fetch: Option<FetchContext>,
) -> Result<String, String> {
    let country = request.probe_country;
    if country.len() != 2
        || !country.bytes().all(|b| b.is_ascii_uppercase())
        || request.probe_ids.is_empty()
        || request.probe_ids.len() > 8
    {
        return Err("VPN_GATE_REQUEST_INVALID".into());
    }
    let network = fetch
        .and_then(|context| context.networks.map(|(_, warp)| warp))
        .filter(|warp| matches!(warp.health_snapshot(), RuntimeHealth::Connected { .. }))
        .ok_or("VPN_GATE_WARP_NOT_READY")?;
    let (catalogue, fetched, source) = CatalogueStore::new(cache)
        .load()
        .map_err(|_| "VPN_GATE_CACHE_INVALID")?
        .ok_or("VPN_GATE_CACHE_INVALID")?;
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(|_| "VPN_GATE_OFFICIAL_REQUIRED")?
        .as_millis();
    if source != OFFICIAL_URL
        || now < u128::from(fetched)
        || now - u128::from(fetched) >= 10_800_000
    {
        return Err("VPN_GATE_OFFICIAL_REQUIRED".into());
    }
    let mut targets = Vec::new();
    let mut ids = std::collections::HashSet::new();
    let mut endpoints = std::collections::HashSet::new();
    for selection in request.probe_ids {
        let (server, prepared) = catalogue
            .prepare(&selection)
            .map_err(|_| "VPN_GATE_SELECTION_STALE")?;
        if server.country_code.as_deref() != Some(country.as_str())
            || server.tcp_probe_port.is_none()
        {
            return Err("VPN_GATE_REQUEST_INVALID".into());
        }
        if ids.insert(server.id.clone()) && endpoints.insert(prepared.remote) {
            targets.push((server.id, prepared.remote));
        }
    }
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|_| "VPN_GATE_UNAVAILABLE")?;
    let probes = runtime.block_on(async move {
        let mut tasks = tokio::task::JoinSet::new();
        for (id, address) in targets {
            let network = network.clone();
            tasks.spawn(async move {
                let latency = network.probe_vpn_gate_tcp(address).await;
                json!({"id": id, "latency_ms": latency})
            });
        }
        let mut results = Vec::new();
        while let Some(result) = tasks.join_next().await {
            results.push(result.map_err(|_| "VPN_GATE_UNAVAILABLE")?);
        }
        Ok::<_, &str>(results)
    })?;
    serde_json::to_string(&json!({"probe_path": "warp", "probes": probes}))
        .map_err(|_| "VPN_GATE_UNAVAILABLE".into())
}

struct Unavailable;
#[async_trait::async_trait]
impl CatalogueHttp for Unavailable {
    async fn get(&self, _: &str, _: &CancellationToken) -> Result<Vec<u8>, DirectoryError> {
        Err(DirectoryError::Unavailable)
    }
}
struct Source {
    profile: Profile,
    identity: tokio::sync::Mutex<Option<WarpIdentity>>,
    protector: Arc<dyn SocketProtector>,
    existing: Option<InternalNetwork>,
    allow_physical: bool,
    refresher: Option<Arc<dyn usque_transport::EndpointPinRefresher>>,
}
#[async_trait::async_trait]
impl WarpCatalogueSource for Source {
    async fn open(
        &self,
        cancel: &CancellationToken,
    ) -> Result<Arc<dyn CatalogueHttp>, DirectoryError> {
        if let Some(network) = &self.existing {
            if matches!(network.health_snapshot(), RuntimeHealth::Connected { .. }) {
                return Ok(Arc::new(network.clone()));
            }
            return Err(DirectoryError::Unavailable);
        }
        self.start_headless_session(cancel).await
    }

    /// A connected refresh may never open a parallel headless path.
    /// Older callers allowed a fresh retry because the live
    /// session's data plane can stall while it still reports Connected,
    /// so re-fetching on it fails again at connect (device: WarpRaw
    /// 15004 ms, then 5003 ms). The stored identity is still present in
    /// live mode — open() never took it — so the fresh open can take it;
    /// in headless mode the first open already consumed it and this
    /// fails with Unavailable. The live VPN itself is untouched: the
    /// fresh session is a separate headless runtime, closed after the
    /// retry fetch.
    async fn open_fresh(
        &self,
        cancel: &CancellationToken,
    ) -> Result<Arc<dyn CatalogueHttp>, DirectoryError> {
        if self.existing.is_some() {
            return Err(DirectoryError::Unavailable);
        }
        self.start_headless_session(cancel).await
    }
}
impl Source {
    async fn start_headless_session(
        &self,
        cancel: &CancellationToken,
    ) -> Result<Arc<dyn CatalogueHttp>, DirectoryError> {
        if !self.allow_physical {
            return Err(DirectoryError::Unavailable);
        }
        let identity = self
            .identity
            .lock()
            .await
            .take()
            .ok_or(DirectoryError::Unavailable)?;
        let identity = MasqueTlsIdentity::from_warp_identity(&identity)
            .map_err(|_| DirectoryError::Unavailable)?;
        let profile = DataPlaneRuntime::headless_profile(&self.profile);
        let runtime = tokio::select! {
            _ = cancel.cancelled() => return Err(DirectoryError::Cancelled),
            result = Box::pin(DataPlaneRuntime::start_with_geo_policy(&profile, identity, self.protector.clone(), self.refresher.clone(), Arc::new(GeoDirectPolicy::disabled()))) => result.map_err(|_| DirectoryError::Unavailable)?,
        };
        Ok(Arc::new(OwnedHttp {
            network: runtime.warp_internal_network(),
            runtime: tokio::sync::Mutex::new(Some(runtime)),
        }))
    }
}
struct OwnedHttp {
    network: InternalNetwork,
    runtime: tokio::sync::Mutex<Option<DataPlaneRuntime>>,
}
#[async_trait::async_trait]
impl CatalogueHttp for OwnedHttp {
    async fn get(&self, url: &str, cancel: &CancellationToken) -> Result<Vec<u8>, DirectoryError> {
        self.network.get(url, cancel).await
    }
    async fn close(&self) {
        if let Some(mut runtime) = self.runtime.lock().await.take() {
            runtime.cancel_immediately();
            let _ = tokio::time::timeout(Duration::from_secs(2), runtime.shutdown()).await;
        }
    }
}

pub(crate) fn pin_settings(
    path: &Path,
    requested: &VpnGateSettings,
    previous: &VpnGateSettings,
) -> Result<(), String> {
    requested
        .validate()
        .map_err(|_| "VPN_GATE_SELECTION_STALE")?;
    if let Some(selection) = &requested.selection {
        let store = CatalogueStore::new(path.parent().ok_or("VPN_GATE_SELECTION_STALE")?);
        if previous.selection.as_ref() == Some(selection) {
            store.load_selection(selection).map(|_| ())
        } else {
            store.pin(selection).map(|_| ())
        }
        .map_err(|_| "VPN_GATE_SELECTION_STALE")?;
    }
    Ok(())
}

#[cfg(test)]
mod m6_probe_tests {
    use super::*;
    #[test]
    fn picker_transport_limit_and_offline_cancellation() {
        let id = format!("v1:{}", "a".repeat(64));
        let ips = vec!["200.200.200.200"; 24];
        let mut query = json!({
            "command":"probe", "pick_id":"1234567890123456789",
            "pick_action":"start", "probe_country":"JP",
            "pick_hints":{"last":id, "cooling":vec![&id;10], "denied":vec!["200.200.200.200";80],
                "home":ips, "hosting":ips}
        });
        let raw = query.to_string();
        assert!(raw.len() <= 4096);
        assert!(parse_request(&raw).unwrap().needs_fetch());
        for action in ["poll", "cancel"] {
            query["pick_action"] = json!(action);
            assert!(!parse_request(&query.to_string()).unwrap().needs_fetch());
        }
        query["pick_id"] = json!("0".repeat(4096));
        assert!(parse_request(&query.to_string()).is_err());
    }

    #[test]
    fn probe_rejects_unbounded_and_foreign_request_shape_before_network() {
        let path = Path::new("/tmp");
        let invalid =
            parse_request(r#"{"command":"probe","probe_country":"ALL","probe_ids":[]}"#).unwrap();
        assert_eq!(
            probe_official_nodes(path, invalid, None).unwrap_err(),
            "VPN_GATE_REQUEST_INVALID"
        );
        let valid = parse_request(r#"{"command":"probe","probe_country":"JP","probe_ids":[{"server_id":"test","config_sha256":"test"}]}"#).unwrap();
        assert!(valid.needs_fetch());
        assert_eq!(
            probe_official_nodes(path, valid, None).unwrap_err(),
            "VPN_GATE_WARP_NOT_READY"
        );
    }
}

#[cfg(test)]
mod m6r6_failure_format_tests {
    use super::*;

    // M6-R6: the failure line the banner shows must carry the stage, the
    // URL and the elapsed ms, and the refresh mode must serialize to the
    // snake_case string the Dart model reads ('live' / 'headless' /
    // 'fast_fail'). Fails on the M6-R5 tree (no format_failure, no
    // elapsed_ms, no refresh_mode).
    #[test]
    fn failure_line_carries_stage_url_error_and_ms() {
        let failure = StageFailure {
            stage: DownloadStage::WarpRaw,
            source_url: Some(OFFICIAL_URL.into()),
            error: DirectoryError::Timeout.to_string(),
            elapsed_ms: Some(15012),
        };
        assert_eq!(
            format_failure(&failure),
            "WarpRaw: https://www.vpngate.net/api/iphone/: VPN Gate directory request timed out (15012 ms)"
        );
        let without_ms = StageFailure {
            elapsed_ms: None,
            ..failure
        };
        assert_eq!(
            format_failure(&without_ms),
            "WarpRaw: https://www.vpngate.net/api/iphone/: VPN Gate directory request timed out"
        );
        let warp_only = StageFailure {
            stage: DownloadStage::PreparingWarp,
            source_url: None,
            error: DirectoryError::Timeout.to_string(),
            elapsed_ms: Some(14002),
        };
        assert_eq!(
            format_failure(&warp_only),
            "PreparingWarp: WARP: VPN Gate directory request timed out (14002 ms)"
        );
    }

    #[test]
    fn refresh_mode_serializes_to_snake_case() {
        assert_eq!(json!(RefreshMode::Live), json!("live"));
        assert_eq!(json!(RefreshMode::Headless), json!("headless"));
        assert_eq!(json!(RefreshMode::FastFail), json!("fast_fail"));
        assert_eq!(json!(None::<RefreshMode>), Value::Null);
    }
}
