//! Turn event spill journals, manifests, gap rebuild staging, and streaming event buffering.

#[allow(unused_imports)]
use super::*;

pub(super) const UNFINALIZED_EVENT_BUF_SOFT_CAP: usize = 512;
pub(super) const UNFINALIZED_EVENT_BUF_MEM_CAP: usize = 4096;
pub(super) const PROMPT_DELIVERY_RECEIPT_TIMEOUT: Duration = Duration::from_secs(15);
pub(super) const DRIVER_BOOT_READY_TIMEOUT: Duration = Duration::from_secs(45);

#[derive(Debug, Clone)]
pub(super) struct UnfinalizedSentPrompt {
    pub(super) turn_id: String,
    pub(super) visible_text: String,
    pub(super) badges: Vec<PromptBadge>,
    pub(super) tree_oid: Option<String>,
    /// Optional driver-deferred prompt snapshot preserved in-memory when the live driver parked
    /// this prompt in its internal queue, so an in-process retry after a transient Phase B SQLite
    /// error can still persist `driver_deferred_prompts` atomically before returning `Ok` (R16-03).
    pub(super) deferred_driver_prompt: Option<orbit_store::StoredDriverDeferredPrompt>,
}

#[derive(Debug, Clone)]
pub(super) struct AwaitingAckPrompt {
    pub(super) prompt: UnfinalizedSentPrompt,
    /// Release-acquire flag shared with the `PromptDeliveryReceipt` moved into
    /// `DriverCommand::SendPrompt` (without retaining `oneshot::Sender`), so
    /// `ingest_driver_event_inner` only switches the active turn AFTER the driver loop has
    /// actually dequeued this command (R10-01).
    pub(super) acked: Arc<std::sync::atomic::AtomicBool>,
    /// Shared flag set once `DriverEvent::TurnActivated` has been enqueued onto the ordered
    /// `evt_tx` stream (or intentionally suppressed for duplicate/queued prompts) (R11-01).
    pub(super) barrier_emitted: Arc<std::sync::atomic::AtomicBool>,
    /// True when the live session has an ordered `evt_tx` event stream carrying
    /// `DriverEvent::TurnActivated` FIFO barriers; prevents preemptive active-turn switching
    /// before prior-turn events queued in `evt_rx` finish draining (R11-01).
    pub(super) uses_event_stream_barrier: bool,
    pub(super) enqueued_seq: u64,
}

/// Monotonically sequenced driver event stored in memory (`mem_events` / `pending_spill`)
/// so cross-medium replay is always strictly FIFO with zero reordering (R9-03 / R9-04 / R17-05).
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub(super) struct SequencedDriverEvent {
    pub(super) seq: u64,
    pub(super) expected_gen: u64,
    pub(super) evt: DriverEvent,
    #[serde(default)]
    pub(super) source_shim_seq: u64,
    #[serde(default)]
    pub(super) source_shim_gen: String,
}

/// On-disk JSONL record written to `<spill_dir>/<sha256(agent_id, message_id)>.jsonl`.
/// Carries an independent strictly contiguous 1-based `spill_index` (`1, 2, ..., expected_spill_count`)
/// decoupled from any in-memory streaming-coalescing `seq` gaps so clean-line truncation and line
/// swaps are deterministically detected during replay (R10-02 / R17-05).
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub(super) struct SpillJsonlRecord {
    pub(super) spill_index: u64,
    pub(super) seq: u64,
    pub(super) expected_gen: u64,
    pub(super) evt: DriverEvent,
    #[serde(default)]
    pub(super) source_shim_seq: u64,
    #[serde(default)]
    pub(super) source_shim_gen: String,
}

/// Atomic durability manifest `<spill_dir>/<sha256(agent_id, message_id)>.manifest.json` updated
/// via temp-file + `sync_all` + atomic `rename` after every successful JSONL append (R10-02 / R10-03).
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub(super) struct TurnSpillManifest {
    pub(super) agent_id: String,
    pub(super) message_id: String,
    pub(super) turn_id: String,
    pub(super) expected_spill_count: u64,
    pub(super) last_seq: u64,
}

/// Transactional spill replay checkpoint metadata passed into `ingest_driver_event_inner` during
/// strict spill replay so each timeline INSERT and checkpoint UPSERT commit in ONE SQLite tx
/// (R10-03).
#[derive(Debug, Clone)]
pub(super) struct SpillReplayCheckpointArg {
    pub(super) message_id: String,
    pub(super) turn_id: String,
    pub(super) spill_index: u64,
    pub(super) next_byte_offset: u64,
}

pub(super) fn spill_stem(agent_id: &str, message_id: &str) -> String {
    use sha2::{Digest, Sha256};
    let mut hasher = Sha256::new();
    hasher.update(agent_id.as_bytes());
    hasher.update([0u8]);
    hasher.update(message_id.as_bytes());
    let digest = hasher.finalize();
    let mut hex = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write;
        let _ = write!(&mut hex, "{b:02x}");
    }
    hex
}

pub(super) fn spill_jsonl_path(spill_dir: &Path, agent_id: &str, message_id: &str) -> PathBuf {
    spill_dir.join(format!("{}.jsonl", spill_stem(agent_id, message_id)))
}

pub(super) fn spill_manifest_path(spill_dir: &Path, agent_id: &str, message_id: &str) -> PathBuf {
    spill_dir.join(format!(
        "{}.manifest.json",
        spill_stem(agent_id, message_id)
    ))
}

pub(super) fn write_manifest_atomic(
    manifest_path: &Path,
    manifest: &TurnSpillManifest,
    fsync_file: bool,
) -> anyhow::Result<()> {
    use std::io::Write;
    let data = serde_json::to_vec(manifest)?;
    let tmp_name = format!(
        "{}.tmp.{}",
        manifest_path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("manifest.json"),
        Uuid::new_v4().simple()
    );
    let tmp_path = manifest_path.with_file_name(tmp_name);
    let write_res: anyhow::Result<()> = (|| {
        let mut f = std::fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(&tmp_path)?;
        f.write_all(&data)?;
        if fsync_file {
            f.sync_all()?;
        }
        Ok(())
    })();
    if let Err(err) = write_res {
        let _ = std::fs::remove_file(&tmp_path);
        return Err(err);
    }
    if let Err(err) = std::fs::rename(&tmp_path, manifest_path) {
        let _ = std::fs::remove_file(&tmp_path);
        return Err(err.into());
    }
    Ok(())
}

pub(super) enum BufferPushOutcome {
    Buffered,
    /// In-memory hard cap (`UNFINALIZED_EVENT_BUF_MEM_CAP`) is full and disk spill could not
    /// accept the event; caller must release locks and apply async backpressure without exceeding
    /// 4,096 in-memory events or silently dropping the event (R9-03).
    FullNeedsBackpressure(Box<DriverEvent>),
}

/// Bounded in-memory + deterministic disk-spilled FIFO buffer for driver turn events that arrive
/// after Phase B receiver acknowledgment and before Phase C commits `UserPrompt` + replay
/// (R6-01 / R7-01 / R8-03 / R9-03 / R9-04 / R10-02 / R10-03).
///
/// Hard invariant: `mem_events.len() + pending_spill.len() <= UNFINALIZED_EVENT_BUF_MEM_CAP` (4096)
/// at all times, all on-disk records carry strictly contiguous 1-based `spill_index` values backed
/// by an atomically updated `.manifest.json`, and `Drop` NEVER deletes incomplete spill files so
/// crash/restart recovery can seamlessly resume from SQLite `pending_turn_replay_checkpoints`.
#[derive(Default)]
pub(super) struct TurnEventBuffer {
    pub(super) next_seq: u64,
    /// In-memory events buffered before disk spill activates (coalescing streaming deltas).
    /// Flushed as a whole to `spill_path` and cleared on first overflow so memory drops to 0.
    pub(super) mem_events: Vec<SequencedDriverEvent>,
    /// Deterministic per-`(agent_id, message_id)` JSONL spill file containing strictly ordered
    /// `SpillJsonlRecord` lines with contiguous 1-based `spill_index`.
    pub(super) spill_path: Option<PathBuf>,
    /// Deterministic companion `.manifest.json` updated atomically after every JSONL append.
    pub(super) manifest_path: Option<PathBuf>,
    /// Number of events durably written to `spill_path` (equals highest on-disk `spill_index`).
    pub(super) spilled_count: usize,
    /// Highest `seq` durably written to `spill_path`.
    pub(super) last_spilled_seq: u64,
    /// Bounded fallback queue for events whose JSONL append temporarily failed (strictly ordered
    /// after `spill_path` by `seq`, flushed ahead of any subsequent append once file recovers).
    pub(super) pending_spill: VecDeque<SequencedDriverEvent>,
    /// Highest `seq` already durably persisted to SQLite during replay (`R9-04`).
    pub(super) replayed_up_to_seq: u64,
    /// Highest `spill_index` already durably persisted to SQLite during replay (`R10-02`/`R10-03`).
    pub(super) spill_committed_count: u64,
    /// Byte offset inside `spill_path` up to which every JSONL line has been durably committed
    /// to SQLite during replay (`R9-04`/`R10-03`).
    pub(super) spill_committed_byte_offset: u64,
}

impl TurnEventBuffer {
    pub(super) fn in_memory_len(&self) -> usize {
        self.mem_events.len() + self.pending_spill.len()
    }

    #[cfg(test)]
    pub(super) fn len(&self) -> usize {
        self.mem_events.len() + self.spilled_count + self.pending_spill.len()
    }

    pub(super) fn alloc_seq(&mut self) -> u64 {
        self.next_seq = self.next_seq.saturating_add(1);
        self.next_seq
    }

    pub(super) fn encode_spill_line(rec: &SpillJsonlRecord) -> anyhow::Result<Vec<u8>> {
        let mut line = serde_json::to_vec(rec)?;
        line.push(b'\n');
        Ok(line)
    }

    /// Hydrates an existing deterministic `(det_jsonl, det_manifest)` pair on disk if one already
    /// exists (e.g. from before a process restart) so newly flushed events append strictly after
    /// prior persisted `spill_index` records without EVER truncating prior durable records.
    /// Fails closed if only one of the pair exists or the manifest identity mismatches (R11-02).
    pub(super) fn ensure_existing_spill_hydrated(
        &mut self,
        spill_dir: &Path,
        agent_id: &str,
        message_id: &str,
    ) -> anyhow::Result<bool> {
        if self.spill_path.is_some() && self.manifest_path.is_some() {
            return Ok(true);
        }
        let path = spill_jsonl_path(spill_dir, agent_id, message_id);
        let manifest_path = spill_manifest_path(spill_dir, agent_id, message_id);
        let j_exists = path.exists();
        let m_exists = manifest_path.exists();
        if j_exists && !m_exists {
            anyhow::bail!(
                "turn spill manifest `{}` missing while JSONL `{}` exists",
                manifest_path.display(),
                path.display()
            );
        }
        if m_exists && !j_exists {
            anyhow::bail!(
                "turn spill JSONL `{}` missing while manifest `{}` exists",
                path.display(),
                manifest_path.display()
            );
        }
        if j_exists && m_exists {
            let bytes = std::fs::read(&manifest_path)?;
            let manifest: TurnSpillManifest = serde_json::from_slice(&bytes)?;
            if manifest.agent_id != agent_id || manifest.message_id != message_id {
                anyhow::bail!(
                    "turn spill manifest `{}` identity mismatch",
                    manifest_path.display()
                );
            }
            self.spill_path = Some(path);
            self.manifest_path = Some(manifest_path);
            self.spilled_count = manifest.expected_spill_count as usize;
            self.last_spilled_seq = manifest.last_seq;
            return Ok(true);
        }
        Ok(false)
    }

    /// Flushes ALL currently buffered `mem_events` (optionally plus `extra`) onto deterministic
    /// `<hash>.jsonl` + atomic `<hash>.manifest.json` with strictly contiguous 1-based
    /// `spill_index` values and clears `mem_events` (R10-02 / R10-03 / R11-02).
    pub(super) fn flush_mem_events_to_spill(
        &mut self,
        spill_dir: &Path,
        agent_id: &str,
        message_id: &str,
        turn_id: &str,
        extra: Option<&SequencedDriverEvent>,
    ) -> anyhow::Result<()> {
        use std::io::Write;
        let has_mem = self
            .mem_events
            .iter()
            .any(|e| e.seq > self.replayed_up_to_seq);
        if !has_mem && extra.is_none() {
            return Ok(());
        }
        std::fs::create_dir_all(spill_dir)?;
        let already_exists =
            self.ensure_existing_spill_hydrated(spill_dir, agent_id, message_id)?;
        let path = self
            .spill_path
            .clone()
            .unwrap_or_else(|| spill_jsonl_path(spill_dir, agent_id, message_id));
        let manifest_path = self
            .manifest_path
            .clone()
            .unwrap_or_else(|| spill_manifest_path(spill_dir, agent_id, message_id));

        let mut file = if already_exists {
            std::fs::OpenOptions::new().append(true).open(&path)?
        } else {
            std::fs::OpenOptions::new()
                .create(true)
                .truncate(true)
                .write(true)
                .open(&path)?
        };
        let start_len = if already_exists {
            file.metadata().map(|m| m.len()).ok()
        } else {
            None
        };
        let mut next_index = self.spilled_count as u64;
        let mut last_seq = self.last_spilled_seq;
        let write_result: anyhow::Result<(usize, u64)> = (|| {
            for ev in &self.mem_events {
                if ev.seq <= self.replayed_up_to_seq {
                    continue;
                }
                next_index += 1;
                last_seq = last_seq.max(ev.seq);
                let rec = SpillJsonlRecord {
                    spill_index: next_index,
                    seq: ev.seq,
                    expected_gen: ev.expected_gen,
                    evt: ev.evt.clone(),
                    source_shim_seq: ev.source_shim_seq,
                    source_shim_gen: ev.source_shim_gen.clone(),
                };
                let line = Self::encode_spill_line(&rec)?;
                file.write_all(&line)?;
            }
            if let Some(inc) = extra {
                next_index += 1;
                last_seq = last_seq.max(inc.seq);
                let inc_rec = SpillJsonlRecord {
                    spill_index: next_index,
                    seq: inc.seq,
                    expected_gen: inc.expected_gen,
                    evt: inc.evt.clone(),
                    source_shim_seq: inc.source_shim_seq,
                    source_shim_gen: inc.source_shim_gen.clone(),
                };
                let inc_line = Self::encode_spill_line(&inc_rec)?;
                file.write_all(&inc_line)?;
            }
            file.flush()?;
            file.sync_data()?;
            write_manifest_atomic(
                &manifest_path,
                &TurnSpillManifest {
                    agent_id: agent_id.to_string(),
                    message_id: message_id.to_string(),
                    turn_id: turn_id.to_string(),
                    expected_spill_count: next_index,
                    last_seq,
                },
                true,
            )?;
            Ok((next_index as usize, last_seq))
        })();
        match write_result {
            Ok((written, new_last_seq)) => {
                self.spill_path = Some(path);
                self.manifest_path = Some(manifest_path);
                self.spilled_count = written;
                self.last_spilled_seq = new_last_seq;
                self.mem_events.clear();
                Ok(())
            }
            Err(err) => {
                if already_exists {
                    if let Some(len) = start_len {
                        let _ = file.set_len(len);
                    }
                } else {
                    let _ = std::fs::remove_file(&path);
                    let _ = std::fs::remove_file(&manifest_path);
                }
                Err(err)
            }
        }
    }

    /// Transitions an in-memory buffer onto disk by flushing ALL `mem_events` plus `incoming` in
    /// strict contiguous 1-based `spill_index` order into the deterministic `<hash>.jsonl` +
    /// atomic `<hash>.manifest.json` and clearing `mem_events` so in-memory usage immediately
    /// drops to 0 (R9-03 / R10-02 / R10-03 / R11-02).
    pub(super) fn try_init_spill_from_mem(
        &mut self,
        spill_dir: &Path,
        agent_id: &str,
        message_id: &str,
        turn_id: &str,
        incoming: SequencedDriverEvent,
    ) -> Result<(), Box<SequencedDriverEvent>> {
        match self.flush_mem_events_to_spill(
            spill_dir,
            agent_id,
            message_id,
            turn_id,
            Some(&incoming),
        ) {
            Ok(()) => Ok(()),
            Err(err) => {
                tracing::warn!(%err, "Failed to initialize turn spill JSONL/manifest; applying backpressure");
                Err(Box::new(incoming))
            }
        }
    }

    /// Strict pre-replay flush of all `pending_spill` entries onto `(spill_path, manifest_path)`
    /// WITHOUT requiring a new incoming event. Rolls back partial JSONL writes via `set_len` and
    /// returns `Err` if `.jsonl` or `.manifest.json` cannot be written (R11-02).
    pub(super) fn flush_pending_spill_to_disk(
        &mut self,
        agent_id: &str,
        message_id: &str,
        turn_id: &str,
    ) -> anyhow::Result<()> {
        use std::io::Write;
        if self.pending_spill.is_empty() {
            return Ok(());
        }
        let (Some(path), Some(manifest_path)) = (&self.spill_path, &self.manifest_path) else {
            anyhow::bail!("turn spill paths missing while pending_spill is non-empty");
        };
        let mut file = std::fs::OpenOptions::new().append(true).open(path)?;
        let start_len = file.metadata().map(|m| m.len()).ok();
        let mut next_index = self.spilled_count as u64;
        let mut last_seq = self.last_spilled_seq;
        let batch_res: anyhow::Result<(usize, u64)> = (|| {
            for front in &self.pending_spill {
                if front.seq <= self.replayed_up_to_seq {
                    continue;
                }
                next_index += 1;
                last_seq = last_seq.max(front.seq);
                let rec = SpillJsonlRecord {
                    spill_index: next_index,
                    seq: front.seq,
                    expected_gen: front.expected_gen,
                    evt: front.evt.clone(),
                    source_shim_seq: front.source_shim_seq,
                    source_shim_gen: front.source_shim_gen.clone(),
                };
                let line = Self::encode_spill_line(&rec)?;
                file.write_all(&line)?;
            }
            file.flush()?;
            file.sync_data()?;
            write_manifest_atomic(
                manifest_path,
                &TurnSpillManifest {
                    agent_id: agent_id.to_string(),
                    message_id: message_id.to_string(),
                    turn_id: turn_id.to_string(),
                    expected_spill_count: next_index,
                    last_seq,
                },
                true,
            )?;
            Ok((next_index as usize, last_seq))
        })();
        match batch_res {
            Ok((new_count, new_last_seq)) => {
                self.pending_spill.clear();
                self.spilled_count = new_count;
                self.last_spilled_seq = new_last_seq;
                Ok(())
            }
            Err(err) => {
                if let Some(len) = start_len {
                    let _ = file.set_len(len);
                }
                Err(err)
            }
        }
    }

    /// Flushes `pending_spill` head-first into `spill_path` and then appends `incoming` with
    /// strictly contiguous 1-based `spill_index` values, atomically updating `.manifest.json`
    /// (R9-03 / R10-02 / R10-03). Rolls back any partial JSONL write via `set_len` if write,
    /// flush, or manifest update fails.
    pub(super) fn try_flush_pending_and_append(
        &mut self,
        agent_id: &str,
        message_id: &str,
        turn_id: &str,
        incoming: SequencedDriverEvent,
    ) -> Result<(), Box<SequencedDriverEvent>> {
        use std::io::Write;
        let (Some(path), Some(manifest_path)) = (&self.spill_path, &self.manifest_path) else {
            return Err(Box::new(incoming));
        };
        let open_res = std::fs::OpenOptions::new().append(true).open(path);
        match open_res {
            Ok(mut file) => {
                let start_len = file.metadata().map(|m| m.len()).ok();
                let mut next_index = self.spilled_count as u64;
                let batch_res: anyhow::Result<(usize, u64)> = (|| {
                    for front in &self.pending_spill {
                        next_index += 1;
                        let rec = SpillJsonlRecord {
                            spill_index: next_index,
                            seq: front.seq,
                            expected_gen: front.expected_gen,
                            evt: front.evt.clone(),
                            source_shim_seq: front.source_shim_seq,
                            source_shim_gen: front.source_shim_gen.clone(),
                        };
                        let line = Self::encode_spill_line(&rec)?;
                        file.write_all(&line)?;
                    }
                    next_index += 1;
                    let last_seq = incoming.seq;
                    let inc_rec = SpillJsonlRecord {
                        spill_index: next_index,
                        seq: incoming.seq,
                        expected_gen: incoming.expected_gen,
                        evt: incoming.evt.clone(),
                        source_shim_seq: incoming.source_shim_seq,
                        source_shim_gen: incoming.source_shim_gen.clone(),
                    };
                    let inc_line = Self::encode_spill_line(&inc_rec)?;
                    file.write_all(&inc_line)?;
                    file.flush()?;
                    let should_fsync = next_index <= 32 || next_index.is_multiple_of(256);
                    if should_fsync {
                        file.sync_data()?;
                    }
                    write_manifest_atomic(
                        manifest_path,
                        &TurnSpillManifest {
                            agent_id: agent_id.to_string(),
                            message_id: message_id.to_string(),
                            turn_id: turn_id.to_string(),
                            expected_spill_count: next_index,
                            last_seq,
                        },
                        should_fsync,
                    )?;
                    Ok((next_index as usize, last_seq))
                })();
                match batch_res {
                    Ok((new_count, new_last_seq)) => {
                        self.pending_spill.clear();
                        self.spilled_count = new_count;
                        self.last_spilled_seq = new_last_seq;
                        return Ok(());
                    }
                    Err(err) => {
                        if let Some(len) = start_len {
                            let _ = file.set_len(len);
                        }
                        tracing::warn!(
                            path = %path.display(),
                            %err,
                            "Turn spill JSONL/manifest append failed; rolled back partial write and queueing in pending_spill"
                        );
                    }
                }
            }
            Err(err) => {
                tracing::warn!(
                    path = %path.display(),
                    %err,
                    "Turn spill JSONL temporarily unwritable; queueing in bounded pending_spill"
                );
            }
        }
        if self.in_memory_len() < UNFINALIZED_EVENT_BUF_MEM_CAP {
            self.pending_spill.push_back(incoming);
            Ok(())
        } else if UnfinalizedPromptTracker::is_intermediate_streaming_event(&incoming.evt) {
            Ok(())
        } else if let Some(evict_idx) = self
            .pending_spill
            .iter()
            .position(|e| UnfinalizedPromptTracker::is_intermediate_streaming_event(&e.evt))
        {
            self.pending_spill.remove(evict_idx);
            self.pending_spill.push_back(incoming);
            Ok(())
        } else {
            Err(Box::new(incoming))
        }
    }

    /// Snapshots all unflushed in-memory events (`mem_events` followed by `pending_spill`) with
    /// strictly contiguous 1-based `spill_index` values starting after the already-spilled count
    /// so they can be durably mirrored into SQLite `pending_turn_replay_tail` when disk JSONL is
    /// unwritable (R12-03). Returns `(required_spill_count, records)`.
    pub(super) fn snapshot_unflushed_tail_records(
        &self,
        det_manifest: &Path,
    ) -> anyhow::Result<(u64, Vec<orbit_store::StoredTurnReplayTailRecord>)> {
        let base_spilled = if self.spilled_count > 0 {
            self.spilled_count as u64
        } else if let Ok(bytes) = std::fs::read(det_manifest)
            && let Ok(m) = serde_json::from_slice::<TurnSpillManifest>(&bytes)
        {
            m.expected_spill_count
        } else {
            0
        };
        let mut next_index = base_spilled;
        let mut records = Vec::new();
        for ev in self.mem_events.iter().chain(self.pending_spill.iter()) {
            if ev.seq <= self.replayed_up_to_seq {
                continue;
            }
            next_index += 1;
            records.push(orbit_store::StoredTurnReplayTailRecord {
                spill_index: next_index,
                seq: ev.seq,
                expected_gen: ev.expected_gen,
                payload_json: serde_json::to_string(&ev.evt)?,
                source_shim_seq: ev.source_shim_seq,
                source_shim_gen: ev.source_shim_gen.clone(),
            });
        }
        Ok((next_index, records))
    }
}

/// Extracts the trailing `_<step>` integer from a turn-scoped assistant segment `item_id`
/// (matching `OrbitStore::max_turn_segment_step`) so cold-reattached drivers never collide with
/// segments already written to verified `.jsonl` / SQLite recovery tails (R16-04).
pub(super) fn parse_turn_segment_step(item_id: &str, turn_id: &str) -> u64 {
    if item_id.is_empty() || turn_id.is_empty() || !item_id.contains(turn_id) {
        return 0;
    }
    item_id
        .rsplit('_')
        .next()
        .and_then(|s| s.parse::<u64>().ok())
        .unwrap_or(0)
}

/// Three-source open streaming assistant segment merger for cold reattach
/// (R16-04 / R17-04 / R17-05 / R18-04):
/// merges open (`streaming == true`) assistant segments, per-segment shim frame provenance
/// (`OpenSegmentReattachProvenance`), and highest segment step for `active_turn_id` strictly across:
/// 1. Main SQLite `timeline_events` (`main_open_segments`, `main_finalized_item_ids`, `main_max_step`);
/// 2. Verified `<hash>.jsonl` + `<hash>.manifest.json` spill files belonging to `active_turn_id`;
/// 3. SQLite `pending_turn_replay_tail` fallback rows belonging to `active_turn_id`.
///
/// Enforces three critical invariants:
/// - **R17-04 (monotonicity)**: Never shortens a longer open segment already persisted in main
///   SQLite (or an earlier source) and never reopens an already-finalized (`streaming == false`)
///   segment;
/// - **R17-05 (cursor-confirmed tail/JSONL provenance)**: New-format spill/tail events with
///   `source_shim_seq > confirmed_cursor` (same generation) are NOT preloaded because the surviving
///   shim will replay them cleanly;
/// - **R18-04 (unified checkpoint provenance & legacy overlap dedup)**: Main-timeline open segments
///   carry their persisted `source_shim_seq` into `covered_through_shim_seq` so replayed frames
///   `<= covered_through_shim_seq` are never double-concatenated even if `shim_cursor` lagged
///   behind `timeline_events`, while pre-R18 legacy rows/JSONL omitting `(source_shim_seq,
///   source_shim_gen)` set `has_legacy_unsequenced = true` so the provider deduplicates replayed
///   overlap across `(boot_seq, reattach_latest_seq]` without losing earlier pre-cursor text.
///
/// Strictly ignores spill logs belonging to OTHER unfinalized turns (e.g. an older turn A while
/// turn B is live) to preserve the R15-03 isolation invariant.
#[allow(clippy::too_many_arguments)]
pub(super) fn merge_reattach_open_streaming_segments(
    spill_dir: &Path,
    agent_id: &str,
    active_turn_id: &str,
    main_open_segments: Vec<orbit_store::StoredOpenStreamingSegment>,
    main_finalized_item_ids: &std::collections::HashSet<String>,
    main_max_step: u64,
    reattach_after_seq: Option<u64>,
    shim_generation_id: &str,
    delivered_with_tails: &[(
        orbit_store::StoredPendingPromptDispatch,
        Vec<orbit_store::StoredTurnReplayTailRecord>,
    )],
    active_checkpoints: &[orbit_store::StoredTurnReplayCheckpoint],
    extra_checkpoint_tails: &HashMap<String, Vec<orbit_store::StoredTurnReplayTailRecord>>,
) -> (
    Vec<(String, String)>,
    HashMap<String, orbit_providers::driver::OpenSegmentReattachProvenance>,
    u64,
) {
    struct MergedSegState {
        text: String,
        open: bool,
        covered_through_shim_seq: u64,
        first_source_shim_seq: u64,
        has_legacy_unsequenced: bool,
    }

    let mut seg_order: Vec<String> = Vec::new();
    let mut segs: HashMap<String, MergedSegState> = HashMap::new();
    let mut max_step = main_max_step;
    let confirmed_cursor = reattach_after_seq.filter(|&c| c < u64::MAX).unwrap_or(0);
    // R22-02: Only segments already confirmed at or before `step_cursor_ceiling` advance
    // `max_step` at boot. Post-cursor segments (`same_gen_seq > step_cursor_ceiling`, e.g.,
    // frame 5 `_2` persisted while frame 4 tool_call failed and cursor stayed at 3) are kept
    // deferred in providers until replay reaches frame 5, so `step_seq` must remain at the
    // cursor-confirmed watermark (`_1`) and mint `_2` (not `_3`) when frame 5 replays.
    let step_cursor_ceiling = reattach_after_seq.unwrap_or(0);

    for finalized_id in main_finalized_item_ids {
        if !finalized_id.is_empty() {
            segs.insert(
                finalized_id.clone(),
                MergedSegState {
                    text: String::new(),
                    open: false,
                    covered_through_shim_seq: 0,
                    first_source_shim_seq: 0,
                    has_legacy_unsequenced: false,
                },
            );
        }
    }

    for seg in main_open_segments {
        if seg.item_id.is_empty() || main_finalized_item_ids.contains(&seg.item_id) {
            continue;
        }
        let same_gen = seg.source_shim_gen.is_empty() || seg.source_shim_gen == shim_generation_id;
        let same_gen_seq = if seg.source_shim_seq > 0 && same_gen {
            seg.source_shim_seq
        } else {
            0
        };
        let same_gen_first_seq = if same_gen {
            if seg.first_source_shim_seq > 0 {
                seg.first_source_shim_seq
            } else {
                same_gen_seq
            }
        } else {
            0
        };
        if same_gen_first_seq == 0 || same_gen_first_seq <= step_cursor_ceiling {
            max_step = max_step.max(parse_turn_segment_step(&seg.item_id, active_turn_id));
        }
        let is_legacy = seg.source_shim_seq == 0;
        if let Some(existing) = segs.get_mut(&seg.item_id) {
            if existing.open {
                if seg.text.len() > existing.text.len() {
                    existing.text = seg.text;
                }
                existing.covered_through_shim_seq =
                    existing.covered_through_shim_seq.max(same_gen_seq);
                if same_gen_first_seq > 0 {
                    existing.first_source_shim_seq = if existing.first_source_shim_seq == 0 {
                        same_gen_first_seq
                    } else {
                        existing.first_source_shim_seq.min(same_gen_first_seq)
                    };
                }
                existing.has_legacy_unsequenced |= is_legacy;
            }
        } else {
            seg_order.push(seg.item_id.clone());
            segs.insert(
                seg.item_id,
                MergedSegState {
                    text: seg.text,
                    open: true,
                    covered_through_shim_seq: same_gen_seq,
                    first_source_shim_seq: same_gen_first_seq,
                    has_legacy_unsequenced: is_legacy,
                },
            );
        }
    }

    let apply_evt = |evt: &DriverEvent,
                     src_seq: u64,
                     is_legacy: bool,
                     segs: &mut HashMap<String, MergedSegState>,
                     seg_order: &mut Vec<String>,
                     max_step: &mut u64| match evt {
        DriverEvent::AssistantText {
            item_id,
            text,
            streaming,
        } if !item_id.is_empty() => {
            if src_seq == 0 || src_seq <= step_cursor_ceiling {
                *max_step = (*max_step).max(parse_turn_segment_step(item_id, active_turn_id));
            }
            if let Some(existing) = segs.get_mut(item_id) {
                if !existing.open {
                    // R17-04: Never reopen an already-finalized segment from an older snapshot.
                    if !*streaming && text.len() > existing.text.len() {
                        existing.text = text.clone();
                    }
                    return;
                }
                if *streaming {
                    // R17-04: Never shorten a newer/longer open segment from main SQLite with an
                    // older/shorter `.jsonl` or tail snapshot.
                    if text.len() > existing.text.len() {
                        existing.text = text.clone();
                        if src_seq > 0 {
                            existing.has_legacy_unsequenced = false;
                        } else if is_legacy {
                            existing.has_legacy_unsequenced = true;
                        }
                    }
                    if src_seq > 0 {
                        existing.covered_through_shim_seq =
                            existing.covered_through_shim_seq.max(src_seq);
                        existing.first_source_shim_seq = if existing.first_source_shim_seq == 0 {
                            src_seq
                        } else {
                            existing.first_source_shim_seq.min(src_seq)
                        };
                        existing.has_legacy_unsequenced = false;
                    }
                } else {
                    existing.open = false;
                    if !(existing.text.len() > text.len() && existing.text.starts_with(text)) {
                        existing.text = text.clone();
                    }
                }
            } else {
                seg_order.push(item_id.clone());
                segs.insert(
                    item_id.clone(),
                    MergedSegState {
                        text: text.clone(),
                        open: *streaming,
                        covered_through_shim_seq: src_seq,
                        first_source_shim_seq: src_seq,
                        has_legacy_unsequenced: is_legacy,
                    },
                );
            }
        }
        DriverEvent::StatusChanged(
            AgentStatus::Idle | AgentStatus::Closed | AgentStatus::Error { .. },
        )
        | DriverEvent::Exited { .. } => {
            for state in segs.values_mut() {
                state.open = false;
            }
        }
        _ => {}
    };

    let mut seen_mids: std::collections::HashSet<String> = std::collections::HashSet::new();
    let mut sources: Vec<(String, Vec<orbit_store::StoredTurnReplayTailRecord>)> = Vec::new();
    for (disp, tails) in delivered_with_tails {
        if disp.turn_id == active_turn_id && seen_mids.insert(disp.message_id.clone()) {
            sources.push((disp.message_id.clone(), tails.clone()));
        }
    }
    for cp in active_checkpoints {
        if cp.turn_id == active_turn_id
            && !cp.is_completed_pending_cleanup()
            && seen_mids.insert(cp.message_id.clone())
        {
            let tails = extra_checkpoint_tails
                .get(&cp.message_id)
                .cloned()
                .unwrap_or_default();
            sources.push((cp.message_id.clone(), tails));
        }
    }

    for (message_id, tail_records) in sources {
        let det_jsonl = spill_jsonl_path(spill_dir, agent_id, &message_id);
        let det_manifest = spill_manifest_path(spill_dir, agent_id, &message_id);
        let mut verified_spill_count: u64 = 0;

        if det_jsonl.exists()
            && det_manifest.exists()
            && let Ok(m_bytes) = std::fs::read(&det_manifest)
            && let Ok(manifest) = serde_json::from_slice::<TurnSpillManifest>(&m_bytes)
            && manifest.agent_id == agent_id
            && manifest.message_id == message_id
            && manifest.turn_id == active_turn_id
            && let Ok(file) = std::fs::File::open(&det_jsonl)
        {
            use std::io::BufRead;
            let reader = std::io::BufReader::new(file);
            let mut expected_idx: u64 = 1;
            for line_res in reader.lines() {
                if expected_idx > manifest.expected_spill_count {
                    break;
                }
                let Ok(raw_line) = line_res else {
                    break;
                };
                if raw_line.trim().is_empty() {
                    continue;
                }
                let Ok(rec) = serde_json::from_str::<SpillJsonlRecord>(&raw_line) else {
                    break;
                };
                if rec.spill_index != expected_idx {
                    break;
                }
                // R17-05 / R18-04:
                // - New-format records with `source_shim_seq > 0`: preload ONLY when already
                //   confirmed by `confirmed_cursor` in the same shim generation (recording
                //   `covered_through_shim_seq = rec.source_shim_seq`).
                // - Legacy pre-R18 JSONL records omitting `(source_shim_seq, source_shim_gen)`
                //   (`source_shim_seq == 0`): preload WITH `has_legacy_unsequenced = true` so
                //   the provider's `ReattachSegmentGuard` deduplicates any replayed frames inside
                //   `(confirmed_cursor, reattach_latest_seq]` while never losing pre-cursor text!
                if rec.source_shim_seq > 0 {
                    if rec.source_shim_seq <= confirmed_cursor
                        && (rec.source_shim_gen.is_empty()
                            || rec.source_shim_gen == shim_generation_id)
                    {
                        apply_evt(
                            &rec.evt,
                            rec.source_shim_seq,
                            false,
                            &mut segs,
                            &mut seg_order,
                            &mut max_step,
                        );
                    }
                } else {
                    apply_evt(&rec.evt, 0, true, &mut segs, &mut seg_order, &mut max_step);
                }
                verified_spill_count = expected_idx;
                expected_idx += 1;
            }
        }

        for rec in tail_records {
            // R17-05: Never preload SQLite fallback tail records from unconfirmed shim frames
            // (`source_shim_seq == 0` or `source_shim_seq > confirmed_cursor` or mismatched gen);
            // the surviving shim will replay those frames directly after `confirmed_cursor`!
            let confirmed_for_preload = rec.source_shim_seq > 0
                && rec.source_shim_seq <= confirmed_cursor
                && !rec.source_shim_gen.is_empty()
                && rec.source_shim_gen == shim_generation_id;
            if rec.spill_index > verified_spill_count
                && confirmed_for_preload
                && let Ok(evt) = serde_json::from_str::<DriverEvent>(&rec.payload_json)
            {
                apply_evt(
                    &evt,
                    rec.source_shim_seq,
                    false,
                    &mut segs,
                    &mut seg_order,
                    &mut max_step,
                );
            }
        }
    }

    let mut merged_open: Vec<(String, String)> = Vec::new();
    let mut provenance: HashMap<String, orbit_providers::driver::OpenSegmentReattachProvenance> =
        HashMap::new();
    for id in seg_order {
        if let Some(state) = segs.remove(&id)
            && state.open
        {
            if state.covered_through_shim_seq > 0 || state.has_legacy_unsequenced {
                provenance.insert(
                    id.clone(),
                    orbit_providers::driver::OpenSegmentReattachProvenance {
                        covered_through_shim_seq: state.covered_through_shim_seq,
                        first_source_shim_seq: state.first_source_shim_seq,
                        has_legacy_unsequenced: state.has_legacy_unsequenced,
                        ambiguous_ring_evicted_legacy: false,
                    },
                );
            }
            merged_open.push((id, state.text));
        }
    }
    (merged_open, provenance, max_step)
}

#[derive(Default)]
pub(super) struct UnfinalizedPromptTracker {
    /// Cross-driver-generation proof of confirmed receiver delivery `(agent_id, message_id) ->
    /// payload` awaiting Phase C SQLite `COMMIT` + replay. Strictly removed after completion so
    /// steady-state resident memory is 0 (R6-01 / R6-02 / R9-01).
    pub(super) sent: HashMap<(String, String), UnfinalizedSentPrompt>,
    /// In-flight Phase B prompts awaiting receiver-loop `PromptDeliveryReceipt` confirmation
    /// `(agent_id, message_id)`. NEVER switches `active_turn_by_agent` or
    /// `current_live_turn_by_agent` until acknowledged (`acked == true`) (R9-01 / R10-01).
    pub(super) awaiting_ack: HashMap<(String, String), AwaitingAckPrompt>,
    /// Monotonic enqueue counter ordering promotions if multiple prompts are acknowledged.
    pub(super) awaiting_seq: u64,
    /// In-process deterministic proof that Phase B aborted BEFORE receiver acknowledgment for
    /// `(agent_id, message_id) -> turn_id`, retained if `cancel_unsent_prompt_dispatch` DELETE
    /// failed so a same-process retry can safely deliver once on a new channel (R8-01 / R9-01).
    pub(super) failed_before_send: HashMap<(String, String), String>,
    /// Per-turn unfinalized index `(agent_id, turn_id) -> message_id` isolating event buffering
    /// strictly to confirmed unfinalized turns so an older unfinalized intent NEVER blocks a newer
    /// turn (R7-02 / R10-01).
    pub(super) unfinalized_turns: HashMap<(String, String), String>,
    /// Tracks the latest confirmed active `turn_id` per agent ONLY while at least one unfinalized
    /// turn exists for that agent, attributing turn-scoped `DriverEvent`s without an explicit
    /// `turn_id` field (`AssistantText`, `ThinkingText`, `ToolCall`, etc.) to the right turn.
    /// Cleared once no unfinalized turns remain for that agent (steady-state 0).
    pub(super) active_turn_by_agent: HashMap<String, String>,
    /// Tracks the currently running driver's confirmed active `turn_id` across turns so live
    /// events emitted AFTER an older delayed turn drains still persist with the current turn's
    /// `turn_id` (R8-02 / R10-01). Cleared on driver stop, `Closed`, `Exited`, and `delete_agent`.
    pub(super) current_live_turn_by_agent: HashMap<String, String>,
    /// Per-`(agent_id, turn_id)` FIFO buffer of driver turn events that arrived after Phase B
    /// receiver acknowledgment and before Phase C committed `UserPrompt` + replay completed.
    pub(super) buffered_events: HashMap<(String, String), TurnEventBuffer>,
    /// Bounded recent set of `(agent_id, message_id)` keys that already completed Phase C2 buffer
    /// exit, preventing a late-dequeued `DriverEvent::TurnActivated` (R23-01) from re-opening an
    /// unfinalized buffer after Phase C2 finished.
    pub(super) finalized_message_ids: std::collections::HashSet<(String, String)>,
    pub(super) finalized_message_order: VecDeque<(String, String)>,
}

impl UnfinalizedPromptTracker {
    pub(super) fn mark_finalized(&mut self, agent_id: &str, message_id: &str) {
        let key = (agent_id.to_string(), message_id.to_string());
        if self.finalized_message_ids.insert(key.clone()) {
            if self.finalized_message_order.len() >= 512
                && let Some(oldest) = self.finalized_message_order.pop_front()
            {
                self.finalized_message_ids.remove(&oldest);
            }
            self.finalized_message_order.push_back(key);
        }
    }

    pub(super) fn is_finalized(&self, agent_id: &str, message_id: &str) -> bool {
        self.finalized_message_ids
            .contains(&(agent_id.to_string(), message_id.to_string()))
    }

    pub(super) fn register_dispatched(
        &mut self,
        agent_id: &str,
        message_id: &str,
        prompt: UnfinalizedSentPrompt,
        set_active_turn: bool,
    ) {
        let turn_id = prompt.turn_id.clone();
        let key = (agent_id.to_string(), message_id.to_string());
        self.awaiting_ack.remove(&key);
        self.failed_before_send.remove(&key);
        self.sent.insert(key, prompt);
        self.unfinalized_turns.insert(
            (agent_id.to_string(), turn_id.clone()),
            message_id.to_string(),
        );
        if set_active_turn {
            self.active_turn_by_agent
                .insert(agent_id.to_string(), turn_id.clone());
            self.current_live_turn_by_agent
                .insert(agent_id.to_string(), turn_id);
        }
    }

    /// Rehydrates in-memory active turn routing and ALL delivered-but-unfinalized spill buffers
    /// BEFORE `ingest_task` consumes the first replayed frame from a cold-reattached shim
    /// (R14-02 / R15-03).
    ///
    /// Crucially, older unfinalized dispatches (e.g., turn A) are registered with
    /// `set_active_turn = false` whenever a different live turn (e.g., turn B) was inferred as
    /// active, so live turn B's replayed frames NEVER get hijacked into A's spill buffer!
    pub(super) fn hydrate_reattached_turn(
        &mut self,
        agent_id: &str,
        active_turn_id: Option<&str>,
        prior_settled_turn_id: Option<&str>,
        delivered_dispatches: &[(
            orbit_store::StoredPendingPromptDispatch,
            Vec<orbit_store::StoredTurnReplayTailRecord>,
        )],
        spill_dir: &Path,
    ) {
        let active_tid_clean = active_turn_id.map(str::trim).filter(|t| !t.is_empty());
        let prior_settled_tid_clean = prior_settled_turn_id
            .map(str::trim)
            .filter(|t| !t.is_empty());
        for (disp, sqlite_tail_records) in delivered_dispatches {
            let prompt = UnfinalizedSentPrompt {
                turn_id: disp.turn_id.clone(),
                visible_text: disp.visible_text.clone(),
                badges: disp.badges.clone(),
                tree_oid: disp.tree_oid.clone(),
                deferred_driver_prompt: None,
            };
            let is_active_disp = active_tid_clean == Some(disp.turn_id.as_str());
            self.register_dispatched(agent_id, &disp.message_id, prompt, is_active_disp);
            let det_jsonl = spill_jsonl_path(spill_dir, agent_id, &disp.message_id);
            let det_manifest = spill_manifest_path(spill_dir, agent_id, &disp.message_id);
            let has_manifest = det_jsonl.exists() && det_manifest.exists();
            if has_manifest || !sqlite_tail_records.is_empty() {
                let buf = self
                    .buffered_events
                    .entry((agent_id.to_string(), disp.turn_id.clone()))
                    .or_default();
                if has_manifest
                    && let Ok(bytes) = std::fs::read(&det_manifest)
                    && let Ok(manifest) = serde_json::from_slice::<TurnSpillManifest>(&bytes)
                {
                    buf.spill_path = Some(det_jsonl);
                    buf.manifest_path = Some(det_manifest);
                    buf.spilled_count = buf
                        .spilled_count
                        .max(manifest.expected_spill_count as usize);
                    buf.last_spilled_seq = buf.last_spilled_seq.max(manifest.last_seq);
                    buf.next_seq = buf.next_seq.max(manifest.last_seq);
                }
                for rec in sqlite_tail_records {
                    if rec.spill_index > buf.spilled_count as u64
                        && let Ok(evt) = serde_json::from_str::<DriverEvent>(&rec.payload_json)
                    {
                        buf.next_seq = buf.next_seq.max(rec.seq);
                        if !buf.pending_spill.iter().any(|e| e.seq == rec.seq) {
                            buf.pending_spill.push_back(SequencedDriverEvent {
                                seq: rec.seq,
                                expected_gen: rec.expected_gen,
                                evt,
                                source_shim_seq: rec.source_shim_seq,
                                source_shim_gen: rec.source_shim_gen.clone(),
                            });
                        }
                    }
                }
            }
        }
        if let Some(tid) = active_tid_clean {
            self.current_live_turn_by_agent
                .insert(agent_id.to_string(), tid.to_string());
            if self
                .unfinalized_turns
                .contains_key(&(agent_id.to_string(), tid.to_string()))
            {
                self.active_turn_by_agent
                    .insert(agent_id.to_string(), tid.to_string());
            } else {
                self.active_turn_by_agent.remove(agent_id);
            }
        } else if let Some(prior_tid) = prior_settled_tid_clean {
            // R26-02: On `Idle` cold reattach, match live daemon semantics by seeding
            // `current_live_turn_by_agent` with the most recent committed turn prior to any
            // future-dispatched turns so late pre-D frames replayed `<= dispatched_after_seq`
            // (e.g. frame 5 `async-prior-A`) attribute to A rather than `turn_id = None`.
            self.current_live_turn_by_agent
                .insert(agent_id.to_string(), prior_tid.to_string());
            self.active_turn_by_agent.remove(agent_id);
        }
    }

    /// Registers an in-flight `SendPrompt` awaiting driver receiver acknowledgment WITHOUT
    /// touching `active_turn_by_agent`, `current_live_turn_by_agent`, or `unfinalized_turns` so
    /// events emitted by the previously active turn A remain 100% attributed to A while B sits
    /// unread in the channel (R10-01 / R11-01).
    #[allow(clippy::too_many_arguments)]
    pub(super) fn begin_awaiting_ack(
        &mut self,
        agent_id: &str,
        message_id: &str,
        prompt: UnfinalizedSentPrompt,
        acked: Arc<std::sync::atomic::AtomicBool>,
        barrier_emitted: Arc<std::sync::atomic::AtomicBool>,
        uses_event_stream_barrier: bool,
    ) {
        let key = (agent_id.to_string(), message_id.to_string());
        self.failed_before_send.remove(&key);
        self.awaiting_seq = self.awaiting_seq.saturating_add(1);
        let enqueued_seq = self.awaiting_seq;
        self.awaiting_ack.insert(
            key,
            AwaitingAckPrompt {
                prompt,
                acked,
                barrier_emitted,
                uses_event_stream_barrier,
                enqueued_seq,
            },
        );
    }

    /// Happens-before promotion barrier for sessions WITHOUT an ordered `evt_tx` stream barrier
    /// (R10-01 / R11-01): promotes ONLY `awaiting_ack` entries whose `acked` `AtomicBool` is
    /// already `true` AND that do NOT use an in-stream `DriverEvent::TurnActivated` barrier.
    /// Sessions with an ordered `evt_tx` stream wait strictly for `DriverEvent::TurnActivated` in
    /// `evt_rx` so already-queued prior-turn replies keep prior-turn ownership.
    pub(super) fn promote_acked_awaiting_prompts(&mut self, agent_id: &str) {
        let mut ready: Vec<(String, u64)> = self
            .awaiting_ack
            .iter()
            .filter_map(|((aid, mid), entry)| {
                if aid == agent_id
                    && entry.acked.load(std::sync::atomic::Ordering::Acquire)
                    && !entry.uses_event_stream_barrier
                    && !entry
                        .barrier_emitted
                        .load(std::sync::atomic::Ordering::Acquire)
                {
                    Some((mid.clone(), entry.enqueued_seq))
                } else {
                    None
                }
            })
            .collect();
        if ready.is_empty() {
            return;
        }
        ready.sort_by_key(|(_, seq)| *seq);
        for (mid, _) in ready {
            let key = (agent_id.to_string(), mid.clone());
            if let Some(awaiting) = self.awaiting_ack.remove(&key) {
                self.register_dispatched(agent_id, &mid, awaiting.prompt, true);
            }
        }
    }

    /// In-stream FIFO turn activation handler called ONLY when `evt_rx` reaches
    /// `DriverEvent::TurnActivated { turn_id, message_id }` (R11-01). Promotes any matching
    /// `awaiting_ack` entry and switches `current_live_turn_by_agent` (and `active_turn_by_agent`
    /// while unfinalized turns exist) to `turn_id` strictly after all preceding events in `evt_rx`.
    pub(super) fn activate_turn_from_event_stream(
        &mut self,
        agent_id: &str,
        turn_id: &str,
        message_id: Option<&str>,
        spill_dir: &Path,
    ) {
        // R15-03: Before switching the live turn away from an older unfinalized turn A, eagerly
        // flush any remaining intermediate `mem_events` of A to deterministic `.jsonl` +
        // `.manifest.json` so A never leaves unflushed RAM events pinning `shim_cursor` while the
        // new turn B runs.
        if let Some(prev_tid) = self.active_turn_by_agent.get(agent_id).cloned()
            && prev_tid != turn_id
            && let Some(prev_mid) = self
                .unfinalized_turns
                .get(&(agent_id.to_string(), prev_tid.clone()))
                .cloned()
            && let Some(prev_buf) = self
                .buffered_events
                .get_mut(&(agent_id.to_string(), prev_tid.clone()))
            && !prev_buf.mem_events.is_empty()
        {
            let _ =
                prev_buf.flush_mem_events_to_spill(spill_dir, agent_id, &prev_mid, &prev_tid, None);
        }
        let matching_key = message_id
            .map(|mid| (agent_id.to_string(), mid.to_string()))
            .filter(|k| self.awaiting_ack.contains_key(k))
            .or_else(|| {
                self.awaiting_ack
                    .iter()
                    .find(|((aid, _), entry)| aid == agent_id && entry.prompt.turn_id == turn_id)
                    .map(|(k, _)| k.clone())
            });
        if let Some(key) = matching_key
            && let Some(awaiting) = self.awaiting_ack.remove(&key)
        {
            self.register_dispatched(agent_id, &key.1, awaiting.prompt, true);
            return;
        }
        self.note_turn_started(agent_id, turn_id);
    }

    pub(super) fn confirm_awaiting_ack(&mut self, agent_id: &str, message_id: &str) {
        self.promote_acked_awaiting_prompts(agent_id);
        let key = (agent_id.to_string(), message_id.to_string());
        if let Some(awaiting) = self.awaiting_ack.remove(&key) {
            let defer_active_switch = awaiting.uses_event_stream_barrier
                || awaiting
                    .barrier_emitted
                    .load(std::sync::atomic::Ordering::Acquire);
            self.register_dispatched(agent_id, message_id, awaiting.prompt, !defer_active_switch);
        }
    }

    /// Aborts an unacknowledged `awaiting_ack` entry cleanly WITHOUT touching any active turn,
    /// live turn, or buffered events belonging to any other turn (R10-01).
    pub(super) fn abort_awaiting_ack(
        &mut self,
        agent_id: &str,
        message_id: &str,
        record_known_unsent: bool,
    ) {
        let key = (agent_id.to_string(), message_id.to_string());
        if let Some(awaiting) = self.awaiting_ack.remove(&key)
            && record_known_unsent
            && !self.sent.contains_key(&key)
        {
            self.failed_before_send.insert(key, awaiting.prompt.turn_id);
        }
    }

    pub(super) fn record_failed_before_send(
        &mut self,
        agent_id: &str,
        message_id: &str,
        turn_id: &str,
    ) {
        let key = (agent_id.to_string(), message_id.to_string());
        if !self.sent.contains_key(&key) {
            self.failed_before_send.insert(key, turn_id.to_string());
        }
    }

    pub(super) fn clear_failed_before_send(&mut self, agent_id: &str, message_id: &str) {
        self.failed_before_send
            .remove(&(agent_id.to_string(), message_id.to_string()));
    }

    pub(super) fn note_turn_started(&mut self, agent_id: &str, turn_id: &str) {
        self.current_live_turn_by_agent
            .insert(agent_id.to_string(), turn_id.to_string());
        if self.has_unfinalized_for_agent(agent_id) {
            self.active_turn_by_agent
                .insert(agent_id.to_string(), turn_id.to_string());
        }
    }

    pub(super) fn clear_live_turn(&mut self, agent_id: &str) {
        self.current_live_turn_by_agent.remove(agent_id);
    }

    pub(super) fn has_unfinalized_for_agent(&self, agent_id: &str) -> bool {
        self.unfinalized_turns
            .keys()
            .any(|(aid, _)| aid == agent_id)
    }

    /// Returns `true` if `agent_id` has ANY prompt delivery awaiting receiver ack, delivered but
    /// unfinalized, or still holding unflushed buffered events in memory.
    pub(super) fn has_in_flight_prompt_for_agent(&self, agent_id: &str) -> bool {
        self.awaiting_ack.keys().any(|(aid, _)| aid == agent_id)
            || self.sent.keys().any(|(aid, _)| aid == agent_id)
            || self.has_unfinalized_for_agent(agent_id)
            || self.has_unflushed_in_memory_events(agent_id)
    }

    /// Returns `true` while any buffered turn for `agent_id` still holds unflushed in-memory
    /// events (`mem_events` or `pending_spill`) not yet persisted to disk JSONL or replayed into
    /// SQLite. Upstream `shim_seq` cursor persistence MUST pause while this is `true` so a crash
    /// or daemon restart can never advance past undelivered in-memory events (R12-03).
    pub(super) fn has_unflushed_in_memory_events(&self, agent_id: &str) -> bool {
        self.buffered_events.iter().any(|((aid, _), buf)| {
            aid == agent_id
                && (buf
                    .mem_events
                    .iter()
                    .any(|e| e.seq > buf.replayed_up_to_seq)
                    || buf
                        .pending_spill
                        .iter()
                        .any(|e| e.seq > buf.replayed_up_to_seq))
        })
    }

    /// Stamps `source_shim_seq` & `source_shim_gen` onto any buffered events for `agent_id` that
    /// were pushed from the current shim frame before its trailing `ShimFrameBoundary` arrived
    /// (R17-05). Returns any affected `(message_id, turn_id, det_manifest)` tuples that still hold
    /// `pending_spill` records needing a refreshed SQLite tail snapshot.
    pub(super) fn stamp_unstamped_shim_frame(
        &mut self,
        spill_dir: &Path,
        agent_id: &str,
        shim_seq: u64,
        shim_gen: &str,
    ) -> Vec<(
        String,
        String,
        u64,
        Vec<orbit_store::StoredTurnReplayTailRecord>,
    )> {
        let mut to_mirror = Vec::new();
        if shim_seq == 0 {
            return to_mirror;
        }
        for ((aid, tid), buf) in &mut self.buffered_events {
            if aid != agent_id {
                continue;
            }
            let mut changed = false;
            for ev in &mut buf.mem_events {
                if ev.source_shim_seq == 0 {
                    ev.source_shim_seq = shim_seq;
                    ev.source_shim_gen = shim_gen.to_string();
                    changed = true;
                }
            }
            for ev in &mut buf.pending_spill {
                if ev.source_shim_seq == 0 {
                    ev.source_shim_seq = shim_seq;
                    ev.source_shim_gen = shim_gen.to_string();
                    changed = true;
                }
            }
            if changed
                && !buf.pending_spill.is_empty()
                && let Some(msg_id) = self.unfinalized_turns.get(&(aid.clone(), tid.clone()))
            {
                let det_man = spill_manifest_path(spill_dir, aid, msg_id);
                if let Ok((req_count, recs)) = buf.snapshot_unflushed_tail_records(&det_man)
                    && (req_count > 0 || !recs.is_empty())
                {
                    to_mirror.push((msg_id.clone(), tid.clone(), req_count, recs));
                }
            }
        }
        to_mirror
    }

    pub(super) fn remove_agent(&mut self, agent_id: &str) -> Vec<PathBuf> {
        let mut files = Vec::new();
        self.sent.retain(|(aid, _), _| aid != agent_id);
        self.awaiting_ack.retain(|(aid, _), _| aid != agent_id);
        self.failed_before_send
            .retain(|(aid, _), _| aid != agent_id);
        self.unfinalized_turns.retain(|(aid, _), _| aid != agent_id);
        self.active_turn_by_agent.remove(agent_id);
        self.current_live_turn_by_agent.remove(agent_id);
        self.buffered_events.retain(|(aid, _), buf| {
            if aid == agent_id {
                if let Some(p) = buf.manifest_path.take() {
                    files.push(p);
                }
                if let Some(p) = buf.spill_path.take() {
                    files.push(p);
                }
                false
            } else {
                true
            }
        });
        files
    }

    pub(super) fn is_intermediate_streaming_event(ev: &DriverEvent) -> bool {
        matches!(
            ev,
            DriverEvent::AssistantText {
                streaming: true,
                ..
            } | DriverEvent::ThinkingText { .. }
                | DriverEvent::ToolCall {
                    status: ToolCallStatus::Running,
                    ..
                }
        )
    }

    /// Appends or coalesces a driver event for an unfinalized turn (R7-01 / R8-03 / R9-03 / R10-02):
    /// - While wholly in memory (`spill_path.is_none()`), coalesces cumulative streaming updates in
    ///   place by stable ID so hundreds of streaming frames occupy 1 slot and final
    ///   `streaming=false` updates replace the in-place slot cleanly;
    /// - On first overflow past 4,096 non-intermediate events, flushes ALL `mem_events` plus the
    ///   new event sequentially with contiguous 1-based `spill_index` values to deterministic
    ///   `<hash>.jsonl` + atomic `<hash>.manifest.json` and clears `mem_events` (memory -> 0);
    /// - If JSONL append temporarily fails, queues in `pending_spill` in strict monotonic `seq`
    ///   order while enforcing `mem_events.len() + pending_spill.len() <= 4096`; if at the hard
    ///   cap, returns `FullNeedsBackpressure(evt)` without ever exceeding 4,096 or dropping data.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn push_buffered_event(
        buf: &mut TurnEventBuffer,
        spill_dir: &Path,
        agent_id: &str,
        message_id: &str,
        turn_id: &str,
        expected_gen: u64,
        source_shim_seq: u64,
        source_shim_gen: &str,
        evt: DriverEvent,
    ) -> BufferPushOutcome {
        if buf.spill_path.is_some() {
            let seq = buf.alloc_seq();
            let item = SequencedDriverEvent {
                seq,
                expected_gen,
                evt,
                source_shim_seq,
                source_shim_gen: source_shim_gen.to_string(),
            };
            return match buf.try_flush_pending_and_append(agent_id, message_id, turn_id, item) {
                Ok(()) => BufferPushOutcome::Buffered,
                Err(rejected) => {
                    buf.next_seq = buf.next_seq.saturating_sub(1);
                    BufferPushOutcome::FullNeedsBackpressure(Box::new(rejected.evt))
                }
            };
        }
        match evt {
            DriverEvent::AssistantText {
                item_id,
                text,
                streaming,
            } => {
                if !item_id.is_empty()
                    && let Some(SequencedDriverEvent {
                        expected_gen: ex_gen,
                        source_shim_seq: ex_sseq,
                        source_shim_gen: ex_sgen,
                        evt:
                            DriverEvent::AssistantText {
                                text: ex_text,
                                streaming: ex_streaming,
                                ..
                            },
                        ..
                    }) = buf.mem_events.iter_mut().rev().find(|e| {
                        matches!(&e.evt, DriverEvent::AssistantText { item_id: id, .. } if id == &item_id)
                    })
                {
                    *ex_gen = expected_gen;
                    if source_shim_seq > 0 {
                        *ex_sseq = (*ex_sseq).max(source_shim_seq);
                        *ex_sgen = source_shim_gen.to_string();
                    }
                    *ex_text = text;
                    *ex_streaming = *ex_streaming && streaming;
                    if !streaming {
                        // Persist terminal final reply immediately so even a crash before Phase C2
                        // recovers short turns cleanly (R11-02).
                        let _ = buf.flush_mem_events_to_spill(
                            spill_dir, agent_id, message_id, turn_id, None,
                        );
                    }
                    return BufferPushOutcome::Buffered;
                }
                Self::push_with_bounded_retention(
                    buf,
                    spill_dir,
                    agent_id,
                    message_id,
                    turn_id,
                    expected_gen,
                    source_shim_seq,
                    source_shim_gen,
                    DriverEvent::AssistantText {
                        item_id,
                        text,
                        streaming,
                    },
                )
            }
            DriverEvent::ThinkingText { item_id, text } => {
                if !item_id.is_empty()
                    && let Some(SequencedDriverEvent {
                        expected_gen: ex_gen,
                        source_shim_seq: ex_sseq,
                        source_shim_gen: ex_sgen,
                        evt: DriverEvent::ThinkingText { text: ex_text, .. },
                        ..
                    }) = buf.mem_events.iter_mut().rev().find(|e| {
                        matches!(&e.evt, DriverEvent::ThinkingText { item_id: id, .. } if id == &item_id)
                    })
                {
                    *ex_gen = expected_gen;
                    if source_shim_seq > 0 {
                        *ex_sseq = (*ex_sseq).max(source_shim_seq);
                        *ex_sgen = source_shim_gen.to_string();
                    }
                    *ex_text = text;
                    return BufferPushOutcome::Buffered;
                }
                Self::push_with_bounded_retention(
                    buf,
                    spill_dir,
                    agent_id,
                    message_id,
                    turn_id,
                    expected_gen,
                    source_shim_seq,
                    source_shim_gen,
                    DriverEvent::ThinkingText { item_id, text },
                )
            }
            DriverEvent::ToolCall {
                call_id,
                status,
                detail,
                background_task,
            } => {
                if !call_id.is_empty()
                    && let Some(SequencedDriverEvent {
                        expected_gen: ex_gen,
                        source_shim_seq: ex_sseq,
                        source_shim_gen: ex_sgen,
                        evt:
                            DriverEvent::ToolCall {
                                status: ex_status,
                                detail: ex_detail,
                                background_task: ex_bg,
                                ..
                            },
                        ..
                    }) = buf.mem_events.iter_mut().rev().find(|e| {
                        matches!(&e.evt, DriverEvent::ToolCall { call_id: id, .. } if id == &call_id)
                    })
                {
                    *ex_gen = expected_gen;
                    if source_shim_seq > 0 {
                        *ex_sseq = (*ex_sseq).max(source_shim_seq);
                        *ex_sgen = source_shim_gen.to_string();
                    }
                    *ex_status = status;
                    *ex_detail = detail;
                    *ex_bg = background_task;
                    if status != ToolCallStatus::Running {
                        let _ = buf.flush_mem_events_to_spill(
                            spill_dir, agent_id, message_id, turn_id, None,
                        );
                    }
                    return BufferPushOutcome::Buffered;
                }
                Self::push_with_bounded_retention(
                    buf,
                    spill_dir,
                    agent_id,
                    message_id,
                    turn_id,
                    expected_gen,
                    source_shim_seq,
                    source_shim_gen,
                    DriverEvent::ToolCall {
                        call_id,
                        status,
                        detail,
                        background_task,
                    },
                )
            }
            DriverEvent::ProviderSubagentUpsert(desc) => {
                if !desc.subagent_id.is_empty()
                    && let Some(SequencedDriverEvent {
                        expected_gen: ex_gen,
                        source_shim_seq: ex_sseq,
                        source_shim_gen: ex_sgen,
                        evt: DriverEvent::ProviderSubagentUpsert(ex_desc),
                        ..
                    }) = buf.mem_events.iter_mut().rev().find(|e| {
                        matches!(&e.evt, DriverEvent::ProviderSubagentUpsert(d) if d.subagent_id == desc.subagent_id)
                    })
                {
                    *ex_gen = expected_gen;
                    if source_shim_seq > 0 {
                        *ex_sseq = (*ex_sseq).max(source_shim_seq);
                        *ex_sgen = source_shim_gen.to_string();
                    }
                    *ex_desc = desc;
                    return BufferPushOutcome::Buffered;
                }
                Self::push_with_bounded_retention(
                    buf,
                    spill_dir,
                    agent_id,
                    message_id,
                    turn_id,
                    expected_gen,
                    source_shim_seq,
                    source_shim_gen,
                    DriverEvent::ProviderSubagentUpsert(desc),
                )
            }
            DriverEvent::StatusChanged(status) => {
                if let Some(SequencedDriverEvent {
                    expected_gen: ex_gen,
                    source_shim_seq: ex_sseq,
                    source_shim_gen: ex_sgen,
                    evt: DriverEvent::StatusChanged(ex_status),
                    ..
                }) = buf.mem_events.last_mut()
                    && *ex_status == status
                {
                    *ex_gen = expected_gen;
                    if source_shim_seq > 0 {
                        *ex_sseq = (*ex_sseq).max(source_shim_seq);
                        *ex_sgen = source_shim_gen.to_string();
                    }
                    return BufferPushOutcome::Buffered;
                }
                Self::push_with_bounded_retention(
                    buf,
                    spill_dir,
                    agent_id,
                    message_id,
                    turn_id,
                    expected_gen,
                    source_shim_seq,
                    source_shim_gen,
                    DriverEvent::StatusChanged(status),
                )
            }
            other => Self::push_with_bounded_retention(
                buf,
                spill_dir,
                agent_id,
                message_id,
                turn_id,
                expected_gen,
                source_shim_seq,
                source_shim_gen,
                other,
            ),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) fn push_with_bounded_retention(
        buf: &mut TurnEventBuffer,
        spill_dir: &Path,
        agent_id: &str,
        message_id: &str,
        turn_id: &str,
        expected_gen: u64,
        source_shim_seq: u64,
        source_shim_gen: &str,
        evt: DriverEvent,
    ) -> BufferPushOutcome {
        let incoming_intermediate = Self::is_intermediate_streaming_event(&evt);
        if !incoming_intermediate {
            // Persist terminal / non-intermediate events eagerly onto deterministic `.jsonl` +
            // atomic `.manifest.json` so short turns (< 4,096) survive a crash even before Phase C2
            // starts. If disk is temporarily unwritable, fall back to bounded in-memory retention
            // (and Phase C2 will enforce durability before writing to SQLite) (R11-02).
            let seq = buf.alloc_seq();
            let item = SequencedDriverEvent {
                seq,
                expected_gen,
                evt,
                source_shim_seq,
                source_shim_gen: source_shim_gen.to_string(),
            };
            match buf.try_init_spill_from_mem(spill_dir, agent_id, message_id, turn_id, item) {
                Ok(()) => return BufferPushOutcome::Buffered,
                Err(rejected) => {
                    if buf.mem_events.len() < UNFINALIZED_EVENT_BUF_MEM_CAP {
                        buf.mem_events.push(*rejected);
                        return BufferPushOutcome::Buffered;
                    }
                    if let Some(evict_idx) = buf
                        .mem_events
                        .iter()
                        .position(|e| Self::is_intermediate_streaming_event(&e.evt))
                    {
                        buf.mem_events.remove(evict_idx);
                        buf.mem_events.push(*rejected);
                        return BufferPushOutcome::Buffered;
                    }
                    buf.next_seq = buf.next_seq.saturating_sub(1);
                    return BufferPushOutcome::FullNeedsBackpressure(Box::new(rejected.evt));
                }
            }
        }
        if buf.mem_events.len() < UNFINALIZED_EVENT_BUF_SOFT_CAP {
            let seq = buf.alloc_seq();
            buf.mem_events.push(SequencedDriverEvent {
                seq,
                expected_gen,
                evt,
                source_shim_seq,
                source_shim_gen: source_shim_gen.to_string(),
            });
            return BufferPushOutcome::Buffered;
        }
        if let Some(evict_idx) = buf
            .mem_events
            .iter()
            .position(|e| Self::is_intermediate_streaming_event(&e.evt))
        {
            buf.mem_events.remove(evict_idx);
            let seq = buf.alloc_seq();
            buf.mem_events.push(SequencedDriverEvent {
                seq,
                expected_gen,
                evt,
                source_shim_seq,
                source_shim_gen: source_shim_gen.to_string(),
            });
            return BufferPushOutcome::Buffered;
        }
        BufferPushOutcome::Buffered
    }
}

/// In-flight staging state for a turn with persisted `unrecovered_turn_frame_gaps` whose missing
/// frames are now covered by verified persisted journals + surviving shim ring (`R29-04` / `R29-06`
/// / `R30-01` / `R30-02`). Staged events are NEVER written piecemeal to SQLite; instead they commit
/// together with digest-verified gap-row deletion and cursor advancement in ONE atomic SQLite
/// transaction strictly after lock-step replay verifies every required gap sequence with zero
/// conflicts, while preserving all confirmed pre-watermark rows (`<= reconcile_after_shim_seq`).
#[derive(Debug, Clone)]
pub(super) struct GapRebuildTurnState {
    pub(super) shim_generation_id: String,
    pub(super) shim_instance_id: String,
    pub(super) required_gaps: Vec<(u64, u64)>,
    pub(super) reconcile_after_shim_seq: u64,
    pub(super) confirmed_open_segment: Option<orbit_store::ConfirmedOpenSegmentSnapshot>,
    pub(super) verified_gap_digests: Vec<orbit_store::VerifiedGapDigest>,
    pub(super) verified_intervals: Vec<(u64, u64)>,
    pub(super) verified_through_seq: u64,
    pub(super) staged_events: Vec<(TimelinePayload, u64)>,
    pub(super) has_finalized_assistant: bool,
    pub(super) settled_seen: bool,
    pub(super) aborted: bool,
}

/// Active persistence fence for a turn affected by an unresolved frame conflict (`R30-03`).
/// Blocks any timeline/FTS persistence for this turn at or after `block_from_shim_seq` while
/// allowing live protocol state & `agents.status` to settle so unrelated subsequent turns run.
#[derive(Debug, Clone)]
pub(super) struct ConflictTurnFence {
    pub(super) shim_generation_id: String,
    #[allow(dead_code)]
    pub(super) shim_instance_id: String,
    #[allow(dead_code)]
    pub(super) first_unresolved_conflict_seq: u64,
    pub(super) block_from_shim_seq: u64,
}

impl GapRebuildTurnState {
    pub(super) fn record_verified_seq(&mut self, seq: u64) {
        if seq > 0 && !self.aborted {
            orbit_providers::driver::push_seq_to_intervals(&mut self.verified_intervals, seq);
            self.verified_through_seq = self.verified_through_seq.max(seq);
        }
    }

    pub(super) fn all_gaps_verified(&self) -> bool {
        if self.aborted || self.required_gaps.is_empty() {
            return false;
        }
        let mut merged = self.verified_intervals.clone();
        orbit_providers::driver::merge_seq_intervals(&mut merged);
        self.required_gaps.iter().all(|&(lo, hi)| {
            orbit_providers::driver::compute_missing_seq_intervals(lo, hi, &merged).is_empty()
        })
    }

    pub(super) fn stage_event(&mut self, payload: TimelinePayload, src_seq: u64) {
        if self.aborted {
            return;
        }
        self.record_verified_seq(src_seq);
        match &payload {
            TimelinePayload::AssistantMessage {
                item_id, streaming, ..
            } => {
                if !*streaming {
                    self.has_finalized_assistant = true;
                }
                if !item_id.is_empty()
                    && let Some(slot) = self.staged_events.iter_mut().rev().find(|(p, _)| {
                        matches!(p, TimelinePayload::AssistantMessage { item_id: prev, .. } if prev == item_id)
                    })
                {
                    slot.0 = payload;
                    slot.1 = slot.1.max(src_seq);
                    return;
                }
            }
            TimelinePayload::AssistantThinking { item_id, .. } if !item_id.is_empty() => {
                if let Some(slot) = self.staged_events.iter_mut().rev().find(|(p, _)| {
                    matches!(p, TimelinePayload::AssistantThinking { item_id: prev, .. } if prev == item_id)
                }) {
                    slot.0 = payload;
                    slot.1 = slot.1.max(src_seq);
                    return;
                }
            }
            TimelinePayload::ToolCall { call_id, .. } if !call_id.is_empty() => {
                if let Some(slot) = self.staged_events.iter_mut().rev().find(|(p, _)| {
                    matches!(p, TimelinePayload::ToolCall { call_id: prev, .. } if prev == call_id)
                }) {
                    let prev = std::mem::replace(
                        &mut slot.0,
                        TimelinePayload::Notice {
                            level: String::new(),
                            message: String::new(),
                        },
                    );
                    slot.0 = orbit_protocol::merge_tool_call_payload(prev, payload);
                    slot.1 = slot.1.max(src_seq);
                    return;
                }
            }
            _ => {}
        }
        self.staged_events.push((payload, src_seq));
    }
}

/// Classification of a stdio `orbit-shim` stdout line when reconstructing a specific open
/// assistant segment's damaged post-gap suffix for pre-R31 legacy gap upgrade recovery (`R32-01`
/// / `R33-01` / `R34-01`). Matches each production provider's exact per-message-ID attribution,
/// JSON-RPC response ownership, and segment-termination rules!
pub(super) enum SegmentSuffixFrameAction {
    Append(String),
    Ignore,
    Boundary,
    /// An `id` + `error` JSON-RPC response whose ownership cannot be proved (neither in persisted
    /// `non_prompt_rpcs`, nor distinguished by a known `target_prompt_rpc_key`). Legacy gap suffix
    /// derivation MUST fail closed (`None`) on `Unprovable` (`R34-01`).
    Unprovable,
}

pub(super) fn classify_segment_suffix_frame(
    provider: ProviderKind,
    line: &str,
    turn_id: &str,
    target_item_id: &str,
    target_prompt_rpc_key: Option<&str>,
    non_prompt_rpcs: &std::collections::HashSet<String>,
) -> SegmentSuffixFrameAction {
    let Ok(val) = serde_json::from_str::<serde_json::Value>(line) else {
        return SegmentSuffixFrameAction::Ignore;
    };
    match provider {
        ProviderKind::Pi => {
            let typ = val.get("type").and_then(serde_json::Value::as_str);
            if matches!(
                typ,
                Some(
                    "tool_execution_start"
                        | "tool_execution_end"
                        | "message_end"
                        | "turn_end"
                        | "agent_end"
                )
            ) {
                return SegmentSuffixFrameAction::Boundary;
            }
            if typ == Some("message_update")
                && val
                    .pointer("/assistantMessageEvent/type")
                    .and_then(serde_json::Value::as_str)
                    == Some("text_delta")
                && let Some(delta) = val
                    .pointer("/assistantMessageEvent/delta")
                    .and_then(serde_json::Value::as_str)
                    .filter(|s| !s.is_empty())
            {
                return SegmentSuffixFrameAction::Append(delta.to_string());
            }
            SegmentSuffixFrameAction::Ignore
        }
        ProviderKind::ClaudeCode => {
            let typ = val.get("type").and_then(serde_json::Value::as_str);
            if typ == Some("result") {
                return SegmentSuffixFrameAction::Boundary;
            }
            if typ == Some("stream_event") {
                let ev_type = val
                    .pointer("/event/type")
                    .and_then(serde_json::Value::as_str);
                let idx_opt = val
                    .pointer("/event/index")
                    .and_then(serde_json::Value::as_u64);
                let target_idx = target_item_id
                    .rsplit_once('_')
                    .and_then(|(_, s)| s.parse::<u64>().ok());
                let idx_matches = match (idx_opt, target_idx) {
                    (Some(i), Some(ti)) => i == ti,
                    _ => true,
                };
                if ev_type == Some("content_block_stop") && idx_matches {
                    return SegmentSuffixFrameAction::Boundary;
                }
                if ev_type == Some("content_block_delta")
                    && idx_matches
                    && val
                        .pointer("/event/delta/type")
                        .and_then(serde_json::Value::as_str)
                        == Some("text_delta")
                    && let Some(txt) = val
                        .pointer("/event/delta/text")
                        .and_then(serde_json::Value::as_str)
                        .filter(|s| !s.is_empty())
                {
                    return SegmentSuffixFrameAction::Append(txt.to_string());
                }
            }
            SegmentSuffixFrameAction::Ignore
        }
        ProviderKind::Codex => {
            let method = val.get("method").and_then(serde_json::Value::as_str);
            if method == Some("turn/completed") {
                return SegmentSuffixFrameAction::Boundary;
            }
            if method == Some("item/completed")
                && let Some(item) = val.pointer("/params/item")
                && matches!(
                    item.get("type").and_then(serde_json::Value::as_str),
                    Some("agentMessage" | "AgentMessage")
                )
            {
                let item_matches = item
                    .get("id")
                    .and_then(serde_json::Value::as_str)
                    .filter(|s| !s.is_empty())
                    .is_none_or(|id| id == target_item_id);
                if item_matches {
                    return SegmentSuffixFrameAction::Boundary;
                }
            }
            if method == Some("item/agentMessage/delta") {
                let item_matches = val
                    .pointer("/params/itemId")
                    .and_then(serde_json::Value::as_str)
                    .filter(|s| !s.is_empty())
                    .is_none_or(|id| id == target_item_id);
                if item_matches
                    && let Some(delta) = val
                        .pointer("/params/delta")
                        .and_then(serde_json::Value::as_str)
                        .filter(|s| !s.is_empty())
                {
                    return SegmentSuffixFrameAction::Append(delta.to_string());
                }
            }
            SegmentSuffixFrameAction::Ignore
        }
        _ => {
            // R33-01 / R34-01: Execute the EXACT shared JSON-RPC response ownership classifier and
            // ACP session/update classifier from `orbit_providers::driver`!
            let is_generic_acp = matches!(provider, ProviderKind::Acp);
            if val.get("method").is_none()
                && let Some(resp_key) = orbit_providers::driver::extract_jsonrpc_id_key(&val)
            {
                return match orbit_providers::driver::classify_acp_rpc_response(
                    &val,
                    &resp_key,
                    target_prompt_rpc_key,
                    non_prompt_rpcs,
                ) {
                    orbit_providers::driver::AcpRpcResponseMatch::TargetPromptCompletion => {
                        SegmentSuffixFrameAction::Boundary
                    }
                    orbit_providers::driver::AcpRpcResponseMatch::NonPromptControl => {
                        SegmentSuffixFrameAction::Ignore
                    }
                    orbit_providers::driver::AcpRpcResponseMatch::Unattributed => {
                        if val.get("error").filter(|v| !v.is_null()).is_some() {
                            SegmentSuffixFrameAction::Unprovable
                        } else {
                            SegmentSuffixFrameAction::Ignore
                        }
                    }
                };
            }
            if val.get("method").and_then(serde_json::Value::as_str) == Some("session/update")
                && let Some(update) = val.pointer("/params/update")
            {
                return match orbit_providers::driver::classify_acp_session_update_for_target(
                    update,
                    turn_id,
                    target_item_id,
                    is_generic_acp,
                ) {
                    orbit_providers::driver::AcpSegmentFrameDecision::Append(s) => {
                        SegmentSuffixFrameAction::Append(s)
                    }
                    orbit_providers::driver::AcpSegmentFrameDecision::Ignore => {
                        SegmentSuffixFrameAction::Ignore
                    }
                    orbit_providers::driver::AcpSegmentFrameDecision::Boundary => {
                        SegmentSuffixFrameAction::Boundary
                    }
                };
            }
            SegmentSuffixFrameAction::Ignore
        }
    }
}

/// Scans verified `(journals + live_ring)` frames within `(reconcile_after_shim_seq + 1 ..=
/// turn_upper_seq_bound)` in O(k) RAM to infer a unique ACP `/result/stopReason` prompt RPC ID
/// when upgrading a pre-R34 DB lacking `shim_rpc_bindings` (`R34-01`). Stops at the first
/// `/result/stopReason` at or after `min_completion_seq` and returns `None` if zero or multiple
/// conflicting IDs are observed.
pub(super) fn infer_unique_acp_stop_reason_rpc_key_from_frames(
    reconcile_after_shim_seq: u64,
    min_completion_seq: u64,
    turn_upper_seq_bound: u64,
    journal_paths: &[PathBuf],
    ring_by_seq: &std::collections::BTreeMap<u64, &orbit_shim::ShimFrame>,
    non_prompt_rpcs: &std::collections::HashSet<String>,
) -> Option<String> {
    let mut j_stream = if !journal_paths.is_empty() {
        Some(
            orbit_providers::driver::AttributionJournalKWayStream::open(
                journal_paths,
                reconcile_after_shim_seq,
            )
            .ok()?,
        )
    } else {
        None
    };
    let mut ring_iter = ring_by_seq
        .range(reconcile_after_shim_seq.saturating_add(1)..=turn_upper_seq_bound)
        .peekable();
    let mut found_key: Option<String> = None;
    loop {
        let j_seq = if let Some(ref mut js) = j_stream {
            js.peek_next_seq()
                .ok()?
                .filter(|&s| s <= turn_upper_seq_bound)
        } else {
            None
        };
        let r_seq = ring_iter.peek().map(|&(&s, _)| s);
        let next_seq = match (j_seq, r_seq) {
            (Some(a), Some(b)) => a.min(b),
            (Some(a), None) => a,
            (None, Some(b)) => b,
            (None, None) => break,
        };
        let mut j_frame_opt: Option<orbit_shim::ShimFrame> = None;
        if j_seq == Some(next_seq)
            && let Some(ref mut js) = j_stream
            && let orbit_providers::driver::ReplayPopOutcome::Frame(f) = js.next_frame().ok()?
        {
            j_frame_opt = Some(f);
        }
        let r_frame_opt = if r_seq == Some(next_seq) {
            ring_iter.next().map(|(_, &f)| f)
        } else {
            None
        };
        if let (Some(jf), Some(rf)) = (j_frame_opt.as_ref(), r_frame_opt)
            && orbit_providers::driver::shim_frame_sha256(jf)
                != orbit_providers::driver::shim_frame_sha256(rf)
        {
            return None;
        }
        let frame_ref = match (r_frame_opt, j_frame_opt.as_ref()) {
            (Some(rf), _) => rf,
            (None, Some(jf)) => jf,
            (None, None) => continue,
        };
        if let orbit_shim::ShimFrame::StdoutLine { line, .. } = frame_ref
            && let Ok(val) = serde_json::from_str::<serde_json::Value>(line)
            && val.get("method").is_none()
            && val.pointer("/result/stopReason").is_some()
            && let Some(resp_key) = orbit_providers::driver::extract_jsonrpc_id_key(&val)
            && !non_prompt_rpcs.contains(&resp_key)
        {
            match &found_key {
                None => found_key = Some(resp_key),
                Some(prev) if prev != &resp_key => return None,
                Some(_) => {}
            }
            if next_seq >= min_completion_seq {
                break;
            }
        }
    }
    found_key
}

/// Verifies and derives an exact pre-gap `ConfirmedOpenSegmentSnapshot` for a pre-R31 legacy gap
/// (`confirmed_open_segment_json` was `NULL`/empty) whose existing open assistant row straddles
/// `reconcile_after_shim_seq` (`0 < first_source_shim_seq <= reconcile_after_shim_seq <
/// source_shim_seq`) (`R32-01` / `R33-01` / `R34-01`).
///
/// Streams the verified `(journals + live_ring)` frames strictly over the non-gap intervals inside
/// `(reconcile_after_shim_seq + 1 ..= seg.source_shim_seq)` in O(k) RAM, reconstructs the exact
/// `replayed_damaged_suffix` appended during degraded reattach, and strips it from `seg.text`.
/// Returns `None` (strict fail-closed) on ANY missing frame, journal/ring digest discrepancy,
/// unprovable `id + error` RPC response, empty suffix, suffix mismatch, or empty derived prefix!
#[allow(clippy::too_many_arguments)]
pub(super) fn derive_legacy_confirmed_open_segment_from_frames(
    provider: ProviderKind,
    turn_id: &str,
    seg: &orbit_store::StoredOpenStreamingSegment,
    reconcile_after_shim_seq: u64,
    gap_intervals: &[(u64, u64)],
    journal_paths: &[PathBuf],
    ring_frames: &[orbit_shim::ShimFrame],
    target_prompt_rpc_key: Option<&str>,
    non_prompt_rpcs: &std::collections::HashSet<String>,
    turn_upper_seq_bound: u64,
) -> Option<orbit_store::ConfirmedOpenSegmentSnapshot> {
    if !seg.has_explicit_first_source_shim_seq
        || seg.first_source_shim_seq == 0
        || seg.first_source_shim_seq > reconcile_after_shim_seq
        || seg.source_shim_seq <= reconcile_after_shim_seq
        || seg.text.is_empty()
        || gap_intervals.is_empty()
    {
        return None;
    }
    let damaged_ranges = orbit_providers::driver::compute_missing_seq_intervals(
        reconcile_after_shim_seq.saturating_add(1),
        seg.source_shim_seq,
        gap_intervals,
    );
    if damaged_ranges.is_empty() {
        return None;
    }

    let mut ring_by_seq: std::collections::BTreeMap<u64, &orbit_shim::ShimFrame> =
        std::collections::BTreeMap::new();
    for rf in ring_frames {
        if let Some(s) = rf.seq() {
            ring_by_seq.insert(s, rf);
        }
    }
    let inferred_target_prompt_rpc_key: Option<String> = if target_prompt_rpc_key.is_none()
        && !matches!(
            provider,
            ProviderKind::Pi | ProviderKind::ClaudeCode | ProviderKind::Codex
        ) {
        infer_unique_acp_stop_reason_rpc_key_from_frames(
            reconcile_after_shim_seq,
            seg.source_shim_seq,
            turn_upper_seq_bound,
            journal_paths,
            &ring_by_seq,
            non_prompt_rpcs,
        )
    } else {
        None
    };
    let effective_target_prompt_rpc_key =
        target_prompt_rpc_key.or(inferred_target_prompt_rpc_key.as_deref());

    let mut j_stream = if !journal_paths.is_empty() {
        Some(
            orbit_providers::driver::AttributionJournalKWayStream::open(
                journal_paths,
                reconcile_after_shim_seq,
            )
            .ok()?,
        )
    } else {
        None
    };

    let mut replayed_damaged_suffix = String::new();
    let mut hit_boundary = false;
    for (range_lo, range_hi) in damaged_ranges {
        for seq in range_lo..=range_hi {
            let mut j_frame_opt: Option<orbit_shim::ShimFrame> = None;
            if let Some(ref mut js) = j_stream {
                while let Some(next_s) = js.peek_next_seq().ok()? {
                    if next_s < seq {
                        let _ = js.next_frame().ok()?;
                    } else if next_s == seq {
                        if let orbit_providers::driver::ReplayPopOutcome::Frame(f) =
                            js.next_frame().ok()?
                        {
                            j_frame_opt = Some(f);
                        }
                        break;
                    } else {
                        break;
                    }
                }
            }
            let r_frame_opt = ring_by_seq.get(&seq).copied();
            if let (Some(jf), Some(rf)) = (j_frame_opt.as_ref(), r_frame_opt)
                && orbit_providers::driver::shim_frame_sha256(jf)
                    != orbit_providers::driver::shim_frame_sha256(rf)
            {
                return None;
            }
            let frame_ref = match (r_frame_opt, j_frame_opt.as_ref()) {
                (Some(rf), _) => rf,
                (None, Some(jf)) => jf,
                (None, None) => return None,
            };
            if !hit_boundary && let orbit_shim::ShimFrame::StdoutLine { line, .. } = frame_ref {
                match classify_segment_suffix_frame(
                    provider,
                    line,
                    turn_id,
                    &seg.item_id,
                    effective_target_prompt_rpc_key,
                    non_prompt_rpcs,
                ) {
                    SegmentSuffixFrameAction::Append(chunk) => {
                        replayed_damaged_suffix.push_str(&chunk);
                    }
                    SegmentSuffixFrameAction::Boundary => {
                        hit_boundary = true;
                    }
                    SegmentSuffixFrameAction::Ignore => {}
                    SegmentSuffixFrameAction::Unprovable => {
                        // R34-01: Unattributable `id + error` response — strictly fail closed!
                        return None;
                    }
                }
            }
        }
    }

    if replayed_damaged_suffix.is_empty() {
        return None;
    }
    let verified_prefix = seg.text.strip_suffix(&replayed_damaged_suffix)?;
    if verified_prefix.is_empty() {
        return None;
    }
    Some(orbit_store::ConfirmedOpenSegmentSnapshot {
        item_id: seg.item_id.clone(),
        timeline_seq: seg.timeline_seq,
        segment_index: parse_turn_segment_step(&seg.item_id, turn_id),
        item_kind: "assistant_message".into(),
        confirmed_text: verified_prefix.to_string(),
        confirmed_shim_seq: reconcile_after_shim_seq,
        first_source_shim_seq: seg.first_source_shim_seq,
    })
}

pub(super) enum StreamPushOutcome {
    Buffered,
    /// A shim frame began (`DriverEvent::ShimFrameBegin { seq }`); updates consumer's active
    /// provenance sequence without advancing the persisted cursor watermark (R18-03 / R18-04).
    ShimBegin(u64),
    /// A shim frame boundary arrived while no streaming chunk was buffered; commit `seq`
    /// immediately if all preceding events persisted cleanly without unflushed turn buffers.
    ShimBoundary(u64),
    /// Non-timeline telemetry (`TurnUsageProgress` / `ContextTelemetry`) passing through
    /// immediately without flushing `pending` or resetting the 65ms streaming coalesce timer.
    PassThrough {
        current: Box<DriverEvent>,
        current_source_seq: u64,
    },
    FlushAndIngest {
        flushed: Option<Box<DriverEvent>>,
        /// Deferred shim frame boundary covered by `flushed` (0 if none), committed strictly
        /// after `flushed` persists cleanly and before `current` is ingested.
        flushed_shim_seq: u64,
        /// Originating shim frame sequence for `flushed` (may be non-zero even before its trailing
        /// `ShimFrameBoundary` commits).
        flushed_source_seq: u64,
        current: Box<DriverEvent>,
        /// Deferred shim frame boundary covered by `current` (0 if none; non-zero when `current`
        /// is a flushed/superseded streaming chunk whose boundary was held while buffered).
        after_current_shim_seq: u64,
        /// Originating shim frame sequence for `current` (R18-03 / R18-04).
        current_source_seq: u64,
    },
}

#[derive(Default)]
pub(super) struct StreamingEventBuffer {
    pub(super) pending: Option<DriverEvent>,
    pub(super) pending_shim_seq: u64,
    pub(super) pending_source_seq: u64,
}

impl StreamingEventBuffer {
    pub(super) fn is_empty(&self) -> bool {
        self.pending.is_none()
    }

    pub(super) fn clear(&mut self) {
        self.pending = None;
        self.pending_shim_seq = 0;
        self.pending_source_seq = 0;
    }

    pub(super) fn take(&mut self) -> (Option<DriverEvent>, u64, u64) {
        (
            self.pending.take(),
            std::mem::take(&mut self.pending_shim_seq),
            std::mem::take(&mut self.pending_source_seq),
        )
    }

    pub(super) fn push(&mut self, evt: DriverEvent, current_frame_seq: u64) -> StreamPushOutcome {
        match evt {
            DriverEvent::ShimFrameBegin { seq } => StreamPushOutcome::ShimBegin(seq),
            DriverEvent::ShimFrameBoundary { seq } => {
                if self.pending.is_some() {
                    self.pending_shim_seq = self.pending_shim_seq.max(seq);
                    if self.pending_source_seq == 0 {
                        self.pending_source_seq = seq;
                    }
                    StreamPushOutcome::Buffered
                } else {
                    StreamPushOutcome::ShimBoundary(seq)
                }
            }
            DriverEvent::AssistantText {
                ref item_id,
                streaming: true,
                ..
            } => {
                let same_pending = matches!(
                    self.pending.as_ref(),
                    Some(DriverEvent::AssistantText {
                        item_id: prev_id,
                        streaming: true,
                        ..
                    }) if prev_id == item_id
                );
                if same_pending || self.pending.is_none() {
                    self.pending = Some(evt);
                    if current_frame_seq > 0 {
                        self.pending_source_seq = self.pending_source_seq.max(current_frame_seq);
                    }
                    StreamPushOutcome::Buffered
                } else {
                    let flushed = self.pending.replace(evt);
                    let after_current_shim_seq = std::mem::take(&mut self.pending_shim_seq);
                    let prev_source_seq =
                        std::mem::replace(&mut self.pending_source_seq, current_frame_seq);
                    StreamPushOutcome::FlushAndIngest {
                        flushed: None,
                        flushed_shim_seq: 0,
                        flushed_source_seq: 0,
                        current: Box::new(flushed.unwrap_or_else(|| unreachable!())),
                        after_current_shim_seq,
                        current_source_seq: prev_source_seq,
                    }
                }
            }
            DriverEvent::ThinkingText { ref item_id, .. } => {
                let same_pending = matches!(
                    self.pending.as_ref(),
                    Some(DriverEvent::ThinkingText {
                        item_id: prev_id,
                        ..
                    }) if prev_id == item_id
                );
                if same_pending || self.pending.is_none() {
                    self.pending = Some(evt);
                    if current_frame_seq > 0 {
                        self.pending_source_seq = self.pending_source_seq.max(current_frame_seq);
                    }
                    StreamPushOutcome::Buffered
                } else {
                    let flushed = self.pending.replace(evt);
                    let after_current_shim_seq = std::mem::take(&mut self.pending_shim_seq);
                    let prev_source_seq =
                        std::mem::replace(&mut self.pending_source_seq, current_frame_seq);
                    StreamPushOutcome::FlushAndIngest {
                        flushed: None,
                        flushed_shim_seq: 0,
                        flushed_source_seq: 0,
                        current: Box::new(flushed.unwrap_or_else(|| unreachable!())),
                        after_current_shim_seq,
                        current_source_seq: prev_source_seq,
                    }
                }
            }
            DriverEvent::AssistantText {
                ref item_id,
                streaming: false,
                ..
            } => {
                let supersedes_pending = matches!(
                    self.pending.as_ref(),
                    Some(DriverEvent::AssistantText {
                        item_id: prev_id,
                        streaming: true,
                        ..
                    }) if prev_id == item_id
                );
                let pending_seq = std::mem::take(&mut self.pending_shim_seq);
                let pending_src = std::mem::take(&mut self.pending_source_seq);
                if supersedes_pending {
                    self.pending = None;
                    StreamPushOutcome::FlushAndIngest {
                        flushed: None,
                        flushed_shim_seq: 0,
                        flushed_source_seq: 0,
                        current: Box::new(evt),
                        after_current_shim_seq: pending_seq,
                        current_source_seq: current_frame_seq.max(pending_src),
                    }
                } else {
                    let flushed = self.pending.take().map(Box::new);
                    StreamPushOutcome::FlushAndIngest {
                        flushed,
                        flushed_shim_seq: pending_seq,
                        flushed_source_seq: pending_src,
                        current: Box::new(evt),
                        after_current_shim_seq: 0,
                        current_source_seq: current_frame_seq,
                    }
                }
            }
            DriverEvent::ProviderSubagentTimeline {
                ref subagent_id,
                payload:
                    TimelinePayload::AssistantMessage {
                        ref item_id,
                        streaming: true,
                        ..
                    },
                ref dedupe_key,
            } if !item_id.is_empty() => {
                let same_pending = matches!(
                    self.pending.as_ref(),
                    Some(DriverEvent::ProviderSubagentTimeline {
                        subagent_id: prev_sub,
                        payload:
                            TimelinePayload::AssistantMessage {
                                item_id: prev_id,
                                streaming: true,
                                ..
                            },
                        dedupe_key: prev_key,
                    }) if prev_sub == subagent_id && prev_id == item_id && prev_key == dedupe_key
                );
                if same_pending || self.pending.is_none() {
                    self.pending = Some(evt);
                    if current_frame_seq > 0 {
                        self.pending_source_seq = self.pending_source_seq.max(current_frame_seq);
                    }
                    StreamPushOutcome::Buffered
                } else {
                    let flushed = self.pending.replace(evt);
                    let after_current_shim_seq = std::mem::take(&mut self.pending_shim_seq);
                    let prev_source_seq =
                        std::mem::replace(&mut self.pending_source_seq, current_frame_seq);
                    StreamPushOutcome::FlushAndIngest {
                        flushed: None,
                        flushed_shim_seq: 0,
                        flushed_source_seq: 0,
                        current: Box::new(flushed.unwrap_or_else(|| unreachable!())),
                        after_current_shim_seq,
                        current_source_seq: prev_source_seq,
                    }
                }
            }
            DriverEvent::ProviderSubagentTimeline {
                ref subagent_id,
                payload: TimelinePayload::AssistantThinking { ref item_id, .. },
                ref dedupe_key,
            } if !item_id.is_empty() => {
                let same_pending = matches!(
                    self.pending.as_ref(),
                    Some(DriverEvent::ProviderSubagentTimeline {
                        subagent_id: prev_sub,
                        payload: TimelinePayload::AssistantThinking {
                            item_id: prev_id,
                            ..
                        },
                        dedupe_key: prev_key,
                    }) if prev_sub == subagent_id && prev_id == item_id && prev_key == dedupe_key
                );
                if same_pending || self.pending.is_none() {
                    self.pending = Some(evt);
                    if current_frame_seq > 0 {
                        self.pending_source_seq = self.pending_source_seq.max(current_frame_seq);
                    }
                    StreamPushOutcome::Buffered
                } else {
                    let flushed = self.pending.replace(evt);
                    let after_current_shim_seq = std::mem::take(&mut self.pending_shim_seq);
                    let prev_source_seq =
                        std::mem::replace(&mut self.pending_source_seq, current_frame_seq);
                    StreamPushOutcome::FlushAndIngest {
                        flushed: None,
                        flushed_shim_seq: 0,
                        flushed_source_seq: 0,
                        current: Box::new(flushed.unwrap_or_else(|| unreachable!())),
                        after_current_shim_seq,
                        current_source_seq: prev_source_seq,
                    }
                }
            }
            DriverEvent::ProviderSubagentTimeline {
                ref subagent_id,
                payload:
                    TimelinePayload::AssistantMessage {
                        ref item_id,
                        streaming: false,
                        ..
                    },
                ref dedupe_key,
            } if !item_id.is_empty() => {
                let supersedes_pending = matches!(
                    self.pending.as_ref(),
                    Some(DriverEvent::ProviderSubagentTimeline {
                        subagent_id: prev_sub,
                        payload:
                            TimelinePayload::AssistantMessage {
                                item_id: prev_id,
                                streaming: true,
                                ..
                            },
                        dedupe_key: prev_key,
                    }) if prev_sub == subagent_id && prev_id == item_id && prev_key == dedupe_key
                );
                let pending_seq = std::mem::take(&mut self.pending_shim_seq);
                let pending_src = std::mem::take(&mut self.pending_source_seq);
                if supersedes_pending {
                    self.pending = None;
                    StreamPushOutcome::FlushAndIngest {
                        flushed: None,
                        flushed_shim_seq: 0,
                        flushed_source_seq: 0,
                        current: Box::new(evt),
                        after_current_shim_seq: pending_seq,
                        current_source_seq: current_frame_seq.max(pending_src),
                    }
                } else {
                    let flushed = self.pending.take().map(Box::new);
                    StreamPushOutcome::FlushAndIngest {
                        flushed,
                        flushed_shim_seq: pending_seq,
                        flushed_source_seq: pending_src,
                        current: Box::new(evt),
                        after_current_shim_seq: 0,
                        current_source_seq: current_frame_seq,
                    }
                }
            }
            DriverEvent::TurnUsageProgress { .. } | DriverEvent::ContextTelemetry { .. } => {
                // Non-timeline in-memory/agent-meta telemetry does not write to `timeline_events`
                // or `provider_subagent_events` and never advances `shim_cursor`; pass it through
                // immediately without flushing `self.pending` or resetting the 65ms coalesce timer.
                StreamPushOutcome::PassThrough {
                    current: Box::new(evt),
                    current_source_seq: current_frame_seq,
                }
            }
            DriverEvent::TurnActivated { .. } => {
                // Non-coalescable FIFO turn-boundary barrier (R11-01): flush any buffered
                // prior-turn streaming chunk BEFORE switching active turn routing.
                let flushed = self.pending.take().map(Box::new);
                let flushed_shim_seq = std::mem::take(&mut self.pending_shim_seq);
                let flushed_source_seq = std::mem::take(&mut self.pending_source_seq);
                StreamPushOutcome::FlushAndIngest {
                    flushed,
                    flushed_shim_seq,
                    flushed_source_seq,
                    current: Box::new(evt),
                    after_current_shim_seq: 0,
                    current_source_seq: current_frame_seq,
                }
            }
            other => {
                let flushed = self.pending.take().map(Box::new);
                let flushed_shim_seq = std::mem::take(&mut self.pending_shim_seq);
                let flushed_source_seq = std::mem::take(&mut self.pending_source_seq);
                StreamPushOutcome::FlushAndIngest {
                    flushed,
                    flushed_shim_seq,
                    flushed_source_seq,
                    current: Box::new(other),
                    after_current_shim_seq: 0,
                    current_source_seq: current_frame_seq,
                }
            }
        }
    }
}

impl AgentOrchestrator {
    pub(super) fn spill_dir(&self) -> PathBuf {
        if let Some(db_path) = self.store.db_path()
            && let Some(parent) = db_path.parent()
            && !parent.as_os_str().is_empty()
        {
            return parent.join(".orbit_turn_spills");
        }
        self.home_dir.join(".orbit_turn_spills")
    }

    pub(super) async fn live_shim_instance_id(&self, agent_id: &str) -> String {
        let cur_gen = self.current_generation(agent_id).await;
        let live_gen = {
            let live_guard = self.live_agents.read().await;
            live_guard
                .get(agent_id)
                .map(|e| e.generation)
                .unwrap_or(cur_gen)
        };
        if let Some(inst) = self
            .slots
            .with_existing_state(agent_id, |st| {
                st.live_shim_instance
                    .as_ref()
                    .filter(|(g, s)| (*g == live_gen || *g == cur_gen) && !s.trim().is_empty())
                    .map(|(_, inst)| inst.clone())
            })
            .flatten()
        {
            return inst;
        }
        let aid = agent_id.to_string();
        self.with_store(move |s| s.get_agent_shim_instance_id(&aid))
            .await
            .unwrap_or_default()
    }

    /// Strictly replays all buffered and disk-spilled events for `(agent_id, message_id)` in
    /// monotonic order (R9-03 / R9-04 / R10-02 / R10-03 / R10-04 / R11-02 / R11-03):
    ///
    /// - First checks `pending_turn_replay_checkpoints` for a `'completed_pending_cleanup'`
    ///   tombstone (R11-03); if present, skips ALL replay and returns only lingering disk files
    ///   for Phase C3b/C3c cleanup;
    /// - Before writing ANY event to SQLite, flushes ALL remaining in-memory `mem_events` and
    ///   `pending_spill` entries onto deterministic `<hash>.jsonl` + atomic `<hash>.manifest.json`
    ///   (R11-02), failing immediately without touching SQLite if disk/manifest writes fail;
    /// - Replays 100% of events through ONE unified disk-backed transactional Stage 2 validating
    ///   strictly contiguous 1-based `spill_index` (`1..=expected_spill_count`), atomic SQLite
    ///   event + checkpoint transactions, and exact EOF count matching;
    /// - Only once ZERO pending memory/disk events remain, atomically exits buffering under
    ///   `unfinalized_prompts.write()` and returns the completed spill files for Phase C3.
    pub(super) fn drain_buffered_events_strict<'a>(
        self: &'a Arc<Self>,
        agent_id: &'a str,
        message_id: &'a str,
    ) -> std::pin::Pin<
        Box<dyn std::future::Future<Output = anyhow::Result<Vec<PathBuf>>> + Send + 'a>,
    > {
        Box::pin(async move {
            let spill_dir = self.spill_dir();
            let det_jsonl = spill_jsonl_path(&spill_dir, agent_id, message_id);
            let det_manifest = spill_manifest_path(&spill_dir, agent_id, message_id);
            let mut allow_unmanifested_tail: Option<u64> = None;

            loop {
                let aid_cp = agent_id.to_string();
                let mid_cp = message_id.to_string();
                let db_cp = self
                    .try_store(move |s| s.get_turn_replay_checkpoint(&aid_cp, &mid_cp))
                    .await?;

                // R11-03: If Phase C3a already marked this replay `'completed_pending_cleanup'`
                // and the process exited before Phase C3b finished deleting disk files, NEVER
                // replay any record from disk or memory; return lingering files for C3b/C3c only.
                if db_cp.as_ref().is_some_and(
                    orbit_store::StoredTurnReplayCheckpoint::is_completed_pending_cleanup,
                ) {
                    {
                        let mut tracker = self.unfinalized_prompts.write().await;
                        let key = (agent_id.to_string(), message_id.to_string());
                        let mut stale_tids: Vec<String> = Vec::new();
                        if let Some(sent) = tracker.sent.remove(&key) {
                            stale_tids.push(sent.turn_id);
                        }
                        tracker.failed_before_send.remove(&key);
                        tracker.mark_finalized(agent_id, message_id);
                        for ((aid, tid), mid) in &tracker.unfinalized_turns {
                            if aid == agent_id && mid == message_id && !stale_tids.contains(tid) {
                                stale_tids.push(tid.clone());
                            }
                        }
                        for tid in stale_tids {
                            let turn_key = (agent_id.to_string(), tid);
                            tracker.unfinalized_turns.remove(&turn_key);
                            tracker.buffered_events.remove(&turn_key);
                        }
                        if !tracker.has_unfinalized_for_agent(agent_id) {
                            tracker.active_turn_by_agent.remove(agent_id);
                        }
                    }
                    let mut cleanup = Vec::new();
                    if det_manifest.exists() {
                        cleanup.push(det_manifest);
                    }
                    if det_jsonl.exists() {
                        cleanup.push(det_jsonl);
                    }
                    return Ok(cleanup);
                }

                // R11-02 / R12-03 Pre-replay Durability Gate: before writing a single event to
                // SQLite timeline, flush ALL in-memory `mem_events` (short turns < 4,096) and
                // `pending_spill` tails onto deterministic `(det_jsonl, det_manifest)` so every
                // buffered reply is durably recoverable across process restarts. If disk
                // persistence fails (e.g. unwritable directory/file), durably mirror the unflushed
                // tail + `required_spill_count` into SQLite `pending_turn_replay_tail` before
                // returning `Err`, guaranteeing zero tail loss and preventing false settlement
                // after restart!
                struct DiskFlushTailSnapshot {
                    turn_id: String,
                    required_spill_count: u64,
                    records: Vec<orbit_store::StoredTurnReplayTailRecord>,
                }
                let mut disk_flush_err: Option<(anyhow::Error, Vec<DiskFlushTailSnapshot>)> = None;
                {
                    let mut tracker = self.unfinalized_prompts.write().await;
                    let mut tids: Vec<String> = Vec::new();
                    if let Some(sent) = tracker
                        .sent
                        .get(&(agent_id.to_string(), message_id.to_string()))
                    {
                        tids.push(sent.turn_id.clone());
                    }
                    for ((aid, tid), mid) in &tracker.unfinalized_turns {
                        if aid == agent_id && mid == message_id && !tids.contains(tid) {
                            tids.push(tid.clone());
                        }
                    }
                    for tid in &tids {
                        let buf_key = (agent_id.to_string(), tid.clone());
                        if let Some(buf) = tracker.buffered_events.get_mut(&buf_key) {
                            let flush_res = (|| -> anyhow::Result<()> {
                                if !buf.mem_events.is_empty() {
                                    buf.flush_mem_events_to_spill(
                                        &spill_dir, agent_id, message_id, tid, None,
                                    )?;
                                }
                                if !buf.pending_spill.is_empty() {
                                    buf.flush_pending_spill_to_disk(agent_id, message_id, tid)?;
                                }
                                Ok(())
                            })();
                            if let Err(err) = flush_res {
                                let mut snapshots = Vec::new();
                                if let Ok((req_count, recs)) =
                                    buf.snapshot_unflushed_tail_records(&det_manifest)
                                    && (req_count > 0 || !recs.is_empty())
                                {
                                    snapshots.push(DiskFlushTailSnapshot {
                                        turn_id: tid.clone(),
                                        required_spill_count: req_count,
                                        records: recs,
                                    });
                                }
                                disk_flush_err = Some((err, snapshots));
                                break;
                            }
                        }
                    }
                }
                if let Some((err, snapshots)) = disk_flush_err {
                    for snap in snapshots {
                        let aid_fb = agent_id.to_string();
                        let mid_fb = message_id.to_string();
                        let tid = snap.turn_id;
                        let req_count = snap.required_spill_count;
                        let recs = snap.records;
                        if let Err(fb_err) = self
                            .try_store(move |s| {
                                s.persist_turn_replay_tail_fallback(
                                    &aid_fb, &mid_fb, &tid, req_count, &recs,
                                )
                            })
                            .await
                        {
                            tracing::warn!(
                                agent_id = %agent_id,
                                message_id = %message_id,
                                %fb_err,
                                "Failed to persist SQLite turn replay tail fallback during disk error"
                            );
                        }
                    }
                    return Err(err);
                }

                // Unified Stage 2: replay deterministic `<hash>.jsonl` (Stage 2a) followed by any
                // durable SQLite `pending_turn_replay_tail` records (Stage 2b), validated against
                // `<hash>.manifest.json` and SQLite `pending_turn_replay_checkpoints` with strict
                // completeness gating `verified_spill_count >= required_total` (R10-02 / R10-03 /
                // R11-02 / R12-03).
                let jsonl_exists = det_jsonl.exists();
                let manifest_exists = det_manifest.exists();
                if jsonl_exists && !manifest_exists {
                    anyhow::bail!(
                        "turn spill manifest `{}` missing while JSONL `{}` exists",
                        det_manifest.display(),
                        det_jsonl.display()
                    );
                }
                if manifest_exists && !jsonl_exists {
                    anyhow::bail!(
                        "turn spill JSONL `{}` missing while manifest `{}` exists",
                        det_jsonl.display(),
                        det_manifest.display()
                    );
                }
                let mut verified_spill_count: u64 =
                    db_cp.as_ref().map_or(0, |c| c.committed_spill_count);
                let mut verified_byte_offset: u64 =
                    db_cp.as_ref().map_or(0, |c| c.committed_byte_offset);
                let db_required_count: u64 = db_cp.as_ref().map_or(0, |c| c.required_spill_count);
                let mut manifest_expected_count: u64 = 0;
                let mut replay_turn_id: Option<String> = db_cp.as_ref().map(|c| c.turn_id.clone());

                if db_cp.is_some() && !jsonl_exists && !manifest_exists {
                    let aid_tail = agent_id.to_string();
                    let mid_tail = message_id.to_string();
                    let tail_preview = self
                        .try_store(move |s| {
                            s.load_turn_replay_tail_after(
                                &aid_tail,
                                &mid_tail,
                                verified_spill_count,
                            )
                        })
                        .await?;
                    let recoverable_from_sqlite_tail = (db_required_count > 0
                        && verified_spill_count >= db_required_count)
                        || tail_preview
                            .first()
                            .is_some_and(|r| r.spill_index == verified_spill_count + 1);
                    if !recoverable_from_sqlite_tail {
                        anyhow::bail!(
                            "turn spill files missing while SQLite replay checkpoint is still active for `{message_id}`"
                        );
                    }
                }

                if jsonl_exists && manifest_exists {
                    let read_manifest = |p: &Path| -> anyhow::Result<TurnSpillManifest> {
                        let bytes = std::fs::read(p).map_err(|err| {
                            anyhow::anyhow!(
                                "failed to read turn spill manifest `{}`: {err}",
                                p.display()
                            )
                        })?;
                        let m: TurnSpillManifest =
                            serde_json::from_slice(&bytes).map_err(|err| {
                                anyhow::anyhow!(
                                    "corrupt turn spill manifest `{}`: {err}",
                                    p.display()
                                )
                            })?;
                        if m.agent_id != agent_id || m.message_id != message_id {
                            anyhow::bail!(
                                "turn spill manifest `{}` identity mismatch (expected {agent_id}/{message_id}, got {}/{})",
                                p.display(),
                                m.agent_id,
                                m.message_id
                            );
                        }
                        Ok(m)
                    };
                    let mut manifest = read_manifest(&det_manifest)?;
                    manifest_expected_count = manifest.expected_spill_count;
                    let spill_tid = manifest.turn_id.clone();
                    replay_turn_id = Some(spill_tid.clone());
                    let required_upper = manifest.expected_spill_count.max(db_required_count);
                    if verified_spill_count > required_upper {
                        anyhow::bail!(
                            "replay checkpoint ({verified_spill_count}) exceeds turn spill expected/required count ({required_upper})"
                        );
                    }
                    let unmanifested_end_offset = allow_unmanifested_tail.take();
                    let read_unmanifested_now = unmanifested_end_offset.is_some();
                    if verified_spill_count < manifest.expected_spill_count || read_unmanifested_now
                    {
                        loop {
                            let path_chunk = det_jsonl.clone();
                            let offset_start = verified_byte_offset;
                            let start_expected_index = verified_spill_count + 1;
                            // Never read past `manifest_expected_count` while unlocked (`!read_unmanifested_now`)
                            // so a concurrent `try_flush_pending_and_append` holding `unfinalized_prompts.write()`
                            // cannot expose an in-flight partial JSONL line before `.manifest.json` updates.
                            // When recovering an un-manifested crash tail, bound reading strictly to the
                            // exact `meta.len()` snapshotted under `unfinalized_prompts.write()`.
                            let target_expected_count = if read_unmanifested_now {
                                u64::MAX
                            } else {
                                manifest_expected_count
                            };
                            let (chunk, eof, read_err) = tokio::task::spawn_blocking(move || {
                                use std::io::{BufRead, Seek, SeekFrom};
                                let mut file = match std::fs::File::open(&path_chunk) {
                                    Ok(f) => f,
                                    Err(err) => {
                                        return (
                                            Vec::new(),
                                            false,
                                            Some(anyhow::anyhow!(
                                                "failed to open turn spill JSONL `{}`: {err}",
                                                path_chunk.display()
                                            )),
                                        );
                                    }
                                };
                                let file_len = match file.metadata() {
                                    Ok(m) => m.len(),
                                    Err(err) => {
                                        return (
                                            Vec::new(),
                                            false,
                                            Some(anyhow::anyhow!(
                                                "failed to stat turn spill JSONL `{}`: {err}",
                                                path_chunk.display()
                                            )),
                                        );
                                    }
                                };
                                if offset_start > file_len {
                                    return (
                                        Vec::new(),
                                        false,
                                        Some(anyhow::anyhow!(
                                            "truncated turn spill JSONL `{}`: checkpoint byte offset {offset_start} exceeds file length {file_len}",
                                            path_chunk.display()
                                        )),
                                    );
                                }
                                if let Err(err) = file.seek(SeekFrom::Start(offset_start)) {
                                    return (
                                        Vec::new(),
                                        false,
                                        Some(anyhow::anyhow!(
                                            "failed to seek turn spill JSONL `{}` to offset {offset_start}: {err}",
                                            path_chunk.display()
                                        )),
                                    );
                                }
                                let mut reader = std::io::BufReader::new(file);
                                let mut batch: Vec<(u64, SpillJsonlRecord)> = Vec::new();
                                let mut line = String::new();
                                let mut pos = offset_start;
                                let mut expected_index = start_expected_index;
                                let mut hit_eof = false;
                                let mut error_out: Option<anyhow::Error> = None;
                                while batch.len() < 256
                                    && expected_index <= target_expected_count
                                    && unmanifested_end_offset.is_none_or(|end| pos < end)
                                {
                                    line.clear();
                                    let line_start = pos;
                                    match reader.read_line(&mut line) {
                                        Ok(0) => {
                                            hit_eof = true;
                                            break;
                                        }
                                        Ok(n) => {
                                            if !line.ends_with('\n') {
                                                error_out = Some(anyhow::anyhow!(
                                                    "truncated turn spill JSONL record (missing trailing newline) in `{}` at byte offset {line_start}",
                                                    path_chunk.display()
                                                ));
                                                break;
                                            }
                                            pos += n as u64;
                                            let trimmed = line.trim();
                                            if trimmed.is_empty() {
                                                error_out = Some(anyhow::anyhow!(
                                                    "unexpected empty line in turn spill JSONL `{}` at byte offset {line_start}",
                                                    path_chunk.display()
                                                ));
                                                break;
                                            }
                                            match serde_json::from_str::<SpillJsonlRecord>(trimmed)
                                            {
                                                Ok(parsed) => {
                                                    if parsed.spill_index != expected_index {
                                                        error_out = Some(anyhow::anyhow!(
                                                            "out-of-order or missing turn spill JSONL record in `{}` at byte offset {line_start}: expected spill_index {expected_index}, got {}",
                                                            path_chunk.display(),
                                                            parsed.spill_index
                                                        ));
                                                        break;
                                                    }
                                                    expected_index += 1;
                                                    batch.push((pos, parsed));
                                                }
                                                Err(err) => {
                                                    error_out = Some(anyhow::anyhow!(
                                                        "corrupt/truncated turn spill JSONL record in `{}` at byte offset {line_start}: {err}",
                                                        path_chunk.display()
                                                    ));
                                                    break;
                                                }
                                            }
                                        }
                                        Err(err) => {
                                            error_out = Some(anyhow::anyhow!(
                                                "I/O error reading turn spill JSONL `{}` at byte offset {line_start}: {err}",
                                                path_chunk.display()
                                            ));
                                            break;
                                        }
                                    }
                                }
                                (batch, hit_eof, error_out)
                            })
                            .await
                            .map_err(|err| {
                                anyhow::anyhow!("turn spill JSONL reader task failed: {err}")
                            })?;

                            for (line_end_offset, rec) in chunk {
                                Box::pin(self.ingest_driver_event_inner(
                                    agent_id,
                                    rec.expected_gen,
                                    rec.evt,
                                    false,
                                    true,
                                    Some(spill_tid.clone()),
                                    true,
                                    Some(SpillReplayCheckpointArg {
                                        message_id: message_id.to_string(),
                                        turn_id: spill_tid.clone(),
                                        spill_index: rec.spill_index,
                                        next_byte_offset: line_end_offset,
                                    }),
                                    rec.source_shim_seq,
                                    &rec.source_shim_gen,
                                ))
                                .await?;
                                verified_spill_count = rec.spill_index;
                                verified_byte_offset = line_end_offset;
                                let mut tracker = self.unfinalized_prompts.write().await;
                                if let Some(buf) = tracker
                                    .buffered_events
                                    .get_mut(&(agent_id.to_string(), spill_tid.clone()))
                                {
                                    if rec.seq > buf.replayed_up_to_seq {
                                        buf.replayed_up_to_seq = rec.seq;
                                    }
                                    if rec.spill_index > buf.spill_committed_count {
                                        buf.spill_committed_count = rec.spill_index;
                                    }
                                    if line_end_offset > buf.spill_committed_byte_offset {
                                        buf.spill_committed_byte_offset = line_end_offset;
                                    }
                                }
                            }
                            if let Some(err) = read_err {
                                return Err(err);
                            }
                            if eof {
                                manifest = read_manifest(&det_manifest)?;
                                manifest_expected_count = manifest.expected_spill_count;
                                let meta = std::fs::metadata(&det_jsonl).map_err(|err| {
                                    anyhow::anyhow!(
                                        "turn spill JSONL `{}` unreadable at EOF verification: {err}",
                                        det_jsonl.display()
                                    )
                                })?;
                                let has_more_in_target = unmanifested_end_offset.map_or(
                                    verified_spill_count < manifest_expected_count,
                                    |end| verified_byte_offset < end,
                                );
                                if meta.len() > verified_byte_offset && has_more_in_target {
                                    continue;
                                }
                                if verified_spill_count < manifest.expected_spill_count {
                                    anyhow::bail!(
                                        "truncated turn spill JSONL `{}` at clean line boundary: committed {verified_spill_count} records, manifest expects {}",
                                        det_jsonl.display(),
                                        manifest.expected_spill_count
                                    );
                                }
                                break;
                            }
                            if !read_unmanifested_now
                                && verified_spill_count >= manifest_expected_count
                            {
                                manifest = read_manifest(&det_manifest)?;
                                manifest_expected_count = manifest.expected_spill_count;
                                if verified_spill_count >= manifest_expected_count {
                                    break;
                                }
                            } else if let Some(end) = unmanifested_end_offset
                                && verified_byte_offset >= end
                            {
                                break;
                            }
                        }
                    } else {
                        let meta = std::fs::metadata(&det_jsonl).map_err(|err| {
                            anyhow::anyhow!(
                                "turn spill JSONL `{}` unreadable during tail verification: {err}",
                                det_jsonl.display()
                            )
                        })?;
                        if verified_byte_offset > meta.len() {
                            anyhow::bail!(
                                "truncated turn spill JSONL `{}`: checkpoint byte offset {verified_byte_offset} exceeds file length {}",
                                det_jsonl.display(),
                                meta.len()
                            );
                        }
                    }
                }

                // Stage 2b (R12-03): replay any durable SQLite fallback tail records strictly
                // after `verified_spill_count` with contiguous `spill_index` validation and
                // transactional checkpoint updates.
                {
                    let aid_tail = agent_id.to_string();
                    let mid_tail = message_id.to_string();
                    let tail_recs = self
                        .try_store(move |s| {
                            s.load_turn_replay_tail_after(
                                &aid_tail,
                                &mid_tail,
                                verified_spill_count,
                            )
                        })
                        .await?;
                    if !tail_recs.is_empty() {
                        let tail_tid = replay_turn_id.clone().unwrap_or_default();
                        for rec in tail_recs {
                            let expected_idx = verified_spill_count + 1;
                            if rec.spill_index != expected_idx {
                                anyhow::bail!(
                                    "out-of-order or missing SQLite turn replay tail record for `{message_id}`: expected spill_index {expected_idx}, got {}",
                                    rec.spill_index
                                );
                            }
                            let evt: DriverEvent = serde_json::from_str(&rec.payload_json)
                                .map_err(|err| {
                                    anyhow::anyhow!(
                                        "corrupt SQLite turn replay tail record #{} for `{message_id}`: {err}",
                                        rec.spill_index
                                    )
                                })?;
                            Box::pin(self.ingest_driver_event_inner(
                                agent_id,
                                rec.expected_gen,
                                evt,
                                false,
                                true,
                                (!tail_tid.is_empty()).then(|| tail_tid.clone()),
                                true,
                                Some(SpillReplayCheckpointArg {
                                    message_id: message_id.to_string(),
                                    turn_id: tail_tid.clone(),
                                    spill_index: rec.spill_index,
                                    next_byte_offset: verified_byte_offset,
                                }),
                                rec.source_shim_seq,
                                &rec.source_shim_gen,
                            ))
                            .await?;
                            verified_spill_count = rec.spill_index;
                            if !tail_tid.is_empty() {
                                let mut tracker = self.unfinalized_prompts.write().await;
                                if let Some(buf) = tracker
                                    .buffered_events
                                    .get_mut(&(agent_id.to_string(), tail_tid.clone()))
                                {
                                    if rec.seq > buf.replayed_up_to_seq {
                                        buf.replayed_up_to_seq = rec.seq;
                                    }
                                    if rec.spill_index > buf.spill_committed_count {
                                        buf.spill_committed_count = rec.spill_index;
                                    }
                                }
                            }
                        }
                    }
                }

                // Stage 2c (R12-03): completeness gate — NEVER settle or clear the queue if any
                // required tail records are missing!
                let required_total = manifest_expected_count.max(db_required_count);
                if verified_spill_count < required_total {
                    anyhow::bail!(
                        "incomplete turn spill replay for `{message_id}`: committed {verified_spill_count} records, required {required_total} (missing durable tail records)"
                    );
                }

                // Linearization point (R10-04 / R11-02 / R12-03): under `unfinalized_prompts.write()`,
                // confirm ZERO new in-memory `mem_events`, ZERO `pending_spill` events, and ZERO
                // unverified/grown disk spill bytes arrived during replay. If completely empty,
                // remove `(agent_id, message_id)` from `sent` & `unfinalized_turns` while STILL
                // holding this write lock so any event arriving 1 ns later goes straight to live
                // SQLite persistence.
                let mut files_to_delete: Vec<PathBuf> = Vec::new();
                let mut still_has_work = false;
                {
                    let mut tracker = self.unfinalized_prompts.write().await;
                    let mut all_tids: Vec<String> = Vec::new();
                    if let Some(sent) = tracker
                        .sent
                        .get(&(agent_id.to_string(), message_id.to_string()))
                    {
                        all_tids.push(sent.turn_id.clone());
                    }
                    for ((aid, tid), mid) in &tracker.unfinalized_turns {
                        if aid == agent_id && mid == message_id && !all_tids.contains(tid) {
                            all_tids.push(tid.clone());
                        }
                    }
                    for tid in &all_tids {
                        let buf_key = (agent_id.to_string(), tid.clone());
                        if let Some(buf) = tracker.buffered_events.get(&buf_key) {
                            let mem_left = buf
                                .mem_events
                                .iter()
                                .any(|e| e.seq > buf.replayed_up_to_seq);
                            let pending_left = buf
                                .pending_spill
                                .iter()
                                .any(|e| e.seq > buf.replayed_up_to_seq);
                            if mem_left || pending_left {
                                still_has_work = true;
                                break;
                            }
                        }
                    }
                    if !still_has_work && (det_jsonl.exists() || det_manifest.exists()) {
                        if !det_jsonl.exists() || !det_manifest.exists() {
                            anyhow::bail!(
                                "turn spill JSONL/manifest pair incomplete for `{message_id}` before finalization"
                            );
                        }
                        let meta = std::fs::metadata(&det_jsonl).map_err(|err| {
                            anyhow::anyhow!(
                                "turn spill JSONL `{}` unreadable before replay finalized: {err}",
                                det_jsonl.display()
                            )
                        })?;
                        let manifest_bytes = std::fs::read(&det_manifest).map_err(|err| {
                            anyhow::anyhow!(
                                "turn spill manifest `{}` unreadable before replay finalized: {err}",
                                det_manifest.display()
                            )
                        })?;
                        let manifest: TurnSpillManifest = serde_json::from_slice(&manifest_bytes)
                            .map_err(|err| {
                            anyhow::anyhow!(
                                "corrupt turn spill manifest `{}` before replay finalized: {err}",
                                det_manifest.display()
                            )
                        })?;
                        if manifest.expected_spill_count > verified_spill_count {
                            still_has_work = true;
                        } else if verified_spill_count <= manifest.expected_spill_count
                            && meta.len() > verified_byte_offset
                        {
                            allow_unmanifested_tail = Some(meta.len());
                            still_has_work = true;
                        } else if verified_spill_count
                            < manifest.expected_spill_count.max(db_required_count)
                        {
                            anyhow::bail!(
                                "incomplete turn spill replay `{}` at finalization: committed {verified_spill_count}, required {}",
                                det_jsonl.display(),
                                manifest.expected_spill_count.max(db_required_count)
                            );
                        } else {
                            files_to_delete.push(det_manifest.clone());
                            files_to_delete.push(det_jsonl.clone());
                        }
                    }
                    if !still_has_work {
                        let key = (agent_id.to_string(), message_id.to_string());
                        tracker.sent.remove(&key);
                        tracker.failed_before_send.remove(&key);
                        tracker.mark_finalized(agent_id, message_id);
                        for tid in all_tids {
                            let turn_key = (agent_id.to_string(), tid.clone());
                            tracker.unfinalized_turns.remove(&turn_key);
                            tracker.buffered_events.remove(&turn_key);
                            if tracker.active_turn_by_agent.get(agent_id) == Some(&tid)
                                && !tracker.has_unfinalized_for_agent(agent_id)
                            {
                                tracker.active_turn_by_agent.remove(agent_id);
                            }
                        }
                        if !tracker.has_unfinalized_for_agent(agent_id) {
                            tracker.active_turn_by_agent.remove(agent_id);
                        }
                    }
                }
                if still_has_work {
                    continue;
                }
                return Ok(files_to_delete);
            }
        })
    }

    pub(super) fn note_verified_frame_for_gap_rebuilds(&self, agent_id: &str, seq: u64) {
        if seq == 0 {
            return;
        }
        self.slots.with_existing_state_mut(agent_id, |st| {
            for state in st.gap_rebuild_staging.values_mut() {
                state.record_verified_seq(seq);
            }
        });
    }

    pub(super) fn has_active_gap_rebuild(&self, agent_id: &str) -> bool {
        self.slots
            .with_existing_state(agent_id, |st| {
                st.gap_rebuild_staging.values().any(|s| !s.aborted)
            })
            .unwrap_or(false)
    }

    pub(super) fn is_turn_in_gap_rebuild_staging(&self, agent_id: &str, turn_id: &str) -> bool {
        self.slots
            .with_existing_state(agent_id, |st| {
                st.gap_rebuild_staging
                    .get(turn_id)
                    .is_some_and(|s| !s.aborted)
            })
            .unwrap_or(false)
    }

    pub(super) fn conflict_fence_blocks_event(
        &self,
        agent_id: &str,
        turn_id: &str,
        source_shim_seq: u64,
        source_shim_gen: &str,
    ) -> bool {
        if self.is_turn_in_gap_rebuild_staging(agent_id, turn_id) {
            return false;
        }
        self.slots
            .with_existing_state(agent_id, |st| {
                let Some(fence) = st.conflict_blocked_turns.get(turn_id) else {
                    return false;
                };
                let same_gen = source_shim_gen.is_empty()
                    || fence.shim_generation_id.is_empty()
                    || source_shim_gen == fence.shim_generation_id;
                same_gen && (source_shim_seq == 0 || source_shim_seq >= fence.block_from_shim_seq)
            })
            .unwrap_or(false)
    }

    pub(super) fn abort_gap_rebuilds_for_agent(&self, agent_id: &str) -> Option<String> {
        self.slots
            .with_existing_state_mut(agent_id, |st| {
                let first_tid = st.gap_rebuild_staging.keys().next().cloned();
                for state in st.gap_rebuild_staging.values_mut() {
                    state.aborted = true;
                    state.staged_events.clear();
                }
                st.gap_rebuild_staging.clear();
                first_tid
            })
            .flatten()
    }

    pub(super) async fn try_commit_rebuilt_gap_turn(
        &self,
        agent_id: &str,
        turn_id: &str,
        commit_cursor_seq: u64,
        expected_gen: u64,
    ) -> anyhow::Result<bool> {
        let Some(snapshot) = self
            .slots
            .with_existing_state(agent_id, |st| {
                let state = st.gap_rebuild_staging.get(turn_id)?;
                if state.aborted || state.staged_events.is_empty() || !state.all_gaps_verified() {
                    return None;
                }
                let other_active = st
                    .gap_rebuild_staging
                    .iter()
                    .any(|(tid, s)| tid != turn_id && !s.aborted);
                Some((
                    state.shim_generation_id.clone(),
                    state.shim_instance_id.clone(),
                    state.required_gaps.clone(),
                    state.reconcile_after_shim_seq,
                    state.confirmed_open_segment.clone(),
                    state.verified_gap_digests.clone(),
                    state.staged_events.clone(),
                    state.verified_through_seq.max(commit_cursor_seq),
                    other_active,
                ))
            })
            .flatten()
        else {
            return Ok(false);
        };
        let (
            sgen,
            sinst,
            req_gaps,
            reconcile_after_shim_seq,
            confirmed_open_segment,
            verified_gap_digests,
            staged_events,
            target_cursor_seq,
            other_active_rebuilds,
        ) = snapshot;

        let has_unfinalized = {
            let tracker = self.unfinalized_prompts.read().await;
            tracker.has_unflushed_in_memory_events(agent_id)
                || tracker.has_unfinalized_for_agent(agent_id)
        };
        let advance_cursor_to =
            if !has_unfinalized && !other_active_rebuilds && target_cursor_seq > 0 {
                Some(target_cursor_seq)
            } else {
                None
            };

        let aid_tx = agent_id.to_string();
        let tid_tx = turn_id.to_string();
        let sgen_tx = sgen.clone();
        let sinst_tx = sinst.clone();
        let (committed_events, cursor_advanced) = self
            .try_store(move |s| {
                s.commit_rebuilt_gap_turn_atomic(
                    &aid_tx,
                    &tid_tx,
                    &sgen_tx,
                    &sinst_tx,
                    &req_gaps,
                    reconcile_after_shim_seq,
                    &verified_gap_digests,
                    confirmed_open_segment.as_ref(),
                    &staged_events,
                    advance_cursor_to,
                )
            })
            .await?;

        // Strictly AFTER the atomic SQLite transaction committed: broadcast replaced events,
        // release in-memory turn protections, release `persist_error_latched` if zero generation
        // gaps remain, and reclaim confirmed attribution journals!
        for ev in committed_events {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::TimelineLive(ev.into()));
        }
        self.slots.with_existing_state_mut(agent_id, |st| {
            st.gap_rebuild_staging.remove(turn_id);
            st.conflict_blocked_turns.remove(turn_id);
            st.gap_incomplete_turns.remove(turn_id);
            st.failed_persist_turns.remove(turn_id);
        });

        let aid_rem = agent_id.to_string();
        let sgen_rem = sgen.clone();
        let remaining_gen_gap = self
            .try_store(move |s| {
                s.has_unrecovered_turn_frame_gap_for_generation(&aid_rem, &sgen_rem)
            })
            .await
            .unwrap_or(true);
        if !remaining_gen_gap && !self.has_active_gap_rebuild(agent_id) {
            let live_handles = {
                let guard = self.live_agents.read().await;
                guard.get(agent_id).map(|e| {
                    (
                        e.generation,
                        Arc::clone(&e.persisted_shim_seq),
                        Arc::clone(&e.persist_error_latched),
                    )
                })
            };
            if let Some((live_gen, persisted_seq, persist_err)) = live_handles
                && live_gen == expected_gen
                && self.current_generation(agent_id).await == expected_gen
            {
                persist_err.store(false, Ordering::Release);
                if cursor_advanced && target_cursor_seq > 0 {
                    persisted_seq.fetch_max(target_cursor_seq, Ordering::Release);
                }
            }
            if cursor_advanced && target_cursor_seq > 0 {
                let spill_dir = self.spill_dir();
                let prefix = pending_attribution_journal_prefix(agent_id, &sgen);
                let _ = orbit_providers::driver::cleanup_confirmed_attribution_journals(
                    &spill_dir,
                    &prefix,
                    target_cursor_seq,
                );
            }
        }
        Ok(true)
    }

    pub(super) async fn try_commit_any_ready_gap_rebuilds(
        &self,
        agent_id: &str,
        commit_cursor_seq: u64,
        expected_gen: u64,
        exclude_turn: Option<&str>,
    ) -> anyhow::Result<()> {
        let ready_tids: Vec<String> = self
            .slots
            .with_existing_state(agent_id, |st| {
                st.gap_rebuild_staging
                    .iter()
                    .filter(|(tid, s)| {
                        exclude_turn != Some(tid.as_str())
                            && !s.aborted
                            && !s.staged_events.is_empty()
                            && (s.settled_seen || s.has_finalized_assistant)
                            && s.all_gaps_verified()
                    })
                    .map(|(tid, _)| tid.clone())
                    .collect()
            })
            .unwrap_or_default();
        for tid in ready_tids {
            let _ = self
                .try_commit_rebuilt_gap_turn(agent_id, &tid, commit_cursor_seq, expected_gen)
                .await?;
        }
        Ok(())
    }

    pub(super) fn should_buffer_event_until_prompt_finalized(evt: &DriverEvent) -> bool {
        !matches!(
            evt,
            DriverEvent::TurnActivated { .. }
                | DriverEvent::ControlOperationSettled { .. }
                | DriverEvent::ControlSettlementFailed { .. }
                | DriverEvent::ControlSettlementCleared { .. }
                | DriverEvent::ShimFrameBoundary { .. }
                | DriverEvent::PermissionRouteRegistered { .. }
                | DriverEvent::ReattachFrameConflict { .. }
                | DriverEvent::PermissionRequest { .. }
                | DriverEvent::QuestionRequest { .. }
                | DriverEvent::Exited { .. }
                | DriverEvent::SessionInitialized { .. }
                | DriverEvent::SessionModelsUpdated { .. }
                | DriverEvent::SessionCommandsUpdated { .. }
                | DriverEvent::SessionTitleUpdated { .. }
                | DriverEvent::StatusChanged(
                    AgentStatus::AwaitingPermission { .. } | AgentStatus::Closed
                )
        ) && !matches!(
            evt,
            DriverEvent::Notice { message, .. }
                if message.contains("[reattach_frame_gap_detected]")
        )
    }
}
