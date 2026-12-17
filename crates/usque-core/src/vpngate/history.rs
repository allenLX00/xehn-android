//! Android official snapshots. Capture each row's own observation time.
use super::*;

pub(super) const CAP: usize = 1000;
const TTL_MS: u64 = 3 * 60 * 60 * 1000;

pub(super) fn variant_id(server: &WireServer) -> String {
    format!(
        "v1:{}",
        hash(
            format!(
                "vpngate-variant-v1\0{}\0{}\0{}",
                server.hostname, server.ip, server.openvpn_config_sha256
            )
            .as_bytes()
        )
    )
}

pub(super) fn endpoint(server: &ServerSummary, content: &str) -> Option<(IpAddr, bool, u16)> {
    if let Some(port) = server.tcp_probe_port {
        return Some((server.ip, true, port));
    }
    // UDP is still rejected by prepare_profile. Retain its directory row only.
    if server.unsupported_reason != Some(UnsupportedReason::UdpTransport) {
        return None;
    }
    content.lines().find_map(|line| {
        let mut parts = line.split_ascii_whitespace();
        if parts.next()? != "remote" || parts.next()?.parse::<IpAddr>().ok()? != server.ip {
            return None;
        }
        let port = parts.next()?.parse::<u16>().ok()?;
        (port != 0).then_some((server.ip, false, port))
    })
}

impl Catalogue {
    pub fn regional_tcp(&self, country: &str, now: u64, fetched: u64) -> Vec<ServerSummary> {
        let times: BTreeMap<_, _> = self
            .document
            .servers
            .iter()
            .map(|row| (row.id.as_str(), row.seen_ms.unwrap_or(fetched)))
            .collect();
        self.servers
            .iter()
            .filter(|s| {
                s.country_code.as_deref() == Some(country)
                    && s.ip.is_ipv4()
                    && s.unsupported_reason.is_none()
                    && s.tcp_probe_port.is_some_and(|p| p > 0)
                    && times
                        .get(s.id.as_str())
                        .is_some_and(|seen| now.checked_sub(*seen).is_some_and(|age| age < TTL_MS))
            })
            .cloned()
            .collect()
    }
}

impl CatalogueStore {
    pub(super) fn merge_official(&self, fresh: &Catalogue, now: u64) -> Result<(), DirectoryError> {
        let _guard = favorites::STORE_WRITE
            .lock()
            .map_err(|_| DirectoryError::CacheIo)?;
        let old = match self.load() {
            Ok(Some((old, stamp, url))) if url == OFFICIAL_URL => Some((old, stamp)),
            Err(DirectoryError::CacheIo) => return Err(DirectoryError::CacheIo),
            _ => None,
        };
        let mut document = fresh.document.clone();
        document.servers.clear();
        let mut endpoints = HashSet::new();
        let mut ids = HashSet::new();
        let mut size = 512;
        for (catalogue, stamp, new) in std::iter::once((fresh, now, true)).chain(
            old.as_ref()
                .map(|(previous, time)| (previous, *time, false)),
        ) {
            for row in &catalogue.document.servers {
                if document.servers.len() == CAP {
                    break;
                }
                let seen = if new {
                    now
                } else {
                    row.seen_ms.unwrap_or(stamp)
                };
                if now.checked_sub(seen).is_none_or(|age| age >= TTL_MS) {
                    continue;
                }
                let (summary, content) = validate_server(row)?;
                let Some(key) = endpoint(&summary, &content) else {
                    continue;
                };
                if !endpoints.insert(key) {
                    continue;
                }
                let mut row = row.clone();
                row.seen_ms = Some(seen);
                if !ids.insert(row.id.clone()) {
                    row.id = variant_id(&row);
                    if !ids.insert(row.id.clone()) {
                        continue;
                    }
                }
                let bytes = serde_json::to_vec(&row)
                    .map_err(|_| DirectoryError::InvalidDirectory)?
                    .len()
                    + 1;
                if size + bytes > MAX_DIRECTORY_BYTES {
                    if new {
                        return Err(DirectoryError::SizeLimit);
                    }
                    continue;
                }
                size += bytes;
                document.servers.push(row);
            }
        }
        document.server_count = document.servers.len();
        self.save(&Catalogue::validate(document)?, now, OFFICIAL_URL)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn snapshot(index: usize) -> Catalogue {
        let mut doc: WireDirectory =
            serde_json::from_slice(&super::super::tests::fixture()).unwrap();
        doc.servers = vec![doc.servers[index].clone()];
        doc.server_count = 1;
        Catalogue::validate(doc).unwrap()
    }
    #[test]
    fn new_first_with_independent_expiry_and_failure_preservation() {
        let dir = tempfile::tempdir().unwrap();
        let store = CatalogueStore::new(dir.path());
        store.merge_official(&snapshot(0), 100).unwrap();
        store.merge_official(&snapshot(1), 200).unwrap();
        let (c, _, _) = store.load().unwrap().unwrap();
        assert_eq!(c.document.servers[0].ip, "1.1.1.1");
        assert_eq!(c.regional_tcp("JP", 300, 200).len(), 1);
        let mut broken = snapshot(1);
        broken.document.servers[0].openvpn_config_bytes += 1;
        assert!(store.merge_official(&broken, 400).is_err());
        assert_eq!(store.load().unwrap().unwrap().1, 200);
        store.merge_official(&snapshot(1), 100 + TTL_MS).unwrap();
        assert_eq!(store.load().unwrap().unwrap().0.servers.len(), 1);
    }
    #[test]
    fn protocol_and_port_variants_survive_repeated_refresh() {
        let parent = tempfile::tempdir().unwrap();
        let store = CatalogueStore::new(parent.path());
        let mut csv = super::super::official::tests::csv();
        let row = csv.lines().nth(2).unwrap().to_owned();
        let encoded = row.rsplit_once(',').unwrap().1;
        let body = String::from_utf8(STANDARD.decode(encoded).unwrap()).unwrap();
        let tcp = row.replace(encoded, &STANDARD.encode(body.replace(" 443", " 8443")));
        let udp = row.replace(
            encoded,
            &STANDARD.encode(body.replace("proto tcp", "proto udp")),
        );
        csv = csv.replace(&row, &format!("{row}\r\n{row}\r\n{tcp}\r\n{udp}"));
        let fresh = Catalogue::from_official_csv(csv.as_bytes()).unwrap();
        store.merge_official(&fresh, 1).unwrap();
        store.merge_official(&fresh, 2).unwrap();
        let (c, _, _) = store.load().unwrap().unwrap();
        assert_eq!(c.regional_tcp("JP", 3, 2).len(), 2);
        assert_eq!(
            c.servers
                .iter()
                .filter(|s| s.country_code.as_deref() == Some("JP"))
                .count(),
            3
        );
    }
    #[test]
    fn concurrent_publication_does_not_lose_disjoint_rows() {
        let dir = tempfile::tempdir().unwrap();
        let store = CatalogueStore::new(dir.path());
        std::thread::scope(|scope| {
            for i in 0..2 {
                let store = store.clone();
                scope.spawn(move || store.merge_official(&snapshot(i), 10).unwrap());
            }
        });
        assert_eq!(store.load().unwrap().unwrap().0.servers.len(), 2);
    }
}
