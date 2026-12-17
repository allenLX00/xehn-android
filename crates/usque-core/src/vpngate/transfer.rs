use super::pool::{COUNTRIES_PATH, SERVERS_PATH};
use super::*;
use futures::stream::{FuturesUnordered, StreamExt};
use std::sync::Arc;
use std::time::Duration;
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Transfer {
    skip_raw: bool,
    quick: bool,
    index: Option<(PoolIndex, String)>,
    servers: Option<Vec<u8>>,
    countries: Option<Vec<u8>>,
}

impl DirectoryDownloader {
    pub fn node_progress(&self) -> NodeProgress {
        self.node_progress.borrow().clone()
    }
    pub fn cancel_node(&self, operation: &str) {
        let progress = self.node_progress();
        if progress.operation_id == operation {
            self.node_cancel
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .cancel();
            if progress.stage == "complete" {
                let mut prepared = self
                    .prepared_operation
                    .lock()
                    .unwrap_or_else(|e| e.into_inner());
                if prepared.as_ref().is_some_and(|(id, _)| id == operation)
                    && let Some((_, selection)) = prepared.take()
                {
                    self.store.release_prepared(&selection);
                }
            }
        }
    }
    pub fn cancel_node_for(&self, server: &str) {
        if self.node_progress.borrow().server_id == server {
            self.node_cancel
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .cancel();
        }
    }
    pub fn begin_node(&self, request: &NodeRequest) {
        *self.node_cancel.lock().unwrap_or_else(|e| e.into_inner()) = CancellationToken::new();
        self.node_progress.send_replace(NodeProgress {
            operation_id: request.operation_id.clone(),
            server_id: request.server_id.clone(),
            config_sha256: request.config_sha256.clone(),
            stage: "preparing".into(),
            error: None,
        });
    }
    pub async fn node_operation(
        &self,
        request: &NodeRequest,
        primary: Arc<dyn CatalogueHttp>,
        warp: &dyn WarpCatalogueSource,
        parent: &CancellationToken,
    ) -> Result<(), DirectoryError> {
        request.validate()?;
        if !matches!(
            request.action,
            NodeAction::Prepare | NodeAction::Favorite | NodeAction::UpdateFavorite
        ) {
            return Err(DirectoryError::StaleSelection);
        }
        let cancel = {
            let mut slot = self.node_cancel.lock().unwrap_or_else(|e| e.into_inner());
            let child = parent.child_token();
            if slot.is_cancelled() {
                child.cancel();
            }
            *slot = child.clone();
            child
        };
        self.progress.send_replace(DownloadProgress::default());
        let preparation = self.store.prepare_operation(&request.selection())?;
        let result = async {
            let revision = if matches!(
                request.action,
                NodeAction::Favorite | NodeAction::UpdateFavorite
            ) {
                Some(self.store.favorite_revision(request)?)
            } else {
                None
            };
            self.prepare_node(&request.selection(), &preparation, primary, warp, &cancel)
                .await?;
            if cancel.is_cancelled() {
                return Err(DirectoryError::Cancelled);
            }
            if let Some(revision) = revision {
                preparation.set_favorite(request, revision, &cancel)?;
            } else {
                preparation.retain_draft(&cancel)?;
                *self
                    .prepared_operation
                    .lock()
                    .unwrap_or_else(|e| e.into_inner()) =
                    Some((request.operation_id.clone(), request.selection()));
            }
            Ok(())
        }
        .await;
        // Release only this operation's lease, also on errors and cancellation.
        // A prepared draft and committed favorite have independent references.
        drop(preparation);
        self.node_progress.send_modify(|p| {
            if p.operation_id != request.operation_id {
                return;
            }
            p.stage = match &result {
                Ok(()) => "complete",
                Err(DirectoryError::Cancelled) => "cancelled",
                Err(_) => "failed",
            }
            .into();
            p.error = result.as_ref().err().map(ToString::to_string);
        });
        self.set_stage(match &result {
            Ok(()) => DownloadStage::Complete,
            Err(DirectoryError::Cancelled) => DownloadStage::Cancelled,
            Err(_) => DownloadStage::Failed,
        });
        result
    }
    async fn prepare_node(
        &self,
        selection: &Selection,
        preparation: &super::favorites::NodePreparation<'_>,
        primary: Arc<dyn CatalogueHttp>,
        warp: &dyn WarpCatalogueSource,
        cancel: &CancellationToken,
    ) -> Result<ServerSummary, DirectoryError> {
        if let Some(summary) = preparation.prepare_local(cancel)? {
            return Ok(summary);
        }
        let (pool, _, _, mut skip_raw) = self
            .store
            .load_pool()?
            .ok_or(DirectoryError::StaleSelection)?;
        let node = pool.selected(selection)?.clone();
        if node.summary()?.unsupported_reason.is_some() {
            return Err(DirectoryError::UnsupportedProfile);
        }
        let validate = |bytes: &[u8]| node.configuration(bytes);
        let mut result = self
            .resource(
                primary.as_ref(),
                Some((&pool.index.data_commit, node.config_path())),
                (false, &mut skip_raw, false),
                cancel,
                &validate,
            )
            .await?;
        if result.is_none() {
            let source = self.open_warp(warp, cancel).await?;
            let retry = self
                .resource(
                    source.as_ref(),
                    Some((&pool.index.data_commit, node.config_path())),
                    (true, &mut skip_raw, false),
                    cancel,
                    &validate,
                )
                .await;
            source.close().await;
            result = retry?;
        }
        let ((summary, wire), _) = result.ok_or(DirectoryError::Unavailable)?;
        preparation.stage_configuration(summary, wire, cancel)
    }
    // Android refresh is official-only: an old mirror must not masquerade as
    // a successful live fetch. Existing cached data remains untouched on error.
    // M6-R7 on the R5 base: exactly one retry, and only in live mode. A
    // transiently slow Cloudflare edge can burn the 15 s fetch cap while the
    // next attempt succeeds in seconds; before the retry the user had to tap
    // again by hand. Only Timeout retries — Unavailable / Cancelled /
    // HttpStatus and every other error return after the first attempt. The
    // retry shares the 28 s overall deadline owned by refresh_inner, so the
    // worst-case tap latency does not grow: a retry only helps when the
    // first attempt fails early and the second is fast.
    // In live mode the retry fetches on a genuinely FRESH session
    // (live_refresh): the live session's data plane can stall while the
    // control plane still reports Connected, so re-fetching on it just
    // fails again at connect — the device showed a WarpRaw timeout at
    // 15004 ms, then a second WarpRaw timeout at 5003 ms (the 5 s connect
    // cap). A fresh session gets a new data plane; the live VPN itself is
    // untouched. In headless mode there is no retry (R5 behavior):
    // M6-R6's headless retry was deliberately NOT ported — the device
    // failure was live-mode only, and the R5 base refreshes fine.
    pub(super) async fn run_android_sources(
        &self,
        primary: Arc<dyn CatalogueHttp>,
        warp: &dyn WarpCatalogueSource,
        primary_is_warp: bool,
        cancel: &CancellationToken,
    ) -> Result<(), DirectoryError> {
        if primary_is_warp {
            return self.live_refresh(primary, warp, cancel).await;
        }
        self.attempt_android_sources(warp, cancel).await
    }

    /// Live mode: fetch on the live session once; on a fetch Timeout,
    /// open a genuinely fresh session and fetch on it once. The fresh
    /// open is capped at 14 s like the headless open, and the 28 s
    /// overall deadline still bounds the whole refresh. If no fresh
    /// session can be opened, the original timeout stands — the retry
    /// never falls back to re-fetching on the stalled session. Exactly
    /// one retry per refresh.
    async fn live_refresh(
        &self,
        primary: Arc<dyn CatalogueHttp>,
        warp: &dyn WarpCatalogueSource,
        cancel: &CancellationToken,
    ) -> Result<(), DirectoryError> {
        self.set_refresh_mode(RefreshMode::Live);
        match self.try_official(primary.as_ref(), true, cancel).await {
            Ok(true) => return Ok(()),
            Ok(false) => return Err(DirectoryError::Unavailable),
            Err(DirectoryError::Timeout) if !cancel.is_cancelled() => {
                self.diagnostic(
                    "VPN Gate refresh retry after timeout (attempt 2 of 2, fresh session)".into(),
                );
            }
            Err(e) => return Err(e),
        }
        let fresh = match self.open_fresh_session(warp, cancel).await {
            Ok(fresh) => fresh,
            Err(_) => return Err(DirectoryError::Timeout),
        };
        let outcome = self.try_official(fresh.as_ref(), true, cancel).await;
        fresh.close().await;
        match outcome {
            Ok(true) => Ok(()),
            Ok(false) => Err(DirectoryError::Unavailable),
            Err(e) => Err(e),
        }
    }

    /// Open a fresh session for the live retry, under the same 14 s cap
    /// as the headless open. A failed open is recorded as a PreparingWarp
    /// failure (it explains why the retry never fetched) and the caller
    /// keeps the original fetch Timeout.
    async fn open_fresh_session(
        &self,
        warp: &dyn WarpCatalogueSource,
        cancel: &CancellationToken,
    ) -> Result<Arc<dyn CatalogueHttp>, DirectoryError> {
        self.set_stage(DownloadStage::PreparingWarp);
        let open_cancel = cancel.child_token();
        let started = std::time::Instant::now();
        let result = tokio::select! {
            biased;
            _ = cancel.cancelled() => return Err(DirectoryError::Cancelled),
            r = tokio::time::timeout(Duration::from_secs(14), warp.open_fresh(&open_cancel)) => r.map_err(|_| DirectoryError::Timeout).and_then(|r| r),
        };
        match result {
            Ok(source) => Ok(source),
            Err(e) => {
                open_cancel.cancel();
                self.failure_timed(
                    DownloadStage::PreparingWarp,
                    None,
                    &e,
                    Some(started.elapsed().as_millis() as u64),
                );
                Err(e)
            }
        }
    }

    /// One headless Android refresh attempt: one headless open plus one
    /// official fetch. Separated out so run_android_sources can retry it
    /// once on Timeout.
    async fn attempt_android_sources(
        &self,
        warp: &dyn WarpCatalogueSource,
        cancel: &CancellationToken,
    ) -> Result<(), DirectoryError> {
        // Android live directory never uses physical HTTP. A headless WARP
        // session is allowed only by the existing platform policy.
        self.set_refresh_mode(RefreshMode::Headless);
        self.set_stage(DownloadStage::PreparingWarp);
        let open_cancel = cancel.child_token();
        let started = std::time::Instant::now();
        let result = tokio::select! {
            biased;
            _ = cancel.cancelled() => return Err(DirectoryError::Cancelled),
            r = tokio::time::timeout(Duration::from_secs(14), warp.open(&open_cancel)) => r.map_err(|_| DirectoryError::Timeout).and_then(|r| r),
        };
        match result {
            Ok(source) => {
                let retry = self.try_official(source.as_ref(), true, cancel).await;
                source.close().await;
                if retry? {
                    Ok(())
                } else {
                    Err(DirectoryError::Unavailable)
                }
            }
            Err(e) => {
                open_cancel.cancel();
                self.failure_timed(
                    DownloadStage::PreparingWarp,
                    None,
                    &e,
                    Some(started.elapsed().as_millis() as u64),
                );
                if e == DirectoryError::Unavailable {
                    // No session was attempted: WARP is not connected (or
                    // the headless session is refused by policy).
                    self.set_refresh_mode(RefreshMode::FastFail);
                }
                Err(e)
            }
        }
    }
    async fn try_official(
        &self,
        http: &dyn CatalogueHttp,
        through_warp: bool,
        cancel: &CancellationToken,
    ) -> Result<bool, DirectoryError> {
        let stage = if through_warp {
            DownloadStage::WarpRaw
        } else {
            DownloadStage::PrimaryRaw
        };
        self.set_stage(stage);
        let started = std::time::Instant::now();
        let result = tokio::select! {
            biased;
            _ = cancel.cancelled() => return Err(DirectoryError::Cancelled),
            r = tokio::time::timeout(Duration::from_secs(25), fetch(self, http, OFFICIAL_URL, cancel, &Catalogue::from_official_csv_with_stats)) => r.map_err(|_| DirectoryError::Timeout).and_then(|r| r),
        };
        match result {
            Ok((catalogue, stats)) => {
                self.diagnostic(stats);
                if cancel.is_cancelled() {
                    return Err(DirectoryError::Cancelled);
                }
                let time = super::download::now_ms();
                if let Err(e) = self.store.merge_official(&catalogue, time) {
                    self.failure(stage, Some(OFFICIAL_URL.into()), &e);
                    return Ok(false);
                }
                self.progress.send_modify(|p| {
                    p.source_url = Some(OFFICIAL_URL.into());
                    p.fetched_at_unix_ms = Some(time);
                });
                Ok(true)
            }
            Err(DirectoryError::Cancelled) => Err(DirectoryError::Cancelled),
            Err(e) => {
                self.failure_timed(
                    stage,
                    Some(OFFICIAL_URL.into()),
                    &e,
                    Some(started.elapsed().as_millis() as u64),
                );
                // M6-R6: a fetch timeout must survive to the UI as a Timeout
                // (and to the retry loop) instead of collapsing into
                // Unavailable. Every other error keeps its current meaning.
                if e == DirectoryError::Timeout {
                    Err(e)
                } else {
                    Ok(false)
                }
            }
        }
    }
    pub(super) async fn run_pool(
        &self,
        primary: Arc<dyn CatalogueHttp>,
        warp: &dyn WarpCatalogueSource,
        cancel: &CancellationToken,
    ) -> Result<(), DirectoryError> {
        let mut transfer = Transfer::default();
        let mut complete = self
            .pool_round(primary.as_ref(), false, &mut transfer, cancel)
            .await?;
        if !complete {
            let source = self.open_warp(warp, cancel).await?;
            let retry = self
                .pool_round(source.as_ref(), true, &mut transfer, cancel)
                .await;
            source.close().await;
            complete = retry?;
        }
        if !complete {
            return Err(DirectoryError::Unavailable);
        }
        self.commit_pool(transfer, cancel)
    }
    fn commit_pool(
        &self,
        transfer: Transfer,
        cancel: &CancellationToken,
    ) -> Result<(), DirectoryError> {
        let (index, url) = transfer.index.ok_or(DirectoryError::Unavailable)?;
        let catalogue = PoolCatalogue::parse(
            index,
            &transfer.servers.ok_or(DirectoryError::Unavailable)?,
            &transfer.countries.ok_or(DirectoryError::Unavailable)?,
        )?;
        if cancel.is_cancelled() {
            return Err(DirectoryError::Cancelled);
        }
        let time = super::download::now_ms();
        self.store
            .save_pool(&catalogue, time, &url, transfer.skip_raw)?;
        self.diagnostic(format!("mirror catalogue: raw={}", catalogue.nodes.len()));
        self.progress.send_modify(|p| {
            p.source_url = Some(url);
            p.fetched_at_unix_ms = Some(time);
        });
        Ok(())
    }
    async fn pool_round(
        &self,
        http: &dyn CatalogueHttp,
        through_warp: bool,
        transfer: &mut Transfer,
        cancel: &CancellationToken,
    ) -> Result<bool, DirectoryError> {
        if transfer.index.is_none() {
            let previous = self.store.load_pool().ok().flatten().map(|(p, ..)| p.index);
            let validate = |bytes: &[u8]| {
                let index = PoolIndex::parse(bytes)?;
                if let Some(previous) = &previous {
                    index.not_older_than(previous)?;
                }
                Ok(index)
            };
            transfer.index = self
                .resource(
                    http,
                    None,
                    (through_warp, &mut transfer.skip_raw, transfer.quick),
                    cancel,
                    &validate,
                )
                .await?;
        }
        let Some((index, _)) = &transfer.index else {
            return Ok(false);
        };
        for (path, target) in [
            (SERVERS_PATH, &mut transfer.servers),
            (COUNTRIES_PATH, &mut transfer.countries),
        ] {
            if target.is_none() {
                let descriptor = &index.files[path];
                *target = self
                    .resource(
                        http,
                        Some((&index.data_commit, path)),
                        (through_warp, &mut transfer.skip_raw, transfer.quick),
                        cancel,
                        &|bytes| {
                            descriptor.verify(bytes, MAX_DIRECTORY_BYTES)?;
                            Ok(bytes.to_vec())
                        },
                    )
                    .await?
                    .map(|(data, _)| data);
            }
        }
        Ok(transfer.servers.is_some() && transfer.countries.is_some())
    }
    async fn open_warp(
        &self,
        warp: &dyn WarpCatalogueSource,
        cancel: &CancellationToken,
    ) -> Result<Arc<dyn CatalogueHttp>, DirectoryError> {
        self.set_stage(DownloadStage::PreparingWarp);
        let result = tokio::select! {
            biased;
            _ = cancel.cancelled() => Err(DirectoryError::Cancelled),
            result = tokio::time::timeout(Duration::from_secs(30), warp.open(cancel)) => result.map_err(|_| DirectoryError::Timeout).and_then(|r| r),
        };
        if let Err(error) = &result {
            self.failure(DownloadStage::PreparingWarp, None, error);
        }
        result
    }
    async fn resource<T: Send, F: Fn(&[u8]) -> Result<T, DirectoryError> + Sync>(
        &self,
        http: &dyn CatalogueHttp,
        pinned: Option<(&str, &str)>,
        route: (bool, &mut bool, bool),
        cancel: &CancellationToken,
        validate: &F,
    ) -> Result<Option<(T, String)>, DirectoryError> {
        let (through_warp, skip_raw, quick) = route;
        let raw = pinned.map(|(sha,path)| format!("https://raw.githubusercontent.com/GeorgeXie2333/vpngate-list-mirror/{sha}/{path}")).unwrap_or_else(|| RAW_URL.into());
        let raw_stage = if through_warp {
            DownloadStage::WarpRaw
        } else {
            DownloadStage::PrimaryRaw
        };
        if !*skip_raw {
            self.set_stage(raw_stage);
            let result = if quick {
                tokio::time::timeout(
                    Duration::from_secs(4),
                    fetch(self, http, &raw, cancel, validate),
                )
                .await
                .map_err(|_| DirectoryError::Timeout)
                .and_then(|r| r)
            } else {
                fetch(self, http, &raw, cancel, validate).await
            };
            match result {
                Ok(data) => return Ok(Some((data, raw))),
                Err(DirectoryError::Cancelled) => return Err(DirectoryError::Cancelled),
                Err(error) => {
                    if error == DirectoryError::Timeout {
                        *skip_raw = true;
                    }
                    self.failure(raw_stage, Some(raw), &error);
                }
            }
        }
        let stage = if through_warp {
            DownloadStage::WarpCdn
        } else {
            DownloadStage::PrimaryCdn
        };
        self.set_stage(stage);
        let race_cancel = cancel.child_token();
        let mut pending = FuturesUnordered::new();
        for host in CDN_HOSTS {
            let race = race_cancel.clone();
            let url = pinned
                .map(|(sha, path)| {
                    format!("https://{host}/gh/GeorgeXie2333/vpngate-list-mirror@{sha}/{path}")
                })
                .unwrap_or_else(|| format!("https://{host}{CDN_PATH}"));
            pending.push(async move {
                let result = fetch(self, http, &url, &race, validate).await;
                (url, result)
            });
        }
        while let Some((url, result)) = pending.next().await {
            match result {
                Ok(value) => {
                    race_cancel.cancel();
                    return Ok(Some((value, url)));
                }
                Err(DirectoryError::Cancelled) => return Err(DirectoryError::Cancelled),
                Err(error) => self.failure(stage, Some(url), &error),
            }
        }
        Ok(None)
    }
}
async fn fetch<T, F: Fn(&[u8]) -> Result<T, DirectoryError>>(
    downloader: &DirectoryDownloader,
    http: &dyn CatalogueHttp,
    url: &str,
    cancel: &CancellationToken,
    validate: &F,
) -> Result<T, DirectoryError> {
    let started = std::time::Instant::now();
    let result = tokio::select! {
        biased;
        _ = cancel.cancelled() => Err(DirectoryError::Cancelled),
        result = tokio::time::timeout(RESPONSE_TIMEOUT, http.get(url, cancel)) => result.map_err(|_| DirectoryError::Timeout).and_then(|r| r),
    };
    let bytes = match result {
        Ok(bytes) => bytes,
        Err(e) => {
            downloader.diagnostic(format!("{url}: {} ms, {e}", started.elapsed().as_millis()));
            return Err(e);
        }
    };
    if bytes.len() > response_limit(url) {
        return Err(DirectoryError::SizeLimit);
    }
    if cancel.is_cancelled() {
        return Err(DirectoryError::Cancelled);
    }
    let result = validate(&bytes);
    tracing::info!(
        url,
        bytes = bytes.len(),
        elapsed_ms = started.elapsed().as_millis() as u64,
        valid = result.is_ok(),
        "VPN Gate downloaded resource"
    );
    downloader.diagnostic(format!(
        "{url}: HTTP 200, {} bytes, {} ms, valid={}",
        bytes.len(),
        started.elapsed().as_millis(),
        result.is_ok()
    ));
    result
}
