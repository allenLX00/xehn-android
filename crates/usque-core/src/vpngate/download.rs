use super::{
    CatalogueStore, DirectoryError, MAX_CONFIG_JSON_BYTES, MAX_DIRECTORY_BYTES, MAX_INDEX_BYTES,
    NodeProgress,
};
use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::sync::{Mutex, watch};
use tokio_util::sync::CancellationToken;

pub const OFFICIAL_URL: &str = "https://www.vpngate.net/api/iphone/";
pub const RAW_URL: &str =
    "https://raw.githubusercontent.com/GeorgeXie2333/vpngate-list-mirror/main/pool/latest.json";
pub const CDN_HOSTS: [&str; 5] = [
    "cdn.jsdelivr.net",
    "fastly.jsdelivr.net",
    "gcore.jsdelivr.net",
    "testingcf.jsdelivr.net",
    "quantil.jsdelivr.net",
];
pub const CDN_PATH: &str = "/gh/GeorgeXie2333/vpngate-list-mirror@latest/pool/latest.json";
pub const RESPONSE_TIMEOUT: Duration = Duration::from_secs(15);
pub const CONNECT_TIMEOUT: Duration = Duration::from_secs(5);

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum DownloadStage {
    #[default]
    Idle,
    PrimaryRaw,
    PrimaryCdn,
    PreparingWarp,
    WarpRaw,
    WarpCdn,
    Complete,
    Failed,
    Cancelled,
}

/// M6-R6: which path an Android directory refresh ran in. The mode decides
/// which timeout gates apply (live session: no headless open; headless: a
/// fresh MASQUE session under a 14 s cap; fast-fail: WARP not connected, the
/// refresh refuses immediately with no timeout), so the failure banner must
/// name it — otherwise a timeout report cannot say which step was slow.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum RefreshMode {
    Live,
    Headless,
    FastFail,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct StageFailure {
    pub stage: DownloadStage,
    pub source_url: Option<String>,
    pub error: String,
    /// M6-R6: wall time spent in this stage's attempt, when measured at the
    /// call site. Shown in the failure line, e.g. "(15012 ms)".
    #[serde(default)]
    pub elapsed_ms: Option<u64>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct DownloadProgress {
    pub stage: DownloadStage,
    pub failures: Vec<StageFailure>,
    #[serde(default)]
    pub diagnostics: Vec<String>,
    pub source_url: Option<String>,
    pub fetched_at_unix_ms: Option<u64>,
    /// M6-R6: refresh path of the current/last Android refresh, if known.
    #[serde(default)]
    pub refresh_mode: Option<RefreshMode>,
}

/// Implementations return the complete HTTP entity, bounded before allocation
/// can grow past the limit. Tunnel implementations must use an internal dialer.
#[async_trait]
pub trait CatalogueHttp: Send + Sync {
    async fn get(
        &self,
        url: &str,
        cancellation: &CancellationToken,
    ) -> Result<Vec<u8>, DirectoryError>;
    /// Close an owned temporary WARP session; borrowed active sessions do nothing.
    async fn close(&self) {}
}

#[async_trait]
pub trait WarpCatalogueSource: Send + Sync {
    async fn open(
        &self,
        cancellation: &CancellationToken,
    ) -> Result<Arc<dyn CatalogueHttp>, DirectoryError>;
    /// Open a genuinely fresh session, bypassing any existing/cached one.
    /// The default is open(): implementers without a live session to
    /// bypass already open fresh. M6-R7: the live refresh retry uses this
    /// so a stalled live data plane is not re-fetched on — re-fetching on
    /// the same stalled session just fails again at connect (device:
    /// WarpRaw 15004 ms, then 5003 ms).
    async fn open_fresh(
        &self,
        cancellation: &CancellationToken,
    ) -> Result<Arc<dyn CatalogueHttp>, DirectoryError> {
        self.open(cancellation).await
    }
}

pub struct DirectCatalogueHttp {
    client: reqwest::Client,
}
impl DirectCatalogueHttp {
    pub fn new() -> Result<Self, DirectoryError> {
        let client = reqwest::Client::builder()
            .no_proxy()
            .connect_timeout(CONNECT_TIMEOUT)
            .timeout(RESPONSE_TIMEOUT)
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .map_err(|_| DirectoryError::Request)?;
        Ok(Self { client })
    }
}
#[async_trait]
impl CatalogueHttp for DirectCatalogueHttp {
    async fn get(
        &self,
        url: &str,
        cancellation: &CancellationToken,
    ) -> Result<Vec<u8>, DirectoryError> {
        if !approved_url(url) {
            return Err(DirectoryError::Request);
        }
        let limit = response_limit(url);
        let request = async {
            // All supported sources accept identity encoding. This keeps the
            // response budget independent of compressed HTTP representations.
            let mut response = self
                .client
                .get(url)
                .header(reqwest::header::ACCEPT_ENCODING, "identity")
                .send()
                .await
                .map_err(request_error)?;
            tracing::info!(url, status = %response.status(), "VPN Gate HTTP response");
            if response.status() != reqwest::StatusCode::OK {
                return Err(DirectoryError::HttpStatus(response.status().as_u16()));
            }
            if response.content_length().is_some_and(|n| n > limit as u64) {
                return Err(DirectoryError::SizeLimit);
            }
            if response
                .headers()
                .get(reqwest::header::CONTENT_ENCODING)
                .is_some_and(|v| v != "identity")
            {
                return Err(DirectoryError::InvalidDirectory);
            }
            let mut bytes = Vec::new();
            while let Some(chunk) = response.chunk().await.map_err(request_error)? {
                if chunk.len() > limit.saturating_sub(bytes.len()) {
                    return Err(DirectoryError::SizeLimit);
                }
                bytes.extend_from_slice(&chunk);
            }
            Ok(bytes)
        };
        tokio::select! {
            biased;
            _ = cancellation.cancelled() => Err(DirectoryError::Cancelled),
            result = request => result,
        }
    }
}
fn request_error(error: reqwest::Error) -> DirectoryError {
    if error.is_timeout() {
        DirectoryError::Timeout
    } else if error.is_connect() {
        // M6-R2: reqwest connect errors cover DNS lookup and TCP connect;
        // keep them distinct from other request failures.
        DirectoryError::Connect
    } else {
        DirectoryError::Request
    }
}

pub fn approved_url(url: &str) -> bool {
    url == OFFICIAL_URL
        || url == RAW_URL
        || CDN_HOSTS
            .iter()
            .any(|host| url == format!("https://{host}{CDN_PATH}"))
        || pinned_path(url).is_some()
}
pub(super) fn legacy_cache_url(url: &str) -> bool {
    approved_url(url)
        || url
            == "https://raw.githubusercontent.com/GeorgeXie2333/vpngate-list-mirror/refs/heads/main/data/servers.json"
        || CDN_HOSTS.iter().any(|host| {
            url == format!(
                "https://{host}/gh/GeorgeXie2333/vpngate-list-mirror@latest/data/servers.json"
            )
        })
}

fn pinned_path(url: &str) -> Option<&str> {
    let rest = url
        .strip_prefix("https://raw.githubusercontent.com/GeorgeXie2333/vpngate-list-mirror/")
        .or_else(|| {
            CDN_HOSTS.iter().find_map(|host| {
                url.strip_prefix(&format!(
                    "https://{host}/gh/GeorgeXie2333/vpngate-list-mirror@"
                ))
            })
        })?;
    let (commit, path) = rest.split_once('/')?;
    if !super::pool::valid_commit(commit) {
        return None;
    }
    if matches!(path, "pool/servers.json" | "pool/countries.json")
        || path
            .strip_prefix("pool/configs/")
            .and_then(|s| s.strip_suffix(".json"))
            .is_some_and(super::valid_hash)
    {
        Some(path)
    } else {
        None
    }
}
pub fn response_limit(url: &str) -> usize {
    if url == OFFICIAL_URL {
        return MAX_DIRECTORY_BYTES;
    }
    match pinned_path(url) {
        Some(path) if path.starts_with("pool/configs/") => MAX_CONFIG_JSON_BYTES,
        Some(_) => MAX_DIRECTORY_BYTES,
        None => MAX_INDEX_BYTES,
    }
}
pub(super) fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .try_into()
        .unwrap_or(u64::MAX)
}

struct RefreshResult {
    generation: u64,
    result: Result<DownloadProgress, DirectoryError>,
}

/// Shared by desktop and Android. Overlapping requests reuse one refresh result;
/// replacing a cache is the final operation after complete validation.
pub struct DirectoryDownloader {
    pub(super) store: CatalogueStore,
    generation: AtomicU64,
    refresh: Mutex<RefreshResult>,
    pub(super) progress: watch::Sender<DownloadProgress>,
    cancel: std::sync::Mutex<CancellationToken>,
    pub(super) node_progress: watch::Sender<NodeProgress>,
    pub(super) node_cancel: std::sync::Mutex<CancellationToken>,
    pub(super) prepared_operation: std::sync::Mutex<Option<(String, super::Selection)>>,
}
impl DirectoryDownloader {
    pub fn new(store: CatalogueStore) -> Self {
        let (progress, _) = watch::channel(DownloadProgress::default());
        Self {
            store,
            generation: AtomicU64::new(0),
            refresh: Mutex::new(RefreshResult {
                generation: 0,
                result: Err(DirectoryError::Unavailable),
            }),
            progress,
            cancel: std::sync::Mutex::new(CancellationToken::new()),
            node_progress: watch::channel(NodeProgress::default()).0,
            node_cancel: std::sync::Mutex::new(CancellationToken::new()),
            prepared_operation: std::sync::Mutex::new(None),
        }
    }
    pub fn subscribe(&self) -> watch::Receiver<DownloadProgress> {
        self.progress.subscribe()
    }
    pub fn progress(&self) -> DownloadProgress {
        self.progress.borrow().clone()
    }
    pub fn begin_refresh(&self) {
        self.progress.send_replace(DownloadProgress {
            stage: DownloadStage::PrimaryRaw,
            ..Default::default()
        });
    }
    pub fn cancel(&self) {
        self.cancel
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .cancel();
    }
    pub async fn refresh(
        &self,
        primary: Arc<dyn CatalogueHttp>,
        warp: &dyn WarpCatalogueSource,
        parent: &CancellationToken,
    ) -> Result<DownloadProgress, DirectoryError> {
        self.refresh_inner(primary, warp, parent, None).await
    }

    pub async fn refresh_android(
        &self,
        primary: Arc<dyn CatalogueHttp>,
        warp: &dyn WarpCatalogueSource,
        parent: &CancellationToken,
        primary_is_warp: bool,
    ) -> Result<DownloadProgress, DirectoryError> {
        self.refresh_inner(primary, warp, parent, Some(primary_is_warp))
            .await
    }

    async fn refresh_inner(
        &self,
        primary: Arc<dyn CatalogueHttp>,
        warp: &dyn WarpCatalogueSource,
        parent: &CancellationToken,
        android: Option<bool>,
    ) -> Result<DownloadProgress, DirectoryError> {
        let observed = self.generation.load(Ordering::Acquire);
        let mut refresh = tokio::select! {
            _ = parent.cancelled() => return Err(DirectoryError::Cancelled),
            guard = self.refresh.lock() => guard,
        };
        if refresh.generation != observed {
            return refresh.result.clone();
        }
        let cancellation = parent.child_token();
        *self.cancel.lock().unwrap_or_else(|e| e.into_inner()) = cancellation.clone();
        self.begin_refresh();
        let result = if let Some(primary_is_warp) = android {
            let deadline = tokio::time::Instant::now() + Duration::from_secs(28);
            let timeout_token = cancellation.clone();
            let timer = tokio_util::task::AbortOnDropHandle::new(tokio::spawn(async move {
                tokio::time::sleep_until(deadline).await;
                timeout_token.cancel();
            }));
            let result = self
                .run_android_sources(primary, warp, primary_is_warp, &cancellation)
                .await;
            drop(timer);
            if result.is_err() && !parent.is_cancelled() && tokio::time::Instant::now() >= deadline
            {
                self.failure(self.progress().stage, None, &DirectoryError::Timeout);
                Err(DirectoryError::Timeout)
            } else {
                result
            }
        } else {
            self.run_pool(primary, warp, &cancellation).await
        };
        self.progress.send_modify(|p| {
            p.stage = match &result {
                Ok(_) => DownloadStage::Complete,
                Err(DirectoryError::Cancelled) => DownloadStage::Cancelled,
                Err(_) => DownloadStage::Failed,
            }
        });
        let result = result.map(|()| self.progress());
        refresh.generation = self.generation.fetch_add(1, Ordering::AcqRel) + 1;
        refresh.result = result.clone();
        result
    }

    pub(super) fn set_stage(&self, stage: DownloadStage) {
        self.progress.send_modify(|p| p.stage = stage);
    }
    pub(super) fn diagnostic(&self, message: String) {
        self.progress.send_modify(|p| {
            if p.diagnostics.len() >= 32 {
                p.diagnostics.remove(0);
            }
            p.diagnostics.push(message);
        });
    }
    pub(super) fn failure(
        &self,
        stage: DownloadStage,
        source_url: Option<String>,
        error: &DirectoryError,
    ) {
        self.failure_timed(stage, source_url, error, None);
    }

    /// Same as [`Self::failure`], but records how long the stage's attempt
    /// took, so the failure line shown to the user can carry the elapsed ms.
    pub(super) fn failure_timed(
        &self,
        stage: DownloadStage,
        source_url: Option<String>,
        error: &DirectoryError,
        elapsed_ms: Option<u64>,
    ) {
        tracing::warn!(?stage, url = source_url.as_deref().unwrap_or("WARP"), %error, "VPN Gate source failed");
        self.progress.send_modify(|p| {
            if p.failures.len() == 16 {
                p.failures.remove(0);
            }
            p.failures.push(StageFailure {
                stage,
                source_url,
                error: error.to_string(),
                elapsed_ms,
            })
        });
    }

    /// M6-R6: record which refresh path the current attempt runs in.
    pub(super) fn set_refresh_mode(&self, mode: RefreshMode) {
        self.progress.send_modify(|p| p.refresh_mode = Some(mode));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::vpngate::pool_tests::{COMMIT, Fixture, node_request};
    use crate::vpngate::{Catalogue, NodeAction, NodeRequest};
    use std::collections::BTreeMap;
    use std::sync::Mutex as StdMutex;
    use std::sync::atomic::AtomicUsize;

    struct Reply {
        delay: Duration,
        body: Result<Vec<u8>, DirectoryError>,
    }
    #[derive(Default)]
    struct MockHttp {
        replies: BTreeMap<String, Reply>,
        calls: StdMutex<Vec<String>>,
        closed: AtomicUsize,
        active: AtomicUsize,
    }
    struct Active<'a>(&'a AtomicUsize);
    impl Drop for Active<'_> {
        fn drop(&mut self) {
            self.0.fetch_sub(1, Ordering::SeqCst);
        }
    }
    #[async_trait]
    impl CatalogueHttp for MockHttp {
        async fn get(
            &self,
            url: &str,
            cancel: &CancellationToken,
        ) -> Result<Vec<u8>, DirectoryError> {
            self.calls.lock().unwrap().push(url.into());
            self.active.fetch_add(1, Ordering::SeqCst);
            let _active = Active(&self.active);
            let Some(reply) = self.replies.get(url) else {
                return Err(DirectoryError::Request);
            };
            tokio::select! {
                _ = cancel.cancelled() => Err(DirectoryError::Cancelled),
                _ = tokio::time::sleep(reply.delay) => reply.body.clone(),
            }
        }
        async fn close(&self) {
            self.closed.fetch_add(1, Ordering::SeqCst);
        }
    }
    struct Warp {
        http: Arc<MockHttp>,
        opens: AtomicUsize,
    }
    #[async_trait]
    impl WarpCatalogueSource for Warp {
        async fn open(
            &self,
            _: &CancellationToken,
        ) -> Result<Arc<dyn CatalogueHttp>, DirectoryError> {
            self.opens.fetch_add(1, Ordering::SeqCst);
            Ok(self.http.clone())
        }
    }
    fn reply(delay: u64, body: Result<Vec<u8>, DirectoryError>) -> Reply {
        Reply {
            delay: Duration::from_millis(delay),
            body,
        }
    }
    fn warp() -> Warp {
        Warp {
            http: Arc::new(MockHttp::default()),
            opens: AtomicUsize::new(0),
        }
    }

    /// M6-R6: returns `Timeout` for the first `fail_first` calls, then the
    /// valid official CSV. Models one intermittently slow directory fetch:
    /// the first attempt burns a timeout budget while the next succeeds.
    struct TimeoutThenOkHttp {
        calls: AtomicUsize,
        fail_first: usize,
        body: Vec<u8>,
    }
    #[async_trait]
    impl CatalogueHttp for TimeoutThenOkHttp {
        async fn get(
            &self,
            _url: &str,
            _cancel: &CancellationToken,
        ) -> Result<Vec<u8>, DirectoryError> {
            if self.calls.fetch_add(1, Ordering::SeqCst) < self.fail_first {
                return Err(DirectoryError::Timeout);
            }
            Ok(self.body.clone())
        }
    }

    /// M6-R6: `open()` fails with `Timeout` `fail_opens` times, then serves
    /// `http`. Models a headless WARP open hitting a transiently slow
    /// Cloudflare edge on the first attempt.
    struct FlakyWarp {
        http: Arc<MockHttp>,
        opens: AtomicUsize,
        fail_opens: StdMutex<usize>,
    }
    #[async_trait]
    impl WarpCatalogueSource for FlakyWarp {
        async fn open(
            &self,
            _: &CancellationToken,
        ) -> Result<Arc<dyn CatalogueHttp>, DirectoryError> {
            self.opens.fetch_add(1, Ordering::SeqCst);
            let mut remaining = self.fail_opens.lock().unwrap();
            if *remaining > 0 {
                *remaining -= 1;
                return Err(DirectoryError::Timeout);
            }
            Ok(self.http.clone())
        }
    }

    /// M6-R6: `open()` always refuses immediately, as the real `Source::open`
    /// does when a runtime exists but WARP is not connected (fast-fail).
    struct UnavailableWarp {
        opens: AtomicUsize,
    }
    #[async_trait]
    impl WarpCatalogueSource for UnavailableWarp {
        async fn open(
            &self,
            _: &CancellationToken,
        ) -> Result<Arc<dyn CatalogueHttp>, DirectoryError> {
            self.opens.fetch_add(1, Ordering::SeqCst);
            Err(DirectoryError::Unavailable)
        }
    }
    fn fixture() -> Vec<u8> {
        Fixture::new().index
    }

    fn with_assets(mut replies: BTreeMap<String, Reply>) -> BTreeMap<String, Reply> {
        let fixture = Fixture::new();
        for (path, bytes) in [
            ("pool/servers.json", fixture.servers),
            ("pool/countries.json", fixture.countries),
        ] {
            replies.insert(format!("https://raw.githubusercontent.com/GeorgeXie2333/vpngate-list-mirror/{COMMIT}/{path}"), reply(1, Ok(bytes.clone())));
            for host in CDN_HOSTS {
                replies.insert(
                    format!("https://{host}/gh/GeorgeXie2333/vpngate-list-mirror@{COMMIT}/{path}"),
                    reply(1, Ok(bytes.clone())),
                );
            }
        }
        replies
    }
    #[tokio::test(start_paused = true)]
    async fn android_official_success_is_cached_and_preparable() {
        let dir = tempfile::tempdir().unwrap();
        let store = CatalogueStore::new(dir.path());
        let downloader = DirectoryDownloader::new(store.clone());
        let http = Arc::new(MockHttp {
            replies: [(
                OFFICIAL_URL.into(),
                reply(1, Ok(super::super::official::tests::csv().into_bytes())),
            )]
            .into(),
            ..Default::default()
        });
        let warp = warp();
        let result = downloader
            .refresh_android(http.clone(), &warp, &CancellationToken::new(), true)
            .await
            .unwrap();
        assert_eq!(result.source_url.as_deref(), Some(OFFICIAL_URL));
        assert_eq!(
            http.calls.lock().unwrap().as_slice(),
            &[OFFICIAL_URL.to_string()]
        );
        let query = super::super::ListQuery {
            country_code: Some("JP".into()),
            ..Default::default()
        };
        let list = store.list(&query).unwrap();
        assert_eq!(list.total, 1);
        assert_eq!(list.servers[0].tcp_probe_port, Some(443));
        let selection = super::super::Selection {
            server_id: list.servers[0].id.clone(),
            config_sha256: list.servers[0].config_sha256.clone(),
        };
        assert!(store.pin(&selection).is_ok());
        assert!(store.load_selection(&selection).is_ok());
        // Corrupt mirror must not hide a valid official cache.
        std::fs::write(dir.path().join("vpngate/pool-cache.json"), b"invalid").unwrap();
        assert_eq!(store.list(&query).unwrap().total, 1);
    }

    #[tokio::test(start_paused = true)]
    async fn android_invalid_official_does_not_fetch_mirror() {
        let dir = tempfile::tempdir().unwrap();
        let downloader = DirectoryDownloader::new(CatalogueStore::new(dir.path()));
        let http = Arc::new(MockHttp {
            replies: with_assets(
                [
                    (OFFICIAL_URL.into(), reply(1, Ok(b"blocked".to_vec()))),
                    (RAW_URL.into(), reply(1, Ok(fixture()))),
                ]
                .into(),
            ),
            ..Default::default()
        });
        let result = downloader
            .refresh_android(http.clone(), &warp(), &CancellationToken::new(), true)
            .await;
        assert!(result.is_err());
        assert_eq!(downloader.progress().stage, DownloadStage::Failed);
        assert_eq!(
            http.calls.lock().unwrap().as_slice(),
            &[OFFICIAL_URL.to_string()]
        );
    }
    #[tokio::test(start_paused = true)]
    async fn android_without_active_warp_never_uses_physical_http() {
        let dir = tempfile::tempdir().unwrap();
        let downloader = DirectoryDownloader::new(CatalogueStore::new(dir.path()));
        let http = Arc::new(MockHttp::default());
        let warp = Warp {
            http: Arc::new(MockHttp {
                replies: [(
                    OFFICIAL_URL.into(),
                    reply(1, Ok(super::super::official::tests::csv().into_bytes())),
                )]
                .into(),
                ..Default::default()
            }),
            opens: AtomicUsize::new(0),
        };
        let result = downloader
            .refresh_android(http.clone(), &warp, &CancellationToken::new(), false)
            .await
            .unwrap();
        assert_eq!(result.source_url.as_deref(), Some(OFFICIAL_URL));
        assert!(http.calls.lock().unwrap().is_empty());
        assert_eq!(warp.opens.load(Ordering::SeqCst), 1);
        assert_eq!(warp.http.closed.load(Ordering::SeqCst), 1);
        assert_eq!(
            warp.http.calls.lock().unwrap().as_slice(),
            &[OFFICIAL_URL.to_string()]
        );
    }

    #[tokio::test(start_paused = true)]
    async fn android_total_deadline_is_terminal_and_drops_pending_requests() {
        let dir = tempfile::tempdir().unwrap();
        let downloader = DirectoryDownloader::new(CatalogueStore::new(dir.path()));
        let mut replies = BTreeMap::from([
            (OFFICIAL_URL.into(), reply(60_000, Ok(vec![]))),
            (RAW_URL.into(), reply(60_000, Ok(vec![]))),
        ]);
        for host in CDN_HOSTS {
            replies.insert(
                format!("https://{host}{CDN_PATH}"),
                reply(60_000, Ok(vec![])),
            );
        }
        let http = Arc::new(MockHttp {
            replies,
            ..Default::default()
        });
        let started = tokio::time::Instant::now();
        let result = downloader
            .refresh_android(http.clone(), &warp(), &CancellationToken::new(), true)
            .await;
        // Every per-request timeout may finish before the overall deadline;
        // either way the refresh must have stopped and released all requests.
        assert!(result.is_err());
        assert!(started.elapsed() <= Duration::from_secs(30));
        assert_eq!(downloader.progress().stage, DownloadStage::Failed);
        assert_eq!(http.active.load(Ordering::SeqCst), 0);
    }

    // M6-R6: retry exactly once on Timeout. These tests fail on the M6-R5
    // tree (one open + one fetch, no retry, Timeout swallowed into
    // Unavailable, no stage ms or refresh mode) and pass after the fix.
    // M6-R7: the live retry fetches on a FRESH session, not the stalled
    // live one (device: WarpRaw 15004 ms, then 5003 ms on the same
    // session). The two live tests below were updated to that contract —
    // one fetch on the stalled session, one fresh open, one fetch on the
    // fresh session — not deleted: they still prove the retry is bounded
    // to one attempt.
    /// M6-R7: counts plain vs fresh opens separately. open_fresh()
    /// serves `fresh_http`; open() serves `http` and is never used by the
    /// live retry. Models the device failure: the live session stalls
    /// (first fetch 15 s response timeout, retry 5 s connect timeout on
    /// the same session) while a fresh session is healthy.
    struct FreshWarp {
        http: Arc<TimeoutThenOkHttp>,
        fresh_http: Arc<TimeoutThenOkHttp>,
        opens: AtomicUsize,
        fresh_opens: AtomicUsize,
    }
    #[async_trait]
    impl WarpCatalogueSource for FreshWarp {
        async fn open(
            &self,
            _: &CancellationToken,
        ) -> Result<Arc<dyn CatalogueHttp>, DirectoryError> {
            self.opens.fetch_add(1, Ordering::SeqCst);
            Ok(self.http.clone())
        }
        async fn open_fresh(
            &self,
            _: &CancellationToken,
        ) -> Result<Arc<dyn CatalogueHttp>, DirectoryError> {
            self.fresh_opens.fetch_add(1, Ordering::SeqCst);
            Ok(self.fresh_http.clone())
        }
    }
    /// M6-R7: open_fresh() always refuses (no identity / policy), so the
    /// live retry cannot fetch at all.
    struct NoFreshWarp {
        opens: AtomicUsize,
        fresh_opens: AtomicUsize,
    }
    #[async_trait]
    impl WarpCatalogueSource for NoFreshWarp {
        async fn open(
            &self,
            _: &CancellationToken,
        ) -> Result<Arc<dyn CatalogueHttp>, DirectoryError> {
            self.opens.fetch_add(1, Ordering::SeqCst);
            Err(DirectoryError::Unavailable)
        }
        async fn open_fresh(
            &self,
            _: &CancellationToken,
        ) -> Result<Arc<dyn CatalogueHttp>, DirectoryError> {
            self.fresh_opens.fetch_add(1, Ordering::SeqCst);
            Err(DirectoryError::Unavailable)
        }
    }

    #[tokio::test(start_paused = true)]
    async fn android_live_session_timeout_retries_once_then_succeeds() {
        let dir = tempfile::tempdir().unwrap();
        let downloader = DirectoryDownloader::new(CatalogueStore::new(dir.path()));
        // The live session stalls: every fetch times out (device: first
        // 15 s response timeout, retry 5 s connect timeout on the same
        // stalled session).
        let http = Arc::new(TimeoutThenOkHttp {
            calls: AtomicUsize::new(0),
            fail_first: usize::MAX,
            body: super::super::official::tests::csv().into_bytes(),
        });
        // A fresh session is healthy: its first fetch succeeds.
        let warp = FreshWarp {
            http: Arc::new(TimeoutThenOkHttp {
                calls: AtomicUsize::new(0),
                fail_first: usize::MAX,
                body: vec![],
            }),
            fresh_http: Arc::new(TimeoutThenOkHttp {
                calls: AtomicUsize::new(0),
                fail_first: 0,
                body: super::super::official::tests::csv().into_bytes(),
            }),
            opens: AtomicUsize::new(0),
            fresh_opens: AtomicUsize::new(0),
        };
        let result = downloader
            .refresh_android(http.clone(), &warp, &CancellationToken::new(), true)
            .await;
        assert!(
            result.is_ok(),
            "one retry on a fresh session must recover: {result:?}"
        );
        assert_eq!(result.unwrap().source_url.as_deref(), Some(OFFICIAL_URL));
        // Exactly one fetch on the stalled live session, one fresh open,
        // one fetch on the fresh session; the plain open is never used.
        assert_eq!(http.calls.load(Ordering::SeqCst), 1);
        assert_eq!(warp.opens.load(Ordering::SeqCst), 0);
        assert_eq!(warp.fresh_opens.load(Ordering::SeqCst), 1);
        assert_eq!(warp.fresh_http.calls.load(Ordering::SeqCst), 1);
    }

    // M6-R7 on the R5 base: M6-R6's headless retry test is deliberately NOT
    // ported — there is no headless retry on this base (single attempt, R5
    // behavior), so a "retry recovers" test would fail by design. The only
    // retry is the live-mode fresh-session retry, covered by the
    // android_live_* / android_timeout_retry_is_bounded tests above.

    #[tokio::test(start_paused = true)]
    async fn android_timeout_retry_is_bounded_to_one_attempt() {
        let dir = tempfile::tempdir().unwrap();
        let downloader = DirectoryDownloader::new(CatalogueStore::new(dir.path()));
        let http = Arc::new(TimeoutThenOkHttp {
            calls: AtomicUsize::new(0),
            fail_first: usize::MAX,
            body: super::super::official::tests::csv().into_bytes(),
        });
        let warp = FreshWarp {
            http: Arc::new(TimeoutThenOkHttp {
                calls: AtomicUsize::new(0),
                fail_first: usize::MAX,
                body: vec![],
            }),
            fresh_http: Arc::new(TimeoutThenOkHttp {
                calls: AtomicUsize::new(0),
                fail_first: usize::MAX,
                body: super::super::official::tests::csv().into_bytes(),
            }),
            opens: AtomicUsize::new(0),
            fresh_opens: AtomicUsize::new(0),
        };
        let result = downloader
            .refresh_android(http.clone(), &warp, &CancellationToken::new(), true)
            .await;
        assert_eq!(result, Err(DirectoryError::Timeout));
        // Exactly one retry, on a fresh session: one fetch on the stalled
        // live session, one fresh open, one fetch on the fresh session.
        assert_eq!(http.calls.load(Ordering::SeqCst), 1);
        assert_eq!(warp.opens.load(Ordering::SeqCst), 0);
        assert_eq!(warp.fresh_opens.load(Ordering::SeqCst), 1);
        assert_eq!(warp.fresh_http.calls.load(Ordering::SeqCst), 1);
        let progress = downloader.progress();
        assert_eq!(progress.refresh_mode, Some(RefreshMode::Live));
        assert_eq!(progress.failures.len(), 2);
        assert!(
            progress
                .failures
                .iter()
                .all(|f| f.stage == DownloadStage::WarpRaw
                    && f.error == DirectoryError::Timeout.to_string()
                    && f.elapsed_ms.is_some())
        );
    }

    // M6-R7: when no fresh session can be opened, the retry never
    // re-fetches on the stalled session and the original timeout stands.
    // Fails on the M6-R6 tree (the retry reuses the stalled session, so
    // the live http is fetched twice), passes after the fix.
    #[tokio::test(start_paused = true)]
    async fn android_live_fetch_timeout_fresh_open_failure_keeps_timeout() {
        let dir = tempfile::tempdir().unwrap();
        let downloader = DirectoryDownloader::new(CatalogueStore::new(dir.path()));
        let http = Arc::new(TimeoutThenOkHttp {
            calls: AtomicUsize::new(0),
            fail_first: usize::MAX,
            body: super::super::official::tests::csv().into_bytes(),
        });
        let warp = NoFreshWarp {
            opens: AtomicUsize::new(0),
            fresh_opens: AtomicUsize::new(0),
        };
        let result = downloader
            .refresh_android(http.clone(), &warp, &CancellationToken::new(), true)
            .await;
        assert_eq!(result, Err(DirectoryError::Timeout));
        assert_eq!(http.calls.load(Ordering::SeqCst), 1);
        assert_eq!(warp.fresh_opens.load(Ordering::SeqCst), 1);
        let progress = downloader.progress();
        assert_eq!(progress.refresh_mode, Some(RefreshMode::Live));
        // The WarpRaw timeout, plus the PreparingWarp line explaining why
        // the retry never fetched.
        assert_eq!(progress.failures.len(), 2);
        assert_eq!(progress.failures[0].stage, DownloadStage::WarpRaw);
        assert_eq!(progress.failures[1].stage, DownloadStage::PreparingWarp);
    }

    #[tokio::test(start_paused = true)]
    async fn android_no_retry_on_unavailable_fetch() {
        // Guard: only Timeout retries. Unavailable must still fail after
        // exactly one attempt (this passes on M6-R5 too, by design).
        let dir = tempfile::tempdir().unwrap();
        let downloader = DirectoryDownloader::new(CatalogueStore::new(dir.path()));
        let http = Arc::new(MockHttp {
            replies: [(
                OFFICIAL_URL.into(),
                reply(1, Err(DirectoryError::Unavailable)),
            )]
            .into(),
            ..Default::default()
        });
        let result = downloader
            .refresh_android(http.clone(), &warp(), &CancellationToken::new(), true)
            .await;
        assert_eq!(result, Err(DirectoryError::Unavailable));
        assert_eq!(http.calls.lock().unwrap().len(), 1);
    }

    #[tokio::test(start_paused = true)]
    async fn android_no_retry_on_fast_fail_unavailable_open() {
        let dir = tempfile::tempdir().unwrap();
        let downloader = DirectoryDownloader::new(CatalogueStore::new(dir.path()));
        let warp = UnavailableWarp {
            opens: AtomicUsize::new(0),
        };
        let http = Arc::new(MockHttp::default());
        let result = downloader
            .refresh_android(http, &warp, &CancellationToken::new(), false)
            .await;
        assert_eq!(result, Err(DirectoryError::Unavailable));
        assert_eq!(warp.opens.load(Ordering::SeqCst), 1);
        assert_eq!(
            downloader.progress().refresh_mode,
            Some(RefreshMode::FastFail)
        );
    }

    // M6-R7 on the R5 base: adapted from M6-R6 — a single headless attempt
    // (no headless retry on this base), so one open and one failure line.
    // Still proves the banner records stage + elapsed ms + mode.
    #[tokio::test(start_paused = true)]
    async fn android_headless_open_timeout_failure_records_stage_ms_and_mode() {
        let dir = tempfile::tempdir().unwrap();
        let downloader = DirectoryDownloader::new(CatalogueStore::new(dir.path()));
        let warp = FlakyWarp {
            http: Arc::new(MockHttp::default()),
            opens: AtomicUsize::new(0),
            fail_opens: StdMutex::new(usize::MAX),
        };
        let http = Arc::new(MockHttp::default());
        let result = downloader
            .refresh_android(http, &warp, &CancellationToken::new(), false)
            .await;
        assert_eq!(result, Err(DirectoryError::Timeout));
        assert_eq!(warp.opens.load(Ordering::SeqCst), 1);
        let progress = downloader.progress();
        assert_eq!(progress.refresh_mode, Some(RefreshMode::Headless));
        assert_eq!(progress.failures.len(), 1);
        assert!(
            progress
                .failures
                .iter()
                .all(|f| f.stage == DownloadStage::PreparingWarp
                    && f.error == DirectoryError::Timeout.to_string()
                    && f.elapsed_ms.is_some())
        );
    }

    #[tokio::test(start_paused = true)]
    async fn raw_success_does_not_start_cdn_or_warp() {
        let directory = tempfile::tempdir().unwrap();
        let downloader = DirectoryDownloader::new(CatalogueStore::new(directory.path()));
        let http = Arc::new(MockHttp {
            replies: with_assets([(RAW_URL.into(), reply(5, Ok(fixture())))].into()),
            ..Default::default()
        });
        let warp = warp();
        let progress = downloader
            .refresh(http.clone(), &warp, &CancellationToken::new())
            .await
            .unwrap();
        assert_eq!(progress.source_url.as_deref(), Some(RAW_URL));
        assert_eq!(progress.stage, DownloadStage::Complete);
        assert_eq!(http.calls.lock().unwrap().len(), 3);
        assert_eq!(warp.opens.load(Ordering::SeqCst), 0);
    }

    #[tokio::test(start_paused = true)]
    async fn raw_timeout_then_first_complete_valid_cdn_wins_and_losers_drop() {
        let directory = tempfile::tempdir().unwrap();
        let downloader = DirectoryDownloader::new(CatalogueStore::new(directory.path()));
        let mut replies = BTreeMap::from([(RAW_URL.into(), reply(20_000, Ok(fixture())))]);
        for (i, host) in CDN_HOSTS.into_iter().enumerate() {
            replies.insert(
                format!("https://{host}{CDN_PATH}"),
                if i == 0 {
                    reply(1, Ok(b"{invalid}".to_vec()))
                } else if i == 1 {
                    reply(10, Ok(fixture()))
                } else {
                    reply(1_000, Ok(fixture()))
                },
            );
        }
        let http = Arc::new(MockHttp {
            replies: with_assets(replies),
            ..Default::default()
        });
        let warp = warp();
        let progress = downloader
            .refresh(http.clone(), &warp, &CancellationToken::new())
            .await
            .unwrap();
        assert_eq!(
            progress.source_url,
            Some(format!("https://{}{CDN_PATH}", CDN_HOSTS[1]))
        );
        assert_eq!(http.calls.lock().unwrap().len(), 16);
        assert_eq!(http.active.load(Ordering::SeqCst), 0);
        assert_eq!(progress.failures.len(), 2);
        assert_eq!(
            progress.failures[0].error,
            DirectoryError::Timeout.to_string()
        );
        assert_eq!(warp.opens.load(Ordering::SeqCst), 0);
    }

    #[tokio::test(start_paused = true)]
    async fn only_after_all_primary_sources_fail_warp_repeats_once_and_closes() {
        let directory = tempfile::tempdir().unwrap();
        let downloader = DirectoryDownloader::new(CatalogueStore::new(directory.path()));
        let http = Arc::new(MockHttp::default());
        let warp = Warp {
            http: Arc::new(MockHttp {
                replies: with_assets([(RAW_URL.into(), reply(1, Ok(fixture())))].into()),
                ..Default::default()
            }),
            opens: AtomicUsize::new(0),
        };
        let progress = downloader
            .refresh(http.clone(), &warp, &CancellationToken::new())
            .await
            .unwrap();
        assert_eq!(progress.failures.len(), 6);
        assert_eq!(http.calls.lock().unwrap().len(), 6);
        assert_eq!(warp.http.calls.lock().unwrap().len(), 3);
        assert_eq!(warp.http.closed.load(Ordering::SeqCst), 1);
        assert_eq!(warp.opens.load(Ordering::SeqCst), 1);
    }

    #[tokio::test(start_paused = true)]
    async fn total_failure_preserves_cache_and_concurrent_refreshes_share_result() {
        let directory = tempfile::tempdir().unwrap();
        let store = CatalogueStore::new(directory.path());
        store
            .save(
                &Catalogue::parse(&super::super::tests::fixture()).unwrap(),
                42,
                RAW_URL,
            )
            .unwrap();
        let downloader = DirectoryDownloader::new(store.clone());
        let http = Arc::new(MockHttp {
            replies: [(RAW_URL.into(), reply(1, Err(DirectoryError::Request)))].into(),
            ..Default::default()
        });
        let warp = warp();
        let cancel = CancellationToken::new();
        let (first, second) = tokio::join!(
            downloader.refresh(http.clone(), &warp, &cancel),
            downloader.refresh(http.clone(), &warp, &cancel)
        );
        assert_eq!(first, Err(DirectoryError::Unavailable));
        assert_eq!(first, second);
        assert_eq!(http.calls.lock().unwrap().len(), 6);
        assert_eq!(warp.http.calls.lock().unwrap().len(), 6);
        assert_eq!(warp.http.closed.load(Ordering::SeqCst), 1);
        assert_eq!(
            store.list(&Default::default()).unwrap().fetched_at_unix_ms,
            Some(42)
        );
    }

    #[tokio::test(start_paused = true)]
    async fn cancelling_warp_download_closes_temporary_session_and_keeps_cache() {
        let directory = tempfile::tempdir().unwrap();
        let store = CatalogueStore::new(directory.path());
        let downloader = DirectoryDownloader::new(store.clone());
        let warp = Warp {
            http: Arc::new(MockHttp {
                replies: [(RAW_URL.into(), reply(100_000, Ok(fixture())))].into(),
                ..Default::default()
            }),
            opens: AtomicUsize::new(0),
        };
        let parent = CancellationToken::new();
        let cancel = async {
            tokio::time::sleep(Duration::from_millis(10)).await;
            downloader.cancel();
        };
        let (result, ()) = tokio::join!(
            downloader.refresh(Arc::new(MockHttp::default()), &warp, &parent),
            cancel
        );
        assert_eq!(result, Err(DirectoryError::Cancelled));
        assert_eq!(warp.http.closed.load(Ordering::SeqCst), 1);
        assert_eq!(warp.http.active.load(Ordering::SeqCst), 0);
        assert!(store.load().unwrap().is_none());
    }

    #[tokio::test(start_paused = true)]
    async fn raw_timeout_skips_raw_in_warp_and_lazy_configuration_but_resets_next_refresh() {
        let directory = tempfile::tempdir().unwrap();
        let store = CatalogueStore::new(directory.path());
        let downloader = DirectoryDownloader::new(store.clone());
        let http = Arc::new(MockHttp {
            replies: [(RAW_URL.into(), reply(1, Err(DirectoryError::Timeout)))].into(),
            ..Default::default()
        });
        let source = Warp {
            http: Arc::new(MockHttp {
                replies: with_assets(
                    [(
                        format!("https://{}{CDN_PATH}", CDN_HOSTS[0]),
                        reply(1, Ok(fixture())),
                    )]
                    .into(),
                ),
                ..Default::default()
            }),
            opens: AtomicUsize::new(0),
        };
        downloader
            .refresh(http.clone(), &source, &CancellationToken::new())
            .await
            .unwrap();
        assert!(
            source
                .http
                .calls
                .lock()
                .unwrap()
                .iter()
                .all(|url| !url.contains("raw.githubusercontent.com"))
        );
        assert_eq!(source.http.closed.load(Ordering::SeqCst), 1);
        let server = store.list(&Default::default()).unwrap().servers.remove(0);
        let request =
            super::super::pool_tests::node_request(&server, super::super::NodeAction::Prepare);
        let f = Fixture::new();
        let replies = f
            .configs
            .iter()
            .map(|(path, bytes)| {
                (
                    format!(
                        "https://{}/gh/GeorgeXie2333/vpngate-list-mirror@{COMMIT}/{path}",
                        CDN_HOSTS[0]
                    ),
                    reply(1, Ok(bytes.clone())),
                )
            })
            .collect();
        let configs = Arc::new(MockHttp {
            replies,
            ..Default::default()
        });
        downloader.begin_node(&request);
        downloader
            .node_operation(
                &request,
                configs.clone(),
                &warp(),
                &CancellationToken::new(),
            )
            .await
            .unwrap();
        assert!(
            configs
                .calls
                .lock()
                .unwrap()
                .iter()
                .all(|url| !url.contains("raw.githubusercontent.com"))
        );
        assert!(store.load_selection(&request.selection()).is_ok());
        downloader
            .refresh(http.clone(), &source, &CancellationToken::new())
            .await
            .unwrap();
        assert_eq!(
            http.calls
                .lock()
                .unwrap()
                .iter()
                .filter(|url| url.as_str() == RAW_URL)
                .count(),
            2
        );
    }

    #[tokio::test(start_paused = true)]
    async fn warp_retries_only_missing_files_at_the_already_chosen_commit() {
        let directory = tempfile::tempdir().unwrap();
        let downloader = DirectoryDownloader::new(CatalogueStore::new(directory.path()));
        let f = Fixture::new();
        let servers = format!(
            "https://raw.githubusercontent.com/GeorgeXie2333/vpngate-list-mirror/{COMMIT}/pool/servers.json"
        );
        let countries = format!(
            "https://raw.githubusercontent.com/GeorgeXie2333/vpngate-list-mirror/{COMMIT}/pool/countries.json"
        );
        let http = Arc::new(MockHttp {
            replies: [
                (RAW_URL.into(), reply(1, Ok(f.index))),
                (servers, reply(1, Ok(f.servers))),
            ]
            .into(),
            ..Default::default()
        });
        let source = Warp {
            http: Arc::new(MockHttp {
                replies: [(countries.clone(), reply(1, Ok(f.countries)))].into(),
                ..Default::default()
            }),
            opens: AtomicUsize::new(0),
        };
        downloader
            .refresh(http, &source, &CancellationToken::new())
            .await
            .unwrap();
        assert_eq!(*source.http.calls.lock().unwrap(), vec![countries]);
    }

    #[tokio::test(start_paused = true)]
    async fn favorite_cycles_failures_and_cancellation_preserve_the_prepared_draft() {
        let directory = tempfile::tempdir().unwrap();
        let store = CatalogueStore::new(directory.path());
        store
            .save(
                &Catalogue::parse(&crate::vpngate::tests::fixture()).unwrap(),
                42,
                RAW_URL,
            )
            .unwrap();
        let server = store.list(&Default::default()).unwrap().servers.remove(0);
        let downloader = DirectoryDownloader::new(store.clone());
        let parent = CancellationToken::new();
        let favorite = node_request(&server, NodeAction::Favorite);
        run_local_node(&downloader, &favorite, &parent)
            .await
            .unwrap();
        let prepare = node_request(&server, NodeAction::Prepare);
        run_local_node(&downloader, &prepare, &parent)
            .await
            .unwrap();
        let selection = prepare.selection();
        let before = store
            .load_selection(&selection)
            .unwrap()
            .1
            .content()
            .to_owned();
        // The pool may no longer contain this configuration. From this point
        // only local references can keep the user's exact draft usable.
        std::fs::remove_file(directory.path().join("vpngate/directory.json")).unwrap();
        let mut remove = node_request(&server, NodeAction::RemoveFavorite);
        remove.expected_favorite_hash = server.config_sha256.clone();
        store.remove_favorite(&remove, &[]).unwrap();

        let second_favorite = node_request(&server, NodeAction::Favorite);
        run_local_node(&downloader, &second_favorite, &parent)
            .await
            .unwrap();
        // Cancelling a completed favorite must not release an earlier Prepare.
        downloader.cancel_node(&second_favorite.operation_id);
        let duplicate = node_request(&server, NodeAction::Favorite);
        assert_eq!(
            run_local_node(&downloader, &duplicate, &parent).await,
            Err(DirectoryError::FavoriteChanged)
        );
        store.remove_favorite(&remove, &[]).unwrap();
        let cancelled = CancellationToken::new();
        cancelled.cancel();
        let third_favorite = node_request(&server, NodeAction::Favorite);
        assert_eq!(
            run_local_node(&downloader, &third_favorite, &cancelled).await,
            Err(DirectoryError::Cancelled)
        );
        assert_eq!(
            store.load_selection(&selection).unwrap().1.content(),
            before
        );
        assert_eq!(store.list(&Default::default()).unwrap().favorite_count, 0);
        assert_eq!(
            std::fs::read_dir(directory.path().join("vpngate/preparing"))
                .unwrap()
                .count(),
            0
        );
        // Save is still completely local; disposing the draft after Save does
        // not remove the durable selected snapshot.
        store.pin(&selection).unwrap();
        store.release_prepared(&selection);
        assert_eq!(
            store.load_selection(&selection).unwrap().1.content(),
            before
        );
        store.retain_selections(&[]).unwrap();
        assert!(store.load_selection(&selection).is_err());
    }

    async fn run_local_node(
        downloader: &DirectoryDownloader,
        request: &NodeRequest,
        parent: &CancellationToken,
    ) -> Result<(), DirectoryError> {
        let http = Arc::new(MockHttp::default());
        let warp = warp();
        downloader.begin_node(request);
        let result = downloader
            .node_operation(request, http.clone(), &warp, parent)
            .await;
        assert!(http.calls.lock().unwrap().is_empty());
        assert_eq!(warp.opens.load(Ordering::SeqCst), 0);
        result
    }

    #[tokio::test(start_paused = true)]
    async fn cancelling_a_favorite_download_closes_warp_and_never_saves_membership() {
        let directory = tempfile::tempdir().unwrap();
        let store = CatalogueStore::new(directory.path());
        let fixture = Fixture::new();
        store
            .save_pool(&fixture.pool(), 42, RAW_URL, false)
            .unwrap();
        let server = store.list(&Default::default()).unwrap().servers.remove(0);
        let request =
            super::super::pool_tests::node_request(&server, super::super::NodeAction::Favorite);
        let replies = fixture.configs.into_iter().map(|(path, bytes)| (format!("https://raw.githubusercontent.com/GeorgeXie2333/vpngate-list-mirror/{COMMIT}/{path}"), reply(100_000, Ok(bytes)))).collect();
        let warp = Warp {
            http: Arc::new(MockHttp {
                replies,
                ..Default::default()
            }),
            opens: AtomicUsize::new(0),
        };
        let downloader = DirectoryDownloader::new(store.clone());
        downloader.begin_node(&request);
        let parent = CancellationToken::new();
        let cancellation = async {
            tokio::time::sleep(Duration::from_millis(10)).await;
            parent.cancel();
        };
        let (result, ()) = tokio::join!(
            downloader.node_operation(&request, Arc::new(MockHttp::default()), &warp, &parent),
            cancellation
        );
        assert_eq!(result, Err(DirectoryError::Cancelled));
        assert_eq!(downloader.node_progress().stage, "cancelled");
        assert_eq!(warp.http.closed.load(Ordering::SeqCst), 1);
        assert_eq!(warp.http.active.load(Ordering::SeqCst), 0);
        assert_eq!(store.list(&Default::default()).unwrap().favorite_count, 0);
        assert!(store.load_selection(&request.selection()).is_err());
    }
}
