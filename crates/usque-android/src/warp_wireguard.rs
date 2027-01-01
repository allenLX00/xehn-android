use std::{
    path::Path,
    sync::{Arc, Mutex, OnceLock},
};
use usque_core::{
    storage::ConfigStore,
    warp_wireguard::{Request, Response},
};
use usque_transport::warp_wireguard::{Context, Manager};
type ManagerSlot = Option<(std::path::PathBuf, Arc<Manager>)>;
static MANAGER: OnceLock<Mutex<ManagerSlot>> = OnceLock::new();
pub(crate) fn signal_stop() {
    if let Some(slot) = MANAGER.get()
        && let Ok(slot) = slot.lock()
        && let Some((_, manager)) = &*slot
    {
        manager.signal_stop();
    }
}
pub(crate) fn stop() -> bool {
    let manager = MANAGER
        .get()
        .and_then(|s| s.lock().ok())
        .and_then(|s| s.as_ref().map(|(_, m)| m.clone()));
    manager.is_none_or(|m| m.stop_blocking())
}
pub(crate) fn command(
    path: &Path,
    request: Request,
    fetch: Option<crate::vpngate::FetchContext>,
) -> Result<String, String> {
    let manager = {
        let mut slot = MANAGER
            .get_or_init(|| Mutex::new(None))
            .lock()
            .map_err(|_| "WARP_GENERATION_UNAVAILABLE")?;
        if slot.is_none() {
            *slot = Some((
                path.into(),
                Arc::new(Manager::new(
                    path.into(),
                    crate::chain_exit::profile_cipher()?,
                )),
            ));
        }
        let (current, manager) = slot.as_ref().ok_or("WARP_GENERATION_UNAVAILABLE")?;
        if current != path {
            return Err("WARP_GENERATION_UNAVAILABLE".into());
        }
        manager.clone()
    };
    let context = if request.needs_network() {
        let fetch = fetch.ok_or("WARP_GENERATION_UNAVAILABLE")?;
        Some(Context {
            lifecycle_lease: None,
            profile: ConfigStore::new(path)
                .load()
                .map_err(|_| "WARP_GENERATION_UNAVAILABLE")?
                .active_profile()
                .ok_or("WARP_IDENTITY_REQUIRED")?,
            existing: fetch.networks.map(|(_, warp)| warp),
            identity: fetch.identity,
            protector: fetch.protector,
            refresher: fetch.refresher,
            allow_physical: fetch.allow_physical,
        })
    } else {
        None
    };
    let response = manager
        .command(request, context)
        .unwrap_or_else(|e| Response {
            error: Some(e.reason),
            ..Default::default()
        });
    serde_json::to_string(&response).map_err(|_| "WARP_GENERATION_UNAVAILABLE".into())
}

/// One-tap WARP WireGuard endpoint scan for the pre-connect UI. Sends real
/// WireGuard Handshake Initiations with an ephemeral keypair over direct UDP
/// sockets and returns a JSON array of `{endpoint, rtt_ms, measured_at_unix}`
/// sorted by RTT. When `geo_cache_dir` is writable the ranking is persisted to
/// the same 6-hour cache the base runtime consumes. Call while disconnected.
#[unsafe(no_mangle)]
pub extern "system" fn Java_io_github_georgexie2333_usque_NativeEngine_nativeScanWarpEndpoints<
    'local,
>(
    mut environment: jni::EnvUnowned<'local>,
    _class: jni::objects::JClass<'local>,
    geo_cache_dir: jni::objects::JString<'local>,
    include_extra_ports: jni::sys::jboolean,
    max_candidates: jni::sys::jint,
) -> jni::sys::jstring {
    crate::with_jni_env(&mut environment, |environment| {
        let Ok(dir) = geo_cache_dir.try_to_string(environment) else {
            return environment
                .new_string("[]")
                .map(jni::objects::JString::into_raw)
                .unwrap_or_default();
        };
        let include_extra = include_extra_ports != 0;
        let max = (max_candidates.clamp(1, 512)) as usize;
        let candidates = usque_core::warp_wireguard::candidate_endpoints(include_extra, max);
        let cache_dir = std::path::PathBuf::from(dir);
        let results = std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .ok()?;
            let results = runtime.block_on(
                usque_transport::warp_wireguard::scanner::scan_endpoints_direct(
                    &candidates,
                    std::time::Duration::from_millis(1500),
                    32,
                ),
            );
            if !results.is_empty() {
                let now = usque_core::speed_gate::now_unix().unwrap_or_default();
                let _ =
                    usque_transport::warp_wireguard::scanner::save_cache(&cache_dir, now, &results);
            }
            Some(results)
        })
        .join()
        .ok()
        .flatten()
        .unwrap_or_default();
        let json = serde_json::to_string(&results).unwrap_or_else(|_| "[]".into());
        environment
            .new_string(json)
            .map(jni::objects::JString::into_raw)
            .unwrap_or_default()
    })
}
