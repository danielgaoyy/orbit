use std::sync::Arc;

use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use futures_util::StreamExt;
use uuid::Uuid;

use orbit_protocol::MediaPreviewKind;

use crate::app_core::OrbitAppCore;

use super::MediaServerState;
use super::cache::{ChunkCacheKey, ChunkLruCache, compute_variant_cache_key};
use super::http::{
    ByteRange, HttpMethod, ParsedMediaQuery, parse_range_header, serve_memory_bytes,
};
use super::remote::{
    RemoteMedia, RemoteMediaMode, STREAM_CHUNK_BYTES, detect_mp4_tail_moov_offset,
};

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
async fn remote_chunk_stream_reuses_buffers_in_file_order() {
    let core = OrbitAppCore::open_in_memory().expect("core");
    let server = Arc::new(MediaServerState::new(None));
    let remote = RemoteMedia::new(
        &server,
        &core,
        "offline",
        "/repo",
        "video.mp4",
        RemoteMediaMode::Original,
        0,
    );
    let stride = u64::from(STREAM_CHUNK_BYTES);
    let mut cached = Vec::new();
    for index in (0..6).rev() {
        cached.push(remote.cache_probe("key", "etag", index * stride, vec![index as u8], false));
    }
    let prefetched = remote.cache_probe("key", "etag", stride, vec![42], false);
    let prefetched_bytes = Arc::clone(&prefetched.bytes);
    let mut chunks = std::pin::pin!(remote.chunks("key", "etag", 0..=5, Some(prefetched)));
    for expected in cached.iter().rev() {
        let Some(Ok(chunk)) = chunks.next().await else {
            panic!("expected cached chunk at {}", expected.offset);
        };
        assert_eq!(chunk.offset, expected.offset);
        let expected_bytes = if chunk.offset == stride {
            &prefetched_bytes
        } else {
            &expected.bytes
        };
        assert!(Arc::ptr_eq(&chunk.bytes, expected_bytes));
    }
    assert!(chunks.next().await.is_none());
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
            false,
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

#[test]
fn parsed_media_query_parses_preview_poster_stream_and_download_precedence() {
    assert_eq!(
        ParsedMediaQuery::parse(None),
        ParsedMediaQuery {
            force_download: false,
            preview_kind: None,
        }
    );
    assert_eq!(
        ParsedMediaQuery::parse(Some("preview=1&w=1280&q=82")),
        ParsedMediaQuery {
            force_download: false,
            preview_kind: Some(MediaPreviewKind::ImageThumbnail {
                max_edge: 1280,
                quality: 82,
            }),
        }
    );
    // Clamps out-of-range width and quality safely
    assert_eq!(
        ParsedMediaQuery::parse(Some("preview=1&w=99999&q=10")),
        ParsedMediaQuery {
            force_download: false,
            preview_kind: Some(MediaPreviewKind::ImageThumbnail {
                max_edge: 2560,
                quality: 50,
            }),
        }
    );
    assert_eq!(
        ParsedMediaQuery::parse(Some("poster=1&w=960")),
        ParsedMediaQuery {
            force_download: false,
            preview_kind: Some(MediaPreviewKind::VideoPoster { max_edge: 960 }),
        }
    );
    assert_eq!(
        ParsedMediaQuery::parse(Some("stream=preview")),
        ParsedMediaQuery {
            force_download: false,
            preview_kind: Some(MediaPreviewKind::VideoFastStream),
        }
    );
    // download=1 always forces original full file
    assert_eq!(
        ParsedMediaQuery::parse(Some("preview=1&w=640&download=1")),
        ParsedMediaQuery {
            force_download: true,
            preview_kind: None,
        }
    );
}

#[test]
fn detect_mp4_tail_moov_offset_identifies_tail_vs_faststart_and_largesize() {
    // Faststart MP4: ftyp -> moov -> mdat
    let mut faststart = Vec::new();
    faststart.extend_from_slice(&16u32.to_be_bytes());
    faststart.extend_from_slice(b"ftypisom\0\0\0\0");
    faststart.extend_from_slice(&16u32.to_be_bytes());
    faststart.extend_from_slice(b"moov\0\0\0\0\0\0\0\0");
    faststart.extend_from_slice(&1024u32.to_be_bytes());
    faststart.extend_from_slice(b"mdat");
    assert_eq!(detect_mp4_tail_moov_offset(&faststart, 1056), None);

    // Non-faststart MP4: ftyp (16 bytes) -> mdat (10 MiB) -> moov at tail
    let mut tail = Vec::new();
    tail.extend_from_slice(&16u32.to_be_bytes());
    tail.extend_from_slice(b"ftypisom\0\0\0\0");
    let mdat_size: u32 = 10 * 1024 * 1024;
    tail.extend_from_slice(&mdat_size.to_be_bytes());
    tail.extend_from_slice(b"mdat");
    tail.resize(4096, 0);
    let total_size = 16 + u64::from(mdat_size) + 8192;
    assert_eq!(
        detect_mp4_tail_moov_offset(&tail, total_size),
        Some(16 + u64::from(mdat_size))
    );

    // 64-bit largesize mdat (>4 GiB)
    let mut large = Vec::new();
    large.extend_from_slice(&16u32.to_be_bytes());
    large.extend_from_slice(b"ftypmp42\0\0\0\0");
    large.extend_from_slice(&1u32.to_be_bytes()); // largesize marker
    large.extend_from_slice(b"mdat");
    let huge_mdat: u64 = 5_000_000_000;
    large.extend_from_slice(&huge_mdat.to_be_bytes());
    large.resize(4096, 0);
    assert_eq!(
        detect_mp4_tail_moov_offset(&large, 16 + huge_mdat + 65536),
        Some(16 + huge_mdat)
    );
}

#[tokio::test]
async fn persistent_chunk_disk_cache_roundtrips_and_separates_variants() {
    let dir = std::env::temp_dir().join(format!("orbit-chunk-cache-{}", Uuid::new_v4().simple()));
    let server = Arc::new(MediaServerState::new(Some(dir.clone())));

    let base_key = compute_variant_cache_key("h1", "/repo", "clip.mp4", "");
    let preview_key = compute_variant_cache_key("h1", "/repo", "clip.mp4", "stream:preview");
    assert_ne!(base_key, preview_key);

    let key = ChunkCacheKey {
        cache_key: preview_key.clone(),
        etag: "etag-v1".to_string(),
        chunk_idx: 3,
    };
    let payload = Arc::new(vec![0xABu8; 4096]);
    server.persist_chunk_to_disk_async(key.clone(), Arc::clone(&payload));

    // Wait briefly for the blocking disk write to finish
    let mut loaded = None;
    for _ in 0..40 {
        if let Some(bytes) = server.read_disk_chunk(&key).await {
            loaded = Some(bytes);
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(15)).await;
    }
    assert_eq!(loaded.as_deref().map(Vec::as_slice), Some(&payload[..]));

    // Mismatched etag or chunk index must miss
    let stale_key = ChunkCacheKey {
        cache_key: preview_key,
        etag: "etag-v2".to_string(),
        chunk_idx: 3,
    };
    assert!(server.read_disk_chunk(&stale_key).await.is_none());

    let _ = tokio::fs::remove_dir_all(&dir).await;
}

#[tokio::test]
async fn loopback_media_http_supports_keep_alive_across_multiple_requests() {
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

    let dir = std::env::temp_dir().join(format!("orbit-ka-media-{}", Uuid::new_v4().simple()));
    tokio::fs::create_dir_all(&dir).await.expect("mkdir");
    let img_path = dir.join("sample.png");
    let body = b"\x89PNG\r\n\x1a\nkeep-alive-payload-123456";
    tokio::fs::write(&img_path, body).await.expect("write png");

    let core = OrbitAppCore::open_in_memory().expect("core");
    core.insert_test_local_host("local-host");
    let resolved = core
        .resolve_media_url("local-host", dir.to_string_lossy().as_ref(), "sample.png")
        .expect("resolve local media url");
    let url = resolved.url;
    let rest = url.strip_prefix("http://").expect("http url");
    let (addr, path) = rest.split_once('/').expect("host/path");
    let req_path = format!("/{path}");

    let stream = tokio::net::TcpStream::connect(addr).await.expect("connect");
    let (read_half, mut write_half) = stream.into_split();
    let mut reader = BufReader::new(read_half);

    for (idx, conn_hdr) in ["keep-alive", "close"].iter().enumerate() {
        let req =
            format!("GET {req_path} HTTP/1.1\r\nHost: {addr}\r\nConnection: {conn_hdr}\r\n\r\n");
        write_half
            .write_all(req.as_bytes())
            .await
            .expect("write req");
        write_half.flush().await.expect("flush req");

        let mut status = String::new();
        reader.read_line(&mut status).await.expect("status");
        assert!(status.contains("200 OK"), "req {idx} status: {status}");

        let mut content_len = 0usize;
        let mut saw_conn = String::new();
        loop {
            let mut line = String::new();
            reader.read_line(&mut line).await.expect("header");
            if line == "\r\n" || line.is_empty() {
                break;
            }
            if let Some((k, v)) = line.split_once(':') {
                if k.eq_ignore_ascii_case("content-length") {
                    content_len = v.trim().parse().expect("content-length");
                } else if k.eq_ignore_ascii_case("connection") {
                    saw_conn = v.trim().to_ascii_lowercase();
                }
            }
        }
        assert_eq!(content_len, body.len());
        assert_eq!(saw_conn, *conn_hdr);
        let mut got = vec![0u8; content_len];
        reader.read_exact(&mut got).await.expect("read body");
        assert_eq!(got.as_slice(), body);
    }

    let _ = tokio::fs::remove_dir_all(&dir).await;
}

#[test]
fn chunk_lru_generation_eviction_and_memory_pressure_trimming() {
    let server = Arc::new(MediaServerState::new(None));
    let k0 = ChunkCacheKey {
        cache_key: "vid".into(),
        etag: "e1".into(),
        chunk_idx: 0,
    };
    let k1 = ChunkCacheKey {
        cache_key: "vid".into(),
        etag: "e1".into(),
        chunk_idx: 1,
    };
    let k2 = ChunkCacheKey {
        cache_key: "vid".into(),
        etag: "e1".into(),
        chunk_idx: 2,
    };

    let mut lru = ChunkLruCache::with_budget(200);
    lru.insert(k0.clone(), Arc::new(vec![1u8; 100]));
    lru.insert(k1.clone(), Arc::new(vec![2u8; 100]));
    // Touch k0 so k1 becomes least-recently-used via generation bump.
    assert!(lru.get(&k0).is_some());
    lru.insert(k2.clone(), Arc::new(vec![3u8; 100]));
    assert!(
        lru.get(&k0).is_some(),
        "recently accessed k0 must stay cached"
    );
    assert!(lru.get(&k1).is_none(), "stale k1 must be evicted first");
    assert!(lru.get(&k2).is_some(), "newly inserted k2 must stay cached");

    server.cache_complete_media(
        "img_a".into(),
        "image/png".into(),
        "e1".into(),
        vec![9u8; 4096],
    );
    {
        let mut chunks = server.chunk_cache.lock().expect("chunks lock");
        chunks.insert(k0, Arc::new(vec![7u8; 64 * 1024]));
        assert_eq!(chunks.total_bytes(), 64 * 1024);
    }
    assert_eq!(
        server.mem_cache.lock().expect("mem lock").total_bytes(),
        4096
    );

    server.trim_for_memory_pressure(1);
    assert_eq!(
        server
            .chunk_cache
            .lock()
            .expect("chunks lock")
            .total_bytes(),
        0
    );
    assert_eq!(server.mem_cache.lock().expect("mem lock").total_bytes(), 0);
}
