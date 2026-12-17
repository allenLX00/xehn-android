//! General-purpose internal HTTPS over BoringSSL.
//!
//! M6-R3: the internal HTTPS client used to be rustls. rustls 0.23 (ring)
//! only offers AEAD cipher suites for TLS 1.2 (AES-GCM and ChaCha20-Poly1305);
//! it cannot negotiate the CBC suites a TLS-1.2-only server may require.
//! `www.vpngate.net` is such a server: IIS 8.0 on Windows Server 2012
//! Schannel, no TLS 1.3, and its TLS 1.2 suites for an RSA certificate are
//! CBC suites. The server's default list (Microsoft Learn, "TLS Cipher
//! Suites in Windows 7", updated by KB 3042058) puts the SHA384/SHA256 CBC
//! suites first, then the SHA1 CBC suites
//! `ECDHE-RSA-AES256-SHA` / `ECDHE-RSA-AES128-SHA` (0xC014/0xC013), then
//! plain-RSA CBC and 3DES. rustls offers none of these, so the server
//! answers `handshake_failure` after ~1 s on a real phone while a browser
//! — which offers the CBC suites — connects fine through the same WARP
//! tunnel. BoringSSL, the TLS stack this crate's MASQUE and WARP-registration
//! paths already use, offers the SHA1 CBC suites in its default list, so it
//! negotiates 0xC014 with the legacy server. Two BoringSSL boundaries are
//! pinned by tests below: it does not implement `ECDHE-RSA-AES256-SHA384`
//! (0xC028) at all, and it marks `ECDHE-RSA-AES128-SHA256` (0xC027)
//! deprecated, so the default list excludes it — the overlap with this
//! server is via the SHA1 CBC suites, not the SHA256/SHA384 ones.
//! Certificate verification is unchanged: the same WebPKI verifier over the
//! same Mozilla roots as the rustls client used; only the TLS record layer
//! changed. No verification is weakened, no cipher is added that BoringSSL
//! does not offer by default (RC4 stays off), and the TLS floor stays at 1.2.
use crate::internal_network::InternalHttpError;
use boring::ssl::{
    Ssl, SslAlert, SslContext, SslContextBuilder, SslMethod, SslOptions, SslVerifyError,
    SslVerifyMode, SslVersion,
};
use rustls::client::danger::ServerCertVerifier;
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{RootCertStore, client::WebPkiServerVerifier};
use std::sync::{Arc, Mutex};
use tokio::io::{AsyncRead, AsyncWrite};

/// Cap for the TLS detail string kept in diagnostics: OpenSSL error text is
/// short, but never let a library string grow the stored failure without
/// bound. The detail is TLS-library text only (alert / verification reason);
/// it never contains a URL, body, token or address.
const MAX_TLS_DETAIL_CHARS: usize = 256;

fn detail(value: String) -> String {
    let value = value.trim().to_string();
    let value = if value.is_empty() {
        "unknown tls error".to_string()
    } else {
        value
    };
    if value.chars().count() > MAX_TLS_DETAIL_CHARS {
        value.chars().take(MAX_TLS_DETAIL_CHARS).collect()
    } else {
        value
    }
}

/// Build the BoringSSL client context for one internal HTTPS host, verified
/// with the given roots. `verify_error` receives the WebPKI verification
/// reason when the peer chain is rejected, so a failed handshake can report
/// the certificate cause instead of only the alert the peer sent back.
pub(crate) fn general_tls_context(
    roots: RootCertStore,
    host: &str,
    verify_error: &Arc<Mutex<Option<String>>>,
) -> Result<SslContext, InternalHttpError> {
    let verifier = WebPkiServerVerifier::builder_with_provider(
        Arc::new(roots),
        Arc::new(rustls::crypto::ring::default_provider()),
    )
    .build()
    .map_err(|error| InternalHttpError::Tls(detail(error.to_string())))?;
    let mut builder = SslContextBuilder::new(SslMethod::tls_client())
        .map_err(|error| InternalHttpError::Tls(detail(error.to_string())))?;
    builder.set_options(SslOptions::NO_COMPRESSION | SslOptions::NO_RENEGOTIATION);
    builder
        .set_min_proto_version(Some(SslVersion::TLS1_2))
        .map_err(|error| InternalHttpError::Tls(detail(error.to_string())))?;
    // No maximum version pin and no cipher-list restriction: the default
    // list (GCM/ChaCha plus the SHA1 CBC suites a TLS-1.2-only server may
    // require) is what lets this client talk to both modern and legacy
    // servers. The old rustls client offered AEAD only and could never
    // complete a handshake with a CBC-only TLS 1.2 server.
    builder
        .set_alpn_protos(b"\x08http/1.1")
        .map_err(|error| InternalHttpError::Tls(detail(error.to_string())))?;
    builder.enable_ocsp_stapling();
    let host = host.to_owned();
    let slot = Arc::clone(verify_error);
    builder.set_custom_verify_callback(SslVerifyMode::PEER, move |ssl| {
        let verify = || -> Option<()> {
            let chain = ssl.peer_cert_chain()?;
            let certificates = chain
                .iter()
                .map(|cert| cert.to_der().map(CertificateDer::from))
                .collect::<Result<Vec<_>, _>>()
                .ok()?;
            let (leaf, intermediates) = certificates.split_first()?;
            let name = ServerName::try_from(host.as_str()).ok()?;
            if let Err(error) = verifier.verify_server_cert(
                leaf,
                intermediates,
                &name,
                ssl.ocsp_status().unwrap_or_default(),
                UnixTime::now(),
            ) {
                if let Ok(mut slot) = slot.lock() {
                    *slot = Some(error.to_string());
                }
                return None;
            }
            Some(())
        };
        verify().ok_or(SslVerifyError::Invalid(SslAlert::BAD_CERTIFICATE))
    });
    Ok(builder.build())
}

/// Run a General-purpose internal HTTPS handshake over `stream` to `host`,
/// verified against the given roots. The returned detail distinguishes a
/// certificate failure from an alert or an I/O failure.
pub(crate) async fn connect_general_tls_with_roots<S>(
    stream: S,
    host: &str,
    roots: RootCertStore,
) -> Result<tokio_boring::SslStream<S>, InternalHttpError>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let verify_error = Arc::new(Mutex::new(None::<String>));
    let context = general_tls_context(roots, host, &verify_error)?;
    let mut ssl =
        Ssl::new(&context).map_err(|error| InternalHttpError::Tls(detail(error.to_string())))?;
    ssl.set_hostname(host)
        .map_err(|error| InternalHttpError::Tls(detail(error.to_string())))?;
    match tokio_boring::SslStreamBuilder::new(ssl, stream)
        .connect()
        .await
    {
        Ok(stream) => Ok(stream),
        Err(error) => {
            let detail = verify_error
                .lock()
                .ok()
                .and_then(|slot| slot.clone())
                .unwrap_or_else(|| detail(error.to_string()));
            tracing::warn!(tls_detail = %detail, "internal HTTPS TLS handshake failed");
            Err(InternalHttpError::Tls(detail))
        }
    }
}

/// Run a General-purpose internal HTTPS handshake over `stream` to `host`,
/// verified against the Mozilla roots.
pub(crate) async fn connect_general_tls<S>(
    stream: S,
    host: &str,
) -> Result<tokio_boring::SslStream<S>, InternalHttpError>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let roots = RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    connect_general_tls_with_roots(stream, host, roots).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use boring::pkey::PKey;
    use boring::rsa::Rsa;
    use boring::ssl::{SslAcceptor, SslVersion};
    use boring::x509::extension::{BasicConstraints, SubjectAlternativeName};
    use boring::x509::{X509Builder, X509NameBuilder};
    use boring::{asn1::Asn1Time, hash::MessageDigest};
    use rustls::pki_types::CertificateDer;
    use std::net::Ipv4Addr;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    /// The cipher list a TLS-1.2-only legacy server can negotiate with this
    /// client must contain the CBC suites rustls cannot offer at all.
    #[test]
    fn general_tls_context_offers_cbc_suites_a_legacy_tls12_server_supports() {
        let roots = RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
        let slot = Arc::new(Mutex::new(None::<String>));
        let context = general_tls_context(roots, "www.vpngate.net", &slot).unwrap();
        let ssl = Ssl::new(&context).unwrap();
        let names: Vec<&str> = ssl.ciphers().iter().map(|cipher| cipher.name()).collect();
        // IIS 8.0 / Windows Server 2012 Schannel offers these SHA1 CBC
        // suites for an RSA certificate (Microsoft Learn, "TLS Cipher
        // Suites in Windows 7", KB 3042058); rustls 0.23 (ring) offers
        // neither, which is why the M6-R2 build failed the handshake on a
        // real phone. This is the overlap the fix negotiates on.
        assert!(
            names.contains(&"ECDHE-RSA-AES256-SHA"),
            "client must offer ECDHE-RSA-AES256-SHA, got {names:?}"
        );
        assert!(
            names.contains(&"ECDHE-RSA-AES128-SHA"),
            "client must offer ECDHE-RSA-AES128-SHA, got {names:?}"
        );
        assert!(
            !names.iter().any(|name| name.contains("RC4")),
            "no RC4 suite may be offered, got {names:?}"
        );
        // BoringSSL boundaries, pinned so a future upgrade that changes
        // them fails loudly instead of silently changing what the client
        // can negotiate: it does not implement ECDHE-RSA-AES256-SHA384
        // (0xC028) at all, and it marks ECDHE-RSA-AES128-SHA256 (0xC027)
        // deprecated, so the default list excludes it. The overlap with a
        // Server 2012 endpoint is via the SHA1 CBC suites above, not the
        // SHA256/SHA384 ones. DES-CBC3-SHA is present in BoringSSL's
        // default list; it is the server's lowest-priority suite and is
        // never selected while an ECDHE suite is available, so the default
        // list is left unmodified rather than risking a hand-rolled list.
        assert!(
            !names.contains(&"ECDHE-RSA-AES256-SHA384"),
            "BoringSSL does not implement ECDHE-RSA-AES256-SHA384, got {names:?}"
        );
        assert!(
            !names.contains(&"ECDHE-RSA-AES128-SHA256"),
            "BoringSSL excludes deprecated ECDHE-RSA-AES128-SHA256 from the default list, got {names:?}"
        );
    }

    /// The old rustls client offers no CBC suite for TLS 1.2 at all, so it
    /// can never complete a handshake with a CBC-only TLS 1.2 server. This
    /// pins the M6-R2 root cause: the failure was in the offered suites,
    /// not in DNS, TCP, SNI or the certificate.
    #[test]
    fn rustls_client_offers_no_cbc_suite_for_tls12() {
        let provider = rustls::crypto::ring::default_provider();
        let tls12: Vec<_> = provider
            .cipher_suites
            .iter()
            .filter(|suite| matches!(suite, rustls::SupportedCipherSuite::Tls12(_)))
            .collect();
        assert_eq!(tls12.len(), 6, "ring must offer exactly 6 TLS 1.2 suites");
        // Every TLS 1.2 suite rustls offers is AEAD; a server that only
        // offers CBC suites for TLS 1.2 has zero overlap with this client.
        for suite in &tls12 {
            assert!(
                matches!(
                    suite.suite(),
                    rustls::CipherSuite::TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256
                        | rustls::CipherSuite::TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384
                        | rustls::CipherSuite::TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256
                        | rustls::CipherSuite::TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384
                        | rustls::CipherSuite::TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256
                        | rustls::CipherSuite::TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256
                ),
                "rustls TLS 1.2 suite {:?} must be AEAD (GCM/ChaCha)",
                suite.suite()
            );
        }
    }

    fn test_ca() -> (boring::x509::X509, PKey<boring::pkey::Private>) {
        let key = PKey::from_rsa(Rsa::generate(2048).unwrap()).unwrap();
        let mut name = X509NameBuilder::new().unwrap();
        name.append_entry_by_text("CN", "test-ca").unwrap();
        let name = name.build();
        let mut builder = X509Builder::new().unwrap();
        builder.set_version(2).unwrap();
        builder
            .set_serial_number(
                &boring::asn1::Asn1Integer::from_bn(&boring::bn::BigNum::from_u32(1).unwrap())
                    .unwrap(),
            )
            .unwrap();
        builder.set_subject_name(&name).unwrap();
        builder.set_issuer_name(&name).unwrap();
        builder.set_pubkey(&key).unwrap();
        builder
            .set_not_before(&Asn1Time::days_from_now(0).unwrap())
            .unwrap();
        builder
            .set_not_after(&Asn1Time::days_from_now(1).unwrap())
            .unwrap();
        let mut constraints = BasicConstraints::new();
        constraints.critical();
        constraints.ca();
        builder
            .append_extension(constraints.build().unwrap())
            .unwrap();
        builder.sign(&key, MessageDigest::sha256()).unwrap();
        (builder.build(), key)
    }

    fn test_leaf(
        ca: &boring::x509::X509,
        ca_key: &PKey<boring::pkey::Private>,
    ) -> (boring::x509::X509, PKey<boring::pkey::Private>) {
        let key = PKey::from_rsa(Rsa::generate(2048).unwrap()).unwrap();
        let mut subject = X509NameBuilder::new().unwrap();
        subject.append_entry_by_text("CN", "localhost").unwrap();
        let subject = subject.build();
        let mut builder = X509Builder::new().unwrap();
        builder.set_version(2).unwrap();
        builder
            .set_serial_number(
                &boring::asn1::Asn1Integer::from_bn(&boring::bn::BigNum::from_u32(2).unwrap())
                    .unwrap(),
            )
            .unwrap();
        builder.set_subject_name(&subject).unwrap();
        builder.set_issuer_name(ca.subject_name()).unwrap();
        builder.set_pubkey(&key).unwrap();
        builder
            .set_not_before(&Asn1Time::days_from_now(0).unwrap())
            .unwrap();
        builder
            .set_not_after(&Asn1Time::days_from_now(1).unwrap())
            .unwrap();
        let mut san = SubjectAlternativeName::new();
        san.dns("localhost");
        let context = builder.x509v3_context(Some(ca), None);
        builder
            .append_extension(san.build(&context).unwrap())
            .unwrap();
        builder.sign(ca_key, MessageDigest::sha256()).unwrap();
        (builder.build(), key)
    }

    fn test_roots(ca: &boring::x509::X509) -> RootCertStore {
        let mut roots = RootCertStore::empty();
        roots
            .add(CertificateDer::from(ca.to_der().unwrap()))
            .unwrap();
        roots
    }

    async fn legacy_server(
        leaf: boring::x509::X509,
        leaf_key: PKey<boring::pkey::Private>,
    ) -> (TcpListener, SslAcceptor) {
        // A TLS-1.2-only server offering a single CBC suite, like the
        // IIS 8.0 endpoint that rejected the rustls client on a real phone.
        // ECDHE-RSA-AES256-SHA (0xC014) is in both BoringSSL's default
        // list and the Server 2012 Schannel default list.
        let mut acceptor = SslAcceptor::mozilla_intermediate(SslMethod::tls_server()).unwrap();
        acceptor
            .set_min_proto_version(Some(SslVersion::TLS1_2))
            .unwrap();
        acceptor
            .set_max_proto_version(Some(SslVersion::TLS1_2))
            .unwrap();
        acceptor.set_cipher_list("ECDHE-RSA-AES256-SHA").unwrap();
        // Select the protocol explicitly: with only set_alpn_protos the
        // server left selected_alpn_protocol() empty on the client in
        // this test setup, so the selection is done here.
        acceptor.set_alpn_select_callback(|_, client| {
            boring::ssl::select_next_proto(b"\x08http/1.1", client)
                .ok_or(boring::ssl::AlpnError::NOACK)
        });
        acceptor.set_certificate(&leaf).unwrap();
        acceptor.set_private_key(&leaf_key).unwrap();
        acceptor.check_private_key().unwrap();
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        (listener, acceptor.build())
    }

    /// The new client completes a TLS 1.2 handshake with a CBC-only legacy
    /// server, negotiates TLS 1.2 with ALPN http/1.1, and exchanges data;
    /// the old rustls client against the same server fails the handshake,
    /// reproducing the M6-R2 real-device failure in a test.
    #[tokio::test]
    async fn boring_tls_completes_cbc_only_tls12_handshake_rustls_cannot() {
        let (ca, ca_key) = test_ca();
        let (leaf, leaf_key) = test_leaf(&ca, &ca_key);
        let roots = test_roots(&ca);
        let (listener, acceptor) = legacy_server(leaf, leaf_key).await;
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            for _ in 0..2 {
                let Ok((socket, _)) = listener.accept().await else {
                    return;
                };
                let acceptor = &acceptor;
                match tokio_boring::accept(acceptor, socket).await {
                    Ok(mut stream) => {
                        let mut byte = [0u8; 1];
                        if stream.read_exact(&mut byte).await.is_ok() {
                            let _ = stream.write_all(&byte).await;
                        }
                    }
                    Err(_) => {
                        // The rustls control handshake is expected to fail
                        // here; keep serving the next connection.
                    }
                }
            }
        });
        // Control first: the old rustls client, with the same roots and
        // ALPN, must fail against the CBC-only server.
        let rustls_roots = test_roots(&ca);
        let rustls_config = rustls::ClientConfig::builder()
            .with_root_certificates(rustls_roots)
            .with_no_client_auth();
        let mut rustls_config = rustls_config;
        rustls_config.alpn_protocols = vec![b"http/1.1".to_vec()];
        let stream = tokio::net::TcpStream::connect(address).await.unwrap();
        let name = rustls::pki_types::ServerName::try_from("localhost").unwrap();
        let rustls_result = tokio_rustls::TlsConnector::from(Arc::new(rustls_config))
            .connect(name, stream)
            .await;
        assert!(
            rustls_result.is_err(),
            "the old rustls client must fail a CBC-only TLS 1.2 handshake"
        );
        // The new BoringSSL client must complete it.
        let stream = tokio::net::TcpStream::connect(address).await.unwrap();
        let mut stream = connect_general_tls_with_roots(stream, "localhost", roots)
            .await
            .expect("BoringSSL client must complete a CBC-only TLS 1.2 handshake");
        assert_eq!(stream.ssl().version(), "TLSv1.2");
        assert_eq!(
            stream.ssl().selected_alpn_protocol(),
            Some(b"http/1.1".as_slice())
        );
        stream.write_all(b"p").await.unwrap();
        let mut byte = [0u8; 1];
        stream.read_exact(&mut byte).await.unwrap();
        assert_eq!(byte, [b'p']);
        server.await.unwrap();
    }
}
