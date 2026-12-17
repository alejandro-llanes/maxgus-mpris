use anyhow::{bail, Context, Result};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, RwLock};
use tokio::sync::{broadcast, oneshot};

use crate::identity::{format_fingerprint_hex, sha256_bytes, write_file_restricted, ServerIdentity};
use crate::proto::now_unix_secs;

const SAS_DOMAIN_SEPARATOR: &[u8] = b"maxgus-mpris-sas-v1";
pub const PAIRING_TTL_SECS: u64 = 300;
const MAX_PENDING_REQUESTS: usize = 16;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PendingPairing {
    pub request_id: String,
    pub device_name: String,
    pub platform: String,
    pub client_fingerprint: String,
    pub sas_code: String,
    pub expires_at_unix: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TrustedClient {
    pub device_id: String,
    pub device_name: String,
    pub platform: String,
    pub cert_fingerprint: String,
    pub paired_at_unix: u64,
}

#[derive(Debug, Clone)]
pub enum PairOutcome {
    Approved {
        device_id: String,
        signed_client_cert_der: Vec<u8>,
    },
    Rejected {
        reason: String,
    },
    Expired,
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct TrustStoreFile {
    #[serde(default)]
    clients: Vec<TrustedClient>,
}

/// Persistent trust store backed by `trusted_clients.toml` with live revocation notifications.
pub struct TrustStore {
    path: PathBuf,
    clients: RwLock<Vec<TrustedClient>>,
    revoked_tx: broadcast::Sender<String>,
}

impl std::fmt::Debug for TrustStore {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("TrustStore")
            .field("path", &self.path)
            .finish()
    }
}

impl TrustStore {
    pub fn load_or_create(path: &Path) -> Result<Self> {
        let clients = if path.exists() {
            let content = fs::read_to_string(path)
                .with_context(|| format!("failed to read trust store {}", path.display()))?;
            let parsed: TrustStoreFile = toml::from_str(&content)
                .with_context(|| format!("failed to parse trust store {}", path.display()))?;
            parsed.clients
        } else {
            Vec::new()
        };

        let (revoked_tx, _) = broadcast::channel(32);
        Ok(Self {
            path: path.to_path_buf(),
            clients: RwLock::new(clients),
            revoked_tx,
        })
    }

    pub fn add_client(&self, client: TrustedClient) -> Result<()> {
        let snapshot = {
            let mut guard = self.clients.write().expect("trust store lock poisoned");
            guard.retain(|c| c.device_id != client.device_id);
            guard.push(client);
            guard.clone()
        };
        self.persist(&snapshot)
    }

    pub fn revoke_client(&self, device_id: &str) -> Result<bool> {
        let (removed, snapshot) = {
            let mut guard = self.clients.write().expect("trust store lock poisoned");
            let before = guard.len();
            guard.retain(|c| c.device_id != device_id);
            (guard.len() < before, guard.clone())
        };
        if removed {
            self.persist(&snapshot)?;
            let _ = self.revoked_tx.send(device_id.to_string());
        }
        Ok(removed)
    }

    pub fn list_clients(&self) -> Vec<TrustedClient> {
        self.clients
            .read()
            .expect("trust store lock poisoned")
            .clone()
    }

    pub fn is_trusted_fingerprint(&self, cert_fp_hex: &str) -> bool {
        let guard = self.clients.read().expect("trust store lock poisoned");
        guard
            .iter()
            .any(|c| c.cert_fingerprint.eq_ignore_ascii_case(cert_fp_hex))
    }

    pub fn find_by_fingerprint(&self, cert_fp_hex: &str) -> Option<TrustedClient> {
        let guard = self.clients.read().expect("trust store lock poisoned");
        guard
            .iter()
            .find(|c| c.cert_fingerprint.eq_ignore_ascii_case(cert_fp_hex))
            .cloned()
    }

    pub fn subscribe_revocations(&self) -> broadcast::Receiver<String> {
        self.revoked_tx.subscribe()
    }

    fn persist(&self, clients: &[TrustedClient]) -> Result<()> {
        let doc = TrustStoreFile {
            clients: clients.to_vec(),
        };
        let rendered = toml::to_string_pretty(&doc)?;
        write_file_restricted(&self.path, rendered.as_bytes(), true)
    }
}

struct PendingEntry {
    info: PendingPairing,
    client_csr_der: Vec<u8>,
    responder: Option<oneshot::Sender<PairOutcome>>,
}

/// Manages in-memory pending pairing requests with TTL, rate-limiting, and SAS derivation.
pub struct PairingManager {
    pending: RwLock<HashMap<String, PendingEntry>>,
}

impl Default for PairingManager {
    fn default() -> Self {
        Self::new()
    }
}

impl PairingManager {
    pub fn new() -> Self {
        Self {
            pending: RwLock::new(HashMap::new()),
        }
    }

    pub fn submit_request(
        &self,
        device_name: String,
        platform: String,
        client_public_key_der: Vec<u8>,
        client_nonce: &[u8],
        server_fp: &[u8],
    ) -> Result<(PendingPairing, Vec<u8>, oneshot::Receiver<PairOutcome>)> {
        if device_name.trim().is_empty() {
            bail!("device_name must not be empty");
        }
        if client_public_key_der.is_empty() {
            bail!("client_public_key_der must not be empty");
        }
        if client_nonce.len() != 32 {
            bail!("client_nonce must be 32 bytes");
        }

        self.prune_expired();

        let mut guard = self.pending.write().expect("pairing lock poisoned");
        if guard.len() >= MAX_PENDING_REQUESTS {
            bail!("too many pending pairing requests; try again later");
        }

        let mut server_nonce = vec![0u8; 32];
        rand::thread_rng().fill_bytes(&mut server_nonce);

        let mut id_bytes = [0u8; 4];
        rand::thread_rng().fill_bytes(&mut id_bytes);
        let request_id = format!("req_{}", hex::encode(id_bytes));

        let sas_code = derive_sas_code(
            server_fp,
            &client_public_key_der,
            client_nonce,
            &server_nonce,
        );
        let client_fingerprint = format_fingerprint_hex(&sha256_bytes(&client_public_key_der));
        let expires_at_unix = now_unix_secs() + PAIRING_TTL_SECS;

        let info = PendingPairing {
            request_id: request_id.clone(),
            device_name,
            platform,
            client_fingerprint,
            sas_code,
            expires_at_unix,
        };

        let (tx, rx) = oneshot::channel();
        guard.insert(
            request_id,
            PendingEntry {
                info: info.clone(),
                client_csr_der: client_public_key_der,
                responder: Some(tx),
            },
        );

        Ok((info, server_nonce, rx))
    }

    pub fn list_pending(&self) -> Vec<PendingPairing> {
        self.prune_expired();
        let guard = self.pending.read().expect("pairing lock poisoned");
        let mut items: Vec<_> = guard.values().map(|e| e.info.clone()).collect();
        items.sort_by_key(|p| p.expires_at_unix);
        items
    }

    pub fn approve(
        &self,
        request_id: &str,
        identity: &ServerIdentity,
        trust_store: &Arc<TrustStore>,
    ) -> Result<TrustedClient> {
        self.prune_expired();

        let mut entry = {
            let mut guard = self.pending.write().expect("pairing lock poisoned");
            guard
                .remove(request_id)
                .with_context(|| format!("pairing request not found or expired: {request_id}"))?
        };

        let mut dev_bytes = [0u8; 4];
        rand::thread_rng().fill_bytes(&mut dev_bytes);
        let device_id = format!("dev_{}", hex::encode(dev_bytes));

        let signed_client_cert_der = identity.sign_client_csr(
            &entry.client_csr_der,
            &device_id,
            &entry.info.device_name,
        )?;
        let cert_fingerprint = format_fingerprint_hex(&sha256_bytes(&signed_client_cert_der));

        let trusted = TrustedClient {
            device_id: device_id.clone(),
            device_name: entry.info.device_name.clone(),
            platform: entry.info.platform.clone(),
            cert_fingerprint,
            paired_at_unix: now_unix_secs(),
        };

        trust_store.add_client(trusted.clone())?;

        if let Some(tx) = entry.responder.take() {
            let _ = tx.send(PairOutcome::Approved {
                device_id,
                signed_client_cert_der,
            });
        }

        Ok(trusted)
    }

    pub fn reject(&self, request_id: &str, reason: Option<String>) -> Result<()> {
        self.prune_expired();

        let mut entry = {
            let mut guard = self.pending.write().expect("pairing lock poisoned");
            guard
                .remove(request_id)
                .with_context(|| format!("pairing request not found or expired: {request_id}"))?
        };

        if let Some(tx) = entry.responder.take() {
            let _ = tx.send(PairOutcome::Rejected {
                reason: reason.unwrap_or_else(|| "Rejected by server operator".to_string()),
            });
        }

        Ok(())
    }

    pub fn cancel(&self, request_id: &str) {
        let mut guard = self.pending.write().expect("pairing lock poisoned");
        guard.remove(request_id);
    }

    pub fn prune_expired(&self) {
        let now = now_unix_secs();
        let mut guard = self.pending.write().expect("pairing lock poisoned");
        let expired_ids: Vec<String> = guard
            .iter()
            .filter(|(_, e)| e.info.expires_at_unix <= now)
            .map(|(k, _)| k.clone())
            .collect();
        for id in expired_ids {
            if let Some(mut entry) = guard.remove(&id) {
                if let Some(tx) = entry.responder.take() {
                    let _ = tx.send(PairOutcome::Expired);
                }
            }
        }
    }
}

/// Derives the 6-digit Short Authentication String (`XXX-XXX`) as defined in `protocol/SPEC.md`.
pub fn derive_sas_code(
    server_fp: &[u8],
    client_pubkey: &[u8],
    client_nonce: &[u8],
    server_nonce: &[u8],
) -> String {
    let mut hasher = Sha256::new();
    hasher.update(SAS_DOMAIN_SEPARATOR);
    hasher.update(server_fp);
    hasher.update(client_pubkey);
    hasher.update(client_nonce);
    hasher.update(server_nonce);
    let digest = hasher.finalize();

    let value = u32::from_be_bytes([digest[0], digest[1], digest[2], digest[3]]) % 1_000_000;
    format!("{:03}-{:03}", value / 1_000, value % 1_000)
}

#[cfg(test)]
mod tests {
    use super::*;
    use rcgen::{CertificateParams, DnType, KeyPair, PKCS_ECDSA_P256_SHA256};
    use tempfile::tempdir;

    #[test]
    fn sas_code_is_deterministic_and_formatted() {
        let code = derive_sas_code(b"server_fp", b"client_key", b"c_nonce", b"s_nonce");
        assert_eq!(code.len(), 7);
        assert_eq!(&code[3..4], "-");
        assert_eq!(
            code,
            derive_sas_code(b"server_fp", b"client_key", b"c_nonce", b"s_nonce")
        );
    }

    #[tokio::test]
    async fn pairing_approve_persists_and_revokes() {
        let dir = tempdir().unwrap();
        let identity = ServerIdentity::load_or_generate(dir.path(), &[]).unwrap();
        let trust_store =
            Arc::new(TrustStore::load_or_create(&dir.path().join("trusted_clients.toml")).unwrap());
        let manager = PairingManager::new();

        let client_key = KeyPair::generate_for(&PKCS_ECDSA_P256_SHA256).unwrap();
        let mut csr_params = CertificateParams::new(vec![]).unwrap();
        csr_params
            .distinguished_name
            .push(DnType::CommonName, "Test Mac");
        let csr = csr_params.serialize_request(&client_key).unwrap();

        let (pending, server_nonce, rx) = manager
            .submit_request(
                "Test Mac".into(),
                "macos".into(),
                csr.der().to_vec(),
                &[7u8; 32],
                identity.fingerprint_bytes(),
            )
            .unwrap();

        let expected_sas = derive_sas_code(
            identity.fingerprint_bytes(),
            csr.der(),
            &[7u8; 32],
            &server_nonce,
        );
        assert_eq!(pending.sas_code, expected_sas);
        assert_eq!(manager.list_pending().len(), 1);

        let trusted = manager
            .approve(&pending.request_id, &identity, &trust_store)
            .unwrap();
        assert!(trust_store.is_trusted_fingerprint(&trusted.cert_fingerprint));

        let outcome = rx.await.unwrap();
        match outcome {
            PairOutcome::Approved {
                device_id,
                signed_client_cert_der,
            } => {
                assert_eq!(device_id, trusted.device_id);
                assert!(!signed_client_cert_der.is_empty());
            }
            _ => panic!("expected Approved"),
        }

        // Reload trust store from disk and verify persistence.
        let reloaded =
            TrustStore::load_or_create(&dir.path().join("trusted_clients.toml")).unwrap();
        assert!(reloaded.is_trusted_fingerprint(&trusted.cert_fingerprint));

        // Revoke and confirm removal.
        assert!(trust_store.revoke_client(&trusted.device_id).unwrap());
        assert!(!trust_store.is_trusted_fingerprint(&trusted.cert_fingerprint));
    }
}
