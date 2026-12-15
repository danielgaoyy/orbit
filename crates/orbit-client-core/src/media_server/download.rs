use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use futures_util::stream::StreamExt;
use orbit_protocol::MAX_MEDIA_STREAM_FILE_BYTES;
use tokio::io::AsyncWriteExt;
use uuid::Uuid;

use crate::app_core::OrbitAppCore;
use crate::contract::ReadWorkspaceFileRequest;

use super::MediaServerState;
use super::cache::compute_cache_key;
use super::remote::{
    ChunkReadError, RemoteMedia, RemoteMediaMode, STREAM_CHUNK_BYTES, StreamCancelGuard,
};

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

        // Remote host: pipelined 256 KiB binary Range streaming (`ReadMediaRange`), falling back
        // to `ReadWorkspaceFile` for non-media files or legacy daemons.
        if !self.is_legacy_fallback(host_id) {
            let stream_id = self.next_stream_id();
            let mut cancel_guard = StreamCancelGuard::new(
                Arc::clone(self),
                Arc::clone(core),
                host_id.to_string(),
                stream_id,
            );
            let remote = RemoteMedia::new(
                self,
                core,
                host_id,
                cwd,
                trimmed,
                RemoteMediaMode::Original,
                stream_id,
            );
            match remote.probe(0, STREAM_CHUNK_BYTES).await {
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
                        let chunks =
                            remote.chunks(&cache_key, &etag, first_next_idx..=last_idx, None);
                        let mut chunks = std::pin::pin!(chunks);
                        while let Some(result) = chunks.next().await {
                            let bytes = match result {
                                Ok(chunk) => chunk.bytes,
                                Err(ChunkReadError::Changed) => {
                                    return Err(
                                        "remote file changed while downloading; please retry"
                                            .to_string(),
                                    );
                                }
                                Err(ChunkReadError::ReadFailed(message)) => return Err(message),
                            };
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
                    cancel_guard.disarm();
                    if total_size > 0
                        && written == total_size
                        && self.can_cache_complete_media(total_size)
                        && let Ok(bytes) = tokio::fs::read(tmp_path).await
                    {
                        self.cache_complete_media(cache_key, mime_type, etag, bytes);
                    }
                    return Ok(written);
                }
                Err((code, _)) if code == "invalid_wire_message" => {
                    cancel_guard.disarm();
                    self.mark_legacy_fallback(host_id);
                }
                Err((code, _)) if code == "read_media_failed" => {
                    cancel_guard.disarm();
                    // Non-media workspace file (e.g. .md/.json/.zip): fall back to ReadWorkspaceFile.
                }
                Err((_, msg)) => {
                    cancel_guard.disarm();
                    return Err(msg);
                }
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
