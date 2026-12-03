//! TLS setup and HTTP request authority handling.

use std::{fs::File, io::BufReader, path::Path, sync::Arc};

use anyhow::Context;
use soko_s3_core::types::S3Error;
use tokio_rustls::TlsAcceptor;

/// Loads a PEM certificate chain and key and enables HTTP/2 and HTTP/1.1 ALPN.
pub fn build_tls_acceptor(cert_path: &Path, key_path: &Path) -> anyhow::Result<TlsAcceptor> {
    let mut cert_file = BufReader::new(File::open(cert_path).context("open TLS certificate")?);
    let certs = rustls_pemfile::certs(&mut cert_file)
        .collect::<Result<Vec<_>, _>>()
        .context("parse TLS certificate chain")?;
    anyhow::ensure!(!certs.is_empty(), "TLS certificate chain is empty");
    let mut key_file = BufReader::new(File::open(key_path).context("open TLS private key")?);
    let key = rustls_pemfile::private_key(&mut key_file)
        .context("parse TLS private key")?
        .context("TLS private key is missing")?;
    let mut config = rustls::ServerConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()?
    .with_no_client_auth()
    .with_single_cert(certs, key)
    .context("invalid TLS certificate or private key")?;
    config.alpn_protocols = vec![b"h2".to_vec(), b"http/1.1".to_vec()];
    Ok(TlsAcceptor::from(Arc::new(config)))
}

/// Reconciles HTTP authority and Host before S3 routing and authentication.
pub fn normalize_request_host(
    uri: &http::Uri,
    headers: &mut Vec<(String, String)>,
) -> Result<(), S3Error> {
    let invalid = || S3Error {
        status: 400,
        code: "InvalidRequest".into(),
        message: "Conflicting or duplicate host headers".into(),
        resource: None,
        request_id: None,
    };
    let mut hosts = headers
        .iter()
        .filter(|(name, _)| name.eq_ignore_ascii_case("host"));
    let host = hosts.next().map(|(_, value)| value.as_str());
    if hosts.next().is_some() {
        return Err(invalid());
    }
    if let Some(authority) = uri.authority().map(http::uri::Authority::as_str) {
        match host {
            Some(value) if !value.eq_ignore_ascii_case(authority) => return Err(invalid()),
            None => headers.push(("host".into(), authority.to_owned())),
            _ => {}
        }
    }
    Ok(())
}
