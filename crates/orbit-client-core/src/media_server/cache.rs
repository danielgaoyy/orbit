use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use uuid::Uuid;

use super::MediaServerState;

const MAX_CACHEABLE_FILE_BYTES: u64 = 16 * 1024 * 1024;
const DISK_CACHE_BUDGET_BYTES: u64 = 512 * 1024 * 1024;
#[cfg(any(target_os = "ios", target_os = "android", target_env = "ohos"))]
const CHUNK_CACHE_BUDGET_BYTES: usize = 24 * 1024 * 1024;
#[cfg(not(any(target_os = "ios", target_os = "android", target_env = "ohos")))]
const CHUNK_CACHE_BUDGET_BYTES: usize = 96 * 1024 * 1024;
const META_CACHE_TTL: Duration = Duration::from_secs(30);
const META_CACHE_MAX_ENTRIES: usize = 1024;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(super) struct DiskCacheMeta {
    pub(super) mime_type: String,
    pub(super) etag: String,
    pub(super) size_bytes: u64,
    cached_at_ms: i64,
}

#[derive(Clone)]
pub(super) struct RemoteMediaMeta {
    pub(super) mime_type: String,
    pub(super) etag: String,
    pub(super) total_size: u64,
    pub(super) cached_at: Instant,
}

#[derive(Default)]
pub(super) struct RemoteMediaMetaCache {
    entries: HashMap<String, (RemoteMediaMeta, u64)>,
    order: VecDeque<(String, u64)>,
    next_gen: u64,
}

impl RemoteMediaMetaCache {
    pub(super) fn get_fresh(&self, key: &str) -> Option<RemoteMediaMeta> {
        let (entry, _) = self.entries.get(key)?;
        if entry.cached_at.elapsed() <= META_CACHE_TTL {
            Some(entry.clone())
        } else {
            None
        }
    }

    pub(super) fn insert(&mut self, key: String, meta: RemoteMediaMeta) {
        self.next_gen = self.next_gen.wrapping_add(1);
        let g = self.next_gen;
        self.entries.insert(key.clone(), (meta, g));
        self.order.push_back((key, g));
        while self.entries.len() > META_CACHE_MAX_ENTRIES {
            let Some((evict, evict_gen)) = self.order.pop_front() else {
                break;
            };
            if self
                .entries
                .get(&evict)
                .is_some_and(|(_, cur_g)| *cur_g == evict_gen)
            {
                self.entries.remove(&evict);
            }
        }
        self.maybe_compact_order();
    }

    pub(super) fn remove(&mut self, key: &str) {
        self.entries.remove(key);
        self.maybe_compact_order();
    }

    pub(super) fn evict_expired(&mut self) {
        self.entries
            .retain(|_, (meta, _)| meta.cached_at.elapsed() <= META_CACHE_TTL);
        self.maybe_compact_order();
    }

    pub(super) fn clear(&mut self) {
        self.entries.clear();
        self.entries.shrink_to_fit();
        self.order.clear();
        self.order.shrink_to_fit();
    }

    fn maybe_compact_order(&mut self) {
        if self.order.len() > self.entries.len().saturating_mul(2).saturating_add(64) {
            let entries = &self.entries;
            self.order
                .retain(|(k, g)| entries.get(k).is_some_and(|(_, cur_g)| *cur_g == *g));
        }
    }
}

#[derive(Hash, PartialEq, Eq, Clone)]
pub(super) struct ChunkCacheKey {
    pub(super) cache_key: String,
    pub(super) etag: String,
    pub(super) chunk_idx: u64,
}

pub(super) struct ChunkLruCache {
    entries: HashMap<ChunkCacheKey, (Arc<Vec<u8>>, u64)>,
    order: VecDeque<(ChunkCacheKey, u64)>,
    total_bytes: usize,
    budget_bytes: usize,
    next_gen: u64,
}

impl Default for ChunkLruCache {
    fn default() -> Self {
        Self::with_budget(CHUNK_CACHE_BUDGET_BYTES)
    }
}

impl ChunkLruCache {
    pub(super) fn with_budget(budget_bytes: usize) -> Self {
        Self {
            entries: HashMap::new(),
            order: VecDeque::new(),
            total_bytes: 0,
            budget_bytes,
            next_gen: 0,
        }
    }

    pub(super) fn get(&mut self, key: &ChunkCacheKey) -> Option<Arc<Vec<u8>>> {
        let entry = self.entries.get_mut(key)?;
        self.next_gen = self.next_gen.wrapping_add(1);
        let g = self.next_gen;
        entry.1 = g;
        let val = Arc::clone(&entry.0);
        self.order.push_back((key.clone(), g));
        self.maybe_compact_order();
        Some(val)
    }

    pub(super) fn insert(&mut self, key: ChunkCacheKey, bytes: Arc<Vec<u8>>) {
        if bytes.is_empty() || bytes.len() > self.budget_bytes {
            return;
        }
        if let Some((prev, _)) = self.entries.remove(&key) {
            self.total_bytes = self.total_bytes.saturating_sub(prev.len());
        }
        self.next_gen = self.next_gen.wrapping_add(1);
        let g = self.next_gen;
        self.total_bytes = self.total_bytes.saturating_add(bytes.len());
        self.entries.insert(key.clone(), (bytes, g));
        self.order.push_back((key, g));
        self.evict_to_target(self.budget_bytes);
        self.maybe_compact_order();
    }

    pub(super) fn trim_to_fraction(&mut self, divisor: usize) {
        let target = self.budget_bytes / divisor.max(1);
        self.evict_to_target(target);
        self.order
            .retain(|(k, g)| self.entries.get(k).is_some_and(|(_, cur_g)| *cur_g == *g));
    }

    pub(super) fn clear(&mut self) {
        self.entries.clear();
        self.entries.shrink_to_fit();
        self.order.clear();
        self.order.shrink_to_fit();
        self.total_bytes = 0;
    }

    #[cfg(test)]
    pub(super) fn total_bytes(&self) -> usize {
        self.total_bytes
    }

    fn evict_to_target(&mut self, target_bytes: usize) {
        while self.total_bytes > target_bytes {
            let Some((evict, evict_gen)) = self.order.pop_front() else {
                break;
            };
            if self
                .entries
                .get(&evict)
                .is_some_and(|(_, cur_g)| *cur_g == evict_gen)
                && let Some((removed, _)) = self.entries.remove(&evict)
            {
                self.total_bytes = self.total_bytes.saturating_sub(removed.len());
            }
        }
    }

    fn maybe_compact_order(&mut self) {
        if self.order.len() > self.entries.len().saturating_mul(2).saturating_add(64) {
            let entries = &self.entries;
            self.order
                .retain(|(k, g)| entries.get(k).is_some_and(|(_, cur_g)| *cur_g == *g));
        }
    }
}

#[derive(Default)]
pub(super) struct InMemoryMediaCache {
    entries: HashMap<String, (Arc<CachedMediaBlob>, u64)>,
    order: VecDeque<(String, u64)>,
    total_bytes: usize,
    next_gen: u64,
}

pub(super) struct CachedMediaBlob {
    pub(super) mime_type: String,
    pub(super) etag: String,
    pub(super) bytes: Vec<u8>,
}

#[cfg(any(target_os = "ios", target_os = "android", target_env = "ohos"))]
const MEM_CACHE_BUDGET_BYTES: usize = 8 * 1024 * 1024;
#[cfg(not(any(target_os = "ios", target_os = "android", target_env = "ohos")))]
const MEM_CACHE_BUDGET_BYTES: usize = 32 * 1024 * 1024;
#[cfg(any(target_os = "ios", target_os = "android", target_env = "ohos"))]
const MEM_CACHE_MAX_ENTRY_BYTES: usize = 4 * 1024 * 1024;
#[cfg(not(any(target_os = "ios", target_os = "android", target_env = "ohos")))]
const MEM_CACHE_MAX_ENTRY_BYTES: usize = 8 * 1024 * 1024;

impl InMemoryMediaCache {
    pub(super) fn get(&mut self, key: &str) -> Option<Arc<CachedMediaBlob>> {
        let entry = self.entries.get_mut(key)?;
        self.next_gen = self.next_gen.wrapping_add(1);
        let g = self.next_gen;
        entry.1 = g;
        let val = Arc::clone(&entry.0);
        self.order.push_back((key.to_string(), g));
        self.maybe_compact_order();
        Some(val)
    }

    fn insert(&mut self, key: String, blob: Arc<CachedMediaBlob>) {
        if blob.bytes.len() > MEM_CACHE_MAX_ENTRY_BYTES {
            return;
        }
        if let Some((prev, _)) = self.entries.remove(&key) {
            self.total_bytes = self.total_bytes.saturating_sub(prev.bytes.len());
        }
        self.next_gen = self.next_gen.wrapping_add(1);
        let g = self.next_gen;
        self.total_bytes = self.total_bytes.saturating_add(blob.bytes.len());
        self.entries.insert(key.clone(), (blob, g));
        self.order.push_back((key, g));
        self.evict_to_target(MEM_CACHE_BUDGET_BYTES);
        self.maybe_compact_order();
    }

    pub(super) fn trim_to_fraction(&mut self, divisor: usize) {
        let target = MEM_CACHE_BUDGET_BYTES / divisor.max(1);
        self.evict_to_target(target);
        self.order
            .retain(|(k, g)| self.entries.get(k).is_some_and(|(_, cur_g)| *cur_g == *g));
    }

    pub(super) fn clear(&mut self) {
        self.entries.clear();
        self.entries.shrink_to_fit();
        self.order.clear();
        self.order.shrink_to_fit();
        self.total_bytes = 0;
    }

    #[cfg(test)]
    pub(super) fn total_bytes(&self) -> usize {
        self.total_bytes
    }

    fn evict_to_target(&mut self, target_bytes: usize) {
        while self.total_bytes > target_bytes {
            let Some((evict_key, evict_gen)) = self.order.pop_front() else {
                break;
            };
            if self
                .entries
                .get(&evict_key)
                .is_some_and(|(_, cur_g)| *cur_g == evict_gen)
                && let Some((removed, _)) = self.entries.remove(&evict_key)
            {
                self.total_bytes = self.total_bytes.saturating_sub(removed.bytes.len());
            }
        }
    }

    fn maybe_compact_order(&mut self) {
        if self.order.len() > self.entries.len().saturating_mul(2).saturating_add(64) {
            let entries = &self.entries;
            self.order
                .retain(|(k, g)| entries.get(k).is_some_and(|(_, cur_g)| *cur_g == *g));
        }
    }
}

impl MediaServerState {
    pub(super) fn can_cache_complete_media(&self, size: u64) -> bool {
        size <= MEM_CACHE_MAX_ENTRY_BYTES as u64
            || (size <= MAX_CACHEABLE_FILE_BYTES && self.cache_dir.is_some())
    }

    pub(super) fn cache_complete_media(
        self: &Arc<Self>,
        key: String,
        mime_type: String,
        etag: String,
        bytes: Vec<u8>,
    ) {
        if !self.can_cache_complete_media(bytes.len() as u64) {
            return;
        }
        let blob = Arc::new(CachedMediaBlob {
            mime_type,
            etag,
            bytes,
        });
        if let Ok(mut cache) = self.mem_cache.lock() {
            cache.insert(key.clone(), Arc::clone(&blob));
        }
        if self.cache_dir.is_some() {
            let server = Arc::clone(self);
            tokio::task::spawn_blocking(move || server.write_disk_cache_sync(&key, &blob));
        }
    }

    fn disk_cache_paths(&self, cache_key: &str) -> Option<(PathBuf, PathBuf)> {
        let dir = self.cache_dir.as_ref()?;
        Some((
            dir.join(format!("{cache_key}.bin")),
            dir.join(format!("{cache_key}.meta")),
        ))
    }

    fn chunk_disk_path(&self, key: &ChunkCacheKey) -> Option<PathBuf> {
        let dir = self.cache_dir.as_ref()?;
        let etag_hash = short_sha256_hex(&key.etag);
        Some(dir.join("chunks").join(format!(
            "{}_{}_{}.chk",
            key.cache_key, etag_hash, key.chunk_idx
        )))
    }

    pub(super) async fn read_disk_chunk(&self, key: &ChunkCacheKey) -> Option<Arc<Vec<u8>>> {
        let path = self.chunk_disk_path(key)?;
        let bytes = tokio::fs::read(&path).await.ok()?;
        if bytes.is_empty() {
            return None;
        }
        Some(Arc::new(bytes))
    }

    pub(super) fn persist_chunk_to_disk_async(
        self: &Arc<Self>,
        key: ChunkCacheKey,
        bytes: Arc<Vec<u8>>,
    ) {
        if self.cache_dir.is_none() || bytes.is_empty() {
            return;
        }
        let server = Arc::clone(self);
        tokio::task::spawn_blocking(move || server.write_disk_chunk_sync(&key, &bytes));
    }

    fn write_disk_chunk_sync(&self, key: &ChunkCacheKey, bytes: &[u8]) {
        let Some(base_dir) = self.cache_dir.as_ref() else {
            return;
        };
        let chunks_dir = base_dir.join("chunks");
        if std::fs::create_dir_all(&chunks_dir).is_err() {
            return;
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(base_dir, std::fs::Permissions::from_mode(0o700));
            let _ = std::fs::set_permissions(&chunks_dir, std::fs::Permissions::from_mode(0o700));
        }
        let Some(final_path) = self.chunk_disk_path(key) else {
            return;
        };
        self.ensure_disk_cache_seeded(base_dir);
        if final_path.exists() {
            return;
        }
        let suffix = Uuid::new_v4().simple().to_string();
        let tmp_path = chunks_dir.join(format!(".{}.{}.chk.tmp", key.cache_key, suffix));
        if std::fs::write(&tmp_path, bytes).is_err() {
            let _ = std::fs::remove_file(&tmp_path);
            return;
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&tmp_path, std::fs::Permissions::from_mode(0o600));
        }
        let prev_len = std::fs::metadata(&final_path).map(|m| m.len()).unwrap_or(0);
        if std::fs::rename(&tmp_path, &final_path).is_err() {
            let _ = std::fs::remove_file(&tmp_path);
            return;
        }
        self.record_disk_write_and_evict_if_needed(base_dir, bytes.len() as u64, prev_len);
    }

    pub(super) async fn read_disk_cache_meta(
        &self,
        cache_key: &str,
    ) -> Option<(PathBuf, DiskCacheMeta)> {
        let (bin_path, meta_path) = self.disk_cache_paths(cache_key)?;
        let meta_bytes = tokio::fs::read(&meta_path).await.ok()?;
        let meta: DiskCacheMeta = serde_json::from_slice(&meta_bytes).ok()?;
        let fs_meta = tokio::fs::metadata(&bin_path).await.ok()?;
        if fs_meta.len() != meta.size_bytes {
            return None;
        }
        Some((bin_path, meta))
    }

    fn write_disk_cache_sync(&self, cache_key: &str, blob: &CachedMediaBlob) {
        let Some(dir) = self.cache_dir.as_ref() else {
            return;
        };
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
        self.ensure_disk_cache_seeded(dir);
        let prev_len = std::fs::metadata(&bin_path).map(|m| m.len()).unwrap_or(0);
        let suffix = Uuid::new_v4().simple().to_string();
        let tmp_bin = dir.join(format!(".{cache_key}.{suffix}.bin.tmp"));
        let tmp_meta = dir.join(format!(".{cache_key}.{suffix}.meta.tmp"));
        if std::fs::write(&tmp_bin, &blob.bytes).is_err() {
            let _ = std::fs::remove_file(&tmp_bin);
            return;
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&tmp_bin, std::fs::Permissions::from_mode(0o600));
        }
        let meta = DiskCacheMeta {
            mime_type: blob.mime_type.clone(),
            etag: blob.etag.clone(),
            size_bytes: blob.bytes.len() as u64,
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
        self.record_disk_write_and_evict_if_needed(dir, blob.bytes.len() as u64, prev_len);
    }

    fn ensure_disk_cache_seeded(&self, dir: &Path) {
        use std::sync::atomic::Ordering;
        self.disk_cache_seeded.get_or_init(|| {
            let initial = scan_disk_cache_total_bytes(dir);
            self.disk_cache_bytes.store(initial, Ordering::Release);
        });
    }

    fn record_disk_write_and_evict_if_needed(
        &self,
        dir: &Path,
        added_bytes: u64,
        replaced_bytes: u64,
    ) {
        use std::sync::atomic::Ordering;
        self.ensure_disk_cache_seeded(dir);
        let est = if added_bytes >= replaced_bytes {
            let delta = added_bytes - replaced_bytes;
            self.disk_cache_bytes
                .fetch_add(delta, Ordering::AcqRel)
                .saturating_add(delta)
        } else {
            let delta = replaced_bytes - added_bytes;
            let mut cur = self.disk_cache_bytes.load(Ordering::Acquire);
            loop {
                let next = cur.saturating_sub(delta);
                match self.disk_cache_bytes.compare_exchange_weak(
                    cur,
                    next,
                    Ordering::AcqRel,
                    Ordering::Acquire,
                ) {
                    Ok(_) => break next,
                    Err(actual) => cur = actual,
                }
            }
        };
        if est > DISK_CACHE_BUDGET_BYTES {
            let remaining = evict_disk_cache_if_needed(dir);
            self.disk_cache_bytes.store(remaining, Ordering::Release);
        }
    }
}

pub(super) fn compute_cache_key(host_id: &str, cwd: &str, path: &str) -> String {
    compute_variant_cache_key(host_id, cwd, path, "")
}

pub(super) fn compute_variant_cache_key(
    host_id: &str,
    cwd: &str,
    path: &str,
    variant_tag: &str,
) -> String {
    let mut hasher = Sha256::new();
    hasher.update(host_id.as_bytes());
    hasher.update([0u8]);
    hasher.update(cwd.as_bytes());
    hasher.update([0u8]);
    hasher.update(path.as_bytes());
    if !variant_tag.is_empty() {
        hasher.update([0u8]);
        hasher.update(variant_tag.as_bytes());
    }
    let digest = hasher.finalize();
    let mut hex = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{b:02x}");
    }
    hex
}

fn short_sha256_hex(raw: &str) -> String {
    let digest = Sha256::digest(raw.as_bytes());
    let mut hex = String::with_capacity(16);
    for b in &digest[..8] {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{b:02x}");
    }
    hex
}

fn scan_disk_cache_total_bytes(dir: &Path) -> u64 {
    let mut total = 0u64;
    if let Ok(entries) = std::fs::read_dir(dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) == Some("bin")
                && let Ok(meta) = entry.metadata()
            {
                total = total.saturating_add(meta.len());
            }
        }
    }
    if let Ok(entries) = std::fs::read_dir(dir.join("chunks")) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) == Some("chk")
                && let Ok(meta) = entry.metadata()
            {
                total = total.saturating_add(meta.len());
            }
        }
    }
    total
}

fn evict_disk_cache_if_needed(dir: &Path) -> u64 {
    let mut files: Vec<(PathBuf, u64, SystemTime, bool)> = Vec::new();
    let mut total = 0u64;
    if let Ok(entries) = std::fs::read_dir(dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("bin") {
                continue;
            }
            if let Ok(meta) = entry.metadata() {
                let len = meta.len();
                let modified = meta.modified().unwrap_or(UNIX_EPOCH);
                total = total.saturating_add(len);
                files.push((path, len, modified, true));
            }
        }
    }
    let chunks_dir = dir.join("chunks");
    if let Ok(entries) = std::fs::read_dir(&chunks_dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("chk") {
                continue;
            }
            if let Ok(meta) = entry.metadata() {
                let len = meta.len();
                let modified = meta.modified().unwrap_or(UNIX_EPOCH);
                total = total.saturating_add(len);
                files.push((path, len, modified, false));
            }
        }
    }
    if total <= DISK_CACHE_BUDGET_BYTES {
        return total;
    }
    files.sort_by_key(|(_, _, modified, _)| *modified);
    for (file_path, len, _, has_meta) in files {
        if total <= (DISK_CACHE_BUDGET_BYTES * 3) / 4 {
            break;
        }
        let _ = std::fs::remove_file(&file_path);
        if has_meta {
            let meta_path = file_path.with_extension("meta");
            let _ = std::fs::remove_file(meta_path);
        }
        total = total.saturating_sub(len);
    }
    total
}

fn unix_ms_now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}
