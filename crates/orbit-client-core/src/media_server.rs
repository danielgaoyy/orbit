//! Loopback-only HTTP/1.1 Range media server & bounded content-addressed disk cache shared
//! across Desktop (Tauri WebView), iOS (`AVPlayer`/ImageIO), Android (`MediaPlayer`/Bitmap),
//! and HarmonyOS (`Image`/`Video`).
//!
//! Eliminates Base64 +33% inflation, wasted Zstd compression, WebSocket HoL blocking,
//! main-thread JS decoding, mobile thumbnail-vs-lightbox double-fetching, and the 25 MiB video cap.

mod cache;
mod download;
mod http;
mod lanes;
mod remote;
#[cfg(test)]
mod tests;

use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use tokio::net::TcpListener;
use uuid::Uuid;

use crate::app_core::OrbitAppCore;
use crate::contract::MediaUrlView;

use cache::{ChunkCacheKey, ChunkLruCache, InMemoryMediaCache, RemoteMediaMetaCache};
use http::accept_loop;
use lanes::MediaLanePool;
pub(crate) use lanes::MediaLaneRelayTarget;
use remote::InflightChunkRx;

const MAX_TICKETS: usize = 2048;

#[derive(Debug, Clone)]
struct MediaTicket {
    host_id: String,
    cwd: String,
    path: String,
}

struct MediaServerInner {
    port: u16,
    token: String,
    tickets: HashMap<String, MediaTicket>,
    ticket_by_key: HashMap<(String, String, String), String>,
    ticket_order: VecDeque<String>,
}

pub(crate) struct MediaServerState {
    cache_dir: Option<PathBuf>,
    inner: Mutex<Option<MediaServerInner>>,
    /// Per-host fallback flag when a connected legacy daemon rejects `ReadMediaRange`.
    legacy_fallback_hosts: Mutex<HashMap<String, bool>>,
    /// In-memory cache of recently fetched small remote files & previews (zero-syscall fast path).
    mem_cache: Mutex<InMemoryMediaCache>,
    /// Bounded 96 MiB chunk-level LRU cache keyed by `(cache_key, etag, chunk_idx)` so `<video>`
    /// range probes, scrubbing, and replays hit RAM in 0ms without re-fetching over Relay.
    chunk_cache: Mutex<ChunkLruCache>,
    /// Single-flight map coalescing concurrent remote chunk reads for the exact same chunk key.
    inflight_chunks: Mutex<HashMap<ChunkCacheKey, InflightChunkRx>>,
    /// Short-lived remote media metadata cache `(mime_type, etag, total_size)` to eliminate
    /// redundant size-probe RTTs on suffix ranges and rapid `<video>` Range bursts.
    meta_cache: Mutex<RemoteMediaMetaCache>,
    /// Lazy 2-lane dedicated E2EE Relay tunnel pool isolating media transfers from control traffic.
    lanes: Arc<MediaLanePool>,
    /// Monotonic local stream identifier used to cancel orphaned remote reads on seek/close.
    next_stream_id: AtomicU64,
    /// Lazily seeded approximate disk cache byte counter so 256 KiB chunk writes only trigger full
    /// `read_dir` + `metadata()` eviction scans when crossing the 512 MiB ceiling.
    disk_cache_bytes: AtomicU64,
    disk_cache_seeded: OnceLock<()>,
}

impl MediaServerState {
    pub(crate) fn new(cache_dir: Option<PathBuf>) -> Self {
        Self {
            cache_dir,
            inner: Mutex::new(None),
            legacy_fallback_hosts: Mutex::new(HashMap::new()),
            mem_cache: Mutex::new(InMemoryMediaCache::default()),
            chunk_cache: Mutex::new(ChunkLruCache::default()),
            inflight_chunks: Mutex::new(HashMap::new()),
            meta_cache: Mutex::new(RemoteMediaMetaCache::default()),
            lanes: Arc::new(MediaLanePool::default()),
            next_stream_id: AtomicU64::new(1),
            disk_cache_bytes: AtomicU64::new(0),
            disk_cache_seeded: OnceLock::new(),
        }
    }

    pub(crate) fn trim_for_memory_pressure(&self, level: u8) {
        if level >= 1 {
            if let Ok(mut chunks) = self.chunk_cache.lock() {
                chunks.clear();
            }
            if let Ok(mut mem) = self.mem_cache.lock() {
                mem.clear();
            }
            if let Ok(mut meta) = self.meta_cache.lock() {
                meta.clear();
            }
        } else {
            if let Ok(mut chunks) = self.chunk_cache.lock() {
                chunks.trim_to_fraction(4);
            }
            if let Ok(mut mem) = self.mem_cache.lock() {
                mem.trim_to_fraction(2);
            }
            if let Ok(mut meta) = self.meta_cache.lock() {
                meta.evict_expired();
            }
        }
    }

    pub(crate) fn next_stream_id(&self) -> u64 {
        let id = self.next_stream_id.fetch_add(1, Ordering::Relaxed);
        if id == 0 { 1 } else { id }
    }

    pub(crate) fn invalidate_host_media_lanes(&self, host_id: &str) {
        self.lanes.invalidate_host(host_id);
    }

    pub(crate) fn clear_host_legacy_fallback(&self, host_id: &str) {
        if let Ok(mut guard) = self.legacy_fallback_hosts.lock() {
            guard.remove(host_id);
        }
    }

    fn is_legacy_fallback(&self, host_id: &str) -> bool {
        self.legacy_fallback_hosts
            .lock()
            .ok()
            .and_then(|g| g.get(host_id).copied())
            .unwrap_or(false)
    }

    fn mark_legacy_fallback(&self, host_id: &str) {
        if let Ok(mut guard) = self.legacy_fallback_hosts.lock() {
            guard.insert(host_id.to_string(), true);
        }
    }

    /// Lazily starts the loopback HTTP/1.1 Range server (on the core's Tokio runtime) and
    /// registers a stable opaque ticket URL for `(host_id, cwd, path)`.
    pub(crate) fn resolve_media_url(
        self: &Arc<Self>,
        core: &Arc<OrbitAppCore>,
        runtime: &tokio::runtime::Handle,
        host_id: &str,
        cwd: &str,
        path: &str,
    ) -> Result<MediaUrlView, String> {
        let normalized_path = orbit_protocol::media::normalize_media_path_input(path);
        let trimmed_path = normalized_path.trim();
        if trimmed_path.is_empty() {
            return Err("media path cannot be empty".to_string());
        }

        let filename = sanitize_url_filename(trimmed_path);
        let inferred = orbit_protocol::media::infer_media_from_path_hint(trimmed_path);
        let modality = inferred
            .map(|m| m.modality.as_str().to_string())
            .unwrap_or_else(|| "unknown".to_string());
        let mime_type = inferred
            .map(|m| m.mime_type.to_string())
            .unwrap_or_else(|| "application/octet-stream".to_string());

        // External HTTP(S) URLs and safe inline data: media URIs pass through directly.
        let lower = trimmed_path.to_ascii_lowercase();
        if lower.starts_with("data:image/")
            || lower.starts_with("data:video/")
            || lower.starts_with("data:audio/")
            || lower.starts_with("data:application/pdf")
        {
            let data_mime = lower
                .strip_prefix("data:")
                .and_then(|rest| rest.split([',', ';']).next())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("application/octet-stream")
                .to_string();
            let data_modality = if data_mime.starts_with("image/") {
                "image"
            } else if data_mime.starts_with("video/") {
                "video"
            } else if data_mime.starts_with("audio/") {
                "audio"
            } else if data_mime == "application/pdf" {
                "pdf"
            } else {
                "unknown"
            }
            .to_string();
            return Ok(MediaUrlView {
                url: trimmed_path.to_string(),
                modality: data_modality,
                mime_type: data_mime,
                filename,
            });
        }
        if lower.starts_with("https://") || lower.starts_with("http://") {
            return Ok(MediaUrlView {
                url: trimmed_path.to_string(),
                modality,
                mime_type,
                filename,
            });
        }

        let (port, token, ticket_id) = {
            let mut guard = self
                .inner
                .lock()
                .map_err(|_| "media server lock poisoned".to_string())?;
            if guard.is_none() {
                let std_listener = std::net::TcpListener::bind("127.0.0.1:0")
                    .map_err(|e| format!("failed to bind loopback media server: {e}"))?;
                std_listener
                    .set_nonblocking(true)
                    .map_err(|e| format!("failed to set nonblocking media listener: {e}"))?;
                let port = std_listener
                    .local_addr()
                    .map_err(|e| format!("failed to read media listener addr: {e}"))?
                    .port();
                let token = format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple());
                let server_weak = Arc::downgrade(self);
                let core_weak = Arc::downgrade(core);
                let token_clone = token.clone();
                runtime.spawn(async move {
                    let Ok(listener) = TcpListener::from_std(std_listener) else {
                        return;
                    };
                    accept_loop(listener, token_clone, server_weak, core_weak).await;
                });
                *guard = Some(MediaServerInner {
                    port,
                    token,
                    tickets: HashMap::new(),
                    ticket_by_key: HashMap::new(),
                    ticket_order: VecDeque::new(),
                });
            }
            let inner = guard
                .as_mut()
                .ok_or_else(|| "media server uninitialized".to_string())?;
            let key = (
                host_id.to_string(),
                cwd.to_string(),
                trimmed_path.to_string(),
            );
            let ticket_id = if let Some(existing) = inner.ticket_by_key.get(&key) {
                existing.clone()
            } else {
                let id = Uuid::new_v4().simple().to_string();
                inner.tickets.insert(
                    id.clone(),
                    MediaTicket {
                        host_id: host_id.to_string(),
                        cwd: cwd.to_string(),
                        path: trimmed_path.to_string(),
                    },
                );
                inner.ticket_by_key.insert(key, id.clone());
                inner.ticket_order.push_back(id.clone());
                while inner.ticket_order.len() > MAX_TICKETS {
                    if let Some(evicted) = inner.ticket_order.pop_front()
                        && let Some(old) = inner.tickets.remove(&evicted)
                    {
                        inner
                            .ticket_by_key
                            .remove(&(old.host_id, old.cwd, old.path));
                    }
                }
                id
            };
            (inner.port, inner.token.clone(), ticket_id)
        };

        let url = format!("http://127.0.0.1:{port}/m/{token}/{ticket_id}/{filename}");
        Ok(MediaUrlView {
            url,
            modality,
            mime_type,
            filename,
        })
    }

    fn lookup_ticket(&self, ticket_id: &str) -> Option<MediaTicket> {
        let guard = self.inner.lock().ok()?;
        guard.as_ref()?.tickets.get(ticket_id).cloned()
    }
}

fn sanitize_url_filename(raw_path: &str) -> String {
    let without_q = raw_path
        .split('#')
        .next()
        .unwrap_or(raw_path)
        .split('?')
        .next()
        .unwrap_or(raw_path);
    let base = without_q.rsplit(['/', '\\']).next().unwrap_or("media");
    let clean: String = base
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') {
                c
            } else {
                '_'
            }
        })
        .take(96)
        .collect();
    if clean.is_empty() || clean == "." || clean == ".." {
        "media".to_string()
    } else {
        clean
    }
}
