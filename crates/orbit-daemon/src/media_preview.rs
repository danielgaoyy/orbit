//! Daemon-side media acceleration engine:
//! - Short-TTL `AuthorizedHostRootsCache` + per-file `AuthorizedMediaMetaCache` eliminating
//!   repeated directory scans and SQLite queries on every streamed Range chunk.
//! - Pure-Rust on-demand image thumbnailing (`image` crate: EXIF orientation, fast downscaling,
//!   JPEG for opaque images / fast PNG for transparent images, zero-copy pass-through for small
//!   images, SVGs, and animated GIF/WebP).
//! - Pure-Rust ISO BMFF (MP4/MOV) box inspection + opportunistic `ffmpeg` video poster extraction,
//!   instant lossless `+faststart` remuxing, and smooth 720p H.264/AAC preview proxy caching.
//! - Single-flight deduplication and bounded `0600` LRU disk/RAM caching under `$ORBIT_HOME`.

use std::collections::{HashMap, VecDeque};
use std::io::Cursor;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use image::codecs::jpeg::JpegEncoder;
use image::codecs::png::{CompressionType, FilterType as PngFilterType, PngEncoder};
use image::imageops::FilterType;
use image::{DynamicImage, ImageDecoder, ImageEncoder, ImageReader, Limits};
use orbit_protocol::{
    DEFAULT_MEDIA_RANGE_CHUNK_BYTES, MAX_MEDIA_RANGE_CHUNK_BYTES, MediaPreviewKind,
};
use orbit_store::OrbitStore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tokio::io::{AsyncReadExt, AsyncSeekExt};
use tokio::sync::{Mutex as AsyncMutex, Semaphore, watch};
use uuid::Uuid;

use crate::git::{self, AuthorizedMediaDescriptor, MediaRangePayload, WorkspaceFileReadScope};

const HOST_ROOTS_CACHE_TTL: Duration = Duration::from_secs(5);
const TEMP_REF_CACHE_TTL: Duration = Duration::from_secs(10);
const TEMP_REF_CACHE_MAX_ENTRIES: usize = 256;
const MEDIA_AUTH_CACHE_TTL: Duration = Duration::from_secs(15);
const MEDIA_AUTH_CACHE_MAX_ENTRIES: usize = 512;

const PREVIEW_RAM_BUDGET_BYTES: usize = 32 * 1024 * 1024;
const PREVIEW_RAM_MAX_ENTRY_BYTES: usize = 2 * 1024 * 1024;
const PREVIEW_DISK_BUDGET_BYTES: u64 = 512 * 1024 * 1024;

const IMAGE_PASSTHROUGH_MAX_BYTES: u64 = 180 * 1024;
const IMAGE_ALREADY_SMALL_ENCODED_BYTES: u64 = 350 * 1024;
const MAX_DECODE_ALLOC_BYTES: u64 = 512 * 1024 * 1024;
const MAX_DECODE_EDGE_PX: u32 = 32_768;

const VIDEO_PASSTHROUGH_SIZE_BYTES: u64 = 10 * 1024 * 1024;
const VIDEO_PASSTHROUGH_BITRATE_BPS: u64 = 4_500_000;
const VIDEO_SYNC_TRANSCODE_MAX_SOURCE_BYTES: u64 = 60 * 1024 * 1024;
const VIDEO_POSTER_TIMEOUT: Duration = Duration::from_secs(10);
const VIDEO_REMUX_TIMEOUT: Duration = Duration::from_secs(15);
const VIDEO_TRANSCODE_TIMEOUT: Duration = Duration::from_secs(45);

const MAX_CONCURRENT_IMAGE_ENCODES: usize = 4;
const MAX_CONCURRENT_VIDEO_ENCODES: usize = 2;

/// Output returned by [`MediaPreviewService::read_media_preview`].
#[derive(Debug, Clone)]
pub(crate) struct MediaPreviewChunk {
    pub payload: MediaRangePayload,
    pub passthrough_original: bool,
}

#[derive(Clone)]
struct CachedMediaAuth {
    canonical_path: PathBuf,
    mime_type: String,
    require_current_user_owner: bool,
    verified_at: Instant,
}

#[derive(Default)]
struct MediaAuthLru {
    entries: HashMap<(String, String), CachedMediaAuth>,
    order: VecDeque<(String, String)>,
}

impl MediaAuthLru {
    fn get_fresh(&self, cwd: &str, path: &str) -> Option<CachedMediaAuth> {
        let entry = self.entries.get(&(cwd.to_string(), path.to_string()))?;
        if entry.verified_at.elapsed() <= MEDIA_AUTH_CACHE_TTL {
            Some(entry.clone())
        } else {
            None
        }
    }

    fn insert(&mut self, cwd: String, path: String, entry: CachedMediaAuth) {
        let key = (cwd, path);
        if self.entries.contains_key(&key) {
            self.order.retain(|k| k != &key);
        }
        self.entries.insert(key.clone(), entry);
        self.order.push_back(key);
        while self.entries.len() > MEDIA_AUTH_CACHE_MAX_ENTRIES {
            if let Some(evict) = self.order.pop_front() {
                self.entries.remove(&evict);
            } else {
                break;
            }
        }
    }

    fn remove(&mut self, cwd: &str, path: &str) {
        let key = (cwd.to_string(), path.to_string());
        self.entries.remove(&key);
        self.order.retain(|k| k != &key);
    }
}

#[derive(Clone)]
struct CachedRamPreview {
    mime_type: String,
    etag: String,
    bytes: Arc<Vec<u8>>,
}

#[derive(Default)]
struct PreviewRamLru {
    entries: HashMap<String, CachedRamPreview>,
    order: VecDeque<String>,
    total_bytes: usize,
}

impl PreviewRamLru {
    fn get(&mut self, key: &str) -> Option<CachedRamPreview> {
        let hit = self.entries.get(key)?.clone();
        self.order.retain(|k| k != key);
        self.order.push_back(key.to_string());
        Some(hit)
    }

    fn insert(&mut self, key: String, entry: CachedRamPreview) {
        if entry.bytes.len() > PREVIEW_RAM_MAX_ENTRY_BYTES {
            return;
        }
        if let Some(prev) = self.entries.remove(&key) {
            self.total_bytes = self.total_bytes.saturating_sub(prev.bytes.len());
            self.order.retain(|k| k != &key);
        }
        self.total_bytes = self.total_bytes.saturating_add(entry.bytes.len());
        self.entries.insert(key.clone(), entry);
        self.order.push_back(key);
        while self.total_bytes > PREVIEW_RAM_BUDGET_BYTES {
            let Some(evict) = self.order.pop_front() else {
                break;
            };
            if let Some(removed) = self.entries.remove(&evict) {
                self.total_bytes = self.total_bytes.saturating_sub(removed.bytes.len());
            }
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct DiskPreviewMeta {
    mime_type: String,
    etag: String,
    size_bytes: u64,
    cached_at_ms: i64,
}

#[derive(Clone)]
enum ResolvedPreviewSource {
    Ram(CachedRamPreview),
    Disk {
        path: PathBuf,
        mime_type: String,
        etag: String,
    },
    PassthroughOriginal,
}

type InflightPreviewRx = watch::Receiver<Option<Result<ResolvedPreviewSource, String>>>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ExtraScopeRequestKind {
    WorkspaceFile,
    MediaStream,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CachedRefKind {
    Structured,
    MediaLink,
}

pub(crate) struct ResolvedExtraReadScope {
    pub roots: Arc<Vec<PathBuf>>,
    pub referenced_files: Vec<PathBuf>,
    pub media_files: Vec<PathBuf>,
}

#[derive(Default)]
struct ReferencedFileCache {
    entries: HashMap<PathBuf, (Instant, CachedRefKind)>,
    order: VecDeque<PathBuf>,
}

impl ReferencedFileCache {
    fn get_fresh(&self, path: &Path) -> Option<CachedRefKind> {
        let (ts, kind) = self.entries.get(path)?;
        (ts.elapsed() <= TEMP_REF_CACHE_TTL).then_some(*kind)
    }

    fn insert(&mut self, path: PathBuf, kind: CachedRefKind) {
        if self.entries.contains_key(&path) {
            self.order.retain(|p| p != &path);
        }
        self.entries.insert(path.clone(), (Instant::now(), kind));
        self.order.push_back(path);
        while self.entries.len() > TEMP_REF_CACHE_MAX_ENTRIES {
            if let Some(evict) = self.order.pop_front() {
                self.entries.remove(&evict);
            } else {
                break;
            }
        }
    }
}

/// Short-TTL cache for authorized host workspace roots & agent-referenced files so streaming media
/// chunks never repeat directory scans and full-table SQLite lookups per chunk.
#[derive(Default)]
pub(crate) struct AuthorizedHostRootsCache {
    roots: Mutex<Option<(Instant, Arc<Vec<PathBuf>>)>>,
    referenced_files: Mutex<ReferencedFileCache>,
}

impl AuthorizedHostRootsCache {
    #[allow(dead_code)]
    pub(crate) fn invalidate_roots(&self) {
        if let Ok(mut guard) = self.roots.lock() {
            *guard = None;
        }
    }

    pub(crate) async fn resolve_extra_scope(
        self: &Arc<Self>,
        store: &Arc<OrbitStore>,
        raw_path: &str,
        kind: ExtraScopeRequestKind,
    ) -> ResolvedExtraReadScope {
        let normalized = orbit_protocol::media::normalize_media_path_input(raw_path);
        let trimmed = normalized.trim();
        let needs_host_roots = Path::new(trimmed).is_absolute()
            || trimmed.starts_with("~/")
            || trimmed.starts_with(r"~\");
        if !needs_host_roots {
            return ResolvedExtraReadScope {
                roots: Arc::new(Vec::new()),
                referenced_files: Vec::new(),
                media_files: Vec::new(),
            };
        }

        let cached_roots = self.roots.lock().ok().and_then(|g| {
            let (ts, roots) = g.as_ref()?;
            (ts.elapsed() <= HOST_ROOTS_CACHE_TTL).then(|| Arc::clone(roots))
        });

        let roots = if let Some(hit) = cached_roots {
            hit
        } else {
            let store_clone = Arc::clone(store);
            let computed = tokio::task::spawn_blocking(move || {
                Arc::new(crate::server::upgrade::collect_authorized_host_roots_sync(
                    &store_clone,
                ))
            })
            .await
            .unwrap_or_else(|_| Arc::new(Vec::new()));
            if let Ok(mut guard) = self.roots.lock() {
                *guard = Some((Instant::now(), Arc::clone(&computed)));
            }
            computed
        };

        let trimmed_owned = trimmed.to_string();
        let allow_media_link = kind == ExtraScopeRequestKind::MediaStream
            || orbit_protocol::media::infer_media_from_path_hint(&trimmed_owned).is_some();
        let cache_clone = Arc::clone(self);
        let store_clone = Arc::clone(store);
        let resolved_ref = tokio::task::spawn_blocking(move || {
            let canon = orbit_store::temp_refs::validate_referenced_file_candidate(&trimmed_owned)?;
            if let Some(hit) = cache_clone
                .referenced_files
                .lock()
                .ok()
                .and_then(|g| g.get_fresh(&canon))
                && (hit == CachedRefKind::Structured || allow_media_link)
            {
                return Some((canon, hit));
            }
            if store_clone
                .host_references_file(
                    &canon,
                    orbit_store::temp_refs::FileReferenceMatchMode::StructuredOnly,
                )
                .unwrap_or(false)
            {
                if let Ok(mut guard) = cache_clone.referenced_files.lock() {
                    guard.insert(canon.clone(), CachedRefKind::Structured);
                }
                return Some((canon, CachedRefKind::Structured));
            }
            if allow_media_link
                && store_clone
                    .host_references_file(
                        &canon,
                        orbit_store::temp_refs::FileReferenceMatchMode::StructuredAndMediaLinks,
                    )
                    .unwrap_or(false)
            {
                if let Ok(mut guard) = cache_clone.referenced_files.lock() {
                    guard.insert(canon.clone(), CachedRefKind::MediaLink);
                }
                return Some((canon, CachedRefKind::MediaLink));
            }
            None
        })
        .await
        .unwrap_or(None);

        let (referenced_files, media_files) = match resolved_ref {
            Some((canon, CachedRefKind::Structured)) => (vec![canon], Vec::new()),
            Some((canon, CachedRefKind::MediaLink)) => (Vec::new(), vec![canon]),
            None => (Vec::new(), Vec::new()),
        };

        ResolvedExtraReadScope {
            roots,
            referenced_files,
            media_files,
        }
    }
}

/// Daemon-wide media acceleration service (auth cache, image thumbnailer, video poster/proxy cache).
pub(crate) struct MediaPreviewService {
    cache_dir: PathBuf,
    pub(crate) host_roots_cache: Arc<AuthorizedHostRootsCache>,
    auth_cache: Mutex<MediaAuthLru>,
    ram_cache: Mutex<PreviewRamLru>,
    inflight: AsyncMutex<HashMap<String, InflightPreviewRx>>,
    image_sem: Arc<Semaphore>,
    video_sem: Arc<Semaphore>,
}

impl MediaPreviewService {
    pub(crate) fn new(home_dir: &Path) -> Self {
        Self {
            cache_dir: home_dir.join("media_preview_cache"),
            host_roots_cache: Arc::new(AuthorizedHostRootsCache::default()),
            auth_cache: Mutex::new(MediaAuthLru::default()),
            ram_cache: Mutex::new(PreviewRamLru::default()),
            inflight: AsyncMutex::new(HashMap::new()),
            image_sem: Arc::new(Semaphore::new(MAX_CONCURRENT_IMAGE_ENCODES)),
            video_sem: Arc::new(Semaphore::new(MAX_CONCURRENT_VIDEO_ENCODES)),
        }
    }

    /// Fast authorized binary range read for `WireMessage::ReadMediaRange`.
    /// Chunk 0 performs full path containment + magic-byte sniffing (using short-TTL cached host
    /// roots); chunks 1..N with matching `expected_etag` take an O(1) stat + seek fast path.
    #[allow(clippy::too_many_arguments)]
    pub(crate) async fn read_media_range_fast(
        self: &Arc<Self>,
        store: &Arc<OrbitStore>,
        attachments_dir: &Path,
        cwd_expanded: &Path,
        cwd_key: &str,
        raw_path: &str,
        offset_bytes: u64,
        max_bytes: u32,
        expected_etag: Option<&str>,
    ) -> Result<MediaRangePayload, String> {
        let normalized_path = orbit_protocol::media::normalize_media_path_input(raw_path);
        let trimmed = normalized_path.trim();

        // Fast path for continuation chunks of an already-authorized file with matching ETag.
        if let Some(exp) = expected_etag.map(str::trim).filter(|s| !s.is_empty())
            && let Some(cached) = self
                .auth_cache
                .lock()
                .ok()
                .and_then(|g| g.get_fresh(cwd_key, trimmed))
        {
            match git::read_authorized_media_range_direct(
                git::DirectMediaRangeTarget {
                    canonical: &cached.canonical_path,
                    display_label: trimmed,
                    mime_type: &cached.mime_type,
                    require_current_user_owner: cached.require_current_user_owner,
                    override_etag: None,
                },
                offset_bytes,
                max_bytes,
                Some(exp),
            )
            .await
            {
                Ok(payload) if !payload.etag_mismatch => return Ok(payload),
                _ => {
                    // File changed or vanished: evict and fall through to full re-authorization.
                    if let Ok(mut g) = self.auth_cache.lock() {
                        g.remove(cwd_key, trimmed);
                    }
                }
            }
        }

        let desc = self
            .authorize_and_cache(store, attachments_dir, cwd_expanded, cwd_key, trimmed)
            .await?;

        git::read_authorized_media_range_direct(
            git::DirectMediaRangeTarget {
                canonical: &desc.canonical_path,
                display_label: trimmed,
                mime_type: &desc.mime_type,
                require_current_user_owner: desc.require_current_user_owner,
                override_etag: None,
            },
            offset_bytes,
            max_bytes,
            expected_etag,
        )
        .await
    }

    /// Server-side optimized media preview / poster / fast-start video range read.
    #[allow(clippy::too_many_arguments)]
    pub(crate) async fn read_media_preview(
        self: &Arc<Self>,
        store: &Arc<OrbitStore>,
        attachments_dir: &Path,
        cwd_expanded: &Path,
        cwd_key: &str,
        raw_path: &str,
        kind: MediaPreviewKind,
        offset_bytes: u64,
        max_bytes: u32,
        expected_etag: Option<&str>,
    ) -> Result<MediaPreviewChunk, String> {
        let normalized_path = orbit_protocol::media::normalize_media_path_input(raw_path);
        let trimmed = normalized_path.trim();

        let desc = self
            .authorize_and_cache(store, attachments_dir, cwd_expanded, cwd_key, trimmed)
            .await?;

        match kind {
            MediaPreviewKind::ImageThumbnail { max_edge, quality } => {
                if !desc.mime_type.starts_with("image/") {
                    return Err(format!("`{trimmed}` is not an image ({})", desc.mime_type));
                }
                let clamped_edge = max_edge.clamp(128, 2560);
                let clamped_quality = quality.clamp(50, 92);

                if should_passthrough_image_fast(&desc).await {
                    let payload = git::read_authorized_media_range_direct(
                        git::DirectMediaRangeTarget {
                            canonical: &desc.canonical_path,
                            display_label: trimmed,
                            mime_type: &desc.mime_type,
                            require_current_user_owner: desc.require_current_user_owner,
                            override_etag: None,
                        },
                        offset_bytes,
                        max_bytes,
                        expected_etag,
                    )
                    .await?;
                    return Ok(MediaPreviewChunk {
                        payload,
                        passthrough_original: true,
                    });
                }

                let variant_tag = format!("img-{clamped_edge}-q{clamped_quality}");
                let derived_etag = format!("p-{}-{variant_tag}", desc.etag);
                let cache_key =
                    compute_preview_cache_key(&desc.canonical_path, &desc.etag, &variant_tag);

                let source = self
                    .get_or_build_preview(cache_key.clone(), {
                        let service = Arc::clone(self);
                        let desc_clone = desc.clone();
                        let derived_etag_clone = derived_etag.clone();
                        move || async move {
                            service
                                .build_image_thumbnail(
                                    &desc_clone,
                                    clamped_edge,
                                    clamped_quality,
                                    &cache_key,
                                    &derived_etag_clone,
                                )
                                .await
                        }
                    })
                    .await?;

                self.serve_resolved_source(
                    source,
                    &desc,
                    trimmed,
                    offset_bytes,
                    max_bytes,
                    expected_etag,
                )
                .await
            }

            MediaPreviewKind::VideoPoster { max_edge } => {
                if !desc.mime_type.starts_with("video/") {
                    return Err(format!("`{trimmed}` is not a video ({})", desc.mime_type));
                }
                let clamped_edge = max_edge.clamp(160, 1600);
                let variant_tag = format!("vposter-{clamped_edge}");
                let derived_etag = format!("p-{}-{variant_tag}", desc.etag);
                let cache_key =
                    compute_preview_cache_key(&desc.canonical_path, &desc.etag, &variant_tag);

                let source = self
                    .get_or_build_preview(cache_key.clone(), {
                        let service = Arc::clone(self);
                        let desc_clone = desc.clone();
                        let derived_etag_clone = derived_etag.clone();
                        move || async move {
                            service
                                .build_video_poster(
                                    &desc_clone,
                                    clamped_edge,
                                    &cache_key,
                                    &derived_etag_clone,
                                )
                                .await
                        }
                    })
                    .await?;

                self.serve_resolved_source(
                    source,
                    &desc,
                    trimmed,
                    offset_bytes,
                    max_bytes,
                    expected_etag,
                )
                .await
            }

            MediaPreviewKind::VideoFastStream => {
                if !desc.mime_type.starts_with("video/") {
                    return Err(format!("`{trimmed}` is not a video ({})", desc.mime_type));
                }

                // Fast check: if disk cache already holds a prepared faststart/720p stream, serve immediately.
                let variant_tag = "vfast-720p";
                let derived_etag = format!("p-{}-{variant_tag}", desc.etag);
                let cache_key =
                    compute_preview_cache_key(&desc.canonical_path, &desc.etag, variant_tag);
                if let Some((path, meta)) = self.read_disk_preview_meta(&cache_key).await {
                    let payload = git::read_authorized_media_range_direct(
                        git::DirectMediaRangeTarget {
                            canonical: &path,
                            display_label: trimmed,
                            mime_type: &meta.mime_type,
                            require_current_user_owner: false,
                            override_etag: Some(&meta.etag),
                        },
                        offset_bytes,
                        max_bytes,
                        expected_etag,
                    )
                    .await?;
                    return Ok(MediaPreviewChunk {
                        payload,
                        passthrough_original: false,
                    });
                }

                // Inspect MP4 container layout in pure Rust (reads ~100 bytes).
                let layout = inspect_mp4_layout_async(&desc.canonical_path).await;
                let avg_bitrate_bps = layout
                    .duration_secs
                    .filter(|d| *d >= 0.5)
                    .map(|d| ((desc.size_bytes as f64) * 8.0 / d) as u64);

                let is_already_fast_mp4 = layout.is_mp4
                    && layout.moov_before_mdat
                    && (desc.size_bytes <= VIDEO_PASSTHROUGH_SIZE_BYTES
                        || avg_bitrate_bps.is_some_and(|bps| bps <= VIDEO_PASSTHROUGH_BITRATE_BPS));

                if is_already_fast_mp4 || find_ffmpeg_binary().is_none() {
                    let payload = git::read_authorized_media_range_direct(
                        git::DirectMediaRangeTarget {
                            canonical: &desc.canonical_path,
                            display_label: trimmed,
                            mime_type: &desc.mime_type,
                            require_current_user_owner: desc.require_current_user_owner,
                            override_etag: None,
                        },
                        offset_bytes,
                        max_bytes,
                        expected_etag,
                    )
                    .await?;
                    return Ok(MediaPreviewChunk {
                        payload,
                        passthrough_original: true,
                    });
                }

                // Needs only lossless `+faststart` remux (no re-encode, typically 50-200ms).
                let remux_only = layout.is_mp4
                    && !layout.moov_before_mdat
                    && (desc.size_bytes <= VIDEO_PASSTHROUGH_SIZE_BYTES + 2 * 1024 * 1024
                        || avg_bitrate_bps.is_some_and(|bps| bps <= VIDEO_PASSTHROUGH_BITRATE_BPS));

                // For huge already-MP4 files (>60 MiB) needing a full transcode, warm the 720p
                // proxy in the background while serving original (or quick remux) right away so
                // playback starts immediately instead of blocking for tens of seconds.
                if !remux_only
                    && layout.is_mp4
                    && desc.size_bytes > VIDEO_SYNC_TRANSCODE_MAX_SOURCE_BYTES
                {
                    let bg_service = Arc::clone(self);
                    let bg_desc = desc.clone();
                    let bg_key = cache_key.clone();
                    let bg_etag = derived_etag.clone();
                    tokio::spawn(async move {
                        let bg_builder = Arc::clone(&bg_service);
                        let _ = bg_service
                            .get_or_build_preview(bg_key.clone(), move || async move {
                                bg_builder
                                    .build_video_fast_stream(&bg_desc, false, &bg_key, &bg_etag)
                                    .await
                            })
                            .await;
                    });
                    let payload = git::read_authorized_media_range_direct(
                        git::DirectMediaRangeTarget {
                            canonical: &desc.canonical_path,
                            display_label: trimmed,
                            mime_type: &desc.mime_type,
                            require_current_user_owner: desc.require_current_user_owner,
                            override_etag: None,
                        },
                        offset_bytes,
                        max_bytes,
                        expected_etag,
                    )
                    .await?;
                    return Ok(MediaPreviewChunk {
                        payload,
                        passthrough_original: true,
                    });
                }

                let source = self
                    .get_or_build_preview(cache_key.clone(), {
                        let service = Arc::clone(self);
                        let desc_clone = desc.clone();
                        let derived_etag_clone = derived_etag.clone();
                        move || async move {
                            service
                                .build_video_fast_stream(
                                    &desc_clone,
                                    remux_only,
                                    &cache_key,
                                    &derived_etag_clone,
                                )
                                .await
                        }
                    })
                    .await
                    .unwrap_or(ResolvedPreviewSource::PassthroughOriginal);

                self.serve_resolved_source(
                    source,
                    &desc,
                    trimmed,
                    offset_bytes,
                    max_bytes,
                    expected_etag,
                )
                .await
            }
        }
    }

    async fn authorize_and_cache(
        self: &Arc<Self>,
        store: &Arc<OrbitStore>,
        attachments_dir: &Path,
        cwd_expanded: &Path,
        cwd_key: &str,
        trimmed_path: &str,
    ) -> Result<AuthorizedMediaDescriptor, String> {
        let extra = self
            .host_roots_cache
            .resolve_extra_scope(store, trimmed_path, ExtraScopeRequestKind::MediaStream)
            .await;

        let desc = git::authorize_media_file_with_scope(
            cwd_expanded,
            trimmed_path,
            WorkspaceFileReadScope {
                extra_attachments_dir: Some(attachments_dir),
                extra_allowed_roots: &extra.roots,
                extra_allowed_temp_files: &[],
                extra_allowed_referenced_files: &extra.referenced_files,
                extra_allowed_media_files: &extra.media_files,
            },
        )
        .await?;

        if let Ok(mut cache) = self.auth_cache.lock() {
            cache.insert(
                cwd_key.to_string(),
                trimmed_path.to_string(),
                CachedMediaAuth {
                    canonical_path: desc.canonical_path.clone(),
                    mime_type: desc.mime_type.clone(),
                    require_current_user_owner: desc.require_current_user_owner,
                    verified_at: Instant::now(),
                },
            );
        }
        Ok(desc)
    }

    async fn serve_resolved_source(
        &self,
        source: ResolvedPreviewSource,
        orig: &AuthorizedMediaDescriptor,
        display_label: &str,
        offset_bytes: u64,
        max_bytes: u32,
        expected_etag: Option<&str>,
    ) -> Result<MediaPreviewChunk, String> {
        match source {
            ResolvedPreviewSource::Ram(blob) => {
                let payload = slice_memory_range(
                    &blob.bytes,
                    &blob.mime_type,
                    &blob.etag,
                    offset_bytes,
                    max_bytes,
                    expected_etag,
                );
                Ok(MediaPreviewChunk {
                    payload,
                    passthrough_original: false,
                })
            }
            ResolvedPreviewSource::Disk {
                path,
                mime_type,
                etag,
            } => {
                let payload = git::read_authorized_media_range_direct(
                    git::DirectMediaRangeTarget {
                        canonical: &path,
                        display_label,
                        mime_type: &mime_type,
                        require_current_user_owner: false,
                        override_etag: Some(&etag),
                    },
                    offset_bytes,
                    max_bytes,
                    expected_etag,
                )
                .await?;
                Ok(MediaPreviewChunk {
                    payload,
                    passthrough_original: false,
                })
            }
            ResolvedPreviewSource::PassthroughOriginal => {
                let payload = git::read_authorized_media_range_direct(
                    git::DirectMediaRangeTarget {
                        canonical: &orig.canonical_path,
                        display_label,
                        mime_type: &orig.mime_type,
                        require_current_user_owner: orig.require_current_user_owner,
                        override_etag: None,
                    },
                    offset_bytes,
                    max_bytes,
                    expected_etag,
                )
                .await?;
                Ok(MediaPreviewChunk {
                    payload,
                    passthrough_original: true,
                })
            }
        }
    }

    async fn get_or_build_preview<F, Fut>(
        self: &Arc<Self>,
        cache_key: String,
        builder: F,
    ) -> Result<ResolvedPreviewSource, String>
    where
        F: FnOnce() -> Fut,
        Fut: std::future::Future<Output = Result<ResolvedPreviewSource, String>>,
    {
        // 1. Hot RAM LRU
        if let Some(hit) = self
            .ram_cache
            .lock()
            .ok()
            .and_then(|mut g| g.get(&cache_key))
        {
            return Ok(ResolvedPreviewSource::Ram(hit));
        }

        // 2. Bounded disk preview cache
        if let Some((path, meta)) = self.read_disk_preview_meta(&cache_key).await {
            if meta.size_bytes <= PREVIEW_RAM_MAX_ENTRY_BYTES as u64
                && let Ok(bytes) = tokio::fs::read(&path).await
                && bytes.len() as u64 == meta.size_bytes
            {
                let blob = CachedRamPreview {
                    mime_type: meta.mime_type.clone(),
                    etag: meta.etag.clone(),
                    bytes: Arc::new(bytes),
                };
                if let Ok(mut ram) = self.ram_cache.lock() {
                    ram.insert(cache_key, blob.clone());
                }
                return Ok(ResolvedPreviewSource::Ram(blob));
            }
            return Ok(ResolvedPreviewSource::Disk {
                path,
                mime_type: meta.mime_type,
                etag: meta.etag,
            });
        }

        // 3. Single-flight coalescing so concurrent requests never double-encode the same file.
        let mut waiter_rx: Option<InflightPreviewRx> = None;
        let tx = {
            let mut map = self.inflight.lock().await;
            if let Some(existing_rx) = map.get(&cache_key) {
                waiter_rx = Some(existing_rx.clone());
                None
            } else {
                let (tx, rx) = watch::channel(None);
                map.insert(cache_key.clone(), rx);
                Some(tx)
            }
        };

        if let Some(mut rx) = waiter_rx {
            loop {
                if let Some(res) = rx.borrow().clone() {
                    return res;
                }
                if rx.changed().await.is_err() {
                    return Err("media preview generation interrupted".to_string());
                }
            }
        }

        struct InflightCleanup<'a> {
            service: &'a MediaPreviewService,
            key: String,
        }
        impl Drop for InflightCleanup<'_> {
            fn drop(&mut self) {
                if let Ok(mut map) = self.service.inflight.try_lock() {
                    map.remove(&self.key);
                }
            }
        }
        let _cleanup = InflightCleanup {
            service: self,
            key: cache_key.clone(),
        };

        let result = builder().await;
        if let Some(tx) = tx {
            let _ = tx.send(Some(result.clone()));
        }
        self.inflight.lock().await.remove(&cache_key);
        result
    }

    async fn build_image_thumbnail(
        self: &Arc<Self>,
        desc: &AuthorizedMediaDescriptor,
        max_edge: u32,
        quality: u8,
        cache_key: &str,
        derived_etag: &str,
    ) -> Result<ResolvedPreviewSource, String> {
        let _permit = self
            .image_sem
            .acquire()
            .await
            .map_err(|_| "image encoder unavailable".to_string())?;

        let src_path = desc.canonical_path.clone();
        let orig_mime = desc.mime_type.clone();
        let orig_size = desc.size_bytes;

        let encoded = tokio::task::spawn_blocking(move || {
            encode_image_thumbnail_sync(&src_path, &orig_mime, orig_size, max_edge, quality)
        })
        .await
        .map_err(|e| format!("image preview worker failed: {e}"))??;

        let Some((mime_type, bytes)) = encoded else {
            return Ok(ResolvedPreviewSource::PassthroughOriginal);
        };

        let bytes_arc = Arc::new(bytes);
        let ram_entry = CachedRamPreview {
            mime_type: mime_type.clone(),
            etag: derived_etag.to_string(),
            bytes: Arc::clone(&bytes_arc),
        };
        if let Ok(mut ram) = self.ram_cache.lock() {
            ram.insert(cache_key.to_string(), ram_entry.clone());
        }

        // Persist asynchronously to disk cache so restarts and evictions still hit disk in <1ms.
        let disk_service = Arc::clone(self);
        let key_owned = cache_key.to_string();
        let mime_owned = mime_type;
        let etag_owned = derived_etag.to_string();
        tokio::task::spawn_blocking(move || {
            let _ = disk_service.write_disk_preview_bytes_sync(
                &key_owned,
                &mime_owned,
                &etag_owned,
                &bytes_arc,
            );
        });

        Ok(ResolvedPreviewSource::Ram(ram_entry))
    }

    async fn build_video_poster(
        self: &Arc<Self>,
        desc: &AuthorizedMediaDescriptor,
        max_edge: u32,
        cache_key: &str,
        derived_etag: &str,
    ) -> Result<ResolvedPreviewSource, String> {
        let Some(ffmpeg) = find_ffmpeg_binary() else {
            return Err("video_poster_unavailable".to_string());
        };
        let _permit = self
            .video_sem
            .acquire()
            .await
            .map_err(|_| "video encoder unavailable".to_string())?;

        let scale_filter = format!(
            "scale='min({max_edge},iw)':'min({max_edge},ih)':force_original_aspect_ratio=decrease"
        );
        let bytes =
            match run_ffmpeg_poster_extract(ffmpeg, &desc.canonical_path, "0.1", &scale_filter)
                .await
            {
                Ok(data) if !data.is_empty() => data,
                _ => run_ffmpeg_poster_extract(ffmpeg, &desc.canonical_path, "0", &scale_filter)
                    .await
                    .map_err(|_| "video_poster_unavailable".to_string())?,
            };
        if bytes.is_empty() {
            return Err("video_poster_unavailable".to_string());
        }

        let bytes_arc = Arc::new(bytes);
        let ram_entry = CachedRamPreview {
            mime_type: "image/jpeg".to_string(),
            etag: derived_etag.to_string(),
            bytes: Arc::clone(&bytes_arc),
        };
        if let Ok(mut ram) = self.ram_cache.lock() {
            ram.insert(cache_key.to_string(), ram_entry.clone());
        }

        let disk_service = Arc::clone(self);
        let key_owned = cache_key.to_string();
        let etag_owned = derived_etag.to_string();
        tokio::task::spawn_blocking(move || {
            let _ = disk_service.write_disk_preview_bytes_sync(
                &key_owned,
                "image/jpeg",
                &etag_owned,
                &bytes_arc,
            );
        });

        Ok(ResolvedPreviewSource::Ram(ram_entry))
    }

    async fn build_video_fast_stream(
        self: &Arc<Self>,
        desc: &AuthorizedMediaDescriptor,
        remux_only: bool,
        cache_key: &str,
        derived_etag: &str,
    ) -> Result<ResolvedPreviewSource, String> {
        let Some(ffmpeg) = find_ffmpeg_binary() else {
            return Ok(ResolvedPreviewSource::PassthroughOriginal);
        };
        let _permit = self
            .video_sem
            .acquire()
            .await
            .map_err(|_| "video encoder unavailable".to_string())?;

        tokio::fs::create_dir_all(&self.cache_dir)
            .await
            .map_err(|e| format!("failed creating media preview cache dir: {e}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ =
                tokio::fs::set_permissions(&self.cache_dir, std::fs::Permissions::from_mode(0o700))
                    .await;
        }

        let suffix = Uuid::new_v4().simple().to_string();
        let tmp_mp4 = self.cache_dir.join(format!(".{cache_key}.{suffix}.mp4"));

        let mut cmd = tokio::process::Command::new(ffmpeg);
        cmd.kill_on_drop(true)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .args(["-v", "error", "-nostdin", "-y", "-i"])
            .arg(&desc.canonical_path);

        let timeout = if remux_only {
            cmd.args(["-c", "copy", "-movflags", "+faststart"]);
            VIDEO_REMUX_TIMEOUT
        } else {
            cmd.args([
                "-vf",
                "scale='min(1280,iw)':-2",
                "-c:v",
                "libx264",
                "-preset",
                "veryfast",
                "-crf",
                "24",
                "-maxrate",
                "2500k",
                "-bufsize",
                "5000k",
                "-pix_fmt",
                "yuv420p",
                "-c:a",
                "aac",
                "-b:a",
                "128k",
                "-ac",
                "2",
                "-movflags",
                "+faststart",
            ]);
            VIDEO_TRANSCODE_TIMEOUT
        };
        cmd.arg(&tmp_mp4);

        let status = tokio::time::timeout(timeout, cmd.status()).await;
        let ok = matches!(status, Ok(Ok(st)) if st.success());
        if !ok {
            let _ = tokio::fs::remove_file(&tmp_mp4).await;
            return Ok(ResolvedPreviewSource::PassthroughOriginal);
        }

        let out_meta = match tokio::fs::metadata(&tmp_mp4).await {
            Ok(m) if m.len() > 0 => m,
            _ => {
                let _ = tokio::fs::remove_file(&tmp_mp4).await;
                return Ok(ResolvedPreviewSource::PassthroughOriginal);
            }
        };

        // If transcoded video ended up larger than a web-playable original MP4, keep original.
        if !remux_only && desc.mime_type == "video/mp4" && out_meta.len() >= desc.size_bytes {
            let _ = tokio::fs::remove_file(&tmp_mp4).await;
            return Ok(ResolvedPreviewSource::PassthroughOriginal);
        }

        let final_path = self
            .commit_disk_preview_file_async(
                cache_key,
                &tmp_mp4,
                "video/mp4",
                derived_etag,
                out_meta.len(),
            )
            .await?;

        Ok(ResolvedPreviewSource::Disk {
            path: final_path,
            mime_type: "video/mp4".to_string(),
            etag: derived_etag.to_string(),
        })
    }

    fn disk_preview_paths(&self, cache_key: &str) -> (PathBuf, PathBuf) {
        (
            self.cache_dir.join(format!("{cache_key}.bin")),
            self.cache_dir.join(format!("{cache_key}.meta")),
        )
    }

    async fn read_disk_preview_meta(&self, cache_key: &str) -> Option<(PathBuf, DiskPreviewMeta)> {
        let (bin_path, meta_path) = self.disk_preview_paths(cache_key);
        let meta_bytes = tokio::fs::read(&meta_path).await.ok()?;
        let meta: DiskPreviewMeta = serde_json::from_slice(&meta_bytes).ok()?;
        let fs_meta = tokio::fs::metadata(&bin_path).await.ok()?;
        if fs_meta.len() != meta.size_bytes {
            return None;
        }
        Some((bin_path, meta))
    }

    fn write_disk_preview_bytes_sync(
        &self,
        cache_key: &str,
        mime_type: &str,
        etag: &str,
        bytes: &[u8],
    ) -> Result<PathBuf, String> {
        std::fs::create_dir_all(&self.cache_dir)
            .map_err(|e| format!("failed creating preview cache dir: {e}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ =
                std::fs::set_permissions(&self.cache_dir, std::fs::Permissions::from_mode(0o700));
        }
        let (bin_path, meta_path) = self.disk_preview_paths(cache_key);
        let suffix = Uuid::new_v4().simple().to_string();
        let tmp_bin = self
            .cache_dir
            .join(format!(".{cache_key}.{suffix}.bin.tmp"));
        let tmp_meta = self
            .cache_dir
            .join(format!(".{cache_key}.{suffix}.meta.tmp"));

        std::fs::write(&tmp_bin, bytes).map_err(|e| format!("failed writing preview bin: {e}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&tmp_bin, std::fs::Permissions::from_mode(0o600));
        }

        let meta = DiskPreviewMeta {
            mime_type: mime_type.to_string(),
            etag: etag.to_string(),
            size_bytes: bytes.len() as u64,
            cached_at_ms: unix_ms_now(),
        };
        let meta_json =
            serde_json::to_vec(&meta).map_err(|e| format!("failed encoding preview meta: {e}"))?;
        if let Err(e) = std::fs::write(&tmp_meta, &meta_json) {
            let _ = std::fs::remove_file(&tmp_bin);
            return Err(format!("failed writing preview meta: {e}"));
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&tmp_meta, std::fs::Permissions::from_mode(0o600));
        }

        if let Err(e) = std::fs::rename(&tmp_bin, &bin_path) {
            let _ = std::fs::remove_file(&tmp_bin);
            let _ = std::fs::remove_file(&tmp_meta);
            return Err(format!("failed renaming preview bin: {e}"));
        }
        if let Err(e) = std::fs::rename(&tmp_meta, &meta_path) {
            let _ = std::fs::remove_file(&tmp_meta);
            return Err(format!("failed renaming preview meta: {e}"));
        }
        evict_preview_disk_cache_if_needed(&self.cache_dir);
        Ok(bin_path)
    }

    async fn commit_disk_preview_file_async(
        self: &Arc<Self>,
        cache_key: &str,
        tmp_bin: &Path,
        mime_type: &str,
        etag: &str,
        size_bytes: u64,
    ) -> Result<PathBuf, String> {
        let (bin_path, meta_path) = self.disk_preview_paths(cache_key);
        let suffix = Uuid::new_v4().simple().to_string();
        let tmp_meta = self
            .cache_dir
            .join(format!(".{cache_key}.{suffix}.meta.tmp"));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ =
                tokio::fs::set_permissions(tmp_bin, std::fs::Permissions::from_mode(0o600)).await;
        }
        let meta = DiskPreviewMeta {
            mime_type: mime_type.to_string(),
            etag: etag.to_string(),
            size_bytes,
            cached_at_ms: unix_ms_now(),
        };
        let meta_json =
            serde_json::to_vec(&meta).map_err(|e| format!("failed encoding preview meta: {e}"))?;
        if let Err(e) = tokio::fs::write(&tmp_meta, &meta_json).await {
            let _ = tokio::fs::remove_file(tmp_bin).await;
            return Err(format!("failed writing preview meta: {e}"));
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ =
                tokio::fs::set_permissions(&tmp_meta, std::fs::Permissions::from_mode(0o600)).await;
        }
        if let Err(e) = tokio::fs::rename(tmp_bin, &bin_path).await {
            let _ = tokio::fs::remove_file(tmp_bin).await;
            let _ = tokio::fs::remove_file(&tmp_meta).await;
            return Err(format!("failed committing preview file: {e}"));
        }
        if let Err(e) = tokio::fs::rename(&tmp_meta, &meta_path).await {
            let _ = tokio::fs::remove_file(&tmp_meta).await;
            return Err(format!("failed committing preview meta: {e}"));
        }
        let dir = self.cache_dir.clone();
        tokio::task::spawn_blocking(move || evict_preview_disk_cache_if_needed(&dir));
        Ok(bin_path)
    }
}

fn slice_memory_range(
    bytes: &[u8],
    mime_type: &str,
    etag: &str,
    offset_bytes: u64,
    max_bytes: u32,
    expected_etag: Option<&str>,
) -> MediaRangePayload {
    let total_size = bytes.len() as u64;
    if let Some(exp) = expected_etag.map(str::trim).filter(|s| !s.is_empty())
        && exp != etag
    {
        return MediaRangePayload {
            offset_bytes,
            total_size_bytes: total_size,
            mime_type: mime_type.to_string(),
            etag: etag.to_string(),
            eof: false,
            etag_mismatch: true,
            data: Vec::new(),
        };
    }
    if offset_bytes >= total_size {
        return MediaRangePayload {
            offset_bytes,
            total_size_bytes: total_size,
            mime_type: mime_type.to_string(),
            etag: etag.to_string(),
            eof: true,
            etag_mismatch: false,
            data: Vec::new(),
        };
    }
    let requested = if max_bytes == 0 {
        DEFAULT_MEDIA_RANGE_CHUNK_BYTES
    } else {
        max_bytes.clamp(4096, MAX_MEDIA_RANGE_CHUNK_BYTES)
    } as u64;
    let start = offset_bytes as usize;
    let end = (offset_bytes.saturating_add(requested).min(total_size)) as usize;
    let data = bytes[start..end].to_vec();
    let eof = (end as u64) >= total_size;
    MediaRangePayload {
        offset_bytes,
        total_size_bytes: total_size,
        mime_type: mime_type.to_string(),
        etag: etag.to_string(),
        eof,
        etag_mismatch: false,
        data,
    }
}

async fn should_passthrough_image_fast(desc: &AuthorizedMediaDescriptor) -> bool {
    if desc.mime_type.eq_ignore_ascii_case("image/svg+xml") {
        return true;
    }
    if desc.size_bytes <= IMAGE_PASSTHROUGH_MAX_BYTES {
        return true;
    }
    // Never freeze animated GIFs or animated WebP files.
    if desc.mime_type.eq_ignore_ascii_case("image/gif") {
        return true;
    }
    if desc.mime_type.eq_ignore_ascii_case("image/webp")
        && is_animated_webp_async(&desc.canonical_path).await
    {
        return true;
    }
    false
}

async fn is_animated_webp_async(path: &Path) -> bool {
    let Ok(mut file) = tokio::fs::File::open(path).await else {
        return false;
    };
    let mut buf = [0u8; 64];
    let Ok(n) = file.read(&mut buf).await else {
        return false;
    };
    let slice = &buf[..n];
    // RIFF....WEBPVP8X: byte 20 holds feature flags; bit 1 (0x02) = Animation.
    if slice.len() >= 21 && &slice[0..4] == b"RIFF" && &slice[8..16] == b"WEBPVP8X" {
        return (slice[20] & 0x02) != 0;
    }
    slice.windows(4).any(|w| w == b"ANIM")
}

/// Decode, orient, resize, and re-encode an image into a compact preview.
/// Returns `Ok(None)` when the untouched original should be served directly.
fn encode_image_thumbnail_sync(
    path: &Path,
    orig_mime: &str,
    orig_size: u64,
    max_edge: u32,
    quality: u8,
) -> Result<Option<(String, Vec<u8>)>, String> {
    let mut reader = ImageReader::open(path)
        .map_err(|e| format!("failed opening image for preview: {e}"))?
        .with_guessed_format()
        .map_err(|e| format!("failed sniffing image format: {e}"))?;

    let mut limits = Limits::default();
    limits.max_alloc = Some(MAX_DECODE_ALLOC_BYTES);
    limits.max_image_width = Some(MAX_DECODE_EDGE_PX);
    limits.max_image_height = Some(MAX_DECODE_EDGE_PX);
    reader.limits(limits);

    let Ok(mut decoder) = reader.into_decoder() else {
        // Unsupported format (e.g. AVIF/HEIC/ICO): transparently serve original.
        return Ok(None);
    };
    let orientation = decoder
        .orientation()
        .unwrap_or(image::metadata::Orientation::NoTransforms);
    let (raw_w, raw_h) = decoder.dimensions();

    if raw_w <= max_edge
        && raw_h <= max_edge
        && matches!(orig_mime, "image/jpeg" | "image/webp")
        && orig_size <= IMAGE_ALREADY_SMALL_ENCODED_BYTES
    {
        return Ok(None);
    }

    let mut img = match DynamicImage::from_decoder(decoder) {
        Ok(i) => i,
        Err(_) => return Ok(None),
    };
    img.apply_orientation(orientation);

    let (w, h) = (img.width(), img.height());
    let resized = if w > max_edge || h > max_edge {
        img.resize(max_edge, max_edge, FilterType::Triangle)
    } else {
        img
    };

    let has_alpha = image_has_transparency(&resized);
    let mut out = Vec::with_capacity(64 * 1024);
    let out_mime = if has_alpha {
        let rgba = resized.to_rgba8();
        let encoder = PngEncoder::new_with_quality(
            Cursor::new(&mut out),
            CompressionType::Fast,
            PngFilterType::Sub,
        );
        encoder
            .write_image(
                rgba.as_raw(),
                rgba.width(),
                rgba.height(),
                image::ExtendedColorType::Rgba8,
            )
            .map_err(|e| format!("failed encoding alpha preview PNG: {e}"))?;
        "image/png".to_string()
    } else {
        let rgb = resized.to_rgb8();
        let mut encoder = JpegEncoder::new_with_quality(&mut out, quality);
        encoder
            .encode(
                rgb.as_raw(),
                rgb.width(),
                rgb.height(),
                image::ExtendedColorType::Rgb8,
            )
            .map_err(|e| format!("failed encoding preview JPEG: {e}"))?;
        "image/jpeg".to_string()
    };

    if out.is_empty() || (out.len() as u64) >= orig_size {
        return Ok(None);
    }
    Ok(Some((out_mime, out)))
}

fn image_has_transparency(img: &DynamicImage) -> bool {
    if !img.color().has_alpha() {
        return false;
    }
    let rgba = img.to_rgba8();
    rgba.pixels().any(|p| p.0[3] < 255)
}

async fn run_ffmpeg_poster_extract(
    ffmpeg: &Path,
    src_path: &Path,
    seek_secs: &str,
    scale_filter: &str,
) -> Result<Vec<u8>, String> {
    let output = tokio::time::timeout(
        VIDEO_POSTER_TIMEOUT,
        tokio::process::Command::new(ffmpeg)
            .kill_on_drop(true)
            .stdin(std::process::Stdio::null())
            .args(["-v", "error", "-nostdin", "-ss", seek_secs, "-i"])
            .arg(src_path)
            .args([
                "-frames:v",
                "1",
                "-vf",
                scale_filter,
                "-f",
                "image2",
                "-c:v",
                "mjpeg",
                "-q:v",
                "4",
                "pipe:1",
            ])
            .output(),
    )
    .await
    .map_err(|_| "ffmpeg poster timed out".to_string())?
    .map_err(|e| format!("ffmpeg poster failed: {e}"))?;

    if !output.status.success() || output.stdout.is_empty() {
        return Err("ffmpeg poster produced empty output".to_string());
    }
    Ok(output.stdout)
}

fn find_ffmpeg_binary() -> Option<&'static Path> {
    static FFMPEG_PATH: OnceLock<Option<PathBuf>> = OnceLock::new();
    FFMPEG_PATH
        .get_or_init(|| {
            let exe_name = if cfg!(windows) {
                "ffmpeg.exe"
            } else {
                "ffmpeg"
            };
            if let Some(path_var) = std::env::var_os("PATH") {
                for dir in std::env::split_paths(&path_var) {
                    let cand = dir.join(exe_name);
                    if cand.is_file() {
                        return Some(cand);
                    }
                }
            }
            for fallback in [
                "/usr/bin/ffmpeg",
                "/usr/local/bin/ffmpeg",
                "/opt/homebrew/bin/ffmpeg",
            ] {
                let p = PathBuf::from(fallback);
                if p.is_file() {
                    return Some(p);
                }
            }
            None
        })
        .as_deref()
}

/// Pure-Rust top-level ISO BMFF (MP4/MOV) layout inspection result.
#[derive(Debug, Clone, Default)]
pub(crate) struct Mp4Layout {
    pub is_mp4: bool,
    pub moov_before_mdat: bool,
    pub duration_secs: Option<f64>,
}

/// Inspect an MP4/MOV file's top-level atoms by seeking box headers (reads only a few hundred bytes).
pub(crate) async fn inspect_mp4_layout_async(path: &Path) -> Mp4Layout {
    let Ok(mut file) = tokio::fs::File::open(path).await else {
        return Mp4Layout::default();
    };
    let Ok(meta) = file.metadata().await else {
        return Mp4Layout::default();
    };
    let file_len = meta.len();
    if file_len < 16 {
        return Mp4Layout::default();
    }

    let mut pos: u64 = 0;
    let mut is_mp4 = false;
    let mut moov_offset: Option<u64> = None;
    let mut moov_size: Option<u64> = None;
    let mut mdat_offset: Option<u64> = None;

    for _ in 0..64 {
        if pos + 8 > file_len {
            break;
        }
        if file.seek(std::io::SeekFrom::Start(pos)).await.is_err() {
            break;
        }
        let mut hdr = [0u8; 8];
        if file.read_exact(&mut hdr).await.is_err() {
            break;
        }
        let size32 = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as u64;
        let box_type = &hdr[4..8];
        let (box_size, header_len) = if size32 == 1 {
            let mut ext = [0u8; 8];
            if file.read_exact(&mut ext).await.is_err() {
                break;
            }
            (u64::from_be_bytes(ext), 16u64)
        } else if size32 == 0 {
            (file_len.saturating_sub(pos), 8u64)
        } else {
            (size32, 8u64)
        };
        if box_size < header_len || pos.saturating_add(box_size) > file_len {
            break;
        }
        match box_type {
            b"ftyp" => is_mp4 = true,
            b"moov" => {
                moov_offset = Some(pos + header_len);
                moov_size = Some(box_size - header_len);
            }
            b"mdat" if mdat_offset.is_none() => {
                mdat_offset = Some(pos);
            }
            _ => {}
        }
        pos = pos.saturating_add(box_size);
    }

    if !is_mp4 {
        return Mp4Layout::default();
    }

    let moov_before_mdat = match (moov_offset, mdat_offset) {
        (Some(moov), Some(mdat)) => moov < mdat,
        (Some(_), None) => true,
        _ => false,
    };

    // Parse `mvhd` inside `moov` (first 256 KiB of moov) to estimate average bitrate.
    let duration_secs = if let (Some(off), Some(sz)) = (moov_offset, moov_size) {
        let to_read = sz.min(256 * 1024) as usize;
        if file.seek(std::io::SeekFrom::Start(off)).await.is_ok() {
            let mut buf = vec![0u8; to_read];
            if file.read_exact(&mut buf).await.is_ok() {
                parse_mvhd_duration_secs(&buf)
            } else {
                None
            }
        } else {
            None
        }
    } else {
        None
    };

    Mp4Layout {
        is_mp4,
        moov_before_mdat,
        duration_secs,
    }
}

fn parse_mvhd_duration_secs(moov_body: &[u8]) -> Option<f64> {
    let mut pos = 0usize;
    while pos + 8 <= moov_body.len() {
        let size = u32::from_be_bytes([
            moov_body[pos],
            moov_body[pos + 1],
            moov_body[pos + 2],
            moov_body[pos + 3],
        ]) as usize;
        let kind = &moov_body[pos + 4..pos + 8];
        if size < 8 || pos + size > moov_body.len() {
            break;
        }
        if kind == b"mvhd" && size >= 32 {
            let body = &moov_body[pos + 8..pos + size];
            let version = body[0];
            if version == 0 && body.len() >= 20 {
                let timescale = u32::from_be_bytes([body[12], body[13], body[14], body[15]]);
                let duration = u32::from_be_bytes([body[16], body[17], body[18], body[19]]);
                if timescale > 0 {
                    return Some(f64::from(duration) / f64::from(timescale));
                }
            } else if version == 1 && body.len() >= 32 {
                let timescale = u32::from_be_bytes([body[20], body[21], body[22], body[23]]);
                let duration = u64::from_be_bytes([
                    body[24], body[25], body[26], body[27], body[28], body[29], body[30], body[31],
                ]);
                if timescale > 0 {
                    return Some((duration as f64) / f64::from(timescale));
                }
            }
        }
        pos += size;
    }
    None
}

fn compute_preview_cache_key(canonical: &Path, source_etag: &str, variant: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(canonical.to_string_lossy().as_bytes());
    hasher.update([0u8]);
    hasher.update(source_etag.as_bytes());
    hasher.update([0u8]);
    hasher.update(variant.as_bytes());
    let digest = hasher.finalize();
    let mut hex = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{b:02x}");
    }
    hex
}

fn evict_preview_disk_cache_if_needed(dir: &Path) {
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
    if total <= PREVIEW_DISK_BUDGET_BYTES {
        return;
    }
    files.sort_by_key(|(_, _, modified)| *modified);
    for (bin_path, len, _) in files {
        if total <= (PREVIEW_DISK_BUDGET_BYTES * 3) / 4 {
            break;
        }
        let _ = std::fs::remove_file(&bin_path);
        let _ = std::fs::remove_file(bin_path.with_extension("meta"));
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
    use image::{Rgba, RgbaImage};

    #[test]
    fn large_opaque_png_shrinks_dramatically_to_compact_jpeg_preview() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let png_path = tmp.path().join("overview_blind.png");

        // Create a noisy 1600x2400 opaque PNG (> 1 MiB) resembling a multi-panel collage.
        let mut img = RgbaImage::new(1600, 2400);
        for (x, y, px) in img.enumerate_pixels_mut() {
            let r = ((x.wrapping_mul(37) ^ y.wrapping_mul(17)) & 0xFF) as u8;
            let g = ((x.wrapping_mul(13).wrapping_add(y.wrapping_mul(29))) & 0xFF) as u8;
            let b = ((x ^ y).wrapping_mul(19) & 0xFF) as u8;
            *px = Rgba([r, g, b, 255]);
        }
        img.save(&png_path).expect("save png");
        let orig_len = std::fs::metadata(&png_path).expect("meta").len();
        assert!(orig_len > IMAGE_PASSTHROUGH_MAX_BYTES);

        let result = encode_image_thumbnail_sync(&png_path, "image/png", orig_len, 1280, 82)
            .expect("encode")
            .expect("must transcode large opaque png");
        assert_eq!(result.0, "image/jpeg");
        assert!(
            (result.1.len() as u64) * 4 < orig_len,
            "preview ({}) should be dramatically smaller than original ({orig_len})",
            result.1.len()
        );

        let decoded = image::load_from_memory(&result.1).expect("decode jpeg preview");
        assert!(decoded.width() <= 1280 && decoded.height() <= 1280);
    }

    #[test]
    fn transparent_png_preserves_alpha_channel_when_downscaled() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let png_path = tmp.path().join("transparent_ui.png");

        let mut img = RgbaImage::new(1800, 1200);
        for (x, y, px) in img.enumerate_pixels_mut() {
            let alpha = if x < 200 { 0 } else { 255 };
            let r = ((x * 23 + y * 11) & 0xFF) as u8;
            let g = (((x * 7) ^ (y * 31)) & 0xFF) as u8;
            *px = Rgba([r, g, 128, alpha]);
        }
        img.save(&png_path).expect("save alpha png");
        let orig_len = std::fs::metadata(&png_path).expect("meta").len();

        let result = encode_image_thumbnail_sync(&png_path, "image/png", orig_len, 960, 82)
            .expect("encode")
            .expect("must downscale transparent png");
        assert_eq!(result.0, "image/png");
        let decoded = image::load_from_memory(&result.1).expect("decode png preview");
        assert!(decoded.width() <= 960 && decoded.height() <= 960);
        assert!(image_has_transparency(&decoded));
    }

    #[tokio::test]
    async fn mp4_layout_inspector_detects_faststart_and_tail_moov_with_duration() {
        let tmp = tempfile::tempdir().expect("tempdir");

        // Build minimal mvhd v0 box (timescale=1000, duration=12000 => 12.0s)
        let mut mvhd = Vec::new();
        mvhd.extend_from_slice(&32u32.to_be_bytes());
        mvhd.extend_from_slice(b"mvhd");
        mvhd.extend_from_slice(&[0u8; 12]); // version(0)+flags+creation+mod
        mvhd.extend_from_slice(&1000u32.to_be_bytes()); // timescale
        mvhd.extend_from_slice(&12_000u32.to_be_bytes()); // duration
        mvhd.extend_from_slice(&[0u8; 4]);

        let mut moov = Vec::new();
        moov.extend_from_slice(&((8 + mvhd.len()) as u32).to_be_bytes());
        moov.extend_from_slice(b"moov");
        moov.extend_from_slice(&mvhd);

        let mut ftyp = Vec::new();
        ftyp.extend_from_slice(&16u32.to_be_bytes());
        ftyp.extend_from_slice(b"ftypisom");
        ftyp.extend_from_slice(&[0u8; 4]);

        let mut mdat = Vec::new();
        mdat.extend_from_slice(&32u32.to_be_bytes());
        mdat.extend_from_slice(b"mdat");
        mdat.extend_from_slice(&[0xAAu8; 24]);

        let fast_path = tmp.path().join("fast.mp4");
        let mut fast_bytes = Vec::new();
        fast_bytes.extend_from_slice(&ftyp);
        fast_bytes.extend_from_slice(&moov);
        fast_bytes.extend_from_slice(&mdat);
        std::fs::write(&fast_path, fast_bytes).expect("write fast");

        let fast_layout = inspect_mp4_layout_async(&fast_path).await;
        assert!(fast_layout.is_mp4);
        assert!(fast_layout.moov_before_mdat);
        assert!((fast_layout.duration_secs.expect("duration") - 12.0).abs() < 0.01);

        let tail_path = tmp.path().join("tail.mp4");
        let mut tail_bytes = Vec::new();
        tail_bytes.extend_from_slice(&ftyp);
        tail_bytes.extend_from_slice(&mdat);
        tail_bytes.extend_from_slice(&moov);
        std::fs::write(&tail_path, tail_bytes).expect("write tail");

        let tail_layout = inspect_mp4_layout_async(&tail_path).await;
        assert!(tail_layout.is_mp4);
        assert!(!tail_layout.moov_before_mdat);
        assert!((tail_layout.duration_secs.expect("duration") - 12.0).abs() < 0.01);
    }
}
