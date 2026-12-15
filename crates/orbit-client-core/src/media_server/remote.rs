use std::ops::RangeInclusive;
use std::sync::Arc;
use std::time::Duration;

use futures_util::stream::{self, Stream, StreamExt};
use orbit_protocol::{MAX_MEDIA_RANGE_CHUNK_BYTES, MediaBinaryFrame, WireMessage};
use uuid::Uuid;

use crate::app_core::OrbitAppCore;

use super::MediaServerState;
use super::cache::ChunkCacheKey;

const MEDIA_RANGE_TIMEOUT: Duration = Duration::from_secs(20);
pub(super) const STREAM_CHUNK_BYTES: u32 = MAX_MEDIA_RANGE_CHUNK_BYTES;
const PIPELINE_CONCURRENCY: usize = 4;

pub(super) enum ChunkReadError {
    Changed,
    ReadFailed(String),
}

pub(super) struct MediaChunk {
    pub(super) offset: u64,
    pub(super) bytes: Arc<Vec<u8>>,
}

pub(super) struct RemoteMedia<'a> {
    server: &'a MediaServerState,
    core: &'a OrbitAppCore,
    host_id: &'a str,
    cwd: &'a str,
    path: &'a str,
}

impl<'a> RemoteMedia<'a> {
    pub(super) fn new(
        server: &'a MediaServerState,
        core: &'a OrbitAppCore,
        host_id: &'a str,
        cwd: &'a str,
        path: &'a str,
    ) -> Self {
        Self {
            server,
            core,
            host_id,
            cwd,
            path,
        }
    }

    pub(super) async fn probe(
        &self,
        offset: u64,
        len: u32,
    ) -> Result<MediaBinaryFrame, (String, String)> {
        self.read_range(offset, len, None).await
    }

    /// Poll up to four range reads at a time, yielding them in file order.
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
    ) -> MediaChunk {
        let key = Self::chunk_key(cache_key, etag, offset / u64::from(STREAM_CHUNK_BYTES));
        self.cache_chunk(key, offset, data)
    }

    fn cache_chunk(&self, key: ChunkCacheKey, offset: u64, data: Vec<u8>) -> MediaChunk {
        let bytes = Arc::new(data);
        if let Ok(mut cache) = self.server.chunk_cache.lock() {
            cache.insert(key, Arc::clone(&bytes));
        }
        MediaChunk { offset, bytes }
    }

    async fn read_chunk(
        &self,
        cache_key: &str,
        etag: &str,
        index: u64,
        offset: u64,
    ) -> Result<MediaChunk, ChunkReadError> {
        let key = Self::chunk_key(cache_key, etag, index);
        if let Some(bytes) = self
            .server
            .chunk_cache
            .lock()
            .ok()
            .and_then(|mut cache| cache.get(&key))
        {
            return Ok(MediaChunk { offset, bytes });
        }
        let frame = self
            .read_range(offset, STREAM_CHUNK_BYTES, Some(etag.to_string()))
            .await
            .map_err(|(_, message)| ChunkReadError::ReadFailed(message))?;
        if frame.is_etag_mismatch() {
            return Err(ChunkReadError::Changed);
        }
        Ok(self.cache_chunk(key, offset, frame.data))
    }

    async fn read_range(
        &self,
        offset_bytes: u64,
        max_bytes: u32,
        expected_etag: Option<String>,
    ) -> Result<MediaBinaryFrame, (String, String)> {
        let session = self
            .core
            .connected_session_for_host(self.host_id)
            .ok_or_else(|| ("offline".to_string(), "host is offline".to_string()))?;
        let request_id = Uuid::new_v4();
        let request = WireMessage::ReadMediaRange {
            request_id,
            cwd: self.cwd.to_string(),
            path: self.path.to_string(),
            offset_bytes,
            max_bytes,
            expected_etag,
        };
        session
            .request_media_range(request, request_id, MEDIA_RANGE_TIMEOUT)
            .await
    }
}
