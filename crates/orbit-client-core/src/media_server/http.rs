use std::path::Path;
use std::sync::{Arc, Weak};
use std::time::{Duration, Instant};

use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use futures_util::stream::StreamExt;
use orbit_protocol::MediaPreviewKind;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncSeekExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};

use crate::app_core::OrbitAppCore;
use crate::contract::ReadWorkspaceFileRequest;

use super::cache::{RemoteMediaMeta, compute_variant_cache_key};
use super::remote::{
    ChunkReadError, MediaChunk, RemoteMedia, RemoteMediaMode, STREAM_CHUNK_BYTES, StreamCancelGuard,
};
use super::{MediaServerState, MediaTicket, sanitize_url_filename};

const MAX_HTTP_HEADER_BYTES: usize = 16 * 1024;
const DISK_STREAM_BUF_BYTES: usize = 64 * 1024;
const MAX_KEEPALIVE_REQUESTS: usize = 128;
const KEEPALIVE_IDLE_TIMEOUT: Duration = Duration::from_secs(15);

pub(super) async fn accept_loop(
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
pub(super) enum HttpMethod {
    Get,
    Head,
    Options,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct ByteRange {
    pub(super) start: u64,
    pub(super) end: u64, // inclusive
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct ParsedMediaQuery {
    pub(super) force_download: bool,
    pub(super) preview_kind: Option<MediaPreviewKind>,
}

impl ParsedMediaQuery {
    pub(super) fn parse(query_str: Option<&str>) -> Self {
        let Some(q) = query_str else {
            return Self {
                force_download: false,
                preview_kind: None,
            };
        };
        let mut force_download = false;
        let mut want_preview = false;
        let mut want_poster = false;
        let mut want_fast_stream = false;
        let mut width: Option<u32> = None;
        let mut quality: Option<u8> = None;

        for pair in q.split('&') {
            if pair.is_empty() {
                continue;
            }
            let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
            match k {
                "download" => {
                    if matches!(v, "" | "1" | "true") {
                        force_download = true;
                    }
                }
                "preview" => {
                    if matches!(v, "" | "1" | "true") {
                        want_preview = true;
                    }
                }
                "poster" => {
                    if matches!(v, "" | "1" | "true") {
                        want_poster = true;
                    }
                }
                "stream" => {
                    if v.eq_ignore_ascii_case("preview") || v.eq_ignore_ascii_case("fast") {
                        want_fast_stream = true;
                    }
                }
                "w" | "max_edge" => {
                    if let Ok(parsed) = v.parse::<u32>() {
                        width = Some(parsed);
                    }
                }
                "q" | "quality" => {
                    if let Ok(parsed) = v.parse::<u8>() {
                        quality = Some(parsed);
                    }
                }
                _ => {}
            }
        }

        let preview_kind = if force_download {
            None
        } else if want_poster {
            Some(MediaPreviewKind::VideoPoster {
                max_edge: width.unwrap_or(960).clamp(160, 1600),
            })
        } else if want_fast_stream {
            Some(MediaPreviewKind::VideoFastStream)
        } else if want_preview {
            Some(MediaPreviewKind::ImageThumbnail {
                max_edge: width.unwrap_or(1280).clamp(128, 2560),
                quality: quality.unwrap_or(82).clamp(50, 92),
            })
        } else {
            None
        };

        Self {
            force_download,
            preview_kind,
        }
    }

    fn cache_variant_tag(kind: Option<MediaPreviewKind>) -> String {
        match kind {
            None => String::new(),
            Some(MediaPreviewKind::ImageThumbnail { max_edge, quality }) => {
                format!("preview:{max_edge}:{quality}")
            }
            Some(MediaPreviewKind::VideoPoster { max_edge }) => format!("poster:{max_edge}"),
            Some(MediaPreviewKind::VideoFastStream) => "stream:preview".to_string(),
        }
    }
}

pub(super) fn parse_range_header(raw: &str, total_size: u64) -> Option<Result<ByteRange, ()>> {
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
    mut stream: TcpStream,
    expected_token: &str,
    server: Arc<MediaServerState>,
    core: Arc<OrbitAppCore>,
) {
    for req_idx in 0..MAX_KEEPALIVE_REQUESTS {
        let read_timeout = if req_idx == 0 {
            Duration::from_secs(5)
        } else {
            KEEPALIVE_IDLE_TIMEOUT
        };

        let mut reader = BufReader::new(&mut stream);
        let mut request_line = String::new();
        let Ok(n) = tokio::time::timeout(read_timeout, reader.read_line(&mut request_line))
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
                drop(reader);
                let _ =
                    write_simple_status(&mut stream, 405, "Method Not Allowed", "", false).await;
                return;
            }
        };
        let raw_target = parts.next().unwrap_or("");
        let http_version = parts.next().unwrap_or("HTTP/1.1");
        let (path_only, query_str) = match raw_target.split_once('?') {
            Some((p, q)) => (p, Some(q)),
            None => (raw_target, None),
        };
        let parsed_query = ParsedMediaQuery::parse(query_str);

        let mut range_header: Option<String> = None;
        let mut client_wants_close = !http_version.eq_ignore_ascii_case("HTTP/1.1");
        let mut header_bytes = request_line.len();
        loop {
            let mut line = String::new();
            let Ok(read_n) =
                tokio::time::timeout(Duration::from_secs(5), reader.read_line(&mut line))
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
                drop(reader);
                let _ = write_simple_status(
                    &mut stream,
                    431,
                    "Request Header Fields Too Large",
                    "",
                    false,
                )
                .await;
                return;
            }
            if let Some((k, v)) = line.split_once(':') {
                let key = k.trim();
                let val = v.trim();
                if key.eq_ignore_ascii_case("range") {
                    range_header = Some(val.to_string());
                } else if key.eq_ignore_ascii_case("connection") {
                    if val.eq_ignore_ascii_case("close") {
                        client_wants_close = true;
                    } else if val.eq_ignore_ascii_case("keep-alive") {
                        client_wants_close = false;
                    }
                }
            }
        }
        // Only keep alive if no pipelined unread bytes remain in BufReader (we drop reader cleanly).
        let keep_alive = !client_wants_close
            && req_idx + 1 < MAX_KEEPALIVE_REQUESTS
            && reader.buffer().is_empty();
        drop(reader);

        let conn_ok = handle_single_request(
            &mut stream,
            method,
            path_only,
            parsed_query,
            range_header.as_deref(),
            keep_alive,
            expected_token,
            &server,
            &core,
        )
        .await;

        if !keep_alive || !conn_ok {
            return;
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn handle_single_request(
    stream: &mut TcpStream,
    method: HttpMethod,
    path_only: &str,
    parsed_query: ParsedMediaQuery,
    range_header: Option<&str>,
    keep_alive: bool,
    expected_token: &str,
    server: &Arc<MediaServerState>,
    core: &Arc<OrbitAppCore>,
) -> bool {
    if method == HttpMethod::Options {
        let conn_hdr = connection_header_value(keep_alive);
        let resp = format!(
            "HTTP/1.1 204 No Content\r\n\
             Access-Control-Allow-Origin: *\r\n\
             Access-Control-Allow-Methods: GET, HEAD, OPTIONS\r\n\
             Access-Control-Allow-Headers: Range\r\n\
             Connection: {conn_hdr}\r\n\r\n"
        );
        return stream.write_all(resp.as_bytes()).await.is_ok();
    }

    // Parse `/m/<token>/<ticket_id>/<filename>`
    let Some(rest) = path_only.strip_prefix("/m/") else {
        return write_simple_status(stream, 404, "Not Found", "not found", keep_alive).await;
    };
    let mut segs = rest.splitn(3, '/');
    let req_token = segs.next().unwrap_or("");
    let ticket_id = segs.next().unwrap_or("");
    if req_token.len() != expected_token.len() || req_token != expected_token {
        return write_simple_status(stream, 403, "Forbidden", "forbidden", keep_alive).await;
    }
    let Some(ticket) = server.lookup_ticket(ticket_id) else {
        return write_simple_status(stream, 404, "Not Found", "ticket not found", keep_alive).await;
    };
    let download_name = parsed_query
        .force_download
        .then(|| sanitize_url_filename(&ticket.path));

    // 1. Local host fast-path: direct authorized disk I/O with zero Base64 and zero copy.
    if core.is_host_local(&ticket.host_id) {
        if matches!(
            parsed_query.preview_kind,
            Some(MediaPreviewKind::VideoPoster { .. })
        ) {
            return write_simple_status(
                stream,
                404,
                "Not Found",
                "poster skipped for local host",
                keep_alive,
            )
            .await;
        }
        let resolved = core
            .resolve_local_media_file_async(&ticket.host_id, &ticket.cwd, &ticket.path)
            .await;
        match resolved {
            Ok(local) => {
                return serve_local_file(
                    stream,
                    method,
                    range_header,
                    &local.canonical_path,
                    local.size_bytes,
                    &local.mime_type,
                    &local.etag,
                    download_name.as_deref(),
                    keep_alive,
                )
                .await;
            }
            Err(err) if core.connected_session_for_host(&ticket.host_id).is_none() => {
                return write_simple_status(stream, 404, "Not Found", &err, keep_alive).await;
            }
            Err(_) => {
                // Fall through to the connected local daemon (`ReadMediaPreview` /
                // `ReadMediaRange`) so daemon-only scopes (`--home` account slots,
                // persisted `artifact_revisions`, and `/btw` side-question media links)
                // achieve full parity with remote hosts and `read_workspace_file`.
            }
        }
    }

    // Determine effective remote mode (transparently falling back on older daemons).
    let supports_preview = core.host_supports_media_preview(&ticket.host_id);
    let effective_preview_kind = match parsed_query.preview_kind {
        Some(MediaPreviewKind::VideoPoster { .. }) if !supports_preview => {
            return write_simple_status(
                stream,
                404,
                "Not Found",
                "video poster unsupported on remote daemon",
                keep_alive,
            )
            .await;
        }
        Some(kind) if supports_preview => Some(kind),
        _ => None,
    };

    let variant_tag = ParsedMediaQuery::cache_variant_tag(effective_preview_kind);
    let cache_key =
        compute_variant_cache_key(&ticket.host_id, &ticket.cwd, &ticket.path, &variant_tag);

    // 2. Remote host: check in-memory fast cache, then bounded content-addressed disk cache.
    if let Some(blob) = server.mem_cache.lock().ok().and_then(|g| g.get(&cache_key)) {
        return serve_memory_bytes(
            stream,
            method,
            range_header,
            &blob.bytes,
            &blob.mime_type,
            &blob.etag,
            download_name.as_deref(),
            keep_alive,
        )
        .await;
    }
    if let Some((bin_path, meta)) = server.read_disk_cache_meta(&cache_key).await {
        return serve_local_file(
            stream,
            method,
            range_header,
            &bin_path,
            meta.size_bytes,
            &meta.mime_type,
            &meta.etag,
            download_name.as_deref(),
            keep_alive,
        )
        .await;
    }

    // 3. Remote host binary Range/Preview streaming (`ReadMediaPreview` / `ReadMediaRange` ->
    //    `MediaBinaryFrame`), falling back seamlessly to `ReadWorkspaceFile` for older daemons.
    serve_remote_media(
        stream,
        method,
        range_header,
        server,
        core,
        &ticket,
        effective_preview_kind,
        &cache_key,
        download_name.as_deref(),
        keep_alive,
    )
    .await
}

fn connection_header_value(keep_alive: bool) -> &'static str {
    if keep_alive { "keep-alive" } else { "close" }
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
async fn write_media_headers(
    stream: &mut TcpStream,
    range_header: Option<&str>,
    size_bytes: u64,
    mime_type: &str,
    etag: &str,
    download_filename: Option<&str>,
    keep_alive: bool,
) -> Option<std::ops::Range<u64>> {
    let conn_hdr = connection_header_value(keep_alive);
    let (status, body, range_line) =
        match range_header.and_then(|h| parse_range_header(h, size_bytes)) {
            Some(Ok(ByteRange { start, end })) => (
                "206 Partial Content",
                start..end + 1,
                format!("Content-Range: bytes {start}-{end}/{size_bytes}\r\n"),
            ),
            Some(Err(())) => {
                let headers = format!(
                    "HTTP/1.1 416 Range Not Satisfiable\r\n\
                 Content-Range: bytes */{size_bytes}\r\n\
                 Access-Control-Allow-Origin: *\r\n\
                 Connection: {conn_hdr}\r\n\r\n"
                );
                let _ = stream.write_all(headers.as_bytes()).await;
                return None;
            }
            None => ("200 OK", 0..size_bytes, String::new()),
        };
    let content_len = body.end - body.start;
    let extra_headers = extra_media_response_headers(mime_type, download_filename);
    let headers = format!(
        "HTTP/1.1 {status}\r\n\
         Content-Type: {mime_type}\r\n\
         Content-Length: {content_len}\r\n\
         Accept-Ranges: bytes\r\n\
         ETag: \"{etag}\"\r\n\
         Cache-Control: private, max-age=3600\r\n\
         Access-Control-Allow-Origin: *\r\n\
         {extra_headers}\
         {range_line}\
         Connection: {conn_hdr}\r\n\r\n"
    );
    stream.write_all(headers.as_bytes()).await.ok()?;
    Some(body)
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
    keep_alive: bool,
) -> bool {
    let Some(body) = write_media_headers(
        stream,
        range_header,
        size_bytes,
        mime_type,
        etag,
        download_filename,
        keep_alive,
    )
    .await
    else {
        return false;
    };
    if method == HttpMethod::Head || body.is_empty() {
        return true;
    }

    let Ok(mut file) = tokio::fs::File::open(path).await else {
        return false;
    };
    if body.start > 0
        && file
            .seek(std::io::SeekFrom::Start(body.start))
            .await
            .is_err()
    {
        return false;
    }
    let mut remaining = body.end - body.start;
    let mut buf = vec![0u8; DISK_STREAM_BUF_BYTES];
    while remaining > 0 {
        let want = (remaining as usize).min(buf.len());
        match file.read(&mut buf[..want]).await {
            Ok(0) => return false,
            Ok(read_n) => {
                if stream.write_all(&buf[..read_n]).await.is_err() {
                    return false;
                }
                remaining = remaining.saturating_sub(read_n as u64);
            }
            Err(_) => return false,
        }
    }
    true
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn serve_memory_bytes(
    stream: &mut TcpStream,
    method: HttpMethod,
    range_header: Option<&str>,
    bytes: &[u8],
    mime_type: &str,
    etag: &str,
    download_filename: Option<&str>,
    keep_alive: bool,
) -> bool {
    let size_bytes = bytes.len() as u64;
    let Some(body) = write_media_headers(
        stream,
        range_header,
        size_bytes,
        mime_type,
        etag,
        download_filename,
        keep_alive,
    )
    .await
    else {
        return false;
    };
    if method == HttpMethod::Head || body.is_empty() {
        return true;
    }
    let slice = &bytes[body.start as usize..body.end as usize];
    stream.write_all(slice).await.is_ok()
}

#[allow(clippy::too_many_arguments)]
async fn serve_remote_media(
    stream: &mut TcpStream,
    method: HttpMethod,
    range_header: Option<&str>,
    server: &Arc<MediaServerState>,
    core: &Arc<OrbitAppCore>,
    ticket: &MediaTicket,
    preview_kind: Option<MediaPreviewKind>,
    cache_key: &str,
    download_filename: Option<&str>,
    keep_alive: bool,
) -> bool {
    if server.is_legacy_fallback(&ticket.host_id) {
        if matches!(preview_kind, Some(MediaPreviewKind::VideoPoster { .. })) {
            return write_simple_status(
                stream,
                404,
                "Not Found",
                "video poster unavailable on legacy daemon",
                keep_alive,
            )
            .await;
        }
        return serve_remote_legacy_fallback(
            stream,
            method,
            range_header,
            server,
            core,
            ticket,
            cache_key,
            download_filename,
            keep_alive,
        )
        .await;
    }

    let mode = match preview_kind {
        Some(kind) => RemoteMediaMode::Preview(kind),
        None => RemoteMediaMode::Original,
    };
    let stream_id = server.next_stream_id();
    let mut cancel_guard = StreamCancelGuard::new(
        Arc::clone(server),
        Arc::clone(core),
        ticket.host_id.clone(),
        stream_id,
    );
    let mut remote = RemoteMedia::new(
        server,
        core,
        &ticket.host_id,
        &ticket.cwd,
        &ticket.path,
        mode,
        stream_id,
    );
    let chunk_size_u64 = u64::from(STREAM_CHUNK_BYTES);
    let cached_meta = server
        .meta_cache
        .lock()
        .ok()
        .and_then(|g| g.get_fresh(cache_key));

    let (total_size, mime_type, etag, prefetched_chunk): (u64, String, String, Option<MediaChunk>) =
        if let Some(meta) = cached_meta {
            (meta.total_size, meta.mime_type, meta.etag, None)
        } else {
            let (probe_offset, probe_len) = match range_header.and_then(parse_range_hint) {
                Some((start, _)) => (
                    (start / chunk_size_u64) * chunk_size_u64,
                    STREAM_CHUNK_BYTES,
                ),
                None => {
                    if method == HttpMethod::Head || range_header.is_some() {
                        (0, 4096)
                    } else {
                        (0, STREAM_CHUNK_BYTES)
                    }
                }
            };

            let first_chunk = remote.probe(probe_offset, probe_len).await;

            let first = match first_chunk {
                Ok(frame) => frame,
                Err((code, msg)) => {
                    cancel_guard.disarm();
                    if code == "video_poster_unavailable" {
                        return write_simple_status(stream, 404, "Not Found", &msg, keep_alive)
                            .await;
                    }
                    if code == "invalid_wire_message" {
                        // If a preview RPC was rejected by an older daemon, fall back cleanly to
                        // `ReadMediaRange` (or legacy `ReadWorkspaceFile`) without failing the view.
                        if preview_kind.is_some()
                            && !matches!(preview_kind, Some(MediaPreviewKind::VideoPoster { .. }))
                        {
                            let orig_key = compute_variant_cache_key(
                                &ticket.host_id,
                                &ticket.cwd,
                                &ticket.path,
                                "",
                            );
                            return Box::pin(serve_remote_media(
                                stream,
                                method,
                                range_header,
                                server,
                                core,
                                ticket,
                                None,
                                &orig_key,
                                download_filename,
                                keep_alive,
                            ))
                            .await;
                        }
                        server.mark_legacy_fallback(&ticket.host_id);
                        return serve_remote_legacy_fallback(
                            stream,
                            method,
                            range_header,
                            server,
                            core,
                            ticket,
                            cache_key,
                            download_filename,
                            keep_alive,
                        )
                        .await;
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
                    return write_simple_status(stream, status, text, &msg, keep_alive).await;
                }
            };

            // If the daemon served the untouched original directly for a preview request, switch
            // subsequent chunk reads cleanly to `Original` mode so they hit the O(1) direct fast-path.
            if preview_kind.is_some() && first.is_passthrough_original() {
                remote = RemoteMedia::new(
                    server,
                    core,
                    &ticket.host_id,
                    &ticket.cwd,
                    &ticket.path,
                    RemoteMediaMode::Original,
                    stream_id,
                );
            }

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
            let persist_chunk = !(body_is_whole_small_file(range_header, total)
                && server.can_cache_complete_media(total));
            let prefetched = if !first.data.is_empty()
                && (probe_len == STREAM_CHUNK_BYTES
                    || first.offset_bytes + first.data.len() as u64 == total)
            {
                let chunk = remote.cache_probe(
                    cache_key,
                    &tag,
                    first.offset_bytes,
                    first.data,
                    persist_chunk,
                );
                if chunk.offset == 0 && total > chunk.bytes.len() as u64 {
                    remote.maybe_prefetch_mp4_moov(cache_key, &tag, &mime, total, &chunk.bytes);
                }
                Some(chunk)
            } else {
                None
            };
            (total, mime, tag, prefetched)
        };

    let Some(body) = write_media_headers(
        stream,
        range_header,
        total_size,
        &mime_type,
        &etag,
        download_filename,
        keep_alive,
    )
    .await
    else {
        return false;
    };
    if method == HttpMethod::Head || body.is_empty() {
        cancel_guard.disarm();
        return true;
    }

    let should_cache_whole = body == (0..total_size) && server.can_cache_complete_media(total_size);
    let mut cache_buf: Option<Vec<u8>> = if should_cache_whole {
        Some(Vec::with_capacity(total_size as usize))
    } else {
        None
    };

    let mut cursor = body.start;
    let end_exclusive = body.end;
    let first_chunk_idx = cursor / chunk_size_u64;
    let last_chunk_idx = (end_exclusive - 1) / chunk_size_u64;

    {
        let chunks = remote.chunks(
            cache_key,
            &etag,
            first_chunk_idx..=last_chunk_idx,
            prefetched_chunk,
        );
        let mut chunks = std::pin::pin!(chunks);
        while let Some(result) = chunks.next().await {
            let MediaChunk {
                offset: chunk_offset,
                bytes: data,
            } = match result {
                Ok(chunk) if !chunk.bytes.is_empty() => chunk,
                Err(ChunkReadError::Changed) => {
                    if let Ok(mut meta_cache) = server.meta_cache.lock() {
                        meta_cache.remove(cache_key);
                    }
                    return false;
                }
                _ => return false,
            };
            let chunk_end = chunk_offset.saturating_add(data.len() as u64);
            if chunk_end <= cursor {
                continue;
            }
            let slice_start = cursor.saturating_sub(chunk_offset) as usize;
            let slice_end = (end_exclusive.min(chunk_end).saturating_sub(chunk_offset)) as usize;
            if slice_start >= slice_end || slice_end > data.len() {
                return false;
            }
            let bytes = &data[slice_start..slice_end];
            if stream.write_all(bytes).await.is_err() {
                // Client disconnected/seeked early: drop `cancel_guard` armed so daemon aborts!
                return false;
            }
            if let Some(ref mut cb) = cache_buf {
                cb.extend_from_slice(bytes);
            }
            cursor = cursor.saturating_add(bytes.len() as u64);
            if cursor >= end_exclusive {
                break;
            }
        }
    }

    let completed = cursor >= end_exclusive;
    if completed {
        cancel_guard.disarm();
        if let Some(full_bytes) = cache_buf
            && full_bytes.len() as u64 == total_size
        {
            server.cache_complete_media(cache_key.to_string(), mime_type, etag, full_bytes);
        }
    }
    completed
}

fn body_is_whole_small_file(range_header: Option<&str>, total_size: u64) -> bool {
    range_header.is_none() && total_size > 0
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
    keep_alive: bool,
) -> bool {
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
            return write_simple_status(stream, 404, "Not Found", &err, keep_alive).await;
        }
    };
    if file.truncated || file.content.is_empty() {
        return write_simple_status(
            stream,
            413,
            "Payload Too Large",
            "Upgrade remote Orbit daemon for streaming >25 MiB media",
            keep_alive,
        )
        .await;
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
        return write_simple_status(
            stream,
            502,
            "Bad Gateway",
            "invalid media payload",
            keep_alive,
        )
        .await;
    };
    let mime_type = file
        .mime_type
        .unwrap_or_else(|| "application/octet-stream".to_string());
    let etag = file.etag.unwrap_or_else(|| format!("{:x}", bytes.len()));

    let ok = serve_memory_bytes(
        stream,
        method,
        range_header,
        &bytes,
        &mime_type,
        &etag,
        download_filename,
        keep_alive,
    )
    .await;

    server.cache_complete_media(cache_key.to_string(), mime_type, etag, bytes);
    ok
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

async fn write_simple_status(
    stream: &mut TcpStream,
    code: u16,
    reason: &str,
    body: &str,
    keep_alive: bool,
) -> bool {
    let conn_hdr = connection_header_value(keep_alive);
    let resp = format!(
        "HTTP/1.1 {code} {reason}\r\n\
         Content-Type: text/plain; charset=utf-8\r\n\
         Content-Length: {}\r\n\
         Access-Control-Allow-Origin: *\r\n\
         Connection: {conn_hdr}\r\n\r\n{body}",
        body.len()
    );
    stream.write_all(resp.as_bytes()).await.is_ok()
}
