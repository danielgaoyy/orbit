//! Loopback-only HTTP/1.1 Range media server & bounded content-addressed disk cache shared
//! across Desktop (Tauri WebView), iOS (`AVPlayer`/ImageIO), Android (`MediaPlayer`/Bitmap),
//! and HarmonyOS (`Image`/`Video`).
//!
//! Eliminates Base64 +33% inflation, wasted Zstd compression, WebSocket HoL blocking,
//! main-thread JS decoding, mobile thumbnail-vs-lightbox double-fetching, and the 25 MiB video cap.

use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, Weak};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use orbit_protocol::{
    DEFAULT_MEDIA_RANGE_CHUNK_BYTES, MAX_MEDIA_RANGE_CHUNK_BYTES, MediaBinaryFrame, WireMessage,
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
        let trimmed_path = path.trim();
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

        // External HTTP(S) URLs pass through directly without wrapping in loopback proxy.
        let lower = trimmed_path.to_ascii_lowercase();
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
    let path_only = raw_target.split('?').next().unwrap_or(raw_target);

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
    )
    .await;
}

async fn serve_local_file(
    stream: &mut TcpStream,
    method: HttpMethod,
    range_header: Option<&str>,
    path: &Path,
    size_bytes: u64,
    mime_type: &str,
    etag: &str,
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
    let headers = format!(
        "HTTP/1.1 {status_code} {status_text}\r\n\
         Content-Type: {mime_type}\r\n\
         Content-Length: {content_len}\r\n\
         Accept-Ranges: bytes\r\n\
         ETag: \"{etag}\"\r\n\
         Cache-Control: private, max-age=3600\r\n\
         Access-Control-Allow-Origin: *\r\n\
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
    let headers = format!(
        "HTTP/1.1 {status_code} {status_text}\r\n\
         Content-Type: {mime_type}\r\n\
         Content-Length: {content_len}\r\n\
         Accept-Ranges: bytes\r\n\
         ETag: \"{etag}\"\r\n\
         Cache-Control: private, max-age=3600\r\n\
         Access-Control-Allow-Origin: *\r\n\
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

async fn serve_remote_media(
    stream: &mut TcpStream,
    method: HttpMethod,
    range_header: Option<&str>,
    server: &Arc<MediaServerState>,
    core: &Arc<OrbitAppCore>,
    ticket: &MediaTicket,
    cache_key: &str,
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
        )
        .await;
        return;
    }

    // Parse an initial hint for offset/len if a bounded Range header was provided so we fetch
    // the exact requested window in ONE RTT (critical for AVPlayer / <video> moov-box probes!).
    let (probe_offset, probe_len) = match range_header.and_then(parse_range_hint) {
        Some((start, Some(end))) => {
            let want = end
                .saturating_sub(start)
                .saturating_add(1)
                .clamp(4096, MAX_MEDIA_RANGE_CHUNK_BYTES as u64) as u32;
            (start, want)
        }
        Some((start, None)) => (start, DEFAULT_MEDIA_RANGE_CHUNK_BYTES),
        None => {
            if method == HttpMethod::Head {
                (0, 4096)
            } else {
                (0, DEFAULT_MEDIA_RANGE_CHUNK_BYTES)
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

    let total_size = first.total_size_bytes;
    let mime_type = if first.mime_type.is_empty() {
        "application/octet-stream".to_string()
    } else {
        first.mime_type.clone()
    };
    let etag = first.etag.clone();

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
    let headers = format!(
        "HTTP/1.1 {status_code} {status_text}\r\n\
         Content-Type: {mime_type}\r\n\
         Content-Length: {content_len}\r\n\
         Accept-Ranges: bytes\r\n\
         ETag: \"{etag}\"\r\n\
         Cache-Control: private, max-age=3600\r\n\
         Access-Control-Allow-Origin: *\r\n\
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
    let mut end_exclusive = req_end.saturating_add(1);
    if end_exclusive > total_size {
        end_exclusive = total_size;
    }

    // Consume any overlapping bytes from our initial `first` probe frame before fetching more.
    if first.offset_bytes <= cursor {
        let first_end = first.offset_bytes.saturating_add(first.data.len() as u64);
        if first_end > cursor {
            let slice_start = (cursor - first.offset_bytes) as usize;
            let slice_end = (end_exclusive.min(first_end) - first.offset_bytes) as usize;
            let bytes = &first.data[slice_start..slice_end];
            if stream.write_all(bytes).await.is_err() {
                return;
            }
            if let Some(ref mut cb) = cache_buf {
                cb.extend_from_slice(bytes);
            }
            cursor = cursor.saturating_add(bytes.len() as u64);
        }
    }

    while cursor < end_exclusive {
        let remaining = end_exclusive - cursor;
        let chunk_want = remaining.min(DEFAULT_MEDIA_RANGE_CHUNK_BYTES as u64) as u32;
        let next = fetch_remote_media_range(
            core,
            &ticket.host_id,
            &ticket.cwd,
            &ticket.path,
            cursor,
            chunk_want,
            Some(etag.clone()),
        )
        .await;
        let Ok(frame) = next else {
            return;
        };
        if frame.is_etag_mismatch() || frame.data.is_empty() {
            return;
        }
        let take_len = (remaining as usize).min(frame.data.len());
        let bytes = &frame.data[..take_len];
        if stream.write_all(bytes).await.is_err() {
            return;
        }
        if let Some(ref mut cb) = cache_buf {
            cb.extend_from_slice(bytes);
        }
        cursor = cursor.saturating_add(take_len as u64);
        if frame.is_eof() {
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

async fn serve_remote_legacy_fallback(
    stream: &mut TcpStream,
    method: HttpMethod,
    range_header: Option<&str>,
    server: &Arc<MediaServerState>,
    core: &Arc<OrbitAppCore>,
    ticket: &MediaTicket,
    cache_key: &str,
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

    serve_memory_bytes(stream, method, range_header, &bytes, &mime_type, &etag).await;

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
}
