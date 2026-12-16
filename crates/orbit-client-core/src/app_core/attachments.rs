//! Staging composer attachments on local and connected hosts.

use super::*;

struct AttachmentUploadTarget<'a> {
    host_id: &'a str,
    session: HostSessionHandle,
    daemon_version: Option<&'a str>,
    daemon_protocol_version: Option<u32>,
}

pub(super) fn version_supports_remote_attachments(raw: &str) -> bool {
    let clean = raw
        .trim()
        .trim_start_matches('v')
        .split(['-', '+'])
        .next()
        .unwrap_or("");
    let mut parts = clean.split('.').map(|s| s.parse::<u32>());
    let (Some(Ok(maj)), Some(Ok(min)), Some(Ok(pat))) = (parts.next(), parts.next(), parts.next())
    else {
        return true;
    };
    (maj, min, pat) >= (0, 3, 3)
}

impl OrbitAppCore {
    pub fn stage_attachment(
        self: &Arc<Self>,
        host_id: &str,
        filename: &str,
        _mime_type: Option<&str>,
        bytes: Vec<u8>,
    ) -> Result<StagedAttachmentView, ClientCoreError> {
        if bytes.is_empty() {
            return Err(ClientCoreError::Transport("Attachment is empty".into()));
        }
        let info = self
            .run_mobile_rpc(self.stage_attachment_on_host(host_id, filename, bytes))
            .map_err(ClientCoreError::Transport)?;
        Ok(StagedAttachmentView {
            path: info.path,
            filename: info.filename,
            size_bytes: info.size_bytes as u64,
        })
    }

    pub async fn stage_attachment_b64_on_host(
        self: &Arc<Self>,
        host_id: &str,
        filename: &str,
        data_b64: &str,
    ) -> Result<StagedAttachmentInfo, String> {
        let bytes = B64
            .decode(data_b64.trim())
            .map_err(|e| format!("invalid base64 attachment payload: {e}"))?;
        self.stage_attachment_on_host(host_id, filename, bytes)
            .await
    }

    pub async fn stage_attachment_on_host(
        self: &Arc<Self>,
        host_id: &str,
        filename: &str,
        bytes: Vec<u8>,
    ) -> Result<StagedAttachmentInfo, String> {
        const MAX_BYTES: usize = 25 * 1024 * 1024;
        const CHUNK_BYTES: usize = 512 * 1024;

        if bytes.len() > MAX_BYTES {
            return Err("Attachment exceeds 25 MiB limit".into());
        }

        let (session, is_local, daemon_version, daemon_protocol_version) = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            (
                h.session.clone(),
                h.is_local,
                h.daemon_version.clone(),
                h.daemon_protocol_version,
            )
        };

        let Some(session) = session else {
            if is_local {
                return stage_local_attachment(filename, &bytes);
            }
            return Err(
                "Remote host is disconnected; reconnect before uploading attachments".into(),
            );
        };

        let supports_remote_attachments = daemon_protocol_version.is_some_and(|pv| pv >= 2);
        if !supports_remote_attachments
            && let Some(ref ver) = daemon_version
            && !version_supports_remote_attachments(ver)
        {
            return Err(format!(
                "Remote orbit daemon (v{ver}) does not support remote attachment upload; please upgrade it to v0.3.3+"
            ));
        }

        let core = Arc::clone(self);
        let owned_host_id = host_id.to_string();
        let owned_filename = filename.to_string();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let result = core
                .upload_attachment_chunks(
                    AttachmentUploadTarget {
                        host_id: &owned_host_id,
                        session,
                        daemon_version: daemon_version.as_deref(),
                        daemon_protocol_version,
                    },
                    &owned_filename,
                    &bytes,
                    CHUNK_BYTES,
                )
                .await;
            let _ = res_tx.send(result);
        });

        res_rx
            .await
            .map_err(|_| "attachment upload task cancelled".to_string())?
    }

    async fn upload_attachment_chunks(
        self: &Arc<Self>,
        target: AttachmentUploadTarget<'_>,
        filename: &str,
        bytes: &[u8],
        chunk_size: usize,
    ) -> Result<StagedAttachmentInfo, String> {
        let AttachmentUploadTarget {
            host_id,
            session,
            daemon_version,
            daemon_protocol_version,
        } = target;
        let chunks: Vec<&[u8]> = if bytes.is_empty() {
            vec![&[]]
        } else {
            bytes.chunks(chunk_size).collect()
        };
        let total_chunks = chunks.len() as u32;
        let upload_id = Uuid::new_v4().simple().to_string();

        for (idx, slice) in chunks.into_iter().enumerate() {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

            {
                let mut guard = self
                    .hosts
                    .write()
                    .map_err(|_| "host state lock poisoned".to_string())?;
                let Some(h) = guard.get_mut(host_id) else {
                    return Err(format!("host `{host_id}` removed during attachment upload"));
                };
                if h.session.is_none() {
                    return Err("Host disconnected during attachment upload".into());
                }
                h.pending_rpcs.insert_typed(req_id, ack_tx);
            }

            let wire_msg = WireMessage::StageAttachmentChunk {
                request_id: req_id,
                upload_id: upload_id.clone(),
                filename: filename.to_string(),
                chunk_index: idx as u32,
                total_chunks,
                data_b64: B64.encode(slice),
            };

            if let Err(e) = session.send_wire(wire_msg).await {
                if let Ok(mut guard) = self.hosts.write()
                    && let Some(h) = guard.get_mut(host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                return Err(format!("failed to send attachment chunk: {e}"));
            }

            let ack: AttachmentStageAck = match tokio::time::timeout(
                Duration::from_secs(30),
                ack_rx,
            )
            .await
            {
                Ok(Ok(Ok(ack))) => ack,
                Ok(Ok(Err(rpc_err))) => return Err(rpc_err),
                Ok(Err(_)) => return Err("Host disconnected during attachment upload".into()),
                Err(_) => {
                    if let Ok(mut guard) = self.hosts.write()
                        && let Some(h) = guard.get_mut(host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    if !daemon_protocol_version.is_some_and(|pv| pv >= 2)
                        && let Some(ver) = daemon_version
                        && !version_supports_remote_attachments(ver)
                    {
                        return Err(format!(
                            "Remote orbit daemon (v{ver}) does not support remote attachment upload; please upgrade it to v0.3.3+"
                        ));
                    }
                    return Err("Timed out waiting for host to acknowledge attachment chunk".into());
                }
            };

            if idx + 1 == total_chunks as usize {
                if !ack.completed {
                    return Err("Daemon did not mark final attachment chunk as completed".into());
                }
                let remote_path = ack
                    .path
                    .ok_or_else(|| "Daemon did not return staged attachment path".to_string())?;
                return Ok(StagedAttachmentInfo {
                    path: remote_path,
                    filename: ack.filename.unwrap_or_else(|| filename.to_string()),
                    size_bytes: ack.size_bytes.map(|n| n as usize).unwrap_or(bytes.len()),
                });
            }
        }

        Err("Attachment upload ended without confirmation".into())
    }
}
