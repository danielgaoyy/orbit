//! Loopback-only HTTP/1.1 Range media server & bounded content-addressed disk cache shared
//! across Desktop (Tauri WebView), iOS (`AVPlayer`/ImageIO), Android (`MediaPlayer`/Bitmap),
//! and HarmonyOS (`Image`/`Video`).
//!
//! Eliminates Base64 +33% inflation, wasted Zstd compression, WebSocket HoL blocking,
//! main-thread JS decoding, mobile thumbnail-vs-lightbox double-fetching, and the 25 MiB video cap.

use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, Weak};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use futures_util::stream::{FuturesOrdered, StreamExt};
use orbit_protocol::{
    MAX_MEDIA_RANGE_CHUNK_BYTES, MAX_MEDIA_STREAM_FILE_BYTES, MediaBinaryFrame, WireMessage,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncSeekExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use uuid::Uuid;

use crate::app_core::OrbitAppCore;
use crate::contract::{MediaUrlView, ReadWorkspaceFileRequest};

const MAX_TICKETS: usize = 2048;
const MAX_CACHEABLE_FILE_BYTES: u64 = 16 * 1024 * 1024;
const DISK_CACHE_BUDGET_BYTES: u64 = 256 * 1024 * 1024;
const MEDIA_RANGE_TIMEOUT: Duration = Duration::from_secs(20);
const MAX_HTTP_HEADER_BYTES: usize = 16 * 1024;
const DISK_STREAM_BUF_BYTES: usize = 64 * 1024;
/// Streaming chunk size (1 MiB) and concurrent pipelined in-flight window for high-throughput
/// remote image/video playback and local downloads over high-RTT E2EE relays.
const STREAM_CHUNK_BYTES: u32 = MAX_MEDIA_RANGE_CHUNK_BYTES;
const PIPELINE_CONCURRENCY: usize = 4;
const CHUNK_CACHE_BUDGET_BYTES: usize = 64 * 1024 * 1024;
const META_CACHE_TTL: Duration = Duration::from_secs(15);
const META_CACHE_MAX_ENTRIES: usize = 512;

#[derive(Debug, Clone)]
struct MediaTicket {
    host_id: String,
    cwd: String,
    path: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct DiskCacheMeta {
    mime_type: String,
    etag: String,
    size_bytes: u64,
    cached_at_ms: i64,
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
    /// In-memory cache of recently fetched small remote files (used when `cache_dir` is None,
    /// e.g. in-memory test cores, and as a zero-syscall fast path for repeated thumbnail->lightbox).
    mem_cache: Mutex<InMemoryMediaCache>,
    /// Bounded 1 MiB chunk-level LRU cache keyed by `(cache_key, etag, chunk_idx)` so `<video>`
    /// range probes, scrubbing, and replays hit RAM in 0ms without re-fetching over Relay.
    chunk_cache: Mutex<ChunkLruCache>,
    /// Short-lived remote media metadata cache `(mime_type, etag, total_size)` to eliminate
    /// redundant size-probe RTTs on suffix ranges and rapid `<video>` Range bursts.
    meta_cache: Mutex<RemoteMediaMetaCache>,
}

#[derive(Clone)]
struct RemoteMediaMeta {
    mime_type: String,
    etag: String,
    total_size: u64,
    cached_at: Instant,
}

#[derive(Default)]
struct RemoteMediaMetaCache {
    entries: HashMap<String, RemoteMediaMeta>,
    order: VecDeque<String>,
}

impl RemoteMediaMetaCache {
    fn get_fresh(&self, key: &str) -> Option<RemoteMediaMeta> {
        let entry = self.entries.get(key)?;
        if entry.cached_at.elapsed() <= META_CACHE_TTL {
            Some(entry.clone())
        } else {
            None
        }
    }

    fn insert(&mut self, key: String, meta: RemoteMediaMeta) {
        if self.entries.contains_key(&key) {
            self.order.retain(|k| k != &key);
        }
        self.entries.insert(key.clone(), meta);
        self.order.push_back(key);
        while self.entries.len() > META_CACHE_MAX_ENTRIES {
            if let Some(evict) = self.order.pop_front() {
                self.entries.remove(&evict);
            } else {
                break;
            }
        }
    }

    fn remove(&mut self, key: &str) {
        self.entries.remove(key);
        self.order.retain(|k| k != key);
    }
}

#[derive(Hash, PartialEq, Eq, Clone)]
struct ChunkCacheKey {
    cache_key: String,
    etag: String,
    chunk_idx: u64,
}

struct ChunkLruCache {
    entries: HashMap<ChunkCacheKey, Arc<Vec<u8>>>,
    order: VecDeque<ChunkCacheKey>,
    total_bytes: usize,
    budget_bytes: usize,
}

impl Default for ChunkLruCache {
    fn default() -> Self {
        Self::with_budget(CHUNK_CACHE_BUDGET_BYTES)
    }
}

impl ChunkLruCache {
    fn with_budget(budget_bytes: usize) -> Self {
        Self {
            entries: HashMap::new(),
            order: VecDeque::new(),
            total_bytes: 0,
            budget_bytes,
        }
    }

    fn get(&mut self, key: &ChunkCacheKey) -> Option<Arc<Vec<u8>>> {
        let val = self.entries.get(key)?.clone();
        self.order.retain(|k| k != key);
        self.order.push_back(key.clone());
        Some(val)
    }

    fn insert(&mut self, key: ChunkCacheKey, bytes: Arc<Vec<u8>>) {
        if bytes.is_empty() || bytes.len() > self.budget_bytes {
            return;
        }
        if let Some(prev) = self.entries.remove(&key) {
            self.total_bytes = self.total_bytes.saturating_sub(prev.len());
            self.order.retain(|k| k != &key);
        }
        self.total_bytes = self.total_bytes.saturating_add(bytes.len());
        self.entries.insert(key.clone(), bytes);
        self.order.push_back(key);
        while self.total_bytes > self.budget_bytes {
            let Some(evict) = self.order.pop_front() else {
                break;
            };
            if let Some(removed) = self.entries.remove(&evict) {
                self.total_bytes = self.total_bytes.saturating_sub(removed.len());
            }
        }
    }
}

#[derive(Default)]
struct InMemoryMediaCache {
    entries: HashMap<String, Arc<CachedMediaBlob>>,
    order: VecDeque<String>,
    total_bytes: usize,
}

struct CachedMediaBlob {
    mime_type: String,
    etag: String,
    bytes: Vec<u8>,
}

const MEM_CACHE_BUDGET_BYTES: usize = 32 * 1024 * 1024;
const MEM_CACHE_MAX_ENTRY_BYTES: usize = 8 * 1024 * 1024;

impl InMemoryMediaCache {
    fn get(&self, key: &str) -> Option<Arc<CachedMediaBlob>> {
        self.entries.get(key).cloned()
    }

    fn insert(&mut self, key: String, blob: Arc<CachedMediaBlob>) {
        if blob.bytes.len() > MEM_CACHE_MAX_ENTRY_BYTES {
            return;
        }
        if let Some(prev) = self.entries.remove(&key) {
            self.total_bytes = self.total_bytes.saturating_sub(prev.bytes.len());
            self.order.retain(|k| k != &key);
        }
        self.total_bytes = self.total_bytes.saturating_add(blob.bytes.len());
        self.entries.insert(key.clone(), blob);
        self.order.push_back(key);
        while self.total_bytes > MEM_CACHE_BUDGET_BYTES {
            let Some(evict_key) = self.order.pop_front() else {
                break;
            };
            if let Some(removed) = self.entries.remove(&evict_key) {
                self.total_bytes = self.total_bytes.saturating_sub(removed.bytes.len());
            }
        }
    }
}

impl MediaServerState {
    pub(crate) fn new(cache_dir: Option<PathBuf>) -> Self {
        Self {
            cache_dir,
            inner: Mutex::new(None),
            legacy_fallback_hosts: Mutex::new(HashMap::new()),
            mem_cache: Mutex::new(InMemoryMediaCache::default()),
            chunk_cache: Mutex::new(ChunkLruCache::default()),
            meta_cache: Mutex::new(RemoteMediaMetaCache::default()),
        }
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

    fn disk_cache_paths(&self, cache_key: &str) -> Option<(PathBuf, PathBuf)> {
        let dir = self.cache_dir.as_ref()?;
        Some((
            dir.join(format!("{cache_key}.bin")),
            dir.join(format!("{cache_key}.meta")),
        ))
    }

    async fn read_disk_cache_meta(&self, cache_key: &str) -> Option<(PathBuf, DiskCacheMeta)> {
        let (bin_path, meta_path) = self.disk_cache_paths(cache_key)?;
        let meta_bytes = tokio::fs::read(&meta_path).await.ok()?;
        let meta: DiskCacheMeta = serde_json::from_slice(&meta_bytes).ok()?;
        let fs_meta = tokio::fs::metadata(&bin_path).await.ok()?;
        if fs_meta.len() != meta.size_bytes {
            return None;
        }
        Some((bin_path, meta))
    }

    fn write_disk_cache_sync(&self, cache_key: &str, bytes: &[u8], mime_type: &str, etag: &str) {
        let Some(dir) = self.cache_dir.as_ref() else {
            return;
        };
        if bytes.len() as u64 > MAX_CACHEABLE_FILE_BYTES {
            return;
        }
        if std::fs::create_dir_all(dir).is_err() {
            return;
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
        }
        let Some((bin_path, meta_path)) = self.disk_cache_paths(cache_key) else {
            return;
        };
        let suffix = Uuid::new_v4().simple().to_string();
        let tmp_bin = dir.join(format!(".{cache_key}.{suffix}.bin.tmp"));
        let tmp_meta = dir.join(format!(".{cache_key}.{suffix}.meta.tmp"));
        if std::fs::write(&tmp_bin, bytes).is_err() {
            let _ = std::fs::remove_file(&tmp_bin);
            return;
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&tmp_bin, std::fs::Permissions::from_mode(0o600));
        }
        let meta = DiskCacheMeta {
            mime_type: mime_type.to_string(),
            etag: etag.to_string(),
            size_bytes: bytes.len() as u64,
            cached_at_ms: unix_ms_now(),
        };
        let Ok(meta_json) = serde_json::to_vec(&meta) else {
            let _ = std::fs::remove_file(&tmp_bin);
            return;
        };
        if std::fs::write(&tmp_meta, &meta_json).is_err() {
            let _ = std::fs::remove_file(&tmp_bin);
            let _ = std::fs::remove_file(&tmp_meta);
            return;
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&tmp_meta, std::fs::Permissions::from_mode(0o600));
        }
        if std::fs::rename(&tmp_bin, &bin_path).is_err() {
            let _ = std::fs::remove_file(&tmp_bin);
            let _ = std::fs::remove_file(&tmp_meta);
            return;
        }
        if std::fs::rename(&tmp_meta, &meta_path).is_err() {
            let _ = std::fs::remove_file(&tmp_meta);
            return;
        }
        evict_disk_cache_if_needed(dir);
    }
}

async fn accept_loop(
    listener: TcpListener,
    expected_token: String,
    server_weak: Weak<MediaServerState>,
    core_weak: Weak<OrbitAppCore>,
) {
    loop {
        let Ok((stream, _peer)) = listener.accept().await else {
            tokio::time::sleep(Duration::from_millis(20)).await;
            continue;
        };
        let Some(server) = server_weak.upgrade() else {
            break;
        };
        let Some(core) = core_weak.upgrade() else {
            break;
        };
        let token = expected_token.clone();
        tokio::spawn(async move {
            let _ = stream.set_nodelay(true);
            handle_http_connection(stream, &token, server, core).await;
        });
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum HttpMethod {
    Get,
    Head,
    Options,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct ByteRange {
    start: u64,
    end: u64, // inclusive
}

fn parse_range_header(raw: &str, total_size: u64) -> Option<Result<ByteRange, ()>> {
    let trimmed = raw.trim();
    let spec = trimmed.strip_prefix("bytes=")?;
    // Use first range in multi-range requests (media players issue single ranges).
    let first = spec.split(',').next()?.trim();
    let (start_s, end_s) = first.split_once('-')?;
    if total_size == 0 {
        return Some(Err(()));
    }
    if start_s.is_empty() {
        let suffix: u64 = end_s.trim().parse().ok()?;
        if suffix == 0 {
            return Some(Err(()));
        }
        let start = total_size.saturating_sub(suffix);
        return Some(Ok(ByteRange {
            start,
            end: total_size - 1,
        }));
    }
    let start: u64 = start_s.trim().parse().ok()?;
    if start >= total_size {
        return Some(Err(()));
    }
    let end = if end_s.trim().is_empty() {
        total_size - 1
    } else {
        let parsed_end: u64 = end_s.trim().parse().ok()?;
        if parsed_end < start {
            return Some(Err(()));
        }
        parsed_end.min(total_size - 1)
    };
    Some(Ok(ByteRange { start, end }))
}

async fn handle_http_connection(
    stream: TcpStream,
    expected_token: &str,
    server: Arc<MediaServerState>,
    core: Arc<OrbitAppCore>,
) {
    let mut reader = BufReader::new(stream);
    let mut request_line = String::new();
    let Ok(n) = tokio::time::timeout(Duration::from_secs(5), reader.read_line(&mut request_line))
        .await
        .unwrap_or(Ok(0))
    else {
        return;
    };
    if n == 0 {
        return;
    }

    let mut parts = request_line.split_whitespace();
    let method = match parts.next() {
        Some("GET") => HttpMethod::Get,
        Some("HEAD") => HttpMethod::Head,
        Some("OPTIONS") => HttpMethod::Options,
        _ => {
            let mut stream = reader.into_inner();
            let _ = write_simple_status(&mut stream, 405, "Method Not Allowed", "").await;
            return;
        }
    };
    let raw_target = parts.next().unwrap_or("");
    let (path_only, query_str) = match raw_target.split_once('?') {
        Some((p, q)) => (p, Some(q)),
        None => (raw_target, None),
    };
    let force_download = query_str.is_some_and(|q| {
        q.split('&')
            .any(|pair| matches!(pair, "download=1" | "download=true" | "download"))
    });

    let mut range_header: Option<String> = None;
    let mut header_bytes = request_line.len();
    loop {
        let mut line = String::new();
        let Ok(read_n) = tokio::time::timeout(Duration::from_secs(5), reader.read_line(&mut line))
            .await
            .unwrap_or(Ok(0))
        else {
            return;
        };
        if read_n == 0 || line == "\r\n" || line == "\n" {
            break;
        }
        header_bytes = header_bytes.saturating_add(read_n);
        if header_bytes > MAX_HTTP_HEADER_BYTES {
            let mut stream = reader.into_inner();
            let _ =
                write_simple_status(&mut stream, 431, "Request Header Fields Too Large", "").await;
            return;
        }
        if let Some((k, v)) = line.split_once(':')
            && k.trim().eq_ignore_ascii_case("range")
        {
            range_header = Some(v.trim().to_string());
        }
    }

    let mut stream = reader.into_inner();

    if method == HttpMethod::Options {
        let resp = "HTTP/1.1 204 No Content\r\n\
            Access-Control-Allow-Origin: *\r\n\
            Access-Control-Allow-Methods: GET, HEAD, OPTIONS\r\n\
            Access-Control-Allow-Headers: Range\r\n\
            Connection: close\r\n\r\n";
        let _ = stream.write_all(resp.as_bytes()).await;
        return;
    }

    // Parse `/m/<token>/<ticket_id>/<filename>`
    let Some(rest) = path_only.strip_prefix("/m/") else {
        let _ = write_simple_status(&mut stream, 404, "Not Found", "not found").await;
        return;
    };
    let mut segs = rest.splitn(3, '/');
    let req_token = segs.next().unwrap_or("");
    let ticket_id = segs.next().unwrap_or("");
    if req_token.len() != expected_token.len() || req_token != expected_token {
        let _ = write_simple_status(&mut stream, 403, "Forbidden", "forbidden").await;
        return;
    }
    let Some(ticket) = server.lookup_ticket(ticket_id) else {
        let _ = write_simple_status(&mut stream, 404, "Not Found", "ticket not found").await;
        return;
    };
    let download_name = force_download.then(|| sanitize_url_filename(&ticket.path));

    // 1. Local host fast-path: direct authorized disk I/O with zero Base64 and zero copy.
    if core.is_host_local(&ticket.host_id) {
        let resolved = core
            .resolve_local_media_file_async(&ticket.host_id, &ticket.cwd, &ticket.path)
            .await;
        match resolved {
            Ok(local) => {
                serve_local_file(
                    &mut stream,
                    method,
                    range_header.as_deref(),
                    &local.canonical_path,
                    local.size_bytes,
                    &local.mime_type,
                    &local.etag,
                    download_name.as_deref(),
                )
                .await;
            }
            Err(err) => {
                let _ = write_simple_status(&mut stream, 404, "Not Found", &err).await;
            }
        }
        return;
    }

    // 2. Remote host: check in-memory fast cache, then bounded content-addressed disk cache.
    let cache_key = compute_cache_key(&ticket.host_id, &ticket.cwd, &ticket.path);
    if let Some(blob) = server.mem_cache.lock().ok().and_then(|g| g.get(&cache_key)) {
        serve_memory_bytes(
            &mut stream,
            method,
            range_header.as_deref(),
            &blob.bytes,
            &blob.mime_type,
            &blob.etag,
            download_name.as_deref(),
        )
        .await;
        return;
    }
    if let Some((bin_path, meta)) = server.read_disk_cache_meta(&cache_key).await {
        serve_local_file(
            &mut stream,
            method,
            range_header.as_deref(),
            &bin_path,
            meta.size_bytes,
            &meta.mime_type,
            &meta.etag,
            download_name.as_deref(),
        )
        .await;
        return;
    }

    // 3. Remote host binary Range streaming (`WireMessage::ReadMediaRange` -> `MediaBinaryFrame`),
    //    falling back seamlessly to `ReadWorkspaceFile` for older daemons.
    serve_remote_media(
        &mut stream,
        method,
        range_header.as_deref(),
        &server,
        &core,
        &ticket,
        &cache_key,
        download_name.as_deref(),
    )
    .await;
}

fn extra_media_response_headers(mime_type: &str, download_filename: Option<&str>) -> String {
    let mut extra = String::new();
    if mime_type.eq_ignore_ascii_case("image/svg+xml") {
        extra.push_str(
            "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; sandbox\r\n\
             X-Content-Type-Options: nosniff\r\n",
        );
    }
    if let Some(name) = download_filename {
        let safe_name = sanitize_url_filename(name);
        extra.push_str(&format!(
            "Content-Disposition: attachment; filename=\"{safe_name}\"\r\n"
        ));
    }
    extra
}

#[allow(clippy::too_many_arguments)]
async fn serve_local_file(
    stream: &mut TcpStream,
    method: HttpMethod,
    range_header: Option<&str>,
    path: &Path,
    size_bytes: u64,
    mime_type: &str,
    etag: &str,
    download_filename: Option<&str>,
) {
    let (status_code, status_text, start, end) =
        match range_header.and_then(|h| parse_range_header(h, size_bytes)) {
            Some(Ok(r)) => (206u16, "Partial Content", r.start, r.end),
            Some(Err(())) => {
                let hdr = format!(
                    "HTTP/1.1 416 Range Not Satisfiable\r\n\
                 Content-Range: bytes */{size_bytes}\r\n\
                 Access-Control-Allow-Origin: *\r\n\
                 Connection: close\r\n\r\n"
                );
                let _ = stream.write_all(hdr.as_bytes()).await;
                return;
            }
            None => (200u16, "OK", 0u64, size_bytes.saturating_sub(1)),
        };
    let content_len = if size_bytes == 0 {
        0
    } else {
        end.saturating_sub(start).saturating_add(1)
    };
    let range_line = if status_code == 206 {
        format!("Content-Range: bytes {start}-{end}/{size_bytes}\r\n")
    } else {
        String::new()
    };
    let extra_headers = extra_media_response_headers(mime_type, download_filename);
    let headers = format!(
        "HTTP/1.1 {status_code} {status_text}\r\n\
         Content-Type: {mime_type}\r\n\
         Content-Length: {content_len}\r\n\
         Accept-Ranges: bytes\r\n\
         ETag: \"{etag}\"\r\n\
         Cache-Control: private, max-age=3600\r\n\
         Access-Control-Allow-Origin: *\r\n\
         {extra_headers}\
         {range_line}\
         Connection: close\r\n\r\n"
    );
    if stream.write_all(headers.as_bytes()).await.is_err() {
        return;
    }
    if method == HttpMethod::Head || content_len == 0 {
        return;
    }

    let Ok(mut file) = tokio::fs::File::open(path).await else {
        return;
    };
    if start > 0 && file.seek(std::io::SeekFrom::Start(start)).await.is_err() {
        return;
    }
    let mut remaining = content_len;
    let mut buf = vec![0u8; DISK_STREAM_BUF_BYTES];
    while remaining > 0 {
        let want = (remaining as usize).min(buf.len());
        match file.read(&mut buf[..want]).await {
            Ok(0) => break,
            Ok(read_n) => {
                if stream.write_all(&buf[..read_n]).await.is_err() {
                    break;
                }
                remaining = remaining.saturating_sub(read_n as u64);
            }
            Err(_) => break,
        }
    }
}

async fn serve_memory_bytes(
    stream: &mut TcpStream,
    method: HttpMethod,
    range_header: Option<&str>,
    bytes: &[u8],
    mime_type: &str,
    etag: &str,
    download_filename: Option<&str>,
) {
    let size_bytes = bytes.len() as u64;
    let (status_code, status_text, start, end) =
        match range_header.and_then(|h| parse_range_header(h, size_bytes)) {
            Some(Ok(r)) => (206u16, "Partial Content", r.start, r.end),
            Some(Err(())) => {
                let hdr = format!(
                    "HTTP/1.1 416 Range Not Satisfiable\r\n\
                 Content-Range: bytes */{size_bytes}\r\n\
                 Access-Control-Allow-Origin: *\r\n\
                 Connection: close\r\n\r\n"
                );
                let _ = stream.write_all(hdr.as_bytes()).await;
                return;
            }
            None => (200u16, "OK", 0u64, size_bytes.saturating_sub(1)),
        };
    let content_len = if size_bytes == 0 {
        0
    } else {
        end.saturating_sub(start).saturating_add(1)
    };
    let range_line = if status_code == 206 {
        format!("Content-Range: bytes {start}-{end}/{size_bytes}\r\n")
    } else {
        String::new()
    };
    let extra_headers = extra_media_response_headers(mime_type, download_filename);
    let headers = format!(
        "HTTP/1.1 {status_code} {status_text}\r\n\
         Content-Type: {mime_type}\r\n\
         Content-Length: {content_len}\r\n\
         Accept-Ranges: bytes\r\n\
         ETag: \"{etag}\"\r\n\
         Cache-Control: private, max-age=3600\r\n\
         Access-Control-Allow-Origin: *\r\n\
         {extra_headers}\
         {range_line}\
         Connection: close\r\n\r\n"
    );
    if stream.write_all(headers.as_bytes()).await.is_err() {
        return;
    }
    if method == HttpMethod::Head || content_len == 0 {
        return;
    }
    let slice = &bytes[start as usize..(end as usize + 1).min(bytes.len())];
    let _ = stream.write_all(slice).await;
}

#[allow(clippy::too_many_arguments)]
async fn serve_remote_media(
    stream: &mut TcpStream,
    method: HttpMethod,
    range_header: Option<&str>,
    server: &Arc<MediaServerState>,
    core: &Arc<OrbitAppCore>,
    ticket: &MediaTicket,
    cache_key: &str,
    download_filename: Option<&str>,
) {
    if server.is_legacy_fallback(&ticket.host_id) {
        serve_remote_legacy_fallback(
            stream,
            method,
            range_header,
            server,
            core,
            ticket,
            cache_key,
            download_filename,
        )
        .await;
        return;
    }

    let chunk_size_u64 = STREAM_CHUNK_BYTES as u64;
    let cached_meta = server
        .meta_cache
        .lock()
        .ok()
        .and_then(|g| g.get_fresh(cache_key));

    let (total_size, mime_type, etag, prefetched_chunk): (
        u64,
        String,
        String,
        Option<(u64, Vec<u8>)>,
    ) = if let Some(meta) = cached_meta {
        (meta.total_size, meta.mime_type, meta.etag, None)
    } else {
        // Align initial probe to a 1 MiB chunk boundary when possible so `<video>` moov probes
        // and image fetches populate `chunk_cache` in ONE RTT without wasted suffix bytes.
        let (probe_offset, probe_len) = match range_header.and_then(parse_range_hint) {
            Some((start, _)) => (
                (start / chunk_size_u64) * chunk_size_u64,
                STREAM_CHUNK_BYTES,
            ),
            None => {
                if method == HttpMethod::Head || range_header.is_some() {
                    // Suffix range (`bytes=-N`) or HEAD: minimal 4 KiB metadata probe.
                    (0, 4096)
                } else {
                    (0, STREAM_CHUNK_BYTES)
                }
            }
        };

        let first_chunk = fetch_remote_media_range(
            core,
            &ticket.host_id,
            &ticket.cwd,
            &ticket.path,
            probe_offset,
            probe_len,
            None,
        )
        .await;

        let first = match first_chunk {
            Ok(frame) => frame,
            Err((code, msg)) => {
                if code == "invalid_wire_message" {
                    server.mark_legacy_fallback(&ticket.host_id);
                    serve_remote_legacy_fallback(
                        stream,
                        method,
                        range_header,
                        server,
                        core,
                        ticket,
                        cache_key,
                        download_filename,
                    )
                    .await;
                    return;
                }
                let status = if code == "read_media_failed" {
                    404
                } else {
                    502
                };
                let text = if status == 404 {
                    "Not Found"
                } else {
                    "Bad Gateway"
                };
                let _ = write_simple_status(stream, status, text, &msg).await;
                return;
            }
        };

        let total = first.total_size_bytes;
        let mime = if first.mime_type.is_empty() {
            "application/octet-stream".to_string()
        } else {
            first.mime_type.clone()
        };
        let tag = first.etag.clone();
        if let Ok(mut mc) = server.meta_cache.lock() {
            mc.insert(
                cache_key.to_string(),
                RemoteMediaMeta {
                    mime_type: mime.clone(),
                    etag: tag.clone(),
                    total_size: total,
                    cached_at: Instant::now(),
                },
            );
        }
        let prefetched = if !first.data.is_empty()
            && (probe_len == STREAM_CHUNK_BYTES
                || first.offset_bytes + first.data.len() as u64 == total)
        {
            let chunk_idx = first.offset_bytes / chunk_size_u64;
            if let Ok(mut cc) = server.chunk_cache.lock() {
                cc.insert(
                    ChunkCacheKey {
                        cache_key: cache_key.to_string(),
                        etag: tag.clone(),
                        chunk_idx,
                    },
                    Arc::new(first.data.clone()),
                );
            }
            Some((first.offset_bytes, first.data))
        } else {
            None
        };
        (total, mime, tag, prefetched)
    };

    let (status_code, status_text, req_start, req_end) =
        match range_header.and_then(|h| parse_range_header(h, total_size)) {
            Some(Ok(r)) => (206u16, "Partial Content", r.start, r.end),
            Some(Err(())) => {
                let hdr = format!(
                    "HTTP/1.1 416 Range Not Satisfiable\r\n\
                 Content-Range: bytes */{total_size}\r\n\
                 Access-Control-Allow-Origin: *\r\n\
                 Connection: close\r\n\r\n"
                );
                let _ = stream.write_all(hdr.as_bytes()).await;
                return;
            }
            None => (200u16, "OK", 0u64, total_size.saturating_sub(1)),
        };

    let content_len = if total_size == 0 {
        0
    } else {
        req_end.saturating_sub(req_start).saturating_add(1)
    };
    let range_line = if status_code == 206 {
        format!("Content-Range: bytes {req_start}-{req_end}/{total_size}\r\n")
    } else {
        String::new()
    };
    let extra_headers = extra_media_response_headers(&mime_type, download_filename);
    let headers = format!(
        "HTTP/1.1 {status_code} {status_text}\r\n\
         Content-Type: {mime_type}\r\n\
         Content-Length: {content_len}\r\n\
         Accept-Ranges: bytes\r\n\
         ETag: \"{etag}\"\r\n\
         Cache-Control: private, max-age=3600\r\n\
         Access-Control-Allow-Origin: *\r\n\
         {extra_headers}\
         {range_line}\
         Connection: close\r\n\r\n"
    );
    if stream.write_all(headers.as_bytes()).await.is_err() {
        return;
    }
    if method == HttpMethod::Head || content_len == 0 {
        return;
    }

    let should_cache_whole =
        req_start == 0 && content_len == total_size && total_size <= MAX_CACHEABLE_FILE_BYTES;
    let mut cache_buf: Option<Vec<u8>> = if should_cache_whole {
        Some(Vec::with_capacity(total_size as usize))
    } else {
        None
    };

    let mut cursor = req_start;
    let end_exclusive = req_end.saturating_add(1).min(total_size);
    let first_chunk_idx = req_start / chunk_size_u64;
    let last_chunk_idx = end_exclusive.saturating_sub(1) / chunk_size_u64;

    type ChunkFetchFuture = std::pin::Pin<
        Box<dyn std::future::Future<Output = Result<(u64, Arc<Vec<u8>>), bool>> + Send>,
    >;

    // Sliding-window pipelined chunk fetcher (`PIPELINE_CONCURRENCY` x 1 MiB in flight).
    let mut next_schedule_idx = first_chunk_idx;
    let mut inflight: FuturesOrdered<ChunkFetchFuture> = FuturesOrdered::new();

    let schedule_chunk = |chunk_idx: u64,
                          prefetched: &Option<(u64, Vec<u8>)>,
                          server: &Arc<MediaServerState>,
                          core: &Arc<OrbitAppCore>,
                          ticket: &MediaTicket,
                          cache_key: &str,
                          etag: &str|
     -> ChunkFetchFuture {
        let chunk_offset = chunk_idx.saturating_mul(chunk_size_u64);
        if let Some((poff, pdata)) = prefetched
            && *poff == chunk_offset
        {
            let arc = Arc::new(pdata.clone());
            return Box::pin(async move { Ok((chunk_offset, arc)) });
        }
        let ck = ChunkCacheKey {
            cache_key: cache_key.to_string(),
            etag: etag.to_string(),
            chunk_idx,
        };
        if let Some(hit) = server.chunk_cache.lock().ok().and_then(|mut g| g.get(&ck)) {
            return Box::pin(async move { Ok((chunk_offset, hit)) });
        }
        let core_c = Arc::clone(core);
        let server_c = Arc::clone(server);
        let host_id = ticket.host_id.clone();
        let cwd = ticket.cwd.clone();
        let path = ticket.path.clone();
        let etag_c = etag.to_string();
        Box::pin(async move {
            let frame = fetch_remote_media_range(
                &core_c,
                &host_id,
                &cwd,
                &path,
                chunk_offset,
                STREAM_CHUNK_BYTES,
                Some(etag_c),
            )
            .await
            .map_err(|_| false)?;
            if frame.is_etag_mismatch() {
                return Err(true);
            }
            if frame.data.is_empty() {
                return Err(false);
            }
            let arc = Arc::new(frame.data);
            if let Ok(mut cc) = server_c.chunk_cache.lock() {
                cc.insert(ck, Arc::clone(&arc));
            }
            Ok((chunk_offset, arc))
        })
    };

    while next_schedule_idx <= last_chunk_idx && inflight.len() < PIPELINE_CONCURRENCY {
        inflight.push_back(schedule_chunk(
            next_schedule_idx,
            &prefetched_chunk,
            server,
            core,
            ticket,
            cache_key,
            &etag,
        ));
        next_schedule_idx += 1;
    }

    while let Some(res) = inflight.next().await {
        while next_schedule_idx <= last_chunk_idx && inflight.len() < PIPELINE_CONCURRENCY {
            inflight.push_back(schedule_chunk(
                next_schedule_idx,
                &prefetched_chunk,
                server,
                core,
                ticket,
                cache_key,
                &etag,
            ));
            next_schedule_idx += 1;
        }
        let (chunk_offset, data) = match res {
            Ok(pair) => pair,
            Err(etag_changed) => {
                if etag_changed && let Ok(mut mc) = server.meta_cache.lock() {
                    mc.remove(cache_key);
                }
                return;
            }
        };
        let chunk_end = chunk_offset.saturating_add(data.len() as u64);
        if chunk_end <= cursor {
            continue;
        }
        let slice_start = cursor.saturating_sub(chunk_offset) as usize;
        let slice_end = (end_exclusive.min(chunk_end).saturating_sub(chunk_offset)) as usize;
        if slice_start >= slice_end || slice_end > data.len() {
            return;
        }
        let bytes = &data[slice_start..slice_end];
        if stream.write_all(bytes).await.is_err() {
            return;
        }
        if let Some(ref mut cb) = cache_buf {
            cb.extend_from_slice(bytes);
        }
        cursor = cursor.saturating_add(bytes.len() as u64);
        if cursor >= end_exclusive {
            break;
        }
    }

    if let Some(full_bytes) = cache_buf
        && full_bytes.len() as u64 == total_size
    {
        if let Ok(mut mem) = server.mem_cache.lock() {
            mem.insert(
                cache_key.to_string(),
                Arc::new(CachedMediaBlob {
                    mime_type: mime_type.clone(),
                    etag: etag.clone(),
                    bytes: full_bytes.clone(),
                }),
            );
        }
        let server_bg = Arc::clone(server);
        let key_bg = cache_key.to_string();
        let mime_bg = mime_type;
        let etag_bg = etag;
        tokio::task::spawn_blocking(move || {
            server_bg.write_disk_cache_sync(&key_bg, &full_bytes, &mime_bg, &etag_bg);
        });
    }
}

#[allow(clippy::too_many_arguments)]
async fn serve_remote_legacy_fallback(
    stream: &mut TcpStream,
    method: HttpMethod,
    range_header: Option<&str>,
    server: &Arc<MediaServerState>,
    core: &Arc<OrbitAppCore>,
    ticket: &MediaTicket,
    cache_key: &str,
    download_filename: Option<&str>,
) {
    let req = ReadWorkspaceFileRequest {
        host_id: ticket.host_id.clone(),
        cwd: ticket.cwd.clone(),
        path: ticket.path.clone(),
        max_bytes: None,
        offset_bytes: None,
        expected_etag: None,
    };
    let file = match core.read_workspace_file_request_async(req).await {
        Ok(f) => f,
        Err(err) => {
            let _ = write_simple_status(stream, 404, "Not Found", &err).await;
            return;
        }
    };
    if file.truncated || file.content.is_empty() {
        let _ = write_simple_status(
            stream,
            413,
            "Payload Too Large",
            "Upgrade remote Orbit daemon for streaming >25 MiB media",
        )
        .await;
        return;
    }
    let raw_b64 = file.content;
    let decoded = tokio::task::spawn_blocking(move || {
        let trimmed = raw_b64.trim();
        let body = if let Some(rest) = trimmed.strip_prefix("data:")
            && let Some((_, b)) = rest.split_once(',')
        {
            b
        } else {
            trimmed
        };
        B64.decode(body)
    })
    .await
    .ok()
    .and_then(Result::ok);

    let Some(bytes) = decoded else {
        let _ = write_simple_status(stream, 502, "Bad Gateway", "invalid media payload").await;
        return;
    };
    let mime_type = file
        .mime_type
        .unwrap_or_else(|| "application/octet-stream".to_string());
    let etag = file.etag.unwrap_or_else(|| format!("{:x}", bytes.len()));

    serve_memory_bytes(
        stream,
        method,
        range_header,
        &bytes,
        &mime_type,
        &etag,
        download_filename,
    )
    .await;

    if let Ok(mut mem) = server.mem_cache.lock() {
        mem.insert(
            cache_key.to_string(),
            Arc::new(CachedMediaBlob {
                mime_type: mime_type.clone(),
                etag: etag.clone(),
                bytes: bytes.clone(),
            }),
        );
    }
    let server_bg = Arc::clone(server);
    let key_bg = cache_key.to_string();
    tokio::task::spawn_blocking(move || {
        server_bg.write_disk_cache_sync(&key_bg, &bytes, &mime_type, &etag);
    });
}

async fn fetch_remote_media_range(
    core: &Arc<OrbitAppCore>,
    host_id: &str,
    cwd: &str,
    path: &str,
    offset_bytes: u64,
    max_bytes: u32,
    expected_etag: Option<String>,
) -> Result<MediaBinaryFrame, (String, String)> {
    let session = core
        .connected_session_for_host(host_id)
        .ok_or_else(|| ("offline".to_string(), "host is offline".to_string()))?;
    let request_id = Uuid::new_v4();
    let msg = WireMessage::ReadMediaRange {
        request_id,
        cwd: cwd.to_string(),
        path: path.to_string(),
        offset_bytes,
        max_bytes,
        expected_etag,
    };
    session
        .request_media_range(msg, request_id, MEDIA_RANGE_TIMEOUT)
        .await
}

fn parse_range_hint(raw: &str) -> Option<(u64, Option<u64>)> {
    let spec = raw.trim().strip_prefix("bytes=")?;
    let first = spec.split(',').next()?.trim();
    let (start_s, end_s) = first.split_once('-')?;
    if start_s.is_empty() {
        return None;
    }
    let start: u64 = start_s.trim().parse().ok()?;
    let end = if end_s.trim().is_empty() {
        None
    } else {
        end_s.trim().parse().ok()
    };
    Some((start, end))
}

async fn write_simple_status(stream: &mut TcpStream, code: u16, reason: &str, body: &str) {
    let resp = format!(
        "HTTP/1.1 {code} {reason}\r\n\
         Content-Type: text/plain; charset=utf-8\r\n\
         Content-Length: {}\r\n\
         Access-Control-Allow-Origin: *\r\n\
         Connection: close\r\n\r\n{body}",
        body.len()
    );
    let _ = stream.write_all(resp.as_bytes()).await;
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

fn compute_cache_key(host_id: &str, cwd: &str, path: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(host_id.as_bytes());
    hasher.update([0u8]);
    hasher.update(cwd.as_bytes());
    hasher.update([0u8]);
    hasher.update(path.as_bytes());
    let digest = hasher.finalize();
    let mut hex = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{b:02x}");
    }
    hex
}

fn evict_disk_cache_if_needed(dir: &Path) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    let mut files: Vec<(PathBuf, u64, SystemTime)> = Vec::new();
    let mut total = 0u64;
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("bin") {
            continue;
        }
        if let Ok(meta) = entry.metadata() {
            let len = meta.len();
            let modified = meta.modified().unwrap_or(UNIX_EPOCH);
            total = total.saturating_add(len);
            files.push((path, len, modified));
        }
    }
    if total <= DISK_CACHE_BUDGET_BYTES {
        return;
    }
    files.sort_by_key(|(_, _, modified)| *modified);
    for (bin_path, len, _) in files {
        if total <= (DISK_CACHE_BUDGET_BYTES * 3) / 4 {
            break;
        }
        let _ = std::fs::remove_file(&bin_path);
        let meta_path = bin_path.with_extension("meta");
        let _ = std::fs::remove_file(meta_path);
        total = total.saturating_sub(len);
    }
}

fn unix_ms_now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

impl MediaServerState {
    /// Stream a local, remote (via pipelined `ReadMediaRange` with `ReadWorkspaceFile` fallback),
    /// `data:`, or external `http(s)://` media/workspace file directly to `dest_path` on the local
    /// machine using atomic temp-file write + rename. Returns total bytes written.
    pub(crate) async fn download_media_to_local_file(
        self: &Arc<Self>,
        core: &Arc<OrbitAppCore>,
        host_id: &str,
        cwd: &str,
        raw_path: &str,
        dest_path: &Path,
    ) -> Result<u64, String> {
        let normalized = orbit_protocol::media::normalize_media_path_input(raw_path);
        let trimmed = normalized.trim();
        if trimmed.is_empty() {
            return Err("download path cannot be empty".to_string());
        }
        let parent = dest_path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or_else(|| Path::new("."));
        tokio::fs::create_dir_all(parent)
            .await
            .map_err(|e| format!("failed to prepare destination folder: {e}"))?;

        let tmp_name = format!(
            ".{}.orbit-dl-{}.tmp",
            dest_path
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("file"),
            Uuid::new_v4().simple()
        );
        let tmp_path = parent.join(tmp_name);

        let write_result = self
            .stream_source_into_tmp(core, host_id, cwd, trimmed, &tmp_path)
            .await;

        match write_result {
            Ok(written) => {
                let mut renamed = Err(std::io::Error::other("rename not attempted"));
                let attempts = if cfg!(windows) { 5 } else { 1 };
                for attempt in 0..attempts {
                    match tokio::fs::rename(&tmp_path, dest_path).await {
                        Ok(()) => {
                            renamed = Ok(());
                            break;
                        }
                        Err(e) => {
                            let retryable = cfg!(windows)
                                && matches!(e.raw_os_error(), Some(5 | 32 | 33))
                                && attempt + 1 < attempts;
                            if retryable {
                                tokio::time::sleep(Duration::from_millis(
                                    25 * (attempt as u64 + 1),
                                ))
                                .await;
                                continue;
                            }
                            renamed = Err(e);
                            break;
                        }
                    }
                }
                if let Err(e) = renamed {
                    let _ = tokio::fs::remove_file(&tmp_path).await;
                    return Err(format!("failed to finalize downloaded file: {e}"));
                }
                Ok(written)
            }
            Err(err) => {
                let _ = tokio::fs::remove_file(&tmp_path).await;
                Err(err)
            }
        }
    }

    async fn stream_source_into_tmp(
        self: &Arc<Self>,
        core: &Arc<OrbitAppCore>,
        host_id: &str,
        cwd: &str,
        trimmed: &str,
        tmp_path: &Path,
    ) -> Result<u64, String> {
        let lower = trimmed.to_ascii_lowercase();
        if lower.starts_with("data:") {
            let bytes = decode_data_uri_bytes(trimmed)?;
            tokio::fs::write(tmp_path, &bytes)
                .await
                .map_err(|e| format!("failed to write file: {e}"))?;
            return Ok(bytes.len() as u64);
        }

        if lower.starts_with("https://") || lower.starts_with("http://") {
            let client = reqwest::Client::builder()
                .timeout(Duration::from_secs(300))
                .build()
                .map_err(|e| format!("failed to initialize HTTP client: {e}"))?;
            let mut resp = client
                .get(trimmed)
                .send()
                .await
                .map_err(|e| format!("download request failed: {e}"))?;
            if !resp.status().is_success() {
                return Err(format!("download failed with HTTP {}", resp.status()));
            }
            if let Some(len) = resp.content_length()
                && len > MAX_MEDIA_STREAM_FILE_BYTES
            {
                return Err("remote file exceeds 2 GiB download limit".to_string());
            }
            let mut file = tokio::fs::File::create(tmp_path)
                .await
                .map_err(|e| format!("failed to create target file: {e}"))?;
            let mut written: u64 = 0;
            while let Some(chunk) = resp
                .chunk()
                .await
                .map_err(|e| format!("download stream error: {e}"))?
            {
                written = written.saturating_add(chunk.len() as u64);
                if written > MAX_MEDIA_STREAM_FILE_BYTES {
                    return Err("remote file exceeds 2 GiB download limit".to_string());
                }
                file.write_all(&chunk)
                    .await
                    .map_err(|e| format!("failed to write downloaded bytes: {e}"))?;
            }
            file.flush()
                .await
                .map_err(|e| format!("failed to flush target file: {e}"))?;
            return Ok(written);
        }

        // Local host: direct authorized disk copy (media fast-path or generic workspace file fallback).
        if core.is_host_local(host_id) {
            if let Ok(local) = core
                .resolve_local_media_file_async(host_id, cwd, trimmed)
                .await
            {
                let copied = tokio::fs::copy(&local.canonical_path, tmp_path)
                    .await
                    .map_err(|e| format!("failed to copy local file: {e}"))?;
                return Ok(copied);
            }
            return write_workspace_file_fallback(core, host_id, cwd, trimmed, tmp_path).await;
        }

        // Remote host: hit RAM/disk cache first for instant 0-RTT download.
        let cache_key = compute_cache_key(host_id, cwd, trimmed);
        if let Some(blob) = self.mem_cache.lock().ok().and_then(|g| g.get(&cache_key)) {
            tokio::fs::write(tmp_path, &blob.bytes)
                .await
                .map_err(|e| format!("failed to write cached media: {e}"))?;
            return Ok(blob.bytes.len() as u64);
        }
        if let Some((bin_path, _meta)) = self.read_disk_cache_meta(&cache_key).await {
            let copied = tokio::fs::copy(&bin_path, tmp_path)
                .await
                .map_err(|e| format!("failed to copy cached media: {e}"))?;
            return Ok(copied);
        }

        // Remote host: pipelined 1 MiB binary Range streaming (`ReadMediaRange`), falling back
        // to `ReadWorkspaceFile` for non-media files or legacy daemons.
        if !self.is_legacy_fallback(host_id) {
            match fetch_remote_media_range(core, host_id, cwd, trimmed, 0, STREAM_CHUNK_BYTES, None)
                .await
            {
                Ok(first) => {
                    let total_size = first.total_size_bytes;
                    let etag = first.etag.clone();
                    let mime_type = first.mime_type.clone();
                    let chunk_size_u64 = STREAM_CHUNK_BYTES as u64;
                    let mut file = tokio::fs::File::create(tmp_path)
                        .await
                        .map_err(|e| format!("failed to create target file: {e}"))?;
                    if !first.data.is_empty() {
                        file.write_all(&first.data)
                            .await
                            .map_err(|e| format!("failed to write chunk: {e}"))?;
                    }
                    let mut written = first.data.len() as u64;
                    if !first.is_eof() && written < total_size {
                        let first_next_idx = (written / chunk_size_u64).max(1);
                        let last_idx = total_size.saturating_sub(1) / chunk_size_u64;
                        let mut next_idx = first_next_idx;
                        type DownloadChunkFuture = std::pin::Pin<
                            Box<dyn std::future::Future<Output = Result<Vec<u8>, String>> + Send>,
                        >;
                        let mut inflight: FuturesOrdered<DownloadChunkFuture> =
                            FuturesOrdered::new();

                        let schedule = |chunk_idx: u64,
                                        server: &Arc<MediaServerState>,
                                        core: &Arc<OrbitAppCore>,
                                        host_id: &str,
                                        cwd: &str,
                                        path: &str,
                                        cache_key: &str,
                                        etag: &str| {
                            let offset = chunk_idx.saturating_mul(chunk_size_u64);
                            let ck = ChunkCacheKey {
                                cache_key: cache_key.to_string(),
                                etag: etag.to_string(),
                                chunk_idx,
                            };
                            if let Some(hit) =
                                server.chunk_cache.lock().ok().and_then(|mut g| g.get(&ck))
                            {
                                return Box::pin(async move { Ok((*hit).clone()) })
                                    as std::pin::Pin<
                                        Box<
                                            dyn std::future::Future<
                                                    Output = Result<Vec<u8>, String>,
                                                > + Send,
                                        >,
                                    >;
                            }
                            let core_c = Arc::clone(core);
                            let server_c = Arc::clone(server);
                            let hid = host_id.to_string();
                            let cwd_c = cwd.to_string();
                            let path_c = path.to_string();
                            let etag_c = etag.to_string();
                            Box::pin(async move {
                                let frame = fetch_remote_media_range(
                                    &core_c,
                                    &hid,
                                    &cwd_c,
                                    &path_c,
                                    offset,
                                    STREAM_CHUNK_BYTES,
                                    Some(etag_c),
                                )
                                .await
                                .map_err(|(_, msg)| msg)?;
                                if frame.is_etag_mismatch() {
                                    return Err(
                                        "remote file changed while downloading; please retry"
                                            .to_string(),
                                    );
                                }
                                let arc = Arc::new(frame.data.clone());
                                if let Ok(mut cc) = server_c.chunk_cache.lock() {
                                    cc.insert(ck, arc);
                                }
                                Ok(frame.data)
                            })
                        };

                        while next_idx <= last_idx && inflight.len() < PIPELINE_CONCURRENCY {
                            inflight.push_back(schedule(
                                next_idx, self, core, host_id, cwd, trimmed, &cache_key, &etag,
                            ));
                            next_idx += 1;
                        }
                        while let Some(res) = inflight.next().await {
                            while next_idx <= last_idx && inflight.len() < PIPELINE_CONCURRENCY {
                                inflight.push_back(schedule(
                                    next_idx, self, core, host_id, cwd, trimmed, &cache_key, &etag,
                                ));
                                next_idx += 1;
                            }
                            let bytes = res?;
                            if !bytes.is_empty() {
                                file.write_all(&bytes)
                                    .await
                                    .map_err(|e| format!("failed to write chunk: {e}"))?;
                                written = written.saturating_add(bytes.len() as u64);
                            }
                        }
                    }
                    file.flush()
                        .await
                        .map_err(|e| format!("failed to flush file: {e}"))?;
                    if total_size > 0
                        && total_size <= MAX_CACHEABLE_FILE_BYTES
                        && written == total_size
                    {
                        let server_bg = Arc::clone(self);
                        let key_bg = cache_key;
                        let tmp_copy = tmp_path.to_path_buf();
                        if let Ok(full_bytes) = tokio::fs::read(&tmp_copy).await {
                            if let Ok(mut mem) = server_bg.mem_cache.lock() {
                                mem.insert(
                                    key_bg.clone(),
                                    Arc::new(CachedMediaBlob {
                                        mime_type: mime_type.clone(),
                                        etag: etag.clone(),
                                        bytes: full_bytes.clone(),
                                    }),
                                );
                            }
                            tokio::task::spawn_blocking(move || {
                                server_bg.write_disk_cache_sync(
                                    &key_bg,
                                    &full_bytes,
                                    &mime_type,
                                    &etag,
                                );
                            });
                        }
                    }
                    return Ok(written);
                }
                Err((code, _)) if code == "invalid_wire_message" => {
                    self.mark_legacy_fallback(host_id);
                }
                Err((code, _)) if code == "read_media_failed" => {
                    // Non-media workspace file (e.g. .md/.json/.zip): fall back to ReadWorkspaceFile.
                }
                Err((_, msg)) => return Err(msg),
            }
        }

        write_workspace_file_fallback(core, host_id, cwd, trimmed, tmp_path).await
    }
}

fn decode_data_uri_bytes(uri: &str) -> Result<Vec<u8>, String> {
    let rest = uri
        .strip_prefix("data:")
        .ok_or_else(|| "invalid data URI".to_string())?;
    let (meta, body) = rest
        .split_once(',')
        .ok_or_else(|| "malformed data URI".to_string())?;
    if meta.to_ascii_lowercase().contains(";base64") {
        B64.decode(body.trim())
            .map_err(|e| format!("invalid base64 data URI: {e}"))
    } else {
        Ok(orbit_protocol::media::normalize_media_path_input(body).into_bytes())
    }
}

async fn write_workspace_file_fallback(
    core: &Arc<OrbitAppCore>,
    host_id: &str,
    cwd: &str,
    path: &str,
    tmp_path: &Path,
) -> Result<u64, String> {
    let file = core
        .read_workspace_file_request_async(ReadWorkspaceFileRequest {
            host_id: host_id.to_string(),
            cwd: cwd.to_string(),
            path: path.to_string(),
            max_bytes: None,
            offset_bytes: None,
            expected_etag: None,
        })
        .await?;
    if file.truncated && file.content.is_empty() {
        return Err("file exceeds legacy inline transfer limit; upgrade remote daemon".to_string());
    }
    let is_base64_payload = matches!(
        file.content_kind.as_str(),
        "image" | "pdf" | "audio" | "video" | "binary"
    );
    let bytes = if is_base64_payload {
        let trimmed = file.content.trim();
        let body = if let Some(rest) = trimmed.strip_prefix("data:")
            && let Some((_, b)) = rest.split_once(',')
        {
            b
        } else {
            trimmed
        };
        B64.decode(body)
            .map_err(|e| format!("failed to decode binary file payload: {e}"))?
    } else {
        file.content.into_bytes()
    };
    tokio::fs::write(tmp_path, &bytes)
        .await
        .map_err(|e| format!("failed to write downloaded file: {e}"))?;
    Ok(bytes.len() as u64)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_range_header_handles_open_closed_suffix_and_invalid() {
        assert_eq!(
            parse_range_header("bytes=0-10", 100),
            Some(Ok(ByteRange { start: 0, end: 10 }))
        );
        assert_eq!(
            parse_range_header("bytes=50-", 100),
            Some(Ok(ByteRange { start: 50, end: 99 }))
        );
        assert_eq!(
            parse_range_header("bytes=-16", 100),
            Some(Ok(ByteRange { start: 84, end: 99 }))
        );
        assert_eq!(
            parse_range_header("bytes=0-9999", 100),
            Some(Ok(ByteRange { start: 0, end: 99 }))
        );
        assert_eq!(parse_range_header("bytes=100-120", 100), Some(Err(())));
        assert_eq!(parse_range_header("bytes=20-10", 100), Some(Err(())));
    }

    #[test]
    fn resolve_media_url_passes_through_http_and_deduplicates_local_tickets() {
        let core = OrbitAppCore::open_in_memory().expect("core");
        let ext = core
            .resolve_media_url("h1", "/repo", "https://example.com/a.png")
            .expect("external url");
        assert_eq!(ext.url, "https://example.com/a.png");
        assert_eq!(ext.modality, "image");
        assert_eq!(ext.mime_type, "image/png");

        let u1 = core
            .resolve_media_url("h1", "/repo", "shots/demo.mp4")
            .expect("media url 1");
        let u2 = core
            .resolve_media_url("h1", "/repo", "shots/demo.mp4")
            .expect("media url 2");
        assert_eq!(u1.url, u2.url);
        assert!(u1.url.starts_with("http://127.0.0.1:"));
        assert!(u1.url.ends_with("/demo.mp4"));
        assert_eq!(u1.modality, "video");
        assert_eq!(u1.mime_type, "video/mp4");
    }

    #[test]
    fn resolve_media_url_normalizes_file_uri_and_passes_through_data_uri() {
        let core = OrbitAppCore::open_in_memory().expect("core");
        let data = core
            .resolve_media_url("h1", "/repo", "data:image/png;base64,iVBORw0KGgo=")
            .expect("data uri");
        assert_eq!(data.url, "data:image/png;base64,iVBORw0KGgo=");
        assert_eq!(data.modality, "image");
        assert_eq!(data.mime_type, "image/png");

        let from_file_uri = core
            .resolve_media_url("h1", "/repo", "file:///repo/clips/my%20demo.mp4")
            .expect("file uri");
        let from_plain = core
            .resolve_media_url("h1", "/repo", "/repo/clips/my demo.mp4")
            .expect("plain path");
        assert_eq!(from_file_uri.url, from_plain.url);
        assert_eq!(from_file_uri.modality, "video");
    }

    #[test]
    fn chunk_lru_cache_tracks_hits_and_evicts_oldest_under_budget() {
        let mut cache = ChunkLruCache::with_budget(10);
        let k1 = ChunkCacheKey {
            cache_key: "c".into(),
            etag: "e1".into(),
            chunk_idx: 0,
        };
        let k2 = ChunkCacheKey {
            cache_key: "c".into(),
            etag: "e1".into(),
            chunk_idx: 1,
        };
        let k3 = ChunkCacheKey {
            cache_key: "c".into(),
            etag: "e1".into(),
            chunk_idx: 2,
        };
        cache.insert(k1.clone(), Arc::new(vec![1u8; 5]));
        cache.insert(k2.clone(), Arc::new(vec![2u8; 5]));
        // Touch k1 so k2 becomes least-recently-used
        assert_eq!(cache.get(&k1).as_deref(), Some(&vec![1u8; 5]));
        // Inserting k3 (5 bytes) must evict k2 while preserving k1
        cache.insert(k3.clone(), Arc::new(vec![3u8; 5]));
        assert!(cache.get(&k2).is_none());
        assert_eq!(cache.get(&k1).as_deref(), Some(&vec![1u8; 5]));
        assert_eq!(cache.get(&k3).as_deref(), Some(&vec![3u8; 5]));
    }

    #[tokio::test]
    async fn download_media_to_local_file_supports_data_uri_atomically() {
        let core = OrbitAppCore::open_in_memory().expect("core");
        let dir = std::env::temp_dir().join(format!("orbit-dl-test-{}", Uuid::new_v4().simple()));
        let dest = dir.join("nested").join("hello.png");
        let payload = b"\x89PNG\r\n\x1a\nhello-orbit";
        let uri = format!("data:image/png;base64,{}", B64.encode(payload));

        let written = core
            .download_media_to_local_path_async("local", "~", &uri, &dest)
            .await
            .expect("download data uri");
        assert_eq!(written, payload.len() as u64);
        let saved = tokio::fs::read(&dest).await.expect("read saved");
        assert_eq!(saved, payload);

        // Verify no leftover atomic temp files remain in destination directory
        let mut entries = tokio::fs::read_dir(dest.parent().expect("parent"))
            .await
            .expect("read dir");
        let mut names = Vec::new();
        while let Some(e) = entries.next_entry().await.expect("entry") {
            names.push(e.file_name().to_string_lossy().to_string());
        }
        assert_eq!(names, vec!["hello.png".to_string()]);
        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    #[tokio::test]
    async fn serve_memory_bytes_sets_download_disposition_and_svg_sandbox_csp() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind");
        let addr = listener.local_addr().expect("addr");
        let server_task = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.expect("accept");
            serve_memory_bytes(
                &mut stream,
                HttpMethod::Get,
                None,
                b"<svg xmlns='http://www.w3.org/2000/svg'/>",
                "image/svg+xml",
                "etag-1",
                Some("diagram.svg"),
            )
            .await;
        });

        let mut client = tokio::net::TcpStream::connect(addr).await.expect("connect");
        let mut raw = Vec::new();
        tokio::io::AsyncReadExt::read_to_end(&mut client, &mut raw)
            .await
            .expect("read");
        server_task.await.expect("join");
        let text = String::from_utf8_lossy(&raw);
        assert!(text.contains("200 OK"));
        assert!(text.contains("Content-Disposition: attachment; filename=\"diagram.svg\""));
        assert!(text.contains(
            "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; sandbox"
        ));
    }
}
