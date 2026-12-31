//! Commands and process-local status for WARP WireGuard configuration generation.
use crate::chain_exit::ImportError;
use serde::{Deserialize, Serialize};
use std::net::{Ipv4Addr, SocketAddr};
use uuid::Uuid;

/// Windows v4.6.18 WARP WireGuard endpoint prefixes.
pub const WARP_WG_IPV4_PREFIXES: [&str; 11] = [
    "162.159.192.0/24",
    "162.159.193.0/24",
    "162.159.195.0/24",
    "188.114.96.0/24",
    "188.114.97.0/24",
    "188.114.98.0/24",
    "188.114.99.0/24",
    "8.35.211.0/24",
    "8.39.125.0/24",
    "8.39.204.0/24",
    "8.39.214.0/24",
];
/// Primary WARP WireGuard ports (same order as the Windows client).
pub const WARP_WG_PRIMARY_PORTS: [u16; 4] = [2408, 500, 1701, 4500];
/// Extended WARP WireGuard ports used only when quick scanning is requested.
pub const WARP_WG_EXTRA_PORTS: [u16; 20] = [
    854, 859, 864, 878, 880, 890, 891, 894, 903, 908, 2371, 2506, 3138, 3476, 3581, 3854, 4177,
    4198, 4233, 5279,
];

/// Deterministic bounded candidate list for the WARP WireGuard scanner.
/// Host octets `.1`..`.8` are sampled first; callers can cap the result to
/// keep a quick scan within a few seconds.
pub fn candidate_endpoints(include_extra_ports: bool, max_candidates: usize) -> Vec<SocketAddr> {
    let ports: Vec<u16> = if include_extra_ports {
        WARP_WG_PRIMARY_PORTS
            .iter()
            .chain(WARP_WG_EXTRA_PORTS.iter())
            .copied()
            .collect()
    } else {
        WARP_WG_PRIMARY_PORTS.to_vec()
    };
    let mut out = Vec::new();
    'outer: for prefix in WARP_WG_IPV4_PREFIXES {
        let mut octets: [u8; 4] = [0; 4];
        for (index, part) in prefix.split('.').take(3).enumerate() {
            octets[index] = part.parse().unwrap_or(0);
        }
        for host in 1u8..=8 {
            octets[3] = host;
            let ip = Ipv4Addr::from(octets);
            for port in &ports {
                out.push(SocketAddr::from((ip, *port)));
                if out.len() >= max_candidates {
                    break 'outer;
                }
            }
        }
    }
    out
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub action: String,
    #[serde(default)]
    pub job_id: Option<Uuid>,
    #[serde(default)]
    pub name: String,
}
impl Request {
    pub fn parse(text: &str) -> Result<Self, ImportError> {
        if text.len() > 4096 {
            return Err(error("invalid_request"));
        }
        let value: Self = serde_json::from_str(text).map_err(|_| error("invalid_request"))?;
        value.validate()?;
        Ok(value)
    }
    pub fn validate(&self) -> Result<(), ImportError> {
        if !matches!(self.action.as_str(), "generate" | "cancel" | "get")
            || self.name.chars().count() > 64
            || self.name.chars().any(char::is_control)
            || (self.action == "cancel" && self.job_id.is_none())
        {
            return Err(error("invalid_request"));
        }
        Ok(())
    }
    pub fn needs_network(&self) -> bool {
        self.action == "generate"
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct Job {
    pub id: Uuid,
    pub state: String,
    pub failure: Option<String>,
    pub profile_id: Option<Uuid>,
}
impl Job {
    pub fn generation() -> Self {
        Self {
            id: Uuid::new_v4(),
            state: "running".into(),
            failure: None,
            profile_id: None,
        }
    }
}
#[derive(Default, Serialize)]
pub struct Response {
    pub job: Option<Job>,
    pub error: Option<String>,
}

pub fn error(reason: &str) -> ImportError {
    ImportError {
        line: 0,
        field: "warp_wireguard".into(),
        reason: reason.into(),
    }
}
pub fn now() -> String {
    chrono::Utc::now().to_rfc3339()
}
