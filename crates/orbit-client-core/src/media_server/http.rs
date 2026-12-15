use std::path::Path;
use std::sync::{Arc, Weak};
use std::time::{Duration, Instant};

use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use futures_util::stream::StreamExt;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncSeekExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};

use crate::app_core::OrbitAppCore;
use crate::contract::ReadWorkspaceFileRequest;

use super::cache::{CachedMediaBlob, MAX_CACHEABLE_FILE_BYTES, RemoteMediaMeta, compute_cache_key};
use super::remote::{ChunkReadError, MediaChunk, RemoteMedia, STREAM_CHUNK_BYTES};
use super::{MediaServerState, MediaTicket, sanitize_url_filename};

const MAX_HTTP_HEADER_BYTES: usize = 16 * 1024;
const DISK_STREAM_BUF_BYTES: usize = 64 * 1024;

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

pub(super) async fn serve_memory_bytes(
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

    let remote = RemoteMedia::new(server, core, &ticket.host_id, &ticket.cwd, &ticket.path);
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

            let first_chunk = remote.probe(probe_offset, probe_len).await;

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
                Some(remote.cache_probe(cache_key, &tag, first.offset_bytes, first.data))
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
                    return;
                }
                _ => return,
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
