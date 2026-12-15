use std::sync::Arc;

use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use futures_util::StreamExt;
use uuid::Uuid;

use crate::app_core::OrbitAppCore;

use super::MediaServerState;
use super::cache::{ChunkCacheKey, ChunkLruCache};
use super::http::{ByteRange, HttpMethod, parse_range_header, serve_memory_bytes};
use super::remote::{RemoteMedia, STREAM_CHUNK_BYTES};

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
    let server = MediaServerState::new(None);
    let remote = RemoteMedia::new(&server, &core, "offline", "/repo", "video.mp4");
    let stride = u64::from(STREAM_CHUNK_BYTES);
    let mut cached = Vec::new();
    for index in (0..6).rev() {
        cached.push(remote.cache_probe("key", "etag", index * stride, vec![index as u8]));
    }
    let prefetched = remote.cache_probe("key", "etag", stride, vec![42]);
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
