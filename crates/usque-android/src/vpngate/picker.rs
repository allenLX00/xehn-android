//! Keep each editor IPC short; stop and join the previous picker before reuse.
use super::*;
use usque_transport::gate_pick;

struct Work {
    id: String,
    token: CancellationToken,
    thread: std::thread::JoinHandle<Result<String, String>>,
}

static WORK: Mutex<Option<Work>> = Mutex::new(None);

fn retire(slot: &mut Option<Work>) {
    if let Some(job) = slot.take() {
        job.token.cancel();
        let _ = job.thread.join();
    }
}

pub(super) fn stop() {
    if let Ok(mut slot) = WORK.lock() {
        retire(&mut slot);
    }
    gate_pick::forget_preview();
}

pub(super) fn signal() {
    if let Ok(slot) = WORK.try_lock()
        && let Some(job) = slot.as_ref()
    {
        job.token.cancel();
    }
}

pub(super) fn command(
    dir: &Path,
    request: Request,
    fetch: Option<FetchContext>,
) -> Result<String, String> {
    let id = request.pick_id;
    if id.is_empty() || id.len() > 40 || !id.bytes().all(|b| b.is_ascii_digit()) {
        return Err("VPN_GATE_REQUEST_INVALID".into());
    }
    let mut slot = WORK.lock().map_err(|_| "VPN_GATE_UNAVAILABLE")?;
    let pending = || json!({"probe_path":"warp","picking":true,"probes":[]}).to_string();
    match request.pick_action.as_str() {
        "cancel" => {
            if slot.as_ref().is_some_and(|job| job.id == id) {
                retire(&mut slot);
                gate_pick::forget_preview();
            }
            Ok(pending())
        }
        "poll" => {
            let job = slot
                .as_ref()
                .filter(|j| j.id == id)
                .ok_or("VPN_GATE_UNAVAILABLE")?;
            if !job.thread.is_finished() {
                return Ok(pending());
            }
            let job = slot.take().ok_or("VPN_GATE_UNAVAILABLE")?;
            job.thread.join().map_err(|_| "VPN_GATE_UNAVAILABLE")?
        }
        "start" => {
            let country = request.probe_country;
            if country.len() != 2 || !country.bytes().all(|b| b.is_ascii_uppercase()) {
                return Err("VPN_GATE_REQUEST_INVALID".into());
            }
            let net = fetch
                .and_then(|c| c.networks.map(|(_, warp)| warp))
                .filter(|warp| matches!(warp.health_snapshot(), RuntimeHealth::Connected { .. }))
                .ok_or("VPN_GATE_WARP_NOT_READY")?;
            retire(&mut slot);
            gate_pick::forget_preview();
            let dir = dir.to_owned();
            let token = CancellationToken::new();
            let cancel = token.clone();
            let thread = std::thread::Builder::new()
                .name("gate-pick".into())
                .spawn(move || {
                    let Some((catalogue, fetched, source)) = CatalogueStore::new(&dir)
                        .load()
                        .map_err(|_| "VPN_GATE_CACHE_INVALID")?
                    else {
                        gate_pick::request_refresh();
                        return Err("VPN_GATE_OFFICIAL_REQUIRED".into());
                    };
                    if source != OFFICIAL_URL {
                        gate_pick::request_refresh();
                        return Err("VPN_GATE_OFFICIAL_REQUIRED".into());
                    }
                    let runtime = tokio::runtime::Builder::new_current_thread()
                        .enable_all()
                        .build()
                        .map_err(|_| "VPN_GATE_UNAVAILABLE")?;
                    let picks = runtime.block_on(gate_pick::shortlist(
                        &net,
                        &dir,
                        (&catalogue, fetched),
                        &country,
                        &cancel,
                        &request.pick_hints,
                    ));
                    if cancel.is_cancelled() {
                        return Err("VPN_GATE_CANCELLED".into());
                    }
                    let rows: Vec<_> = picks
                        .iter()
                        .map(|p| {
                            json!({
                                "id":p.server.id,"server":p.server,"latency_ms":p.latency,
                                "fraud":p.fraud,"level":p.level,
                            })
                        })
                        .collect();
                    gate_pick::remember_preview(&net, fetched, picks);
                    Ok(json!({"probe_path":"warp","picking":false,"probes":rows}).to_string())
                })
                .map_err(|_| "VPN_GATE_UNAVAILABLE")?;
            *slot = Some(Work { id, token, thread });
            Ok(pending())
        }
        _ => Err("VPN_GATE_REQUEST_INVALID".into()),
    }
}
