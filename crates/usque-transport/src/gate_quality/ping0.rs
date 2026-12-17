//! Parse only the shared-user count for the IPv4 established by both exit probes.
//! Neither IP type nor a nearby risk percentage is evidence of a shared-user range.
use super::{Verdict, get};
use crate::InternalNetwork;
use regex::Regex;
use std::net::IpAddr;
use std::sync::LazyLock;
use std::time::Duration;
use tokio_util::sync::CancellationToken;

const HIGH: &str = "Ping0 sharing > 10";
const UNKNOWN: &str = "Ping0 sharing unavailable";
const MISMATCH: &str = "Ping0 exit mismatch";

static WINDOW: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"(?i)\bwindow\s*\.\s*ip\s*=\s*['"]\s*([^'"]+?)\s*['"]"#).unwrap()
});
static LINK: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r#"(?i)\bhref\s*=\s*['"][^'"]*?/ping/([0-9.]+)/?['"]"#).unwrap());
static ATTRIBUTE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r#"(?i)\busecount\s*=\s*['"]([^'"]+)['"]"#).unwrap());
static BAR: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r#"(?is)<div\b[^>]*\bclass\s*=\s*['"][^'"]*\busecountbar\b[^'"]*['"][^>]*>(.*?)</div\s*>"#,
    )
    .unwrap()
});
static SPAN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"(?is)<span\b[^>]*\bclass\s*=\s*['"][^'"]*\busecountbar\b[^'"]*['"][^>]*>(.*?)</span\s*>"#).unwrap()
});
static TAG: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"<[^>]*>").unwrap());
static RANGE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"^\s*([0-9]+)(?:\s*[-–—~～至]\s*([0-9]+))?\s*人?\s*(?:[(（][^0-9+＋()（）]*[)）])?\s*$",
    )
    .unwrap()
});

fn label(raw: &str) -> Verdict<String> {
    let clean = TAG
        .replace_all(raw, " ")
        .replace("&nbsp;", " ")
        .replace("&#160;", " ")
        .replace("&ndash;", "-")
        .replace("&#45;", "-")
        .replace([',', '，'], "");
    if clean.contains(['+', '＋']) || clean.contains("以上") {
        return Err(HIGH);
    }
    let parts = RANGE.captures(&clean).ok_or(UNKNOWN)?;
    let lo = parts[1].parse::<u64>().map_err(|_| UNKNOWN)?;
    let hi = parts
        .get(2)
        .map_or(Ok(lo), |v| v.as_str().parse::<u64>())
        .map_err(|_| UNKNOWN)?;
    if lo > 10 || hi > 10 {
        return Err(HIGH);
    }
    if lo == 0 || hi < lo {
        return Err(UNKNOWN);
    }
    Ok(if lo == hi {
        lo.to_string()
    } else {
        format!("{lo}-{hi}")
    })
}

fn parse(body: &[u8], expected: IpAddr) -> Verdict<String> {
    let html = std::str::from_utf8(body).map_err(|_| UNKNOWN)?;
    let lower = html.to_ascii_lowercase();
    if [
        "cf-turnstile",
        "challenge-platform",
        "aliyuncaptchaconfig",
        "<title>just a moment...</title>",
    ]
    .iter()
    .any(|needle| lower.contains(*needle))
    {
        return Err("Ping0 challenge");
    }
    let ip_source = if WINDOW.is_match(html) {
        &WINDOW
    } else {
        &LINK
    };
    let mut matched = false;
    for capture in ip_source.captures_iter(html) {
        if !expected.is_ipv4() || capture[1].trim().parse::<IpAddr>().ok() != Some(expected) {
            return Err(MISMATCH);
        }
        matched = true;
    }
    if !matched {
        return Err("Ping0 address unavailable");
    }
    let mut found = None;
    let mut conflict = false;
    // Inspect both sources: a stale attribute must never mask a high visible range.
    for capture in ATTRIBUTE
        .captures_iter(html)
        .chain(BAR.captures_iter(html))
        .chain(SPAN.captures_iter(html))
    {
        if capture[1].trim().is_empty() {
            continue;
        }
        match label(&capture[1]) {
            Err(HIGH) => return Err(HIGH),
            Err(_) => conflict = true,
            Ok(value) => {
                if found.as_ref().is_some_and(|previous| previous != &value) {
                    conflict = true;
                }
                found = Some(value);
            }
        }
    }
    if conflict {
        return Err(UNKNOWN);
    }
    found.ok_or(UNKNOWN)
}

async fn check<F, Fut>(ip: IpAddr, mut fetch: F) -> Verdict<String>
where
    F: FnMut() -> Fut,
    Fut: std::future::Future<Output = Option<Vec<u8>>>,
{
    for attempt in 1..=2 {
        let result = match fetch().await {
            Some(body) => parse(&body, ip),
            None => Err("Ping0 request failed"),
        };
        match result {
            Ok(range) => {
                tracing::info!(attempt, shared = %range, "Ping0 exit confirmed");
                return Ok(range);
            }
            Err(reason) => {
                tracing::warn!(attempt, reason, "Ping0 exit check failed");
                if reason == HIGH || attempt == 2 {
                    return Err(reason);
                }
            }
        }
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
    Err(UNKNOWN)
}

pub(super) async fn verify(
    net: &InternalNetwork,
    ip: IpAddr,
    token: &CancellationToken,
) -> Verdict<String> {
    check(ip, || get(net, "https://ping0.cc/", 512 * 1024, token)).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::future::ready;
    const IP: IpAddr = IpAddr::V4(std::net::Ipv4Addr::new(112, 136, 1, 215));
    const CLEAN: &[u8] = br#"<script>window.ip='112.136.1.215'</script><div class="usecountbar" usecount="1-10">1-10</div>"#;
    const HIGH_PAGE: &str = r#"<script>window.ip = "112.136.1.215";</script><span>32%</span><div class="usecountbar"><span>1000 - 10000 (高危)</span></div>"#;

    #[test]
    fn requires_a_finite_matching_shared_range() {
        assert_eq!(parse(CLEAN, IP).as_deref(), Ok("1-10"));
        assert_eq!(parse(HIGH_PAGE.as_bytes(), IP), Err(HIGH));
        let split = r#"<script>window.ip = '112.136.1.215'</script><div class="usecountbar"><span>1</span> - <span>1000</span></div>"#;
        assert_eq!(parse(split.as_bytes(), IP), Err(HIGH));
        assert_eq!(
            parse(
                br#"<a href="/ping/112.136.1.215"></a><div usecount = '1 - 10'></div>"#,
                IP
            )
            .as_deref(),
            Ok("1-10")
        );
        for value in [
            "10-100",
            "1,000 - 10,000 (高危)",
            "10000+",
            "10+",
            "11",
            "1–11",
        ] {
            assert_eq!(label(value), Err(HIGH));
        }
        for value in ["", "N/A", "0", "32%", "8-1", "1 -", "unknown 1", "1-10 32%"] {
            assert_eq!(label(value), Err(UNKNOWN));
        }
        assert_eq!(label("10").as_deref(), Ok("10"));
        assert_eq!(label("1&nbsp;-&nbsp;10（极好）").as_deref(), Ok("1-10"));
        assert_eq!(parse(CLEAN, "1.1.1.1".parse().unwrap()), Err(MISMATCH));
        assert_eq!(parse(br#"window.ip='112.136.1.215';<div class="usecountbar" usecount="1-10">1000 - 10000</div>"#,IP),Err(HIGH));
        assert!(
            parse(
                br#"window.ip='112.136.1.215'; cf-turnstile usecount="1-10""#,
                IP
            )
            .is_err()
        );
        assert!(parse(br#"window.ip='112.136.1.215'; <span>3%</span>"#, IP).is_err());
        assert!(parse(br#"<div usecount="1-10"></div>"#, IP).is_err());
    }

    #[tokio::test(start_paused = true)]
    async fn high_is_immediate_and_unknown_retries_only_once() {
        let mut calls = 0;
        let result = check(IP, || {
            calls += 1;
            ready(Some(HIGH_PAGE.as_bytes().to_vec()))
        })
        .await;
        assert_eq!((calls, result), (1, Err(HIGH)));
        calls = 0;
        let result = check(IP, || {
            calls += 1;
            ready(None)
        })
        .await;
        assert_eq!((calls, result), (2, Err("Ping0 request failed")));
        let mut answers = [None, Some(CLEAN.to_vec())].into_iter();
        assert_eq!(
            check(IP, || ready(answers.next().unwrap()))
                .await
                .as_deref(),
            Ok("1-10")
        );
    }
}
