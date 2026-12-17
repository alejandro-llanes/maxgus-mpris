use bytes::Bytes;
use std::collections::{HashMap, VecDeque};
use std::fs;
use std::path::Path;
use std::sync::RwLock;

use crate::identity::{format_fingerprint_hex, sha256_bytes};

const MAX_ART_BYTES: usize = 4 * 1024 * 1024;
const MAX_CACHE_ENTRIES: usize = 128;

#[derive(Debug, Clone)]
pub struct CachedArt {
    pub mime_type: String,
    pub data: Bytes,
}

/// Content-addressed album artwork cache for resolving local `file://` MPRIS `mpris:artUrl` paths.
#[derive(Default)]
pub struct ArtCache {
    inner: RwLock<ArtCacheInner>,
}

#[derive(Default)]
struct ArtCacheInner {
    by_hash: HashMap<String, CachedArt>,
    order: VecDeque<String>,
    url_to_hash: HashMap<String, String>,
}

impl ArtCache {
    pub fn new() -> Self {
        Self::default()
    }

    /// Resolve a `file://` URL (or local path), hash its contents, cache it, and return the hash.
    pub fn register_art_url(&self, art_url: &str) -> Option<String> {
        {
            let guard = self.inner.read().expect("art cache lock poisoned");
            if let Some(existing) = guard.url_to_hash.get(art_url) {
                if guard.by_hash.contains_key(existing) {
                    return Some(existing.clone());
                }
            }
        }

        let local_path = if let Some(rest) = art_url.strip_prefix("file://") {
            percent_decode(rest)
        } else if Path::new(art_url).is_absolute() {
            art_url.to_string()
        } else {
            return None;
        };

        let meta = fs::metadata(&local_path).ok()?;
        if !meta.is_file() || meta.len() as usize > MAX_ART_BYTES {
            return None;
        }

        let bytes = fs::read(&local_path).ok()?;
        let mime_type = detect_mime(&bytes, &local_path).to_string();
        let hash = self.insert_bytes(mime_type, Bytes::from(bytes));

        let mut guard = self.inner.write().expect("art cache lock poisoned");
        guard.url_to_hash.insert(art_url.to_string(), hash.clone());
        Some(hash)
    }

    /// Insert raw image bytes directly (useful for testing or in-memory artwork).
    pub fn insert_bytes(&self, mime_type: String, data: Bytes) -> String {
        let hash = format_fingerprint_hex(&sha256_bytes(&data))[..32].to_string();
        let mut guard = self.inner.write().expect("art cache lock poisoned");
        if !guard.by_hash.contains_key(&hash) {
            if guard.order.len() >= MAX_CACHE_ENTRIES {
                if let Some(evict) = guard.order.pop_front() {
                    guard.by_hash.remove(&evict);
                }
            }
            guard.order.push_back(hash.clone());
            guard
                .by_hash
                .insert(hash.clone(), CachedArt { mime_type, data });
        }
        hash
    }

    pub fn get(&self, art_hash: &str) -> Option<CachedArt> {
        let guard = self.inner.read().expect("art cache lock poisoned");
        guard.by_hash.get(art_hash).cloned()
    }
}

fn detect_mime(bytes: &[u8], path: &str) -> &'static str {
    if bytes.starts_with(&[0x89, 0x50, 0x4E, 0x47]) {
        "image/png"
    } else if bytes.starts_with(&[0xFF, 0xD8, 0xFF]) {
        "image/jpeg"
    } else if bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        "image/webp"
    } else if bytes.starts_with(b"GIF8") {
        "image/gif"
    } else if path.ends_with(".png") {
        "image/png"
    } else if path.ends_with(".webp") {
        "image/webp"
    } else {
        "image/jpeg"
    }
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(hex_str) = std::str::from_utf8(&bytes[i + 1..i + 3]) {
                if let Ok(val) = u8::from_str_radix(hex_str, 16) {
                    out.push(val);
                    i += 3;
                    continue;
                }
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}
