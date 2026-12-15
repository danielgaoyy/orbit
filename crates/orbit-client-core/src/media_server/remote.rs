use std::ops::RangeInclusive;
use std::sync::Arc;
use std::time::Duration;

use futures_util::stream::{self, Stream, StreamExt};
use orbit_protocol::{
    FAST_MEDIA_STREAM_CHUNK_BYTES, MediaBinaryFrame, MediaPreviewKind, ReadMediaPreviewRequest,
    WireMessage,
};
use tokio::sync::watch;
use uuid::Uuid;

use crate::app_core::OrbitAppCore;

use super::MediaServerState;
use super::cache::ChunkCacheKey;

const MEDIA_RANGE_TIMEOUT: Duration = Duration::from_secs(25);
const MEDIA_PREVIEW_BUILD_TIMEOUT: Duration = Duration::from_secs(50);
pub(super) const STREAM_CHUNK_BYTES: u32 = FAST_MEDIA_STREAM_CHUNK_BYTES;
const PIPELINE_CONCURRENCY: usize = 10;
const MAX_MOOV_PREFETCH_CHUNKS: u64 = 8;

#[derive(Debug, Clone)]
pub(super) enum ChunkReadError {
    Changed,
    ReadFailed(String),
}

pub(super) type InflightChunkRx = watch::Receiver<Option<Result<Arc<Vec<u8>>, ChunkReadError>>>;

pub(super) struct MediaChunk {
    pub(super) offset: u64,
    pub(super) bytes: Arc<Vec<u8>>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum RemoteMediaMode {
    Original,
    Preview(MediaPreviewKind),
}

impl RemoteMediaMode {
    pub(super) fn is_high_priority(self, offset_bytes: u64) -> bool {
        match self {
            Self::Preview(
                MediaPreviewKind::ImageThumbnail { .. } | MediaPreviewKind::VideoPoster { .. },
            ) => true,
            Self::Preview(MediaPreviewKind::VideoFastStream) => offset_bytes == 0,
            Self::Original => offset_bytes == 0,
        }
    }

    fn timeout_for(self, offset_bytes: u64) -> Duration {
        match self {
            Self::Preview(MediaPreviewKind::VideoFastStream) if offset_bytes == 0 => {
                MEDIA_PREVIEW_BUILD_TIMEOUT
            }
            _ => MEDIA_RANGE_TIMEOUT,
        }
    }
}

/// RAII cancellation guard that sends a best-effort `CancelMediaStream` when dropped early
/// (e.g. when `<video>` aborts an old Range request on seek or the user closes the viewer).
pub(super) struct StreamCancelGuard {
    server: Arc<MediaServerState>,
    core: Arc<OrbitAppCore>,
    host_id: String,
    stream_id: u64,
    armed: bool,
}

impl StreamCancelGuard {
    pub(super) fn new(
        server: Arc<MediaServerState>,
        core: Arc<OrbitAppCore>,
        host_id: String,
        stream_id: u64,
    ) -> Self {
        Self {
            server,
            core,
            host_id,
            stream_id,
            armed: stream_id != 0,
        }
    }

    pub(super) fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for StreamCancelGuard {
    fn drop(&mut self) {
        if self.armed {
            self.server
                .lanes
                .cancel_stream(&self.core, &self.host_id, self.stream_id);
        }
    }
}

#[derive(Clone)]
pub(super) struct RemoteMedia {
    server: Arc<MediaServerState>,
    core: Arc<OrbitAppCore>,
    host_id: String,
    cwd: String,
    path: String,
    mode: RemoteMediaMode,
    stream_id: u64,
}

impl RemoteMedia {
    pub(super) fn new(
        server: &Arc<MediaServerState>,
        core: &Arc<OrbitAppCore>,
        host_id: &str,
        cwd: &str,
        path: &str,
        mode: RemoteMediaMode,
        stream_id: u64,
    ) -> Self {
        Self {
            server: Arc::clone(server),
            core: Arc::clone(core),
            host_id: host_id.to_string(),
            cwd: cwd.to_string(),
            path: path.to_string(),
            mode,
            stream_id,
        }
    }

    pub(super) async fn probe(
        &self,
        offset: u64,
        len: u32,
    ) -> Result<MediaBinaryFrame, (String, String)> {
        let stripe = offset / u64::from(STREAM_CHUNK_BYTES);
        self.read_range(offset, len, None, stripe).await
    }

    /// Poll up to `PIPELINE_CONCURRENCY` (10) 256 KiB range reads at a time across up to 2
    /// parallel Relay E2EE lanes, yielding chunks strictly in file order.
    pub(super) fn chunks<'b>(
        &'b self,
        cache_key: &'b str,
        etag: &'b str,
        indices: RangeInclusive<u64>,
        prefetched: Option<MediaChunk>,
    ) -> impl Stream<Item = Result<MediaChunk, ChunkReadError>> + 'b {
        let mut prefetched = prefetched;
        stream::iter(indices)
            .map(move |index| {
                let offset = index.saturating_mul(u64::from(STREAM_CHUNK_BYTES));
                let ready = if prefetched
                    .as_ref()
                    .is_some_and(|chunk| chunk.offset == offset)
                {
                    prefetched.take()
                } else {
                    None
                };
                async move {
                    match ready {
                        Some(chunk) => Ok(chunk),
                        None => self.read_chunk(cache_key, etag, index, offset).await,
                    }
                }
            })
            .buffered(PIPELINE_CONCURRENCY)
    }

    fn chunk_key(cache_key: &str, etag: &str, index: u64) -> ChunkCacheKey {
        ChunkCacheKey {
            cache_key: cache_key.to_string(),
            etag: etag.to_string(),
            chunk_idx: index,
        }
    }

    pub(super) fn cache_probe(
        &self,
        cache_key: &str,
        etag: &str,
        offset: u64,
        data: Vec<u8>,
        persist_chunk: bool,
    ) -> MediaChunk {
        let key = Self::chunk_key(cache_key, etag, offset / u64::from(STREAM_CHUNK_BYTES));
        self.cache_chunk(key, offset, data, persist_chunk)
    }

    fn cache_chunk(
        &self,
        key: ChunkCacheKey,
        offset: u64,
        data: Vec<u8>,
        persist_chunk: bool,
    ) -> MediaChunk {
        let bytes = Arc::new(data);
        if let Ok(mut cache) = self.server.chunk_cache.lock() {
            cache.insert(key.clone(), Arc::clone(&bytes));
        }
        if persist_chunk {
            self.server
                .persist_chunk_to_disk_async(key, Arc::clone(&bytes));
        }
        MediaChunk { offset, bytes }
    }

    /// Speculatively prefetch tail `moov` chunks into RAM/disk cache when chunk 0 of an MP4/MOV
    /// indicates a non-faststart layout (`mdat` precedes `moov`), eliminating extra Relay RTTs.
    pub(super) fn maybe_prefetch_mp4_moov(
        &self,
        cache_key: &str,
        etag: &str,
        mime_type: &str,
        total_size: u64,
        chunk0: &[u8],
    ) {
        if !(mime_type.eq_ignore_ascii_case("video/mp4")
            || mime_type.eq_ignore_ascii_case("video/quicktime"))
        {
            return;
        }
        let Some(moov_offset) = detect_mp4_tail_moov_offset(chunk0, total_size) else {
            return;
        };
        let chunk_size = u64::from(STREAM_CHUNK_BYTES);
        let first_idx = moov_offset / chunk_size;
        let last_idx = total_size.saturating_sub(1) / chunk_size;
        if first_idx == 0 || first_idx > last_idx {
            return;
        }
        let capped_last = last_idx.min(first_idx.saturating_add(MAX_MOOV_PREFETCH_CHUNKS - 1));
        let bg_remote = Self {
            server: Arc::clone(&self.server),
            core: Arc::clone(&self.core),
            host_id: self.host_id.clone(),
            cwd: self.cwd.clone(),
            path: self.path.clone(),
            mode: self.mode,
            stream_id: 0, // background prefetch is not tied to the initial chunk-0 HTTP socket
        };
        let owned_key = cache_key.to_string();
        let owned_etag = etag.to_string();
        tokio::spawn(async move {
            let mut s = std::pin::pin!(bg_remote.chunks(
                &owned_key,
                &owned_etag,
                first_idx..=capped_last,
                None,
            ));
            while let Some(res) = s.next().await {
                if res.is_err() {
                    break;
                }
            }
        });
    }

    async fn read_chunk(
        &self,
        cache_key: &str,
        etag: &str,
        index: u64,
        offset: u64,
    ) -> Result<MediaChunk, ChunkReadError> {
        let key = Self::chunk_key(cache_key, etag, index);
        for _attempt in 0..2 {
            // 1. Hot RAM LRU (0ms)
            if let Some(bytes) = self
                .server
                .chunk_cache
                .lock()
                .ok()
                .and_then(|mut cache| cache.get(&key))
            {
                return Ok(MediaChunk { offset, bytes });
            }

            // 2. Persistent disk chunk cache (~0.1ms across restarts & >16 MiB files)
            if let Some(bytes) = self.server.read_disk_chunk(&key).await {
                if let Ok(mut cache) = self.server.chunk_cache.lock() {
                    cache.insert(key, Arc::clone(&bytes));
                }
                return Ok(MediaChunk { offset, bytes });
            }

            // 3. Single-flight coalescing so concurrent requests never double-fetch the same chunk.
            let mut waiter: Option<InflightChunkRx> = None;
            let leader_tx = if let Ok(mut inflight) = self.server.inflight_chunks.lock() {
                if let Some(existing_rx) = inflight.get(&key) {
                    waiter = Some(existing_rx.clone());
                    None
                } else {
                    let (tx, rx) = watch::channel(None);
                    inflight.insert(key.clone(), rx);
                    Some(tx)
                }
            } else {
                None
            };

            if let Some(mut rx) = waiter {
                loop {
                    if let Some(res) = rx.borrow().clone() {
                        return res.map(|bytes| MediaChunk { offset, bytes });
                    }
                    if rx.changed().await.is_err() {
                        // Leader was cancelled before finishing: retry once as leader.
                        break;
                    }
                }
                continue;
            }

            struct InflightChunkCleanup<'a> {
                server: &'a MediaServerState,
                key: ChunkCacheKey,
            }
            impl Drop for InflightChunkCleanup<'_> {
                fn drop(&mut self) {
                    if let Ok(mut map) = self.server.inflight_chunks.lock() {
                        map.remove(&self.key);
                    }
                }
            }
            let _cleanup = InflightChunkCleanup {
                server: &self.server,
                key: key.clone(),
            };

            let fetch_res: Result<Arc<Vec<u8>>, ChunkReadError> = match self
                .read_range(offset, STREAM_CHUNK_BYTES, Some(etag.to_string()), index)
                .await
            {
                Ok(frame) if frame.is_etag_mismatch() => Err(ChunkReadError::Changed),
                Ok(frame) => {
                    let chunk = self.cache_chunk(key.clone(), offset, frame.data, true);
                    Ok(chunk.bytes)
                }
                Err((_, message)) => Err(ChunkReadError::ReadFailed(message)),
            };

            if let Some(tx) = leader_tx {
                let _ = tx.send(Some(fetch_res.clone()));
            }
            return fetch_res.map(|bytes| MediaChunk { offset, bytes });
        }

        Err(ChunkReadError::ReadFailed(
            "chunk single-flight leader cancelled".to_string(),
        ))
    }

    async fn read_range(
        &self,
        offset_bytes: u64,
        max_bytes: u32,
        expected_etag: Option<String>,
        stripe_index: u64,
    ) -> Result<MediaBinaryFrame, (String, String)> {
        let high_priority = self.mode.is_high_priority(offset_bytes);
        let session = self
            .server
            .lanes
            .select_session(&self.core, &self.host_id, high_priority, stripe_index)
            .ok_or_else(|| ("offline".to_string(), "host is offline".to_string()))?;

        let request_id = Uuid::new_v4();
        let request = match self.mode {
            RemoteMediaMode::Original => WireMessage::ReadMediaRange {
                request_id,
                cwd: self.cwd.clone(),
                path: self.path.clone(),
                offset_bytes,
                max_bytes,
                expected_etag,
                stream_id: self.stream_id,
            },
            RemoteMediaMode::Preview(kind) => {
                WireMessage::ReadMediaPreview(Box::new(ReadMediaPreviewRequest {
                    request_id,
                    cwd: self.cwd.clone(),
                    path: self.path.clone(),
                    kind,
                    offset_bytes,
                    max_bytes,
                    expected_etag,
                    stream_id: self.stream_id,
                }))
            }
        };
        let timeout = self.mode.timeout_for(offset_bytes);
        session
            .request_media_range(request, request_id, timeout)
            .await
    }
}

/// Inspect the top-level ISO BMFF boxes present inside chunk 0 of an MP4/MOV file.
/// Returns `Some(moov_offset)` when `mdat` precedes `moov` and its size locates the trailing
/// `moov` atom inside `total_size`, allowing immediate speculative prefetch into `chunk_cache`.
pub(super) fn detect_mp4_tail_moov_offset(chunk0: &[u8], total_size: u64) -> Option<u64> {
    if chunk0.len() < 16 || &chunk0[4..8] != b"ftyp" {
        return None;
    }
    let mut pos: u64 = 0;
    let buf_len = chunk0.len() as u64;
    for _ in 0..16 {
        if pos + 8 > buf_len {
            return None;
        }
        let p = pos as usize;
        let size32 =
            u32::from_be_bytes([chunk0[p], chunk0[p + 1], chunk0[p + 2], chunk0[p + 3]]) as u64;
        let kind = &chunk0[p + 4..p + 8];
        let (box_size, header_len) = if size32 == 1 {
            if pos + 16 > buf_len {
                return None;
            }
            let ext = u64::from_be_bytes([
                chunk0[p + 8],
                chunk0[p + 9],
                chunk0[p + 10],
                chunk0[p + 11],
                chunk0[p + 12],
                chunk0[p + 13],
                chunk0[p + 14],
                chunk0[p + 15],
            ]);
            (ext, 16u64)
        } else if size32 == 0 {
            (total_size.saturating_sub(pos), 8u64)
        } else {
            (size32, 8u64)
        };
        if box_size < header_len {
            return None;
        }
        let next = pos.saturating_add(box_size);
        if next > total_size {
            return None;
        }
        if kind == b"moov" {
            // Already faststart (`moov` is inside chunk 0).
            return None;
        }
        if kind == b"mdat" {
            if next >= buf_len && next < total_size {
                return Some(next);
            }
            return None;
        }
        pos = next;
    }
    None
}
