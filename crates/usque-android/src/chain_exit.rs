//! Android Keystore codec bound once in each native-owning process.
use super::*;
use std::path::Path;
use std::sync::{Mutex, OnceLock};
use usque_core::chain_exit::{ImportError, store::ProfileCipher};
use uuid::Uuid;

static CIPHER: OnceLock<AndroidCipher> = OnceLock::new();
static PROTON_SELECTION: OnceLock<Mutex<usque_core::proton_vpn::ConnectionSelection>> =
    OnceLock::new();

fn proton_selection() -> &'static Mutex<usque_core::proton_vpn::ConnectionSelection> {
    PROTON_SELECTION.get_or_init(Default::default)
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_io_github_georgexie2333_usque_NativeEngine_nativeResetProtonSelection<
    'local,
>(
    mut environment: EnvUnowned<'local>,
    _class: JClass<'local>,
) {
    with_jni_env(&mut environment, |_| {
        *proton_selection()
            .lock()
            .unwrap_or_else(|error| error.into_inner()) = Default::default();
    });
}

#[cfg(feature = "wireguard")]
pub(crate) fn profile_cipher() -> Result<Arc<dyn ProfileCipher>, String> {
    struct Shared(&'static AndroidCipher);
    impl ProfileCipher for Shared {
        fn seal(&self, id: Uuid, value: &[u8]) -> Result<Vec<u8>, ImportError> {
            self.0.seal(id, value)
        }
        fn open(&self, id: Uuid, value: &[u8]) -> Result<Zeroizing<Vec<u8>>, ImportError> {
            self.0.open(id, value)
        }
    }
    Ok(Arc::new(Shared(
        CIPHER.get().ok_or("CHAIN_CRYPTO_UNAVAILABLE")?,
    )))
}

/// The newest saved WARP WireGuard enrollment, usable as a plain base tunnel.
#[cfg(feature = "wireguard")]
pub(crate) fn base_wireguard_profile(
    parent: &Path,
) -> Option<usque_core::chain_exit::WireGuardProfile> {
    let cipher = profile_cipher().ok()?;
    let store = usque_core::chain_exit::store::ChainProfileStore::new(parent, &*cipher);
    match store.load_warp_wireguard().ok()?.1 {
        usque_core::chain_exit::ValidatedProfile::WireGuard(profile) => Some(profile),
        _ => None,
    }
}
struct AndroidCipher {
    vm: JavaVM,
    object: Global<JObject<'static>>,
}
impl AndroidCipher {
    fn crypt(&self, id: Uuid, value: &[u8], seal: bool) -> Result<Zeroizing<Vec<u8>>, ImportError> {
        self.vm
            .attach_current_thread(|env| -> jni::errors::Result<_> {
                let id = env.new_string(id.to_string())?;
                let bytes = env.byte_array_from_slice(value)?;
                let method = if seal {
                    jni_str!("seal")
                } else {
                    jni_str!("open")
                };
                let result = env.call_method(
                    &self.object,
                    method,
                    jni_sig!("(Ljava/lang/String;[B)[B"),
                    &[JValue::Object(id.as_ref()), JValue::Object(bytes.as_ref())],
                );
                // Clear a provider/authentication exception before making any
                // further JNI call. CheckJNI rejects array writes while an
                // exception is pending, including our secret-buffer cleanup.
                if env.exception_check() {
                    env.exception_clear();
                }
                let zeros = vec![0i8; value.len()];
                bytes.set_region(env, 0, &zeros)?;
                let result = match result {
                    Ok(value) => value.l()?,
                    Err(error) => return Err(error),
                };
                let array = env.cast_local::<JByteArray>(result)?;
                let output = Zeroizing::new(env.convert_byte_array(&array)?);
                array.set_region(env, 0, &vec![0i8; output.len()])?;
                Ok(output)
            })
            .map_err(|_| ImportError::new(0, "storage", "secure_storage_failed"))
    }
}
impl ProfileCipher for AndroidCipher {
    fn seal(&self, id: Uuid, value: &[u8]) -> Result<Vec<u8>, ImportError> {
        self.crypt(id, value, true).map(|v| v.to_vec())
    }
    fn open(&self, id: Uuid, value: &[u8]) -> Result<Zeroizing<Vec<u8>>, ImportError> {
        self.crypt(id, value, false)
    }
}
#[unsafe(no_mangle)]
pub extern "system" fn Java_io_github_georgexie2333_usque_NativeEngine_nativeInitializeChainCrypto<
    'local,
>(
    mut environment: EnvUnowned<'local>,
    _class: JClass<'local>,
    codec: JObject<'local>,
) -> jboolean {
    with_jni_env(&mut environment, |env| {
        if CIPHER.get().is_some() {
            return JNI_TRUE;
        }
        let Ok(vm) = env.get_java_vm() else {
            return JNI_FALSE;
        };
        let Ok(object) = env.new_global_ref(codec) else {
            return JNI_FALSE;
        };
        if CIPHER.set(AndroidCipher { vm, object }).is_ok() {
            JNI_TRUE
        } else {
            JNI_FALSE
        }
    })
}
/// Validate a durable selection without requiring a live Psiphon tunnel.
/// Imported exits retain the existing secure-storage preparation checks.
/// Runtime callers must still use `prepare`, which requires the injected port.
pub(crate) fn validate_saved_selection(parent: &Path, profile: &Profile) -> Result<(), String> {
    if !profile.chain_enabled() {
        return Ok(());
    }
    if let Some(chain) = profile.custom_chain()
        && chain.source == usque_core::chain_exit::ChainSource::PsiphonVpn
    {
        chain.validate().map_err(|_| "Invalid Psiphon selection")?;
        psiphon_region(chain)?;
        return Ok(());
    }
    prepare(parent, profile).map(|_| ())
}

fn psiphon_region(chain: &usque_core::chain_exit::ChainExitSettings) -> Result<String, String> {
    let region = chain
        .psiphon_region_id
        .as_deref()
        .unwrap_or_default()
        .trim()
        .to_ascii_uppercase();
    if !(region.is_empty() || region.len() == 2 && region.bytes().all(|b| b.is_ascii_alphabetic()))
    {
        return Err("Psiphon region is invalid".into());
    }
    Ok(region)
}

pub(crate) fn prepare(
    parent: &Path,
    profile: &Profile,
) -> Result<
    Option<(
        usque_core::vpngate::ServerSummary,
        usque_core::vpngate::PreparedProfile,
    )>,
    String,
> {
    if !profile.chain_enabled() {
        return Ok(None);
    }
    if let Some(chain) = profile.custom_chain()
        && chain.source == usque_core::chain_exit::ChainSource::PsiphonVpn
    {
        // M6-R9 Psiphon (third branch): no imported profile exists — the
        // exit is the live Psiphon tunnel the Android service started, and
        // the data plane reaches it as an upstream SOCKS5 proxy on
        // loopback. The service injects the live port into the connect-time
        // profile JSON; a missing port fails closed instead of dialling a
        // guessed one.
        return prepare_psiphon(chain).map(Some);
    }
    if profile.custom_chain().is_none() {
        return profile
            .vpn_gate
            .selection
            .as_ref()
            .ok_or_else(|| "Missing chain selection".to_owned())
            .and_then(|s| {
                usque_core::vpngate::CatalogueStore::new(parent)
                    .load_selection(s)
                    .map(|(server, mut prepared)| {
                        #[cfg(target_os = "android")]
                        let automatic = profile.vpn_gate.automatic;
                        #[cfg(not(target_os = "android"))]
                        let automatic = false;
                        if server.ip.is_ipv4() && prepared.remote.is_ipv4() {
                            prepared.android_gate = Some((parent.to_owned(), automatic));
                        }
                        Some((server, prepared))
                    })
                    .map_err(|_| "Invalid chain selection".to_owned())
            });
    }
    let cipher = CIPHER.get().ok_or("Chain secure storage is unavailable")?;
    let result = usque_core::chain_exit::prepare_selection(parent, profile, cipher)
        .map_err(|e| e.to_string())?;
    #[cfg(feature = "wireguard")]
    let result = {
        let mut result = result;
        if let Some((_, prepared)) = result.as_mut() {
            prepared.proton_selection = proton_selection()
                .lock()
                .unwrap_or_else(|error| error.into_inner())
                .clone();
            usque_transport::proton_vpn::attach(parent, profile_cipher()?, prepared)
                .map_err(|_| "Proton encrypted session unavailable")?;
        }
        result
    };
    if !cfg!(feature = "wireguard")
        && result.as_ref().is_some_and(|(_, p)| {
            p.summary
                .as_ref()
                .is_some_and(|s| s.protocol == usque_core::chain_exit::ChainProtocol::Wireguard)
        })
    {
        return Err("WireGuard is unavailable".into());
    }
    Ok(result)
}
/// M6-R9 Psiphon: build the synthetic exit the data plane installs.
///
/// The exit is the live Psiphon tunnel the Android service started (see
/// `PsiphonTunnelManager`): the data plane reaches it as an upstream
/// SOCKS5 proxy on loopback, through the existing `install_gate` Proxy
/// branch — no second data plane. The service injects the live port into
/// the connect-time profile JSON; a missing port fails closed instead of
/// dialling a guessed one. The region is normalised here ("" = automatic)
/// and carried on the prepared profile so `install_gate` can match a
/// HotVpnGate re-prepare against the saved selection, mirroring
/// `proton_server_id`.
fn prepare_psiphon(
    chain: &usque_core::chain_exit::ChainExitSettings,
) -> Result<
    (
        usque_core::vpngate::ServerSummary,
        usque_core::vpngate::PreparedProfile,
    ),
    String,
> {
    let port = chain
        .psiphon_socks_port
        .ok_or_else(|| "Psiphon SOCKS port is missing".to_owned())?;
    if port == 0 {
        return Err("Psiphon SOCKS port is invalid".into());
    }
    let region = psiphon_region(chain)?;
    let endpoint = usque_core::chain_exit::Endpoint {
        host: "127.0.0.1".into(),
        port,
    };
    let proxy = usque_core::chain_exit::ProxyProfile {
        protocol: usque_core::chain_exit::ChainProtocol::Socks5,
        endpoint: endpoint.clone(),
        auth_mode: usque_core::chain_exit::ProxyAuthMode::None,
        dns_servers: Vec::new(),
        dns_transport: usque_core::chain_exit::ProxyDnsTransport::Auto,
    };
    let summary = usque_core::chain_exit::ChainProfileSummary {
        id: Uuid::nil(),
        revision: Uuid::nil(),
        edit_revision: Uuid::nil(),
        name: "Psiphon".into(),
        protocol: usque_core::chain_exit::ChainProtocol::Socks5,
        source: usque_core::chain_exit::ChainSource::PsiphonVpn,
        endpoint: endpoint.clone(),
        candidates: Vec::new(),
        remote_random: false,
        address_family: "IPv4".into(),
        addresses: Vec::new(),
        dns_servers: Vec::new(),
        dns_transport: None,
        allowed_ips: Vec::new(),
        mtu: None,
        requires_auth: false,
        requires_key_password: false,
    };
    let server = usque_core::vpngate::ServerSummary {
        id: "psiphon".into(),
        hostname: "Psiphon".into(),
        ip: std::net::IpAddr::V4(std::net::Ipv4Addr::LOCALHOST),
        country_code: (!region.is_empty()).then_some(region.clone()),
        country_name: None,
        score: None,
        ping_ms: None,
        speed_bps: None,
        num_vpn_sessions: None,
        tcp_probe_port: Some(port),
        // Stable identity for the synthetic exit (region, not a catalogue
        // hash): the speed memory and the gate status key on it.
        config_sha256: format!("psiphon:{region}"),
        unsupported_reason: None,
        pool: None,
        favorite: None,
    };
    let mut prepared = usque_core::vpngate::PreparedProfile::imported(
        summary,
        usque_core::chain_exit::ValidatedProfile::Proxy(proxy),
        usque_core::chain_exit::ImportSecrets::default(),
    );
    prepared.psiphon_region_id = Some(region);
    Ok((server, prepared))
}

pub(crate) fn command(
    path: &Path,
    request: usque_core::chain_exit::ChainProfileRequest,
    status: &usque_core::vpngate::GateStatus,
) -> Result<String, String> {
    let parent = path.parent().ok_or("Invalid configuration path")?;
    let config_store = usque_core::storage::ConfigStore::new(path);
    // Serialize retained-reference inspection with settings commits in both
    // Android processes. Lock ordering is always configuration then library.
    let _guard = config_store
        .lock_exclusive()
        .map_err(|_| "Configuration is busy")?;
    let config = config_store.load().map_err(|_| "Invalid configuration")?;
    let mut retained = usque_core::scenarios::retained_chain_profiles(&config);
    if let Some(profile) = &status.current_profile {
        retained.push(profile.id);
    }
    let cipher = CIPHER.get().ok_or("Chain secure storage is unavailable")?;
    let result = usque_core::chain_exit::profile_command(parent, cipher, request, &retained);
    serde_json::to_string(&result).map_err(|_| "Chain response failed".into())
}

pub(crate) fn scenario_dependency_revision(
    parent: &Path,
    selection: &usque_core::chain_exit::ChainExitSettings,
) -> Result<String, String> {
    let cipher = CIPHER.get().ok_or("SCENARIO_DEPENDENCY_UNAVAILABLE")?;
    selected_dependency_revision(
        &usque_core::chain_exit::store::ChainProfileStore::new(parent, cipher),
        selection,
    )
}

fn selected_dependency_revision(
    store: &usque_core::chain_exit::store::ChainProfileStore<'_>,
    selection: &usque_core::chain_exit::ChainExitSettings,
) -> Result<String, String> {
    let (profile, _, _) = store
        .load(selection)
        .map_err(|_| "SCENARIO_DEPENDENCY_UNAVAILABLE")?;
    let metadata = (profile.id, profile.revision, profile.edit_revision);
    serde_json::to_string(&metadata).map_err(|_| "SCENARIO_DEPENDENCY_UNAVAILABLE".into())
}

#[cfg(test)]
mod scenario_tests {
    use super::*;
    use usque_core::chain_exit::{ChainSource, ImportSecrets, store::ChainProfileStore};

    struct Cipher {
        unreadable: Option<Uuid>,
    }
    impl ProfileCipher for Cipher {
        fn seal(&self, _: Uuid, value: &[u8]) -> Result<Vec<u8>, ImportError> {
            Ok(value.to_vec())
        }
        fn open(&self, id: Uuid, value: &[u8]) -> Result<Zeroizing<Vec<u8>>, ImportError> {
            if Some(id) == self.unreadable {
                return Err(ImportError::new(0, "storage", "unreadable"));
            }
            Ok(Zeroizing::new(value.to_vec()))
        }
    }

    #[test]
    fn scene_dependency_ignores_unrelated_unreadable_exit_but_checks_selected_revision() {
        let directory = tempfile::tempdir().unwrap();
        let cipher = Cipher { unreadable: None };
        let store = ChainProfileStore::new(directory.path(), &cipher);
        let secrets = || ImportSecrets {
            proxy: Some(
                serde_json::from_value(serde_json::json!({
                    "host":"proxy.example", "port":1080, "auth_mode":"none",
                    "dns_servers":["1.1.1.1"], "dns_transport":"auto"
                }))
                .unwrap(),
            ),
            configuration: String::new(),
            username: String::new(),
            password: String::new(),
            private_key_password: String::new(),
        };
        let selected = store
            .import(ChainSource::HttpProxy, "Selected", secrets())
            .unwrap();
        let other = store
            .import(ChainSource::HttpProxy, "Other", secrets())
            .unwrap();
        let expected = selected_dependency_revision(&store, &selected.selection()).unwrap();
        let broken_other = Cipher {
            unreadable: Some(other.id),
        };
        let partial = ChainProfileStore::new(directory.path(), &broken_other);
        assert!(partial.list().is_err());
        assert_eq!(
            selected_dependency_revision(&partial, &selected.selection()).unwrap(),
            expected
        );
        assert!(selected_dependency_revision(&partial, &other.selection()).is_err());
        let renamed = store
            .rename(selected.id, selected.edit_revision, "Changed")
            .unwrap();
        assert_ne!(
            selected_dependency_revision(&store, &renamed.selection()).unwrap(),
            expected
        );
        let mut stale = renamed.selection();
        stale.revision = Some(Uuid::new_v4());
        assert!(selected_dependency_revision(&store, &stale).is_err());
    }

    fn psiphon_profile(region: &str, port: Option<u16>) -> Profile {
        let mut profile = Profile::default();
        profile.chain_exit = Some(usque_core::chain_exit::ChainExitSettings {
            enabled: true,
            source: ChainSource::PsiphonVpn,
            profile_id: None,
            revision: None,
            endpoint_override: None,
            proton_server_id: None,
            psiphon_region_id: Some(region.into()),
            psiphon_socks_port: port,
        });
        profile
    }

    #[test]
    fn psiphon_prepare_builds_a_loopback_socks5_exit() {
        // M6-R9: the third prepare() branch. The data plane reaches the
        // live Psiphon tunnel as an upstream SOCKS5 proxy on loopback.
        // (Fail-before: the old prepare() fell through to the custom-chain
        // store load and failed with "Invalid chain selection"-class
        // errors, because no imported profile exists for Psiphon.)
        let directory = tempfile::tempdir().unwrap();
        let (server, prepared) = prepare(directory.path(), &psiphon_profile("jp", Some(1080)))
            .expect("psiphon prepare")
            .expect("psiphon selection");
        assert_eq!(server.id, "psiphon");
        assert_eq!(server.hostname, "Psiphon");
        assert_eq!(server.country_code.as_deref(), Some("JP"));
        assert_eq!(server.tcp_probe_port, Some(1080));
        assert_eq!(prepared.psiphon_region_id.as_deref(), Some("JP"));
        let usque_core::chain_exit::ValidatedProfile::Proxy(proxy) =
            prepared.custom.as_deref().expect("proxy profile")
        else {
            panic!("psiphon exit must be a proxy profile");
        };
        assert_eq!(
            proxy.protocol,
            usque_core::chain_exit::ChainProtocol::Socks5
        );
        assert_eq!(proxy.endpoint.host, "127.0.0.1");
        assert_eq!(proxy.endpoint.port, 1080);
        assert_eq!(proxy.auth_mode, usque_core::chain_exit::ProxyAuthMode::None);
        assert_eq!(
            prepared.summary.as_ref().map(|s| s.source),
            Some(ChainSource::PsiphonVpn)
        );
        // Automatic (empty region) keeps the same shape with no country.
        let (auto_server, auto_prepared) =
            prepare(directory.path(), &psiphon_profile("", Some(1081)))
                .expect("auto prepare")
                .expect("auto selection");
        assert_eq!(auto_server.country_code, None);
        assert_eq!(auto_prepared.psiphon_region_id.as_deref(), Some(""));
    }

    #[test]
    fn psiphon_saved_selection_does_not_require_a_running_tunnel() {
        let directory = tempfile::tempdir().unwrap();
        for region in ["", "JP", " jp "] {
            let profile = psiphon_profile(region, None);
            validate_saved_selection(directory.path(), &profile).unwrap();
            assert!(prepare(directory.path(), &profile).is_err());
        }
        let mut inherited = psiphon_profile("", None);
        inherited.chain_exit.as_mut().unwrap().psiphon_region_id = None;
        validate_saved_selection(directory.path(), &inherited).unwrap();
        let invalid = psiphon_profile("JPN", None);
        assert!(validate_saved_selection(directory.path(), &invalid).is_err());
        assert!(prepare(directory.path(), &psiphon_profile("JP", Some(0))).is_err());
    }

    #[test]
    fn psiphon_prepare_fails_closed_without_a_live_socks_port() {
        // No port means the Android service did not start the tunnel (or
        // the profile predates Psiphon): never dial a guessed port.
        let directory = tempfile::tempdir().unwrap();
        let error = prepare(directory.path(), &psiphon_profile("JP", None)).unwrap_err();
        assert!(error.contains("SOCKS port"), "{error}");
    }
}
