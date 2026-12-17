//! Admission for one Android VPN Gate candidate, before exposing its frontend.
use crate::InternalNetwork;
use crate::internal_network::InternalRequest;
use serde_json::Value;
use std::future::Future;
use std::net::IpAddr;
use std::time::Duration;
use tokio::time::{Instant, timeout};
use tokio_util::sync::CancellationToken;
use usque_core::exit_probe::{PurityInfo, parse_ippure_response};
use usque_core::speed_gate::{OPENVPN_MIN_BPS, SpeedGateConfig, speed_probe_url};
use usque_core::{ExitInfo, GeoLocation};

pub(crate) type Verdict<T> = Result<T, &'static str>;
const LOOKUP: Duration = Duration::from_secs(5);

async fn get(
    net: &InternalNetwork,
    url: &str,
    limit: usize,
    token: &CancellationToken,
) -> Option<Vec<u8>> {
    let request = InternalRequest {
        url,
        limit,
        method: http::Method::GET,
        headers: vec![],
        body: bytes::Bytes::new(),
        ipv6: Some(false),
    };
    timeout(LOOKUP, net.request_https(request, token))
        .await
        .ok()?
        .ok()
}

fn parse_fraud(body: &[u8], ip: IpAddr) -> Option<u8> {
    let data: Value = serde_json::from_slice(body).ok()?;
    if data["success"] == false || data["ip"].as_str()?.parse::<IpAddr>().ok()? != ip {
        return None;
    }
    data["fraud_score"]
        .as_u64()
        .filter(|n| *n <= 100)
        .map(|n| n as u8)
}

pub(crate) async fn fraud(
    net: &InternalNetwork,
    ip: IpAddr,
    token: &CancellationToken,
) -> Option<u8> {
    let body = get(
        net,
        &format!("https://api.ffraud.com/public/ip/{ip}"),
        16384,
        token,
    )
    .await?;
    parse_fraud(&body, ip)
}

pub(crate) async fn level(
    net: &InternalNetwork,
    ip: IpAddr,
    token: &CancellationToken,
) -> Option<String> {
    let body = get(
        net,
        &format!("https://ipure.dev/en/ip/{ip}.json"),
        256 * 1024,
        token,
    )
    .await?;
    let data: Value = serde_json::from_slice(&body).ok()?;
    if let Some(value) = data["ip"].as_str()
        && value.parse::<IpAddr>().ok() != Some(ip)
    {
        return None;
    }
    let level = data["risk"]["level"].as_str()?.trim().to_ascii_lowercase();
    matches!(
        level.as_str(),
        "pristine" | "clean" | "neutral" | "suspicious" | "risky" | "dangerous"
    )
    .then_some(level)
}

pub(crate) fn veto(level: Option<&str>) -> bool {
    matches!(level, Some("suspicious" | "risky" | "dangerous"))
}

fn ping_upper(body: &[u8], ip: IpAddr) -> Option<u64> {
    let html = std::str::from_utf8(body).ok()?.to_ascii_lowercase();
    if [
        "cf-turnstile",
        "challenge-platform",
        "aliyuncaptchaconfig",
        "<title>just a moment...</title>",
    ]
    .iter()
    .any(|needle| html.contains(*needle))
    {
        return None;
    }
    let address = html
        .split_once("window.ip")
        .and_then(|(_, tail)| {
            let s = tail.trim_start().strip_prefix('=')?.trim_start();
            let quote = s.chars().next().filter(|q| matches!(q, '\'' | '"'))?;
            s.strip_prefix(quote)?
                .split_once(quote)
                .map(|(value, _)| value)
        })
        .or_else(|| html.split_once("/ping/")?.1.split_once('"').map(|(v, _)| v))?;
    if address.trim().parse::<IpAddr>().ok()? != ip {
        return None;
    }
    let value = if let Some((_, tail)) = html.split_once("usecount=\"") {
        tail.split_once('"')?.0.to_owned()
    } else {
        let text = html
            .split_once("usecountbar")?
            .1
            .split_once('>')?
            .1
            .split_once("</div>")?
            .0;
        text.split('<')
            .map(|s| s.split_once('>').map_or(s, |(_, v)| v))
            .collect()
    };
    let value = value.replace(',', "");
    let n: u64 = value
        .rsplit(|c: char| !c.is_ascii_digit())
        .find(|s| !s.is_empty())?
        .parse()
        .ok()?;
    Some(n.saturating_add(u64::from(value.contains('+'))))
}

async fn twice<T, F: Future<Output = Option<T>>>(f: impl Fn() -> F) -> Option<T> {
    if let Some(value) = f().await {
        return Some(value);
    }
    tokio::time::sleep(Duration::from_secs(1)).await;
    f().await
}

fn residential(info: PurityInfo) -> Verdict<PurityInfo> {
    if info.fraud_score.is_none() || info.is_residential.is_none() || info.is_broadcast.is_none() {
        return Err("IPPure missing fields");
    }
    if info.fraud_score.is_some_and(|score| score >= 10) {
        return Err("IPPure score");
    }
    if info.is_residential != Some(true) {
        return Err("IPPure residential");
    }
    if info.is_broadcast != Some(false) {
        return Err("IPPure broadcast");
    }
    Ok(info)
}

async fn quality(
    net: &InternalNetwork,
    ip: IpAddr,
    token: &CancellationToken,
) -> Verdict<PurityInfo> {
    let live = async {
        let info = twice(|| async {
            let body = get(net, "https://my.ippure.com/v1/info", 16384, token).await?;
            parse_ippure_response(ip, &body)
        })
        .await
        .ok_or("IPPure missing or mismatched")?;
        residential(info)
    };
    let ff = async {
        let score = twice(|| fraud(net, ip, token))
            .await
            .ok_or("FFraud missing")?;
        if score > 10 {
            Err("FFraud score")
        } else {
            Ok(())
        }
    };
    let report = async {
        let value = twice(|| level(net, ip, token)).await;
        if veto(value.as_deref()) {
            Err("IPure risk")
        } else {
            Ok(())
        }
    };
    let shared = async {
        // Retry only transport/timeouts. A challenge or an unrelated page is neutral.
        let body = twice(|| get(net, "https://ping0.cc/", 512 * 1024, token)).await;
        if body
            .as_deref()
            .and_then(|b| ping_upper(b, ip))
            .is_some_and(|n| n > 10)
        {
            Err("Ping0 sharing > 10")
        } else {
            Ok(())
        }
    };
    let (info, (), (), ()) = tokio::try_join!(live, ff, report, shared)?;
    Ok(info)
}

async fn small(net: &InternalNetwork, token: &CancellationToken) -> Option<GeoLocation> {
    let body = get(net, "https://api.ip.sb/geoip", 16384, token).await?;
    let mut loc: GeoLocation = serde_json::from_slice(&body).ok()?;
    if !loc.ip.is_ipv4() || loc.ip.is_unspecified() || loc.ip.is_loopback() || loc.ip.is_multicast()
    {
        return None;
    }
    loc.flag_svg = None;
    for value in [
        &loc.country,
        &loc.country_code,
        &loc.region,
        &loc.city,
        &loc.organization,
        &loc.timezone,
    ]
    .into_iter()
    .flatten()
    {
        if value.len() > 256 || value.chars().any(char::is_control) {
            return None;
        }
    }
    if loc
        .country_code
        .as_ref()
        .is_some_and(|s| s.len() != 2 || !s.bytes().all(|b| b.is_ascii_alphabetic()))
    {
        return None;
    }
    Some(loc)
}

// Every child is polled in this future. Dropping the scope synchronously drops
// all probes, including a late diagnostic. No observer can publish a stale exit.
async fn parallel<T, Q, F: Future<Output = Verdict<Q>>>(
    small: impl Future<Output = Option<(IpAddr, T)>>,
    echo: impl Future<Output = Option<IpAddr>>,
    download: impl Future<Output = Verdict<Option<u64>>>,
    quality: impl FnOnce(IpAddr) -> F,
    dns: impl Future<Output = ()>,
    token: &CancellationToken,
) -> Verdict<(T, Q, Option<u64>)> {
    let (send, receive) = tokio::sync::oneshot::channel();
    let https = async {
        let (ip, info) = small.await.ok_or("HTTPS")?;
        send.send(ip).map_err(|_| "echo cancelled")?;
        tracing::info!("VPN Gate HTTPS passed; download and DNS started");
        let essential = async { download.await.map(|bps| (info, bps)) };
        tokio::pin!(essential);
        tokio::select! {
            result = &mut essential => result,
            () = dns => essential.await,
        }
    };
    let validate = async {
        let actual = echo.await.ok_or("IPv4 echo missing")?;
        let expected = receive.await.map_err(|_| "HTTPS")?;
        if actual != expected {
            return Err("IPv4 echo mismatch");
        }
        tracing::info!("VPN Gate IPv4 confirmed; quality started");
        quality(actual).await
    };
    tokio::select! {
        biased;
        _ = token.cancelled() => Err("cancelled"),
        result = async { tokio::try_join!(https, validate) } => {
            result.map(|((info,bps),q)| (info,q,bps))
        }
    }
}

fn accept_speed(value: Option<u64>, pinned: bool, slow: usize) -> Verdict<Option<u64>> {
    match value {
        Some(n) if !pinned && slow < 2 && n > 0 && n < OPENVPN_MIN_BPS => Err("slow"),
        None | Some(0) if !pinned => Err("download failed"),
        _ => Ok(value),
    }
}

pub(crate) async fn verify(
    net: &InternalNetwork,
    parent: &CancellationToken,
    pinned: bool,
    slow: usize,
    record: impl FnOnce(u64),
) -> Verdict<(ExitInfo, Option<u64>)> {
    let token = parent.child_token();
    let _guard = token.clone().drop_guard();
    let start = Instant::now();
    tracing::info!("VPN Gate handshake complete; starting HTTPS and IPv4 echo");
    let https = async { twice(|| small(net, &token)).await.map(|s| (s.ip, s)) };
    let echo = async {
        let body = get(net, "https://api.ipify.org/", 128, &token).await?;
        std::str::from_utf8(&body)
            .ok()?
            .trim()
            .parse::<IpAddr>()
            .ok()
            .filter(IpAddr::is_ipv4)
    };
    let download = async {
        let config = SpeedGateConfig::vpn_gate();
        let value = net
            .measure_download_bps(
                &speed_probe_url(config.probe_bytes),
                config.probe_bytes,
                config.probe_timeout,
                &token,
            )
            .await
            .ok();
        if let Some(bps) = value {
            tracing::info!(
                bps,
                elapsed_ms = start.elapsed().as_millis() as u64,
                "VPN Gate download"
            );
            record(bps);
        }
        accept_speed(value, pinned, slow)
    };
    let dns = async {
        let result = net.resolve_registration_api(&token).await;
        tracing::info!(ok = result.is_ok(), "VPN Gate DNS diagnostic");
    };
    let (loc, purity, bps) = parallel(
        https,
        echo,
        download,
        |ip| quality(net, ip, &token),
        dns,
        &token,
    )
    .await?;
    tracing::info!(
        elapsed_ms = start.elapsed().as_millis() as u64,
        "VPN Gate quality passed"
    );
    Ok((
        ExitInfo {
            ipv4: Some(loc.ip),
            ipv6: None,
            ipv4_location: Some(loc),
            ipv6_location: None,
            fraud_score: purity.fraud_score,
            is_residential: purity.is_residential,
            is_broadcast: purity.is_broadcast,
            checked_at: std::time::SystemTime::now().into(),
        },
        bps,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::future::pending;
    const IP: IpAddr = IpAddr::V4(std::net::Ipv4Addr::new(1, 1, 1, 1));

    #[test]
    fn exact_floor_pinned_and_two_slow_exits() {
        let slow = Some(91 * 1024);
        assert_eq!(accept_speed(slow, false, 0), Err("slow"));
        assert_eq!(accept_speed(slow, false, 1), Err("slow"));
        assert_eq!(accept_speed(slow, false, 2), Ok(slow));
        assert_eq!(accept_speed(Some(153600), false, 0), Ok(Some(153600)));
        assert_eq!(accept_speed(None, true, 0), Ok(None));
        assert_eq!(accept_speed(slow, true, 0), Ok(slow));
        assert!(accept_speed(None, false, 2).is_err());
    }

    #[test]
    fn live_quality_never_substitutes_a_report_for_another_address() {
        let body = br#"{"ip":"1.1.1.1","success":true,"fraud_score":10}"#;
        assert_eq!(parse_fraud(body, IP), Some(10));
        assert_eq!(parse_fraud(body, "8.8.8.8".parse().unwrap()), None);
        assert_eq!(
            ping_upper(br#"window.ip = '1.1.1.1'; usecount="1-10""#, IP),
            Some(10)
        );
        assert_eq!(
            ping_upper(br#"window.ip = '1.1.1.1'; usecount="10+""#, IP),
            Some(11)
        );
        assert_eq!(
            ping_upper(br#"window.ip = '1.1.1.1'; cf-turnstile usecount="10+""#, IP),
            None
        );
        assert_eq!(
            ping_upper(br#"window.ip = '8.8.8.8'; usecount="21""#, IP),
            None
        );
        assert!(!veto(None));
        assert!(veto(Some("suspicious")));
        let clean = PurityInfo {
            ip: IP,
            fraud_score: Some(9),
            is_residential: Some(true),
            is_broadcast: Some(false),
        };
        assert!(residential(clean.clone()).is_ok());
        assert!(
            residential(PurityInfo {
                fraud_score: Some(10),
                ..clean.clone()
            })
            .is_err()
        );
        assert!(
            residential(PurityInfo {
                is_broadcast: None,
                ..clean
            })
            .is_err()
        );
    }

    #[tokio::test(start_paused = true)]
    async fn early_slow_result_drops_pending_quality() {
        let cancel = CancellationToken::new();
        let dropped = CancellationToken::new();
        let guard = dropped.clone().drop_guard();
        let now = Instant::now();
        let result = parallel(
            async { Some((IP, ())) },
            async { Some(IP) },
            async {
                tokio::time::sleep(Duration::from_millis(100)).await;
                accept_speed(Some(91 * 1024), false, 0)
            },
            |_| async move {
                let _guard = guard;
                tokio::time::sleep(Duration::from_secs(30)).await;
                Ok(())
            },
            pending(),
            &cancel,
        )
        .await;
        assert_eq!(result, Err("slow"));
        assert!(dropped.is_cancelled());
        assert_eq!(now.elapsed(), Duration::from_millis(100));
    }

    #[tokio::test(start_paused = true)]
    async fn echo_overlaps_https_download_overlaps_quality_and_dns_is_optional() {
        let now = Instant::now();
        let delay = || tokio::time::sleep(Duration::from_secs(1));
        let result = parallel(
            async {
                delay().await;
                Some((IP, 4))
            },
            async {
                delay().await;
                Some(IP)
            },
            async {
                delay().await;
                Ok(Some(153600))
            },
            |_| async {
                delay().await;
                Ok(9)
            },
            tokio::time::sleep(Duration::from_secs(30)),
            &CancellationToken::new(),
        )
        .await;
        assert_eq!(result, Ok((4, 9, Some(153600))));
        assert_eq!(now.elapsed(), Duration::from_secs(2));
    }

    #[tokio::test]
    async fn mismatch_missing_veto_and_cancel_fail_closed() {
        for ip in [None, Some("8.8.8.8".parse().unwrap())] {
            let result = parallel(
                async { Some((IP, ())) },
                async { ip },
                pending(),
                |_| async { Ok(()) },
                pending(),
                &CancellationToken::new(),
            )
            .await;
            assert!(result.is_err());
        }
        let veto = parallel(
            async { Some((IP, ())) },
            async { Some(IP) },
            pending(),
            |_| async { Err::<(), _>("denied") },
            pending(),
            &CancellationToken::new(),
        )
        .await;
        assert_eq!(veto, Err("denied"));
        let token = CancellationToken::new();
        token.cancel();
        let stopped = parallel(
            pending::<Option<(IpAddr, ())>>(),
            pending(),
            pending(),
            |_| async { Ok(()) },
            pending(),
            &token,
        )
        .await;
        assert_eq!(stopped, Err("cancelled"));
    }
}
