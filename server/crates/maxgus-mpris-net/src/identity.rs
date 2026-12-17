use anyhow::{Context, Result};
use rcgen::{
    BasicConstraints, Certificate, CertificateParams, CertificateSigningRequestParams, DnType,
    ExtendedKeyUsagePurpose, IsCa, KeyPair, KeyUsagePurpose, SanType, PKCS_ECDSA_P256_SHA256,
};
use rustls::client::danger::HandshakeSignatureValid;
use rustls::server::danger::{ClientCertVerified, ClientCertVerifier};
use rustls::server::WebPkiClientVerifier;
use rustls::{
    CertificateError, DigitallySignedStruct, DistinguishedName, Error as RustlsError, RootCertStore,
    ServerConfig, SignatureScheme,
};
use rustls_pki_types::{CertificateDer, CertificateSigningRequestDer, PrivateKeyDer, UnixTime};
use sha2::{Digest, Sha256};
use std::fs;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use uuid::Uuid;

use crate::pairing::TrustStore;

pub fn sha256_bytes(data: &[u8]) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(data);
    let digest = hasher.finalize();
    let mut out = [0u8; 32];
    out.copy_from_slice(&digest);
    out
}

pub fn format_fingerprint_hex(fp: &[u8]) -> String {
    hex::encode(fp)
}

pub fn format_fingerprint_colon(fp: &[u8]) -> String {
    fp.iter()
        .map(|b| format!("{b:02X}"))
        .collect::<Vec<_>>()
        .join(":")
}

pub struct ServerIdentity {
    pub server_id: String,
    pub hostname: String,
    ca_cert_pem: String,
    ca_key_pem: String,
    ca_cert_der: Vec<u8>,
    server_cert_der: Vec<u8>,
    server_key_der: Vec<u8>,
    server_fingerprint: [u8; 32],
}

impl ServerIdentity {
    /// Load an existing server CA & leaf certificate from `data_dir`, or generate a fresh one.
    pub fn load_or_generate(data_dir: &Path, extra_sans: &[String]) -> Result<Self> {
        fs::create_dir_all(data_dir)
            .with_context(|| format!("failed to create data dir {}", data_dir.display()))?;

        let ca_cert_path = data_dir.join("ca.pem");
        let ca_key_path = data_dir.join("ca.key");
        let server_cert_path = data_dir.join("server.pem");
        let server_key_path = data_dir.join("server.key");
        let server_id_path = data_dir.join("server_id");

        let hostname = detect_hostname();

        let server_id = if server_id_path.exists() {
            fs::read_to_string(&server_id_path)?.trim().to_string()
        } else {
            let id = Uuid::new_v4().to_string();
            write_file_restricted(&server_id_path, id.as_bytes(), false)?;
            id
        };

        if ca_cert_path.exists()
            && ca_key_path.exists()
            && server_cert_path.exists()
            && server_key_path.exists()
        {
            return Self::load_existing(
                server_id,
                hostname,
                &ca_cert_path,
                &ca_key_path,
                &server_cert_path,
                &server_key_path,
            );
        }

        // Generate ECDSA P-256 CA (supported natively by both rustls and Apple Security.framework).
        let ca_key = KeyPair::generate_for(&PKCS_ECDSA_P256_SHA256)
            .context("failed to generate CA keypair")?;
        let mut ca_params = CertificateParams::default();
        ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        ca_params
            .distinguished_name
            .push(DnType::CommonName, format!("Maxgus MPRIS CA ({hostname})"));
        ca_params
            .distinguished_name
            .push(DnType::OrganizationName, "Maxgus MPRIS");
        ca_params.key_usages = vec![
            KeyUsagePurpose::KeyCertSign,
            KeyUsagePurpose::CrlSign,
            KeyUsagePurpose::DigitalSignature,
        ];
        let ca_cert = ca_params
            .self_signed(&ca_key)
            .context("failed to self-sign CA cert")?;

        // Generate ECDSA P-256 server leaf certificate signed by CA.
        let server_key = KeyPair::generate_for(&PKCS_ECDSA_P256_SHA256)
            .context("failed to generate server keypair")?;
        let mut server_params = CertificateParams::default();
        server_params.is_ca = IsCa::NoCa;
        server_params
            .distinguished_name
            .push(DnType::CommonName, hostname.clone());
        server_params
            .distinguished_name
            .push(DnType::OrganizationName, "Maxgus MPRIS");
        server_params.key_usages = vec![
            KeyUsagePurpose::DigitalSignature,
            KeyUsagePurpose::KeyEncipherment,
        ];
        server_params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];

        let mut sans = vec![
            "localhost".to_string(),
            "127.0.0.1".to_string(),
            "::1".to_string(),
            hostname.clone(),
        ];
        if !hostname.ends_with(".local") {
            sans.push(format!("{hostname}.local"));
        }
        sans.extend(extra_sans.iter().cloned());

        for san in sans {
            if let Ok(ip) = san.parse::<IpAddr>() {
                server_params.subject_alt_names.push(SanType::IpAddress(ip));
            } else if let Ok(ia5) = san.try_into() {
                server_params.subject_alt_names.push(SanType::DnsName(ia5));
            }
        }

        let server_cert = server_params
            .signed_by(&server_key, &ca_cert, &ca_key)
            .context("failed to sign server cert with CA")?;

        let ca_cert_pem = ca_cert.pem();
        let ca_key_pem = ca_key.serialize_pem();
        let server_cert_pem = server_cert.pem();
        let server_key_pem = server_key.serialize_pem();

        write_file_restricted(&ca_cert_path, ca_cert_pem.as_bytes(), false)?;
        write_file_restricted(&ca_key_path, ca_key_pem.as_bytes(), true)?;
        write_file_restricted(&server_cert_path, server_cert_pem.as_bytes(), false)?;
        write_file_restricted(&server_key_path, server_key_pem.as_bytes(), true)?;

        let ca_cert_der = ca_cert.der().to_vec();
        let server_cert_der = server_cert.der().to_vec();
        let server_key_der = server_key.serialize_der();
        let server_fingerprint = sha256_bytes(&server_cert_der);

        Ok(Self {
            server_id,
            hostname,
            ca_cert_pem,
            ca_key_pem,
            ca_cert_der,
            server_cert_der,
            server_key_der,
            server_fingerprint,
        })
    }

    fn load_existing(
        server_id: String,
        hostname: String,
        ca_cert_path: &PathBuf,
        ca_key_path: &PathBuf,
        server_cert_path: &PathBuf,
        server_key_path: &PathBuf,
    ) -> Result<Self> {
        let ca_cert_pem = fs::read_to_string(ca_cert_path)?;
        let ca_key_pem = fs::read_to_string(ca_key_path)?;
        let server_cert_pem = fs::read_to_string(server_cert_path)?;
        let server_key_pem = fs::read_to_string(server_key_path)?;

        let ca_cert_der = parse_first_cert_der(ca_cert_pem.as_bytes())
            .context("failed to parse ca.pem")?;
        let server_cert_der = parse_first_cert_der(server_cert_pem.as_bytes())
            .context("failed to parse server.pem")?;
        let server_key_der = parse_first_key_der(server_key_pem.as_bytes())
            .context("failed to parse server.key")?;
        let server_fingerprint = sha256_bytes(&server_cert_der);

        Ok(Self {
            server_id,
            hostname,
            ca_cert_pem,
            ca_key_pem,
            ca_cert_der,
            server_cert_der,
            server_key_der,
            server_fingerprint,
        })
    }

    pub fn fingerprint_bytes(&self) -> &[u8; 32] {
        &self.server_fingerprint
    }

    pub fn fingerprint_hex(&self) -> String {
        format_fingerprint_hex(&self.server_fingerprint)
    }

    pub fn fingerprint_colon(&self) -> String {
        format_fingerprint_colon(&self.server_fingerprint)
    }

    pub fn ca_cert_der(&self) -> &[u8] {
        &self.ca_cert_der
    }

    pub fn server_cert_der(&self) -> &[u8] {
        &self.server_cert_der
    }

    /// Reconstruct the rcgen CA pair for signing an approved client CSR.
    fn load_ca_signer(&self) -> Result<(Certificate, KeyPair)> {
        let ca_key = KeyPair::from_pem(&self.ca_key_pem).context("invalid CA private key PEM")?;
        let ca_params = CertificateParams::from_ca_cert_pem(&self.ca_cert_pem)
            .context("invalid CA cert PEM")?;
        let ca_cert = ca_params
            .self_signed(&ca_key)
            .context("failed to reconstruct CA signer")?;
        Ok((ca_cert, ca_key))
    }

    /// Sign a client PKCS#10 CSR (DER) using the server's CA, issuing a ClientAuth certificate.
    pub fn sign_client_csr(
        &self,
        csr_der: &[u8],
        device_id: &str,
        device_name: &str,
    ) -> Result<Vec<u8>> {
        let csr_der_typed = CertificateSigningRequestDer::from(csr_der);
        let mut csr_params = CertificateSigningRequestParams::from_der(&csr_der_typed)
            .context("invalid PKCS#10 client CSR DER")?;

        csr_params.params.is_ca = IsCa::NoCa;
        csr_params.params.distinguished_name = rcgen::DistinguishedName::new();
        csr_params
            .params
            .distinguished_name
            .push(DnType::CommonName, format!("{device_name} ({device_id})"));
        csr_params
            .params
            .distinguished_name
            .push(DnType::OrganizationName, "Maxgus MPRIS Client");
        csr_params.params.key_usages = vec![KeyUsagePurpose::DigitalSignature];
        csr_params.params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ClientAuth];

        let (ca_cert, ca_key) = self.load_ca_signer()?;
        let signed = csr_params
            .signed_by(&ca_cert, &ca_key)
            .context("failed to sign client CSR with server CA")?;
        Ok(signed.der().to_vec())
    }

    /// Build a `rustls::ServerConfig` enforcing TLS 1.3 and verifying any presented client cert
    /// against both the server's CA and the live `TrustStore` (for instant revocation).
    ///
    /// Unauthenticated TLS handshakes are permitted so `/v1/pair` can serve pairing requests on
    /// the same port; `/v1/ws` strictly requires a verified peer certificate after handshake.
    pub fn build_tls_config(&self, trust_store: Arc<TrustStore>) -> Result<Arc<ServerConfig>> {
        #[allow(deprecated)]
        let provider = Arc::new(rustls::crypto::ring::default_provider());

        let mut root_store = RootCertStore::empty();
        root_store
            .add(CertificateDer::from(self.ca_cert_der.clone()))
            .context("failed to add server CA to root store")?;

        let inner_verifier =
            WebPkiClientVerifier::builder_with_provider(Arc::new(root_store), provider.clone())
                .allow_unauthenticated()
                .build()
                .context("failed to build WebPkiClientVerifier")?;

        let verifier = Arc::new(RevocationAwareClientVerifier {
            inner: inner_verifier,
            trust_store,
        });

        let cert_chain = vec![
            CertificateDer::from(self.server_cert_der.clone()),
            CertificateDer::from(self.ca_cert_der.clone()),
        ];
        let private_key = PrivateKeyDer::try_from(self.server_key_der.clone())
            .map_err(|e| anyhow::anyhow!("invalid server private key DER: {e}"))?;

        let mut config = ServerConfig::builder_with_provider(provider)
            .with_protocol_versions(&[&rustls::version::TLS13])
            .context("failed to configure TLS 1.3")?
            .with_client_cert_verifier(verifier)
            .with_single_cert(cert_chain, private_key)
            .context("failed to attach server certificate")?;

        config.alpn_protocols = vec![b"http/1.1".to_vec()];
        Ok(Arc::new(config))
    }
}

#[derive(Debug)]
struct RevocationAwareClientVerifier {
    inner: Arc<dyn ClientCertVerifier>,
    trust_store: Arc<TrustStore>,
}

impl ClientCertVerifier for RevocationAwareClientVerifier {
    fn offer_client_auth(&self) -> bool {
        true
    }

    fn client_auth_mandatory(&self) -> bool {
        false
    }

    fn root_hint_subjects(&self) -> &[DistinguishedName] {
        self.inner.root_hint_subjects()
    }

    fn verify_client_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        now: UnixTime,
    ) -> Result<ClientCertVerified, RustlsError> {
        let verified = self
            .inner
            .verify_client_cert(end_entity, intermediates, now)?;

        let fp_hex = format_fingerprint_hex(&sha256_bytes(end_entity.as_ref()));
        if !self.trust_store.is_trusted_fingerprint(&fp_hex) {
            return Err(RustlsError::InvalidCertificate(CertificateError::Revoked));
        }

        Ok(verified)
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, RustlsError> {
        self.inner.verify_tls12_signature(message, cert, dss)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, RustlsError> {
        self.inner.verify_tls13_signature(message, cert, dss)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.inner.supported_verify_schemes()
    }
}

fn parse_first_cert_der(mut pem_bytes: &[u8]) -> Result<Vec<u8>> {
    let cert = rustls_pemfile::certs(&mut pem_bytes)
        .next()
        .context("no certificate found in PEM")??;
    Ok(cert.to_vec())
}

fn parse_first_key_der(mut pem_bytes: &[u8]) -> Result<Vec<u8>> {
    let key = rustls_pemfile::private_key(&mut pem_bytes)?
        .context("no private key found in PEM")?;
    Ok(key.secret_der().to_vec())
}

pub(crate) fn write_file_restricted(path: &Path, data: &[u8], private: bool) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let tmp = path.with_extension("tmp");
    fs::write(&tmp, data)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = if private { 0o600 } else { 0o644 };
        fs::set_permissions(&tmp, fs::Permissions::from_mode(mode))?;
    }
    fs::rename(&tmp, path)?;
    Ok(())
}

fn detect_hostname() -> String {
    std::env::var("HOSTNAME")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            fs::read_to_string("/etc/hostname")
                .ok()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
        })
        .unwrap_or_else(|| "maxgus-host".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn generate_reload_and_sign_csr() {
        let dir = tempdir().unwrap();
        let id1 = ServerIdentity::load_or_generate(dir.path(), &[]).unwrap();
        let id2 = ServerIdentity::load_or_generate(dir.path(), &[]).unwrap();
        assert_eq!(id1.server_id, id2.server_id);
        assert_eq!(id1.fingerprint_hex(), id2.fingerprint_hex());

        // Generate a client P-256 CSR and sign it with the server CA.
        let client_key = KeyPair::generate_for(&PKCS_ECDSA_P256_SHA256).unwrap();
        let mut csr_params = CertificateParams::new(vec![]).unwrap();
        csr_params
            .distinguished_name
            .push(DnType::CommonName, "MacBook-Pro");
        let csr = csr_params.serialize_request(&client_key).unwrap();
        let signed_der = id1
            .sign_client_csr(csr.der(), "dev_1234", "MacBook-Pro")
            .unwrap();
        assert!(!signed_der.is_empty());
    }
}
