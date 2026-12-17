//! Official VPN Gate CSV ingestion. Profiles still pass the existing restricted
//! OpenVPN allowlist and pinning path; never execute or log downloaded profiles.
use super::*;

// The official API uses one CSV record per physical line, with base64 profiles.
// Accept quoted commas and escaped quotes; reject malformed/multiline records.
fn fields(line: &str) -> Option<Vec<String>> {
    let mut result = Vec::new();
    let mut chars = line.chars().peekable();
    loop {
        let mut value = String::new();
        if chars.peek() == Some(&'"') {
            chars.next();
            loop {
                match chars.next()? {
                    '"' if chars.peek() == Some(&'"') => {
                        chars.next();
                        value.push('"');
                    }
                    '"' => break,
                    c => value.push(c),
                }
            }
        } else {
            while let Some(&c) = chars.peek() {
                if c == ',' {
                    break;
                }
                if c == '"' {
                    return None;
                }
                value.push(c);
                chars.next();
            }
        }
        result.push(value);
        match chars.next() {
            Some(',') => {}
            None => return Some(result),
            _ => return None,
        }
    }
}

impl Catalogue {
    #[cfg(test)]
    pub(super) fn from_official_csv(bytes: &[u8]) -> Result<Self, DirectoryError> {
        Self::from_official_csv_with_stats(bytes).map(|(catalogue, _)| catalogue)
    }
    pub(super) fn from_official_csv_with_stats(
        bytes: &[u8],
    ) -> Result<(Self, String), DirectoryError> {
        if bytes.len() > MAX_DIRECTORY_BYTES {
            return Err(DirectoryError::SizeLimit);
        }
        let text = std::str::from_utf8(bytes).map_err(|_| DirectoryError::InvalidDirectory)?;
        let mut lines = text.trim_start_matches('\u{feff}').lines();
        if lines.next().map(str::trim) != Some("*vpn_servers") {
            return Err(DirectoryError::InvalidDirectory);
        }
        let header = fields(
            lines
                .next()
                .ok_or(DirectoryError::InvalidDirectory)?
                .trim_start_matches('#'),
        )
        .ok_or(DirectoryError::InvalidDirectory)?;
        let column = |name: &str| {
            header
                .iter()
                .position(|x| x == name)
                .ok_or(DirectoryError::InvalidDirectory)
        };
        let (host, ip, country, name, config) = (
            column("HostName")?,
            column("IP")?,
            column("CountryShort")?,
            column("CountryLong")?,
            column("OpenVPN_ConfigData_Base64")?,
        );
        let mut servers = Vec::new();
        let mut endpoints = HashSet::new();
        let mut compatible = 0usize;
        let mut ids = HashSet::new();
        let (mut raw, mut rejected, mut incompatible) = (0, 0, 0);
        let mut ended = false;
        for line in lines {
            if line.trim() == "*" {
                ended = true;
                break;
            }
            if line.trim().is_empty() {
                continue;
            }
            raw += 1;
            if raw > MAX_SERVERS {
                return Err(DirectoryError::SizeLimit);
            }
            let row = (|| {
                let f = fields(line)?;
                if f.len() != header.len() {
                    return None;
                }
                let get = |i: usize| f.get(i).map(String::as_str);
                let metric = |key: &str| {
                    column(key)
                        .ok()
                        .and_then(get)
                        .and_then(|s| s.parse::<u64>().ok())
                        .filter(|n| *n <= MAX_SAFE_INTEGER)
                };
                let hostname = get(host)?.trim().trim_end_matches('.').to_ascii_lowercase();
                let address = get(ip)?.parse::<IpAddr>().ok()?.to_string();
                let code = get(country)?.trim().to_ascii_uppercase();
                let code = (code.len() == 2
                    && code.bytes().all(|b| b.is_ascii_uppercase())
                    && !matches!(code.as_str(), "XX" | "ZZ"))
                .then_some(code);
                let country_name = get(name)?.trim().to_owned();
                let encoded = get(config)?.trim();
                if encoded.len() > MAX_CONFIG_BYTES.div_ceil(3) * 4 {
                    return None;
                }
                let decoded = Zeroizing::new(STANDARD.decode(encoded).ok()?);
                if decoded.is_empty() || decoded.len() > MAX_CONFIG_BYTES {
                    return None;
                }
                Some(WireServer {
                    seen_ms: None,
                    id: format!(
                        "v1:{}",
                        hash(format!("vpngate-node-v1\0{hostname}\0{address}").as_bytes())
                    ),
                    hostname,
                    ip: address,
                    country_code: code,
                    country_name: (!country_name.is_empty()).then_some(country_name),
                    score: metric("Score"),
                    ping_ms: metric("Ping"),
                    speed_bps: metric("Speed"),
                    num_vpn_sessions: metric("NumVpnSessions"),
                    openvpn_config_base64: STANDARD.encode(&decoded),
                    openvpn_config_sha256: hash(&decoded),
                    openvpn_config_bytes: decoded.len(),
                })
            })();
            let Some(mut server) = row else {
                rejected += 1;
                continue;
            };
            match validate_server(&server) {
                Ok((summary, content))
                    if matches!(
                        summary.unsupported_reason,
                        None | Some(UnsupportedReason::UdpTransport)
                    ) =>
                {
                    let Some(key) = history::endpoint(&summary, &content) else {
                        rejected += 1;
                        continue;
                    };
                    if !endpoints.insert(key) {
                        rejected += 1;
                        continue;
                    }
                    if !ids.insert(server.id.clone()) {
                        server.id = history::variant_id(&server);
                    }
                    if servers.len() < history::CAP {
                        if summary.tcp_probe_port.is_some() {
                            compatible += 1;
                        } else {
                            incompatible += 1;
                        }
                        servers.push(server);
                    } else {
                        rejected += 1;
                    }
                }
                Ok(_) => incompatible += 1,
                Err(_) => rejected += 1,
            }
        }
        tracing::info!(
            raw,
            rejected,
            incompatible,
            compatible,
            ended,
            "VPN Gate official CSV parsed"
        );
        if !ended {
            return Err(DirectoryError::InvalidDirectory);
        }
        if compatible == 0 {
            return Err(DirectoryError::OfficialRejected {
                raw,
                rejected,
                incompatible,
            });
        }
        let stats = format!(
            "official CSV: raw={raw}, rejected={rejected}, incompatible={incompatible}, compatible={compatible}"
        );
        Self::validate(WireDirectory {
            schema_version: 1,
            source_csv_sha256: hash(bytes),
            server_count: servers.len(),
            servers,
        })
        .map(|c| (c, stats))
    }
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;
    pub(in crate::vpngate) fn csv() -> String {
        let doc: WireDirectory = serde_json::from_slice(&super::super::tests::fixture()).unwrap();
        let mut text = String::from(
            "*vpn_servers\r\n#HostName,IP,Score,Ping,Speed,CountryLong,CountryShort,NumVpnSessions,Message,OpenVPN_ConfigData_Base64\r\n",
        );
        for s in doc.servers {
            text.push_str(&format!(
                "{},{},7,99,10,{}, {},0,\"hello, \"\"world\"\"\",{}\r\n",
                s.hostname,
                s.ip,
                s.country_name.unwrap_or_default(),
                s.country_code.unwrap_or_default(),
                s.openvpn_config_base64
            ));
        }
        text.push_str("*\r\n");
        text
    }
    #[test]
    fn official_csv_uses_validated_tcp_profile_and_filters_country() {
        let (c, stats) = Catalogue::from_official_csv_with_stats(csv().as_bytes()).unwrap();
        assert_eq!(c.servers.len(), 3);
        assert!(stats.ends_with("incompatible=1, compatible=2"));
        let list = c.list(&ListQuery {
            country_code: Some("JP".into()),
            ..Default::default()
        });
        assert_eq!(list.total, 1);
        assert_eq!(list.servers[0].tcp_probe_port, Some(443));
        assert_eq!(c.list(&ListQuery::default()).total, 2); // UDP stays metadata-only.
        let server = &list.servers[0];
        assert!(
            c.prepare(&Selection {
                server_id: server.id.clone(),
                config_sha256: server.config_sha256.clone()
            })
            .is_ok()
        );
    }
    #[test]
    fn rejects_html_and_truncated_csv() {
        assert!(Catalogue::from_official_csv(b"<html>blocked</html>").is_err());
        assert!(
            Catalogue::from_official_csv(csv().trim_end_matches(['\r', '\n', '*']).as_bytes())
                .is_err()
        );
    }
    #[test]
    fn handles_quoted_csv() {
        assert_eq!(
            fields("a,\"b,c\",\"x\"\"y\",").unwrap(),
            vec!["a", "b,c", "x\"y", ""]
        );
        assert!(fields("a,\"unterminated").is_none());
    }
}
