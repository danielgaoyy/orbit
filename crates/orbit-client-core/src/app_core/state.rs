//! Host in-memory state, timeline/stage caches, pending RPC maps, and cache bounds.

use super::*;

// Tag private home probes in the opaque request ID so a delayed broadcast
// remains private even after the RPC waiter times out or is cancelled.
const HOME_PROBE_TAG: u32 = u32::from_be_bytes(*b"HOME");

pub(super) fn home_probe_id() -> Uuid {
    let random = Uuid::new_v4();
    let (_, b, c, d) = random.as_fields();
    let id = Uuid::from_fields(HOME_PROBE_TAG, b, c, d);
    uuid::Builder::from_custom_bytes(id.into_bytes()).into_uuid()
}

pub(super) fn is_home_probe(id: &Uuid) -> bool {
    id.get_version() == Some(uuid::Version::Custom) && id.as_fields().0 == HOME_PROBE_TAG
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(super) struct CachedMeshToken {
    pub(super) token_id: String,
    pub(super) secret: String,
    pub(super) updated_at_ms: i64,
    #[serde(default)]
    pub(super) allowed_host_ids: Vec<String>,
}

#[derive(Debug, Clone)]
pub(super) struct PendingTerminalSlotBind {
    pub(super) request_id: Uuid,
    pub(super) bind_gen: u64,
    /// True when the caller explicitly pinned the slot via `start_terminal_slot`.
    /// If a legacy daemon replies with `attached_slot != expected_slot`, we keep the barrier
    /// active on `expected_slot`, suppress the daemon's auto-allocated temporary slot, and
    /// immediately rebind the new `terminal_id` onto `expected_slot` via `AttachTerminal`
    /// before releasing buffered input.
    pub(super) explicit_slot: bool,
    /// Expected `terminal_id` once a legacy-daemon slot-mismatch rebind `AttachTerminal` is in flight.
    pub(super) expected_terminal_id: Option<String>,
    /// Bounded rebind retry counter (max 1 attempt to prevent infinite loops).
    pub(super) rebind_attempts: u8,
}

#[derive(Debug, Clone)]
pub(super) struct PendingTerminalSlotAttach {
    pub(super) request_id: Uuid,
    pub(super) attach_gen: u64,
    pub(super) terminal_id: String,
    pub(super) silent: bool,
}

#[derive(Debug, Clone)]
pub(super) struct StoredGitDiff {
    pub(super) raw_cwd: String,
    pub(super) unified_diff: String,
    pub(super) diff_revision: u64,
    pub(super) source_req_seq: u64,
}

#[derive(Debug, Clone)]
pub(super) struct PendingGitDiffRequest {
    pub(super) norm_cwd: String,
    pub(super) raw_cwd: String,
    pub(super) path: Option<String>,
    pub(super) staged: bool,
    pub(super) req_seq: u64,
    pub(super) status_seq_at_dispatch: u64,
}

#[derive(Debug, Clone)]
pub(super) struct RemainingGitStatusPath {
    pub(super) norm_path: String,
    pub(super) staged: bool,
    pub(super) is_dir_summary: bool,
}

pub(super) const COMPOSER_DRAFT_SYNC_INTERVAL_MS: u64 = 80;
pub(super) const COMPOSER_DRAFT_LARGE_PASTE_BYTES: usize = 4_096;
pub(super) const COMPOSER_DRAFT_LARGE_INTERVAL_MS: u64 = 250;
pub(super) const PENDING_CONFIG_GUARD_TTL: Duration = Duration::from_secs(15);

#[derive(Debug, Clone)]
pub(super) struct PendingComposerDraftSend {
    pub(super) scope_key: String,
    pub(super) text: String,
    pub(super) config: Option<orbit_protocol::ComposerDraftConfig>,
    pub(super) updated_at_ms: i64,
    pub(super) due_at: std::time::Instant,
}

#[derive(Default)]
pub(super) struct ComposerDraftCoalescer {
    pub(super) pending: Mutex<HashMap<(String, String), PendingComposerDraftSend>>,
    pub(super) notify: tokio::sync::Notify,
}

#[derive(Debug, Clone)]
pub(super) struct AgentConfigFieldsSnapshot {
    pub(super) provider: ProviderKind,
    pub(super) acp_agent_id: Option<String>,
    pub(super) model: Option<String>,
    pub(super) effort: Option<ReasoningEffort>,
    pub(super) fast_mode: bool,
    pub(super) mode: SessionMode,
}

#[derive(Debug, Clone)]
pub(super) struct PendingAgentReadGuard {
    pub(super) req_id: Uuid,
    pub(super) seen_seq: u64,
    pub(super) set_at: std::time::Instant,
}

#[derive(Debug, Clone)]
pub(super) struct PendingAgentDeleteGuard {
    pub(super) req_id: Uuid,
    pub(super) set_at: std::time::Instant,
}

#[derive(Debug, Clone)]
pub(super) struct PendingAgentArchiveGuard {
    pub(super) req_id: Uuid,
    pub(super) archived_at: chrono::DateTime<chrono::Utc>,
    pub(super) set_at: std::time::Instant,
}

#[derive(Debug, Clone)]
pub(super) struct PendingWorkspaceArchiveGuard {
    pub(super) req_id: Uuid,
    pub(super) archived_at: chrono::DateTime<chrono::Utc>,
    pub(super) set_at: std::time::Instant,
}

#[derive(Debug, Clone)]
pub(super) struct PendingProjectUpsertGuard {
    pub(super) req_id: Uuid,
    pub(super) project: HostProjectEntry,
    pub(super) set_at: std::time::Instant,
}

#[derive(Debug, Clone)]
pub(super) struct PendingProjectDeleteGuard {
    pub(super) req_id: Uuid,
    pub(super) deleted_at_ms: i64,
    pub(super) set_at: std::time::Instant,
}

#[derive(Debug, Clone)]
pub(super) struct PendingProjectOrderGuard {
    pub(super) req_id: Uuid,
    pub(super) project_order: Vec<String>,
    pub(super) set_at: std::time::Instant,
}

impl PendingAgentReadGuard {
    /// Applies optimistic read/attention protection against stale in-flight `AgentUpdated` or
    /// `ListAgentsResult` snapshots. Returns `true` if the guard should be retired.
    pub(super) fn apply_or_should_retire(&self, ag: &mut AgentSummary) -> bool {
        if self.set_at.elapsed() >= PENDING_CONFIG_GUARD_TTL {
            return true;
        }
        // An explicit manual unread or new permission gate always wins.
        if matches!(
            ag.attention,
            AttentionState::ManualUnread | AttentionState::Permission
        ) {
            return true;
        }
        // Server caught up and cleared attention.
        if ag.read_seq >= self.seen_seq && ag.attention == AttentionState::None {
            return true;
        }
        // A genuinely newer turn finished or errored after our read cursor.
        if ag.latest_seq > self.seen_seq
            && matches!(
                ag.attention,
                AttentionState::Finished | AttentionState::Error
            )
        {
            return true;
        }
        if ag.read_seq < self.seen_seq {
            ag.read_seq = self.seen_seq;
        }
        if matches!(
            ag.attention,
            AttentionState::Finished | AttentionState::Error
        ) {
            ag.attention = AttentionState::None;
        }
        false
    }
}

#[derive(Debug, Clone)]
pub(super) struct PendingAgentConfigGuard {
    pub(super) req_id: Uuid,
    pub(super) set_at: std::time::Instant,
    pub(super) prev: AgentConfigFieldsSnapshot,
    pub(super) provider: Option<ProviderKind>,
    pub(super) acp_agent_id: Option<Option<String>>,
    pub(super) model: Option<Option<String>>,
    pub(super) effort: Option<Option<ReasoningEffort>>,
    pub(super) fast_mode: Option<bool>,
    pub(super) mode: Option<SessionMode>,
}

impl PendingAgentConfigGuard {
    pub(super) fn matches_agent(&self, ag: &AgentSummary) -> bool {
        if let Some(p) = self.provider
            && ag.provider != p
        {
            return false;
        }
        if let Some(ref acp) = self.acp_agent_id
            && &ag.acp_agent_id != acp
        {
            return false;
        }
        if let Some(ref m) = self.model
            && &ag.model != m
        {
            return false;
        }
        if let Some(e) = self.effort
            && ag.effort != e
        {
            return false;
        }
        if let Some(fm) = self.fast_mode
            && ag.fast_mode != fm
        {
            return false;
        }
        if let Some(ref md) = self.mode
            && &ag.mode != md
        {
            return false;
        }
        true
    }

    pub(super) fn apply_overlay(&self, ag: &mut AgentSummary) {
        if let Some(p) = self.provider {
            ag.provider = p;
        }
        if let Some(ref acp) = self.acp_agent_id {
            ag.acp_agent_id = acp.clone();
        }
        if let Some(ref m) = self.model {
            ag.model = m.clone();
        }
        if let Some(e) = self.effort {
            ag.effort = e;
        }
        if let Some(fm) = self.fast_mode {
            ag.fast_mode = fm;
        }
        if let Some(ref md) = self.mode {
            ag.mode = md.clone();
        }
    }

    pub(super) fn restore_prev(&self, ag: &mut AgentSummary) {
        ag.provider = self.prev.provider;
        ag.acp_agent_id = self.prev.acp_agent_id.clone();
        ag.model = self.prev.model.clone();
        ag.effort = self.prev.effort;
        ag.fast_mode = self.prev.fast_mode;
        ag.mode = self.prev.mode.clone();
    }

    pub(super) fn merge_with(&mut self, next: PendingAgentConfigGuard) {
        self.req_id = next.req_id;
        self.set_at = next.set_at;
        if let Some(p) = next.provider {
            if self.provider.is_none() {
                self.prev.provider = next.prev.provider;
            }
            self.provider = Some(p);
        }
        if let Some(acp) = next.acp_agent_id {
            if self.acp_agent_id.is_none() {
                self.prev.acp_agent_id = next.prev.acp_agent_id;
            }
            self.acp_agent_id = Some(acp);
        }
        if let Some(m) = next.model {
            if self.model.is_none() {
                self.prev.model = next.prev.model;
            }
            self.model = Some(m);
        }
        if let Some(e) = next.effort {
            if self.effort.is_none() {
                self.prev.effort = next.prev.effort;
            }
            self.effort = Some(e);
        }
        if let Some(fm) = next.fast_mode {
            if self.fast_mode.is_none() {
                self.prev.fast_mode = next.prev.fast_mode;
            }
            self.fast_mode = Some(fm);
        }
        if let Some(md) = next.mode {
            if self.mode.is_none() {
                self.prev.mode = next.prev.mode;
            }
            self.mode = Some(md);
        }
    }
}

pub(super) fn upsert_pending_config_guard(
    guards: &mut HashMap<String, PendingAgentConfigGuard>,
    agent_id: &str,
    next: PendingAgentConfigGuard,
) {
    if let Some(existing) = guards.get_mut(agent_id)
        && existing.set_at.elapsed() < PENDING_CONFIG_GUARD_TTL
    {
        existing.merge_with(next);
    } else {
        guards.insert(agent_id.to_string(), next);
    }
}

pub(super) fn reset_host_composer_draft_session_state(h: &mut HostMemoryState) {
    h.composer_draft_sync_supported = false;
    h.composer_drafts_requested_for_gen = false;
    h.supports_rich_side_sessions = false;
    h.last_sent_composer_draft.clear();
    // Reset cached revision watermarks while keeping scopes in `synced_composer_drafts` so the
    // reconnect `ComposerDraftsSnapshot` still diffs removed scopes AND post-restart daemon
    // revisions starting from 1 are never rejected as stale.
    for draft in h.synced_composer_drafts.values_mut() {
        draft.revision = 0;
    }
}

pub(super) type SideQuestionMarkdownState = (bool, crate::viewmodel::StreamingMarkdownCache);

pub(super) enum DeferredSideQuestionWork {
    ParseBlocks {
        tx: tokio::sync::mpsc::UnboundedSender<SideQuestionStreamEvent>,
        request_id: String,
        accumulated: String,
        md_state: Arc<Mutex<SideQuestionMarkdownState>>,
    },
    Finish {
        tx: tokio::sync::mpsc::UnboundedSender<SideQuestionStreamEvent>,
        request_id: String,
        effective_text: String,
        error: Option<String>,
        cancelled: bool,
        usage: Option<orbit_protocol::SideQuestionUsage>,
        md_state: Arc<Mutex<SideQuestionMarkdownState>>,
    },
}

impl DeferredSideQuestionWork {
    pub(super) fn execute(self) {
        match self {
            Self::ParseBlocks {
                tx,
                request_id,
                accumulated,
                md_state,
            } => {
                // Serialize `Blocks` vs `Done` under the per-request mutex so concurrent cancel,
                // watchdog timeout, or disconnect can never deliver stale `Blocks` after `Done`.
                if let Ok(mut guard) = md_state.lock() {
                    if guard.0 {
                        return;
                    }
                    let blocks = guard
                        .1
                        .parse_or_update(("_btw".into(), request_id.clone()), &accumulated);
                    if !blocks.is_empty() {
                        let _ = tx.send(SideQuestionStreamEvent::Blocks { request_id, blocks });
                    }
                }
            }
            Self::Finish {
                tx,
                request_id,
                effective_text,
                error,
                cancelled,
                usage,
                md_state,
            } => {
                let blocks = if effective_text.trim().is_empty() {
                    Vec::new()
                } else {
                    parse_markdown_blocks(&effective_text, false)
                };
                if let Ok(mut guard) = md_state.lock() {
                    if guard.0 {
                        return;
                    }
                    guard.0 = true;
                    let _ = tx.send(SideQuestionStreamEvent::Done {
                        request_id,
                        full_text: effective_text,
                        error,
                        cancelled,
                        usage,
                        blocks,
                    });
                } else {
                    let _ = tx.send(SideQuestionStreamEvent::Done {
                        request_id,
                        full_text: effective_text,
                        error,
                        cancelled,
                        usage,
                        blocks,
                    });
                }
            }
        }
    }
}

pub(super) struct PendingSideQuestionStream {
    pub(super) tx: tokio::sync::mpsc::UnboundedSender<SideQuestionStreamEvent>,
    pub(super) accumulated: String,
    pub(super) last_blocks_at: Option<Instant>,
    pub(super) started_at: Instant,
    pub(super) last_activity_at: Instant,
    pub(super) md_state: Arc<Mutex<SideQuestionMarkdownState>>,
}

impl PendingSideQuestionStream {
    pub(super) fn new(tx: tokio::sync::mpsc::UnboundedSender<SideQuestionStreamEvent>) -> Self {
        let now = Instant::now();
        Self {
            tx,
            accumulated: String::new(),
            last_blocks_at: None,
            started_at: now,
            last_activity_at: now,
            md_state: Arc::new(Mutex::new((
                false,
                crate::viewmodel::StreamingMarkdownCache::new(),
            ))),
        }
    }

    pub(super) fn touch(&mut self) {
        self.last_activity_at = Instant::now();
    }

    pub(super) fn next_timeout_deadline(&self, idle: Duration, max: Duration) -> (Instant, bool) {
        let idle_dl = self.last_activity_at + idle;
        let hard_dl = self.started_at + max;
        if hard_dl <= idle_dl {
            (hard_dl, true)
        } else {
            (idle_dl, false)
        }
    }

    /// Appends `text_delta` and emits the lightweight raw `Delta` event immediately, returning
    /// optional deferred Markdown block parsing work to execute outside `self.hosts.write()`.
    pub(super) fn stage_text_delta(
        &mut self,
        request_id: &str,
        text_delta: String,
    ) -> Option<DeferredSideQuestionWork> {
        self.touch();
        self.accumulated.push_str(&text_delta);
        let _ = self.tx.send(SideQuestionStreamEvent::Delta {
            request_id: request_id.to_string(),
            text_delta,
        });
        let should_parse = self
            .last_blocks_at
            .is_none_or(|t| t.elapsed() >= Duration::from_millis(85));
        if should_parse && !self.accumulated.trim().is_empty() {
            self.last_blocks_at = Some(Instant::now());
            Some(DeferredSideQuestionWork::ParseBlocks {
                tx: self.tx.clone(),
                request_id: request_id.to_string(),
                accumulated: self.accumulated.clone(),
                md_state: Arc::clone(&self.md_state),
            })
        } else {
            None
        }
    }

    pub(super) fn prepare_finish(
        self,
        request_id: &str,
        full_text: String,
        error: Option<String>,
        cancelled: bool,
        usage: Option<orbit_protocol::SideQuestionUsage>,
    ) -> DeferredSideQuestionWork {
        let effective_text = if full_text.is_empty() {
            self.accumulated
        } else {
            full_text
        };
        DeferredSideQuestionWork::Finish {
            tx: self.tx,
            request_id: request_id.to_string(),
            effective_text,
            error,
            cancelled,
            usage,
            md_state: self.md_state,
        }
    }

    pub(super) fn finish(
        self,
        request_id: &str,
        full_text: String,
        error: Option<String>,
        cancelled: bool,
        usage: Option<orbit_protocol::SideQuestionUsage>,
    ) {
        self.prepare_finish(request_id, full_text, error, cancelled, usage)
            .execute();
    }
}

#[derive(Debug, Clone)]
pub(super) struct RawFileReadResponse {
    pub(super) resolved_path: String,
    pub(super) content_kind: String,
    pub(super) mime_type: Option<String>,
    pub(super) content: String,
    pub(super) size_bytes: u64,
    pub(super) truncated: bool,
    pub(super) etag: Option<String>,
    pub(super) mtime_unix_ms: Option<i64>,
    pub(super) writable: bool,
    pub(super) line_ending: Option<String>,
    pub(super) offset_bytes: u64,
    pub(super) next_offset_bytes: u64,
    pub(super) etag_mismatch: bool,
}

#[derive(Debug, Clone)]
pub(super) struct AttachmentStageAck {
    pub(super) completed: bool,
    pub(super) path: Option<String>,
    pub(super) filename: Option<String>,
    pub(super) size_bytes: Option<u64>,
}

#[derive(Debug, Clone, Default)]
pub(super) struct StageDirtyState {
    pub(super) dirty_from_event_idx: Option<usize>,
    pub(super) force_full: bool,
    pub(super) meta_dirty: bool,
    pub(super) aux_dirty: bool,
}

#[derive(Debug, Clone)]
pub(super) struct TailSegmentDeltaRecord {
    pub(super) revision: u64,
    pub(super) turn_key: String,
    pub(super) prev_live_count: usize,
    pub(super) prev_display_count: Option<usize>,
    pub(super) keep_live_prefix: usize,
    pub(super) keep_display_prefix: Option<usize>,
    pub(super) opening_items_unchanged: bool,
}

#[derive(Clone)]
pub(super) struct CachedAgentStage {
    pub(super) rendered_by_event: Vec<Option<Arc<TimelineItemView>>>,
    /// Immutable reuse fingerprints `(seq, payload_kind_tag, payload_len)` parallel to `rendered_by_event`.
    /// Entries with `seq == 0` are never reused across full rebuilds.
    pub(super) event_reuse_keys: Vec<(u64, u8, usize)>,
    pub(super) items: Vec<Arc<TimelineItemView>>,
    pub(super) event_to_item_idx: Vec<usize>,
    pub(super) turns: Vec<Arc<StageTurnView>>,
    pub(super) turn_item_starts: Vec<usize>,
    /// Distinct `turn_id`s present in each cached turn (parallel to `turns`) for O(1) truncation.
    /// Wrapped in `Arc` so 33ms tail-turn streaming deltas skip deep-cloning 200-turn ID vectors.
    pub(super) turn_ids_by_turn: Arc<Vec<Vec<String>>>,
    /// Reverse index mapping `turn_id -> sorted cached turn indices` for O(1) fixpoint widening.
    /// Wrapped in `Arc` so 33ms tail-turn streaming deltas skip deep-cloning the reverse map.
    pub(super) turn_id_to_indices: Arc<HashMap<String, Vec<usize>>>,
    pub(super) pending_permissions: Arc<Vec<TimelineItemView>>,
    pub(super) pending_questions: Arc<Vec<TimelineItemView>>,
    pub(super) pending_plan_approval: Arc<Option<crate::stage::PendingPlanApprovalView>>,
    pub(super) session_turn_diffs: Arc<Vec<DiffFileView>>,
    pub(super) insights: Arc<SessionInsightsView>,
    pub(super) stage_revision: u64,
    pub(super) aux_revision: u64,
    pub(super) last_reset_revision: u64,
    pub(super) history_floor_revision: u64,
    pub(super) tail_content_revision: u64,
    pub(super) delta_history: VecDeque<(u64, usize)>,
    pub(super) tail_segment_history: VecDeque<TailSegmentDeltaRecord>,
    pub(super) latest_seq: u64,
    /// Snapshot `stage_input_epoch` from which this stage was projected.
    /// Used to guarantee monotonic forward progress under concurrent streaming deltas.
    pub(super) built_epoch: u64,
    /// Session visibility context used to classify incoming `AgentMessage` items.
    /// Forces a full rebuild if session tier or router metadata changes (e.g. cold hydration or detach).
    pub(super) agent_message_context: crate::stage::AgentMessageRenderContext,
}

#[cfg(any(target_os = "ios", target_os = "android", target_env = "ohos"))]
pub(super) const MAX_CACHED_STAGES_PER_HOST: usize = 8;
#[cfg(not(any(target_os = "ios", target_os = "android", target_env = "ohos")))]
pub(super) const MAX_CACHED_STAGES_PER_HOST: usize = 12;
#[cfg(any(target_os = "ios", target_os = "android", target_env = "ohos"))]
pub(super) const MAX_CACHED_TIMELINES_PER_HOST: usize = 10;
#[cfg(not(any(target_os = "ios", target_os = "android", target_env = "ohos")))]
pub(super) const MAX_CACHED_TIMELINES_PER_HOST: usize = 16;

/// Global cross-host ceilings so pairing multiple daemons never multiplies cached stage or
/// timeline RAM linearly by host count while keeping desktop switching warm.
#[cfg(any(target_os = "ios", target_os = "android", target_env = "ohos"))]
pub(super) const MAX_GLOBAL_CACHED_STAGES: usize = 10;
#[cfg(not(any(target_os = "ios", target_os = "android", target_env = "ohos")))]
pub(super) const MAX_GLOBAL_CACHED_STAGES: usize = 16;
#[cfg(any(target_os = "ios", target_os = "android", target_env = "ohos"))]
pub(super) const MAX_GLOBAL_CACHED_TIMELINES: usize = 16;
#[cfg(not(any(target_os = "ios", target_os = "android", target_env = "ohos")))]
pub(super) const MAX_GLOBAL_CACHED_TIMELINES: usize = 24;

pub(crate) use crate::viewmodel::StageMarkdownCaches;

pub(super) type PendingArtifactListEntry = (
    bool,
    tokio::sync::oneshot::Sender<Result<Vec<ArtifactSummary>, String>>,
);

pub(super) type PendingManagedSkillsListEntry = (
    Option<String>,
    tokio::sync::oneshot::Sender<Result<Vec<ManagedSkillRecord>, String>>,
);

pub(super) const MAX_PREVIEW_TUNNEL_QUEUED_FRAMES: usize = 64;
pub(super) const MAX_PREVIEW_TUNNEL_QUEUED_BYTES: usize = 4 * 1024 * 1024;
pub(super) const MAX_PREVIEW_TUNNEL_INBOUND_FRAME_BYTES: usize = 512 * 1024;
pub(super) const PREVIEW_TUNNEL_OPEN_TIMEOUT: Duration = Duration::from_secs(10);

pub(super) struct AbortPreviewTaskOnDrop(pub(super) tokio::task::AbortHandle);

impl Drop for AbortPreviewTaskOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

pub(super) struct ClientQueuedPreviewBytes {
    pub(super) data: Vec<u8>,
    pub(super) len: usize,
    pub(super) queued_bytes: Arc<std::sync::atomic::AtomicUsize>,
}

impl Drop for ClientQueuedPreviewBytes {
    fn drop(&mut self) {
        let mut cur = self.queued_bytes.load(std::sync::atomic::Ordering::Acquire);
        loop {
            let next = cur.saturating_sub(self.len);
            match self.queued_bytes.compare_exchange_weak(
                cur,
                next,
                std::sync::atomic::Ordering::AcqRel,
                std::sync::atomic::Ordering::Acquire,
            ) {
                Ok(_) => break,
                Err(actual) => cur = actual,
            }
        }
    }
}

pub(super) struct PreviewTunnelSink {
    pub(super) tx: tokio::sync::mpsc::Sender<ClientQueuedPreviewBytes>,
    pub(super) queued_bytes: Arc<std::sync::atomic::AtomicUsize>,
    pub(super) cancel_tx: tokio::sync::watch::Sender<bool>,
}

pub(super) struct TrackedPreviewConnection {
    pub(super) request_id: Uuid,
    pub(super) abort_handle: tokio::task::AbortHandle,
}

#[derive(Default)]
pub(super) struct PreviewListenerConnections {
    pub(super) closed: bool,
    pub(super) conns: HashMap<Uuid, TrackedPreviewConnection>,
}

pub(super) struct ActivePreviewListener {
    pub(super) session_gen: u64,
    pub(super) target_port: u16,
    pub(super) proxy_host: Option<String>,
    pub(super) local_port: u16,
    pub(super) local_url: String,
    pub(super) session: HostSessionHandle,
    pub(super) runtime: tokio::runtime::Handle,
    pub(super) connections: Arc<std::sync::Mutex<PreviewListenerConnections>>,
    pub(super) task: tokio::task::AbortHandle,
}

impl ActivePreviewListener {
    pub(super) fn shutdown_connections(&self) -> Vec<(Uuid, Uuid)> {
        self.task.abort();
        let mut closed = Vec::new();
        if let Ok(mut guard) = self.connections.lock() {
            guard.closed = true;
            for (tunnel_id, entry) in guard.conns.drain() {
                entry.abort_handle.abort();
                closed.push((entry.request_id, tunnel_id));
            }
        }
        closed
    }

    pub(super) fn notify_remote_close(&self, tunnel_ids: Vec<Uuid>, reason: &'static str) {
        if tunnel_ids.is_empty() {
            return;
        }
        let session = self.session.clone();
        self.runtime.spawn(async move {
            for tunnel_id in tunnel_ids {
                let _ = session
                    .send_wire(WireMessage::PreviewTunnelClose {
                        tunnel_id,
                        reason: Some(reason.to_string()),
                    })
                    .await;
            }
        });
    }
}

impl Drop for ActivePreviewListener {
    fn drop(&mut self) {
        let closed = self.shutdown_connections();
        let tunnel_ids: Vec<Uuid> = closed.into_iter().map(|(_, tid)| tid).collect();
        self.notify_remote_close(tunnel_ids, "listener_closed");
    }
}

pub(super) struct GitMutationAck {
    pub(super) outcome: GitMutationOutcome,
    pub(super) status_refreshed: bool,
    pub(super) origin_cwd_rebound: bool,
    pub(super) reverify_pending: bool,
}

pub(super) struct PendingGitMutation {
    pub(super) tx: tokio::sync::oneshot::Sender<Result<GitMutationAck, String>>,
    pub(super) origin_norm_cwd: String,
    pub(super) origin_repo_root: Option<String>,
    pub(super) origin_identity_epoch: u64,
    pub(super) dispatch_seq: u64,
    pub(super) accepted_overlapping_status_cwds: HashMap<String, String>,
}

pub(super) type PendingQueueRemovalEntry = (Uuid, String, Option<(usize, QueuedPromptView)>);

#[derive(Default)]
pub(super) struct CachedTimeline {
    events: Vec<Arc<TimelineEvent>>,
    // In-place coalescing can move the largest sequence ahead of smaller ones. Track both
    // exact maximum and exact minimum positive sequence (`seq > 0`, or `0` when none) so
    // `stage_history()` stays O(1) on every 32ms streaming delta pull.
    pub(super) max_seq: u64,
    pub(super) min_seq: u64,
    // Exact O(1) coalescing indices kept strictly encapsulated under `CachedTimeline` mutators:
    pending_optimistic_count: usize,
    zero_seq_count: usize,
    last_pos_turn_boundary_idx: Option<usize>,
    last_pos_seg_boundary_idx: Option<usize>,
    /// Maps `(kind_tag, normalized_raw_item_id)` -> last slot index (`1` = AssistantMessage,
    /// `2` = AssistantThinking) strictly for non-empty, non-legacy item IDs.
    non_legacy_item_last_idx: HashMap<(u8, String), usize>,
    /// Maps non-empty `UserPrompt.message_id` -> first slot index (matching `.find(...)`).
    user_prompt_msg_id_idx: HashMap<String, usize>,
}

impl From<Vec<TimelineEvent>> for CachedTimeline {
    fn from(events: Vec<TimelineEvent>) -> Self {
        let wrapped: Vec<Arc<TimelineEvent>> = events.into_iter().map(Arc::new).collect();
        Self::from(wrapped)
    }
}

impl From<Vec<Arc<TimelineEvent>>> for CachedTimeline {
    fn from(events: Vec<Arc<TimelineEvent>>) -> Self {
        let mut out = Self {
            events,
            ..Self::default()
        };
        out.rebuild_indices();
        out
    }
}

impl std::ops::Deref for CachedTimeline {
    type Target = [Arc<TimelineEvent>];

    fn deref(&self) -> &Self::Target {
        &self.events
    }
}

impl CachedTimeline {
    pub(super) fn events(&self) -> &[Arc<TimelineEvent>] {
        &self.events
    }

    pub(super) fn events_vec_clone(&self) -> Vec<Arc<TimelineEvent>> {
        self.events.clone()
    }

    pub(super) fn into_owned_events(self) -> Vec<TimelineEvent> {
        self.events.into_iter().map(Arc::unwrap_or_clone).collect()
    }

    fn recompute_min_seq(&self) -> u64 {
        self.events
            .iter()
            .filter(|event| event.seq > 0)
            .map(|event| event.seq)
            .min()
            .unwrap_or(0)
    }

    fn rebuild_indices(&mut self) {
        self.max_seq = 0;
        self.min_seq = 0;
        self.pending_optimistic_count = 0;
        self.zero_seq_count = 0;
        self.last_pos_turn_boundary_idx = None;
        self.last_pos_seg_boundary_idx = None;
        self.non_legacy_item_last_idx.clear();
        self.user_prompt_msg_id_idx.clear();

        for idx in 0..self.events.len() {
            self.index_slot(idx);
        }
    }

    fn index_slot(&mut self, idx: usize) {
        let ev = &self.events[idx];
        if ev.seq > 0 {
            self.max_seq = self.max_seq.max(ev.seq);
            if self.min_seq == 0 || ev.seq < self.min_seq {
                self.min_seq = ev.seq;
            }
            match &ev.payload {
                TimelinePayload::UserPrompt { .. } | TimelinePayload::AgentMessage { .. } => {
                    self.last_pos_turn_boundary_idx = Some(
                        self.last_pos_turn_boundary_idx
                            .map_or(idx, |prev| prev.max(idx)),
                    );
                    self.last_pos_seg_boundary_idx = Some(
                        self.last_pos_seg_boundary_idx
                            .map_or(idx, |prev| prev.max(idx)),
                    );
                }
                TimelinePayload::ToolCall { .. } => {
                    self.last_pos_seg_boundary_idx = Some(
                        self.last_pos_seg_boundary_idx
                            .map_or(idx, |prev| prev.max(idx)),
                    );
                }
                _ => {}
            }
        } else {
            self.zero_seq_count += 1;
            if crate::viewmodel::is_pending_optimistic_prompt(ev) {
                self.pending_optimistic_count += 1;
            }
        }

        match &ev.payload {
            TimelinePayload::UserPrompt { message_id, .. } if !message_id.is_empty() => {
                self.user_prompt_msg_id_idx
                    .entry(message_id.clone())
                    .or_insert(idx);
            }
            TimelinePayload::AssistantMessage { item_id, .. } if !item_id.is_empty() => {
                let raw_id = crate::viewmodel::strip_segment_scope(item_id);
                if !crate::viewmodel::is_legacy_shared_item_id(raw_id) {
                    let key = (1u8, raw_id.to_string());
                    self.non_legacy_item_last_idx
                        .entry(key)
                        .and_modify(|prev| *prev = (*prev).max(idx))
                        .or_insert(idx);
                }
            }
            TimelinePayload::AssistantThinking { item_id, .. } if !item_id.is_empty() => {
                let raw_id = crate::viewmodel::strip_segment_scope(item_id);
                if !crate::viewmodel::is_legacy_shared_item_id(raw_id) {
                    let key = (2u8, raw_id.to_string());
                    self.non_legacy_item_last_idx
                        .entry(key)
                        .and_modify(|prev| *prev = (*prev).max(idx))
                        .or_insert(idx);
                }
            }
            _ => {}
        }
    }

    fn update_min_max_after_monotonic_replace(&mut self, idx: usize, old_seq: u64, new_seq: u64) {
        if old_seq == 0 && new_seq > 0 {
            self.zero_seq_count = self.zero_seq_count.saturating_sub(1);
        }
        self.max_seq = self.max_seq.max(new_seq);
        if new_seq > 0 && (self.min_seq == 0 || new_seq < self.min_seq) {
            self.min_seq = new_seq;
        } else if old_seq > 0 && old_seq == self.min_seq && new_seq != old_seq {
            let min_still_at_front = idx > 0
                && self
                    .events
                    .first()
                    .is_some_and(|first| first.seq == self.min_seq);
            if !min_still_at_front
                && (idx == 0 || !self.events.iter().any(|e| e.seq == self.min_seq))
            {
                self.min_seq = self.recompute_min_seq();
            }
        }
    }

    /// O(1) amortized coalescing fast path for strictly monotonic positive events when no
    /// pending optimistic prompt is present (covers 99.9%+ of 30Hz live streaming chunks).
    /// Mathematically equivalent to `coalesce_or_push_timeline_arc`.
    fn coalesce_fast_monotonic(&mut self, mut incoming: TimelineEvent) -> usize {
        debug_assert!(self.pending_optimistic_count == 0);
        debug_assert!(incoming.seq > 0 && incoming.seq > self.max_seq);

        let turn_start_idx = self.last_pos_turn_boundary_idx.map_or(0, |i| i + 1);
        let seg_start_idx = self.last_pos_seg_boundary_idx.map_or(0, |i| i + 1);
        let seg_boundary_seq = if seg_start_idx > 0 {
            self.events[seg_start_idx - 1].seq
        } else {
            0
        };

        match &mut incoming.payload {
            TimelinePayload::UserPrompt { message_id, .. } => {
                if self.zero_seq_count > 0 {
                    let index = coalesce_or_push_timeline_arc(&mut self.events, incoming);
                    self.rebuild_indices();
                    return index;
                }
                if !message_id.is_empty()
                    && let Some(&idx) = self.user_prompt_msg_id_idx.get(message_id)
                {
                    self.events[idx] = Arc::new(incoming);
                    self.rebuild_indices();
                    return idx;
                }
            }
            TimelinePayload::AssistantMessage {
                item_id,
                text,
                streaming,
            } if !item_id.is_empty() => {
                let raw_id = crate::viewmodel::strip_segment_scope(item_id).to_string();
                if crate::viewmodel::is_legacy_shared_item_id(&raw_id) {
                    let effective_id = format!("{raw_id}@s{seg_boundary_seq}");
                    *item_id = effective_id.clone();
                    if let Some(rel_idx) =
                        self.events[seg_start_idx..].iter().rposition(|prev_ev| {
                            matches!(
                                &prev_ev.payload,
                                TimelinePayload::AssistantMessage { item_id: existing_id, .. }
                                    if existing_id == &effective_id
                            )
                        })
                    {
                        let idx = seg_start_idx + rel_idx;
                        let old_seq = self.events[idx].seq;
                        let new_seq = incoming.seq;
                        self.events[idx] = Arc::new(incoming);
                        self.update_min_max_after_monotonic_replace(idx, old_seq, new_seq);
                        return idx;
                    }
                } else {
                    *item_id = raw_id.clone();
                    if let Some(&idx) = self.non_legacy_item_last_idx.get(&(1u8, raw_id)) {
                        if idx >= seg_start_idx {
                            let old_seq = self.events[idx].seq;
                            let new_seq = incoming.seq;
                            self.events[idx] = Arc::new(incoming);
                            self.update_min_max_after_monotonic_replace(idx, old_seq, new_seq);
                        } else {
                            let prev_ev = Arc::make_mut(&mut self.events[idx]);
                            if let TimelinePayload::AssistantMessage {
                                text: prev_text,
                                streaming: prev_streaming,
                                ..
                            } = &mut prev_ev.payload
                            {
                                if !text.is_empty() || prev_text.is_empty() {
                                    *prev_text = std::mem::take(text);
                                }
                                *prev_streaming = if idx < turn_start_idx {
                                    false
                                } else {
                                    *streaming
                                };
                            }
                        }
                        return idx;
                    }
                }
            }
            TimelinePayload::AssistantThinking { item_id, text } if !item_id.is_empty() => {
                let raw_id = crate::viewmodel::strip_segment_scope(item_id).to_string();
                if crate::viewmodel::is_legacy_shared_item_id(&raw_id) {
                    let effective_id = format!("{raw_id}@s{seg_boundary_seq}");
                    *item_id = effective_id.clone();
                    if let Some(rel_idx) =
                        self.events[seg_start_idx..].iter().rposition(|prev_ev| {
                            matches!(
                                &prev_ev.payload,
                                TimelinePayload::AssistantThinking { item_id: existing_id, .. }
                                    if existing_id == &effective_id
                            )
                        })
                    {
                        let idx = seg_start_idx + rel_idx;
                        let old_seq = self.events[idx].seq;
                        let new_seq = incoming.seq;
                        self.events[idx] = Arc::new(incoming);
                        self.update_min_max_after_monotonic_replace(idx, old_seq, new_seq);
                        return idx;
                    }
                } else {
                    *item_id = raw_id.clone();
                    if let Some(&idx) = self.non_legacy_item_last_idx.get(&(2u8, raw_id)) {
                        if idx >= seg_start_idx {
                            let old_seq = self.events[idx].seq;
                            let new_seq = incoming.seq;
                            self.events[idx] = Arc::new(incoming);
                            self.update_min_max_after_monotonic_replace(idx, old_seq, new_seq);
                        } else {
                            let prev_ev = Arc::make_mut(&mut self.events[idx]);
                            if let TimelinePayload::AssistantThinking {
                                text: prev_text, ..
                            } = &mut prev_ev.payload
                                && (!text.is_empty() || prev_text.is_empty())
                            {
                                *prev_text = std::mem::take(text);
                            }
                        }
                        return idx;
                    }
                }
            }
            TimelinePayload::ToolCall { call_id, .. } if !call_id.is_empty() => {
                let target_call_id = call_id.clone();
                if let Some(rel_idx) = self.events[turn_start_idx..].iter().rposition(|prev_ev| {
                    matches!(
                        &prev_ev.payload,
                        TimelinePayload::ToolCall { call_id: existing_id, .. }
                            if existing_id == &target_call_id
                    )
                }) {
                    let idx = turn_start_idx + rel_idx;
                    let old_seq = self.events[idx].seq;
                    let preserved_ts = if self.events[idx].timestamp <= incoming.timestamp {
                        self.events[idx].timestamp
                    } else {
                        incoming.timestamp
                    };
                    incoming.payload = orbit_protocol::merge_tool_call_payload(
                        self.events[idx].payload.clone(),
                        incoming.payload,
                    );
                    incoming.timestamp = preserved_ts;
                    let new_seq = incoming.seq;
                    self.events[idx] = Arc::new(incoming);
                    self.update_min_max_after_monotonic_replace(idx, old_seq, new_seq);
                    self.last_pos_seg_boundary_idx = Some(
                        self.last_pos_seg_boundary_idx
                            .map_or(idx, |prev| prev.max(idx)),
                    );
                    return idx;
                }
            }
            _ => {}
        }

        // Since `incoming.seq > self.max_seq`, exact-seq deduplication cannot match.
        if self.zero_seq_count > 0
            && let Some(insert_idx) = self.events.iter().position(|ev| ev.seq == 0)
        {
            self.events.insert(insert_idx, Arc::new(incoming));
            self.rebuild_indices();
            return insert_idx;
        }
        let idx = self.events.len();
        self.events.push(Arc::new(incoming));
        self.index_slot(idx);
        idx
    }

    pub(super) fn coalesce(&mut self, event: TimelineEvent) -> usize {
        if self.pending_optimistic_count == 0 && event.seq > 0 && event.seq > self.max_seq {
            return self.coalesce_fast_monotonic(event);
        }
        let index = coalesce_or_push_timeline_arc(&mut self.events, event);
        self.rebuild_indices();
        index
    }

    pub(super) fn push(&mut self, event: TimelineEvent) {
        let idx = self.events.len();
        self.events.push(Arc::new(event));
        self.index_slot(idx);
    }

    pub(super) fn remove(&mut self, index: usize) {
        let _removed = self.events.remove(index);
        self.rebuild_indices();
    }

    pub(super) fn retain_local(&mut self, mut keep: impl FnMut(&TimelineEvent) -> bool) {
        let before = self.events.len();
        self.events.retain(|event| event.seq > 0 || keep(event));
        if self.events.len() != before {
            self.rebuild_indices();
        }
    }

    /// Prepends an older page of history events (`FetchTimelineBefore` / local SQLite replica).
    ///
    /// Fast path (O(K) coalesce + O(N) `Arc` pointer copy, zero deep-cloning or sorting of the
    /// existing suffix): used whenever all incoming events have `seq > 0`, strictly precede the
    /// earliest existing positive `seq`, and have no boundary logical-key collision with the
    /// existing leading turn. Falls back to full sort + coalesce when sequence ranges overlap.
    pub(super) fn prepend_older(&mut self, mut older: Vec<TimelineEvent>) -> u64 {
        if older.is_empty() {
            return self.min_seq;
        }

        older.sort_by_key(|e| (e.seq == 0, e.seq));
        let mut older_coalesced = Vec::with_capacity(older.len());
        for ev in older {
            coalesce_or_push_timeline(&mut older_coalesced, ev);
        }

        let older_max_seq = older_coalesced.iter().map(|e| e.seq).max().unwrap_or(0);
        let older_all_positive = older_coalesced.iter().all(|e| e.seq > 0);
        let existing_min_positive = (self.min_seq > 0).then_some(self.min_seq);

        let can_fast_prepend = older_all_positive
            && !self.events.is_empty()
            && existing_min_positive.is_some_and(|min_seq| older_max_seq < min_seq)
            && !has_boundary_coalesce_collision(&older_coalesced, &self.events);

        if can_fast_prepend {
            let mut next = Vec::with_capacity(older_coalesced.len() + self.events.len());
            for ev in older_coalesced {
                next.push(Arc::new(ev));
            }
            next.append(&mut self.events);
            self.events = next;
            self.rebuild_indices();
        } else {
            let existing = std::mem::take(&mut self.events);
            let mut combined: Vec<TimelineEvent> =
                Vec::with_capacity(older_coalesced.len() + existing.len());
            combined.extend(older_coalesced);
            combined.extend(existing.into_iter().map(Arc::unwrap_or_clone));
            combined.sort_by_key(|e| (e.seq == 0, e.seq));
            let mut rebuilt = Vec::with_capacity(combined.len());
            for ev in combined {
                coalesce_or_push_timeline(&mut rebuilt, ev);
            }
            *self = rebuilt.into();
        }

        self.min_seq
    }
}

fn timeline_event_logical_key(ev: &TimelineEvent) -> Option<(&'static str, &str)> {
    match &ev.payload {
        TimelinePayload::AssistantThinking { item_id, .. } if !item_id.is_empty() => {
            Some(("thinking", item_id.as_str()))
        }
        TimelinePayload::AssistantMessage { item_id, .. } if !item_id.is_empty() => {
            Some(("msg", item_id.as_str()))
        }
        TimelinePayload::ToolCall { call_id, .. } if !call_id.is_empty() => {
            Some(("tool", call_id.as_str()))
        }
        TimelinePayload::PermissionRequest { request_id, .. } if !request_id.is_empty() => {
            Some(("perm", request_id.as_str()))
        }
        TimelinePayload::QuestionRequest { request_id, .. } if !request_id.is_empty() => {
            Some(("question", request_id.as_str()))
        }
        TimelinePayload::UserPrompt { message_id, .. } if !message_id.is_empty() => {
            Some(("user", message_id.as_str()))
        }
        TimelinePayload::AgentMessage { message_id, .. } if !message_id.is_empty() => {
            Some(("agent_msg", message_id.as_str()))
        }
        TimelinePayload::AgentMessageDeliveryUpdated { message_id, .. }
            if !message_id.is_empty() =>
        {
            Some(("agent_msg", message_id.as_str()))
        }
        _ => None,
    }
}

fn has_boundary_coalesce_collision(
    older: &[TimelineEvent],
    existing: &[Arc<TimelineEvent>],
) -> bool {
    let mut existing_keys: HashSet<(&'static str, &str)> = HashSet::new();
    for ev in existing {
        if ev.seq == 0 {
            // Pending optimistic local events may need seq-0 reconciliation against older history.
            return true;
        }
        if let Some(key) = timeline_event_logical_key(ev) {
            existing_keys.insert(key);
        }
    }
    if existing_keys.is_empty() {
        return false;
    }
    older.iter().any(|ev| {
        timeline_event_logical_key(ev).is_some_and(|key| existing_keys.contains(&key))
            || matches!(
                ev.payload,
                TimelinePayload::PermissionResolved { .. }
                    | TimelinePayload::QuestionResolved { .. }
            )
    })
}

pub(super) struct HostMemoryState {
    pub(super) profile: SavedHostProfile,
    pub(super) is_local: bool,
    pub(super) bridge_host_ids: Vec<String>,
    pub(super) last_error: Option<String>,
    pub(super) via_ssh_tunnel: bool,
    pub(super) last_ping_ms: Option<u32>,
    pub(super) daemon_version: Option<String>,
    pub(super) daemon_protocol_version: Option<u32>,
    pub(super) supports_safe_queue_flush: bool,
    pub(super) composer_draft_sync_supported: bool,
    pub(super) composer_drafts_requested_for_gen: bool,
    pub(super) supports_rich_side_sessions: bool,
    pub(super) supports_media_preview: bool,
    pub(super) supports_cli_install: bool,
    pub(super) supports_command_kernel_v2: bool,
    pub(super) synced_composer_drafts: HashMap<String, orbit_protocol::ComposerDraftState>,
    pub(super) composer_draft_client_seq: HashMap<String, u64>,
    pub(super) last_sent_composer_draft:
        HashMap<String, (String, Option<orbit_protocol::ComposerDraftConfig>)>,
    pub(super) pending_config_guards: HashMap<String, PendingAgentConfigGuard>,
    pub(super) pending_read_guards: HashMap<String, PendingAgentReadGuard>,
    pub(super) pending_delete_guards: HashMap<String, PendingAgentDeleteGuard>,
    pub(super) pending_archive_guards: HashMap<String, PendingAgentArchiveGuard>,
    pub(super) pending_workspace_archive_guards: HashMap<String, PendingWorkspaceArchiveGuard>,
    /// Count of mutations that inserted a `pending_*_guard` under `hosts.write()` and are currently
    /// persisting their matching `WireMessage` into SQLite `outbox` via `dispatch_wire_queued`,
    /// preventing concurrent reconnect/disconnect teardown from observing `has_outbox == false` in
    /// the intervening window and prematurely wiping active guards.
    pub(super) in_flight_outbox_enqueues: usize,
    pub(super) pending_project_upserts: HashMap<String, PendingProjectUpsertGuard>,
    pub(super) pending_project_deletes: HashMap<String, PendingProjectDeleteGuard>,
    pub(super) pending_project_order: Option<PendingProjectOrderGuard>,
    pub(super) os_arch: Option<String>,
    pub(super) reconnect_attempt: u32,
    pub(super) ssh_heal_attempted: bool,
    pub(super) local_heal_last_attempt: Option<std::time::Instant>,
    pub(super) pending_relay_override: bool,
    pub(super) connecting_in_flight: bool,
    pub(super) connect_attempt_gen: u64,
    pub(super) connect_started_at: Option<std::time::Instant>,
    pub(super) connect_abort: Option<tokio::task::AbortHandle>,
    pub(super) reconnect_scheduled: bool,
    pub(super) session_gen: u64,
    /// Watch channel broadcasting every `session_gen` / transport replacement so in-flight
    /// capacity waits (e.g. protective flush awaiting `reserve_wire_permit`) cancel immediately (R5-02).
    pub(super) session_gen_tx: tokio::sync::watch::Sender<u64>,
    pub(super) available_providers: Vec<ProviderKind>,
    pub(super) provider_readiness: Vec<ProviderReadinessInfo>,
    pub(super) cli_install_jobs: Vec<CliHarnessInstallJob>,
    pub(super) session: Option<HostSessionHandle>,
    pub(super) transient_requests: Vec<WireMessage>,
    pub(super) outbox_writer: Arc<tokio::sync::Mutex<()>>,
    pub(super) pending_queue_adds: HashMap<String, Vec<(Uuid, QueuedPromptView)>>,
    /// Queue IDs added optimistically on this client that have NEVER been confirmed by daemon
    /// `Ack` or an authoritative `HostStateSnapshot`/`AgentUpdated`. Survives disconnect so a
    /// retained unconfirmed row is NEVER misrepresented as `is_optimistic: false` (R6-03).
    pub(super) optimistic_queue_add_ids: HashMap<String, HashSet<String>>,
    /// Queue IDs whose optimistic `EnqueuePrompt` was explicitly rejected by daemon `RpcError`
    /// (or lost across disconnect and absent from the next authoritative snapshot) so UI clients
    /// transition them to `failed_retryable` instead of assuming consumption (R5-05 / R6-03).
    pub(super) rejected_queue_add_ids: HashMap<String, Vec<String>>,
    /// Optimistic server-side queue removals awaiting `Ack` or `AgentUpdated` confirmation.
    /// Stores `(request_id, queue_id, Option<(original_index, removed_item)>)` so async callers
    /// can restore the removed entry if the daemon rejects or disconnects.
    pub(super) pending_queue_removals: HashMap<String, Vec<PendingQueueRemovalEntry>>,
    pub(super) pending_queue_reorders: HashMap<String, (Uuid, Vec<String>, Vec<QueuedPromptView>)>,
    pub(super) pending_rpcs: PendingRpcTable,
    pub(super) pending_side_questions: HashMap<Uuid, PendingSideQuestionStream>,
    pub(super) pending_git_mutations: HashMap<Uuid, PendingGitMutation>,
    pub(super) pending_artifact_lists: HashMap<Uuid, PendingArtifactListEntry>,
    pub(super) unsolicited_unfiltered_artifact_reqs: HashSet<Uuid>,
    pub(super) pending_managed_skills_lists: HashMap<Uuid, PendingManagedSkillsListEntry>,
    pub(super) background_managed_skills_reqs: HashSet<Uuid>,
    pub(super) active_managed_skills_cwd: Option<String>,
    pub(super) path_rules_by_cwd: HashMap<String, Vec<PathScopedRule>>,
    pub(super) background_routing_account_reqs: HashSet<Uuid>,
    pub(super) background_timer_list_reqs: HashSet<Uuid>,
    pub(super) active_preview_tunnels: HashMap<Uuid, PreviewTunnelSink>,
    pub(super) active_preview_listeners: HashMap<(u16, Option<String>), ActivePreviewListener>,
    pub(super) active_login_loopback_relays:
        HashMap<String, super::login_loopback::ActiveLoginLoopbackRelay>,
    pub(super) rewound_agents: std::collections::HashSet<String>,
    pub(super) caught_up_agents: std::collections::HashSet<String>,
    pub(super) evicted_timelines: HashSet<String>,
    pub(super) timeline_has_older: HashMap<String, bool>,
    pub(super) timeline_reached_origin: HashSet<String>,
    pub(super) timeline_loading_older: HashSet<String>,
    pub(super) pending_timeline_before_requests: HashMap<Uuid, String>,
    pub(super) pending_tail_catchups: HashSet<String>,
    pub(super) subscribed_timelines: HashSet<String>,
    pub(super) active_timeline_agent_id: Option<String>,
    pub(super) pending_gap_resubscribe: HashSet<String>,
    pub(super) optimistic_by_req_id: HashMap<Uuid, String>,
    pub(super) cancelled_optimistic_req_ids: HashSet<Uuid>,
    pub(super) cancelled_optimistic_agents: HashSet<String>,
    pub(super) agent_req_by_req_id: HashMap<Uuid, String>,
    pub(super) pending_optimistic_prompt_by_req_id: HashMap<Uuid, (String, String)>,
    /// Optimistic `seq == 0` `UserPrompt` `message_id`s whose `SendPrompt` left `pending_outbox`
    /// before disconnect without receiving a daemon `Ack`, awaiting verification on the next
    /// authoritative `TimelineCatchup` (`!has_more`).
    pub(super) unacked_optimistic_prompts_awaiting_catchup: HashMap<String, HashSet<String>>,
    pub(super) replaced_optimistic_agents: HashMap<String, String>,
    pub(super) last_created_agent_id: Option<String>,
    pub(super) initial_agents_hydrated: bool,
    pub(super) host_sync_supported: bool,
    pub(super) host_sync_state: HostSyncState,
    pub(super) discovered_projects: Vec<DiscoveredProject>,
    pub(super) directory_listing: Option<DirectoryListingView>,
    pub(super) models_by_provider: HashMap<ProviderKind, Vec<ModelOption>>,
    pub(super) workspaces: Vec<WorkspaceSummary>,
    pub(super) agents: HashMap<String, AgentSummary>,
    pub(super) timelines: HashMap<String, CachedTimeline>,
    pub(super) full_outline_prompts: HashMap<String, Vec<TimelineOutlinePrompt>>,
    pub(super) pending_epoch_outline_fallback: HashMap<String, Vec<TimelineOutlinePrompt>>,
    pub(super) stage_cache: HashMap<String, Arc<CachedAgentStage>>,
    pub(super) stage_access_order: VecDeque<String>,
    pub(super) stage_dirty: HashMap<String, StageDirtyState>,
    pub(super) stage_input_epoch: HashMap<String, u64>,
    pub(super) markdown_caches: Arc<Mutex<StageMarkdownCaches>>,
    pub(super) quotas: Vec<ProviderQuotaSnapshot>,
    pub(super) last_quota_refresh_sent_at: Option<std::time::Instant>,
    pub(super) provider_catalogs: Vec<ProviderModelCatalog>,
    pub(super) cached_effective_provider_catalogs: Option<Arc<Vec<ProviderModelCatalog>>>,
    pub(super) terminals: Vec<TerminalSummary>,
    pub(super) active_terminal_id: Option<String>,
    pub(super) active_terminal_slot: u8,
    pub(super) slot_terminal_ids: HashMap<u8, String>,
    pub(super) slot_attach_dispatched_gen: HashMap<u8, u64>,
    pub(super) slot_confirmed_gen: HashMap<u8, u64>,
    pub(super) pending_slot_frames: HashMap<u8, VecDeque<TerminalBinaryFrame>>,
    pub(super) next_terminal_slot_bind_gen: u64,
    pub(super) pending_slot_create_by_slot: HashMap<u8, PendingTerminalSlotBind>,
    pub(super) pending_slot_create_by_req: HashMap<Uuid, (u8, u64)>,
    pub(super) pending_slot_attach_by_slot: HashMap<u8, PendingTerminalSlotAttach>,
    pub(super) pending_slot_attach_by_req: HashMap<Uuid, (u8, u64)>,
    pub(super) rebinding_drop_slots: HashMap<u8, Uuid>,
    /// Legacy-daemon temporary slots auto-allocated during an explicit-slot mismatch rebind (`R4-P0`).
    /// While present, inbound output/snapshot/resize frames for that slot are dropped and outbound
    /// slot input/resize frames are rejected until the user explicitly binds that slot.
    pub(super) suppressed_legacy_temp_slots: HashMap<u8, String>,
    pub(super) blocked_terminal_slots: HashSet<u8>,
    pub(super) board_cas_supported: bool,
    pub(super) terminal_emulators: HashMap<u8, TerminalGridEmulator>,
    pub(super) terminal_raw_history: HashMap<String, Vec<u8>>,
    pub(super) pending_slot_raw_history: HashMap<u8, Vec<u8>>,
    pub(super) authoritative_home_dir: Option<String>,
    pub(super) git_statuses: HashMap<String, GitStatusSnapshot>,
    pub(super) git_status_seq_by_cwd: HashMap<String, u64>,
    pub(super) next_git_status_req_seq: u64,
    pub(super) pending_git_status_requests: HashMap<Uuid, (String, String, u64, u64)>,
    pub(super) git_status_revision_counter: u64,
    pub(super) git_status_revision_by_cwd: HashMap<String, u64>,
    pub(super) git_status_identity_epoch_by_cwd: HashMap<String, u64>,
    pub(super) git_cwd_identity_epoch: HashMap<String, u64>,
    pub(super) git_cwd_identity_status_watermark: HashMap<String, u64>,
    pub(super) git_cwd_identity_established_status_seq: HashMap<String, u64>,
    pub(super) git_pending_mutation_reverify_by_cwd: HashMap<String, u64>,
    pub(super) git_diff_error_revision_counter: u64,
    pub(super) last_git_diff_error_revision: HashMap<(String, Option<String>, bool), (u64, u64)>,
    pub(super) git_repo_root_by_cwd: HashMap<String, String>,
    pub(super) git_repo_prefix_by_cwd: HashMap<String, String>,
    pub(super) git_cwd_identity_watermark: HashMap<String, u64>,
    pub(super) git_cwd_root_set_seq: HashMap<String, u64>,
    pub(super) latest_mutation_watermark_by_repo_root: HashMap<String, u64>,
    pub(super) latest_git_status_by_repo_root: HashMap<String, (u64, GitStatusSnapshot)>,
    pub(super) git_diffs: HashMap<(String, Option<String>, bool), StoredGitDiff>,
    pub(super) pending_git_diff_requests: HashMap<Uuid, PendingGitDiffRequest>,
    pub(super) latest_dispatched_git_diff_req_seq: HashMap<(String, Option<String>, bool), u64>,
    pub(super) next_git_diff_req_seq: u64,
    pub(super) git_diff_revision_counter: u64,
    pub(super) last_git_diff_staged: HashMap<String, bool>,
    pub(super) git_repos_by_cwd: HashMap<String, GitReposInspectionView>,
    pub(super) workspace_files: HashMap<String, Vec<String>>,
    pub(super) workspace_boards: HashMap<String, WorkspaceBoardSnapshot>,
    pub(super) workspace_events: HashMap<String, Vec<WorkspaceEventRecord>>,
    pub(super) workspace_organize_status: HashMap<String, WorkspaceOrganizeEvent>,
    pub(super) profiles: Vec<AgentProfile>,
    pub(super) schedules: Vec<ScheduleSpec>,
    pub(super) conditional_timers: Vec<ConditionalTimerRecord>,
    pub(super) schedule_runs: HashMap<String, Vec<ScheduleRunRecord>>,
    pub(super) connected_hosts: Vec<ConnectedHostSummary>,
    /// Transient friendly alias inferred from authenticated peer `connected_hosts` in the
    /// same `mesh_id` (used only when both `custom_name` and `ssh_alias` are unset).
    pub(super) mesh_label: Option<String>,
    pub(super) orchestration_config: OrchestrationConfig,
    pub(super) orchestration_skills: Vec<OrchestrationSkillInfo>,
    pub(super) managed_skills: Vec<ManagedSkillRecord>,
    pub(super) external_mcp_servers: Vec<orbit_protocol::ExternalMcpServerRecord>,
    pub(super) keep_awake_status: Option<KeepAwakeStatus>,
    pub(super) workspace_scripts: HashMap<String, Vec<WorkspaceScriptInfo>>,
    pub(super) next_workspace_scripts_ver: u64,
    pub(super) workspace_scripts_snapshot_versions: HashMap<String, u64>,
    pub(super) pending_workspace_scripts_requests: HashMap<Uuid, u64>,
    pub(super) applied_workspace_scripts_request_ids: HashSet<Uuid>,
    pub(super) workspace_script_live_versions: HashMap<(String, String), u64>,
    pub(super) pending_permissions: Vec<PendingPermissionSummary>,
    pub(super) provider_subagents: HashMap<String, Vec<ProviderSubagentDescriptor>>,
    pub(super) provider_subagent_timelines: HashMap<(String, String), Vec<ProviderSubagentEvent>>,
    pub(super) provider_subagent_access_order: VecDeque<(String, String)>,
    pub(super) active_provider_subagent: Option<(String, String)>,
    // Some(since_seq) pins a catchup's restart point while later live events arrive.
    pub(super) subscribed_provider_subagents: HashMap<(String, String), Option<u64>>,
    pub(super) acp_agents: Vec<AcpAgentAvailability>,
    pub(super) artifacts: Vec<ArtifactSummary>,
    pub(super) goal_runs: Vec<GoalRunRecord>,
    pub(super) monitor_watches: Vec<MonitorWatchRecord>,
    pub(super) workflow_runs: Vec<WorkflowRunRecord>,
    pub(super) task_routing_policy: Option<TaskRoutingPolicy>,
    pub(super) effective_task_routes: Vec<EffectiveTaskRouteView>,
    pub(super) routing_ready_provider_count: usize,
    pub(super) routing_distinct_family_count: usize,
    pub(super) account_slots: Vec<ProviderAccountSlot>,
    pub(super) account_capabilities: Vec<ProviderMultiAccountCapability>,
    pub(super) account_failover_policy: AccountFailoverPolicy,
    pub(super) active_failovers: Vec<ConversationFailoverState>,
    pub(super) active_account_logins: Vec<AccountLoginSession>,
    pub(super) session_telemetry: HashMap<String, SessionTelemetrySnapshot>,
}

/// Recompute transient `mesh_label` fallbacks across all paired hosts using only `connected_hosts`
/// snapshots already scoped to this client's own authenticated `mesh_id`.
///
/// Matching requires exact non-empty `daemon_pubkey_b64` equality (plus matching `host_id` whenever
/// the summary carries one) and excludes blank labels, raw OS hostnames, and synthetic `host_id`s.
/// Among multiple valid peer reports, picks the newest `updated_at` (tie-broken by `peer_id`).
/// Returns the sorted list of `host_id`s whose `effective_display_name()` changed.
pub(super) fn recompute_mesh_labels(hosts: &mut HashMap<String, HostMemoryState>) -> Vec<String> {
    let mut best_by_target: HashMap<String, (chrono::DateTime<Utc>, String, String)> =
        HashMap::new();
    for (target_id, target) in hosts.iter() {
        let target_pk = target.profile.daemon_pubkey_b64.trim();
        if target_pk.is_empty() {
            continue;
        }
        let target_hostname = target.profile.hostname.trim();
        let target_hid = target.profile.host_id.trim();
        for (peer_id, peer) in hosts.iter() {
            if peer_id == target_id {
                continue;
            }
            for ch in &peer.connected_hosts {
                if !ch.enabled || ch.daemon_pubkey_b64.trim() != target_pk {
                    continue;
                }
                if let Some(ref ch_hid) = ch.host_id
                    && !ch_hid.trim().is_empty()
                    && ch_hid.trim() != target_hid
                {
                    continue;
                }
                let lbl = ch.label.trim();
                if lbl.is_empty() || lbl.eq_ignore_ascii_case(target_hostname) || lbl == target_hid
                {
                    continue;
                }
                if let Some(ref ch_hostname) = ch.hostname {
                    let clean_ch_host = ch_hostname.trim();
                    if !clean_ch_host.is_empty() && lbl.eq_ignore_ascii_case(clean_ch_host) {
                        continue;
                    }
                }
                let replace = match best_by_target.get(target_id) {
                    None => true,
                    Some((best_ts, best_peer, _)) => {
                        ch.updated_at > *best_ts
                            || (ch.updated_at == *best_ts && peer_id < best_peer)
                    }
                };
                if replace {
                    best_by_target.insert(
                        target_id.clone(),
                        (ch.updated_at, peer_id.clone(), lbl.to_string()),
                    );
                }
            }
        }
    }

    let mut changed: Vec<String> = Vec::new();
    for (hid, state) in hosts.iter_mut() {
        let prev_effective = state.effective_display_name();
        let next_label = best_by_target.remove(hid).map(|(_, _, lbl)| lbl);
        state.mesh_label = next_label;
        if state.effective_display_name() != prev_effective {
            changed.push(hid.clone());
        }
    }
    changed.sort();
    changed
}

impl HostMemoryState {
    pub(super) fn replace_session(&mut self, next: Option<HostSessionHandle>) {
        if let Some(prev) = self.session.take() {
            prev.close_gracefully();
        }
        self.session = next;
    }

    pub(super) fn commit_workspace_scripts_snapshot(
        &mut self,
        workspace_id: String,
        scripts: Vec<WorkspaceScriptInfo>,
    ) {
        self.next_workspace_scripts_ver = self.next_workspace_scripts_ver.saturating_add(1);
        self.workspace_scripts_snapshot_versions
            .insert(workspace_id.clone(), self.next_workspace_scripts_ver);
        self.workspace_scripts.insert(workspace_id, scripts);
    }

    pub(super) fn commit_workspace_scripts_reply(
        &mut self,
        request_id: Option<Uuid>,
        workspace_id: String,
        mut scripts: Vec<WorkspaceScriptInfo>,
        allow_untracked: bool,
    ) -> (bool, Vec<WorkspaceScriptInfo>) {
        if let Some(request_id) = request_id {
            if let Some(prev_ver) = self.pending_workspace_scripts_requests.remove(&request_id) {
                self.applied_workspace_scripts_request_ids
                    .insert(request_id);
                let snapshot_ver = self
                    .workspace_scripts_snapshot_versions
                    .get(&workspace_id)
                    .copied()
                    .unwrap_or(0);
                if snapshot_ver > prev_ver {
                    return (
                        false,
                        self.workspace_scripts
                            .get(&workspace_id)
                            .cloned()
                            .unwrap_or(scripts),
                    );
                }
                // Live updates can create a partial list while the full snapshot is in flight.
                for script in self
                    .workspace_scripts
                    .get(&workspace_id)
                    .into_iter()
                    .flatten()
                {
                    let key = (workspace_id.clone(), script.name.clone());
                    if self
                        .workspace_script_live_versions
                        .get(&key)
                        .copied()
                        .unwrap_or(0)
                        > prev_ver
                    {
                        if let Some(existing) =
                            scripts.iter_mut().find(|item| item.name == script.name)
                        {
                            *existing = script.clone();
                        } else {
                            scripts.push(script.clone());
                        }
                    }
                }
                // Keep the versions of the overlaid entries for other requests still in flight.
                self.workspace_script_live_versions
                    .retain(|(id, _), ver| id != &workspace_id || *ver > prev_ver);
                self.commit_workspace_scripts_snapshot(workspace_id, scripts.clone());
                return (true, scripts);
            }
            if self
                .applied_workspace_scripts_request_ids
                .remove(&request_id)
            {
                return (
                    false,
                    self.workspace_scripts
                        .get(&workspace_id)
                        .cloned()
                        .unwrap_or(scripts),
                );
            }
        }
        if !allow_untracked {
            return (
                false,
                self.workspace_scripts
                    .get(&workspace_id)
                    .cloned()
                    .unwrap_or(scripts),
            );
        }
        self.workspace_script_live_versions
            .retain(|(id, _), _| id != &workspace_id);
        self.commit_workspace_scripts_snapshot(workspace_id, scripts.clone());
        (true, scripts)
    }

    pub(super) fn new(profile: SavedHostProfile) -> Self {
        let mut terminal_emulators = HashMap::new();
        terminal_emulators.insert(1, TerminalGridEmulator::new(100, 30));
        Self {
            profile,
            is_local: false,
            bridge_host_ids: Vec::new(),
            last_error: None,
            via_ssh_tunnel: false,
            last_ping_ms: None,
            daemon_version: None,
            daemon_protocol_version: None,
            supports_safe_queue_flush: false,
            composer_draft_sync_supported: false,
            composer_drafts_requested_for_gen: false,
            supports_rich_side_sessions: false,
            supports_media_preview: false,
            supports_cli_install: false,
            supports_command_kernel_v2: false,
            synced_composer_drafts: HashMap::new(),
            composer_draft_client_seq: HashMap::new(),
            last_sent_composer_draft: HashMap::new(),
            pending_config_guards: HashMap::new(),
            pending_read_guards: HashMap::new(),
            pending_delete_guards: HashMap::new(),
            pending_archive_guards: HashMap::new(),
            pending_workspace_archive_guards: HashMap::new(),
            in_flight_outbox_enqueues: 0,
            pending_project_upserts: HashMap::new(),
            pending_project_deletes: HashMap::new(),
            pending_project_order: None,
            os_arch: None,
            reconnect_attempt: 0,
            ssh_heal_attempted: false,
            local_heal_last_attempt: None,
            pending_relay_override: false,
            connecting_in_flight: false,
            connect_attempt_gen: 0,
            connect_started_at: None,
            connect_abort: None,
            reconnect_scheduled: false,
            session_gen: 0,
            session_gen_tx: tokio::sync::watch::channel(0u64).0,
            available_providers: Vec::new(),
            provider_readiness: Vec::new(),
            cli_install_jobs: Vec::new(),
            session: None,
            transient_requests: Vec::new(),
            outbox_writer: Arc::default(),
            pending_queue_adds: HashMap::new(),
            optimistic_queue_add_ids: HashMap::new(),
            rejected_queue_add_ids: HashMap::new(),
            pending_queue_removals: HashMap::new(),
            pending_queue_reorders: HashMap::new(),
            pending_rpcs: PendingRpcTable::new(),
            pending_side_questions: HashMap::new(),
            pending_git_mutations: HashMap::new(),
            pending_artifact_lists: HashMap::new(),
            unsolicited_unfiltered_artifact_reqs: HashSet::new(),
            pending_managed_skills_lists: HashMap::new(),
            background_managed_skills_reqs: HashSet::new(),
            active_managed_skills_cwd: None,
            path_rules_by_cwd: HashMap::new(),
            background_routing_account_reqs: HashSet::new(),
            background_timer_list_reqs: HashSet::new(),
            active_preview_tunnels: HashMap::new(),
            active_preview_listeners: HashMap::new(),
            active_login_loopback_relays: HashMap::new(),
            rewound_agents: std::collections::HashSet::new(),
            caught_up_agents: std::collections::HashSet::new(),
            evicted_timelines: HashSet::new(),
            timeline_has_older: HashMap::new(),
            timeline_reached_origin: HashSet::new(),
            timeline_loading_older: HashSet::new(),
            pending_timeline_before_requests: HashMap::new(),
            pending_tail_catchups: HashSet::new(),
            subscribed_timelines: HashSet::new(),
            active_timeline_agent_id: None,
            pending_gap_resubscribe: HashSet::new(),
            optimistic_by_req_id: HashMap::new(),
            cancelled_optimistic_req_ids: HashSet::new(),
            cancelled_optimistic_agents: HashSet::new(),
            agent_req_by_req_id: HashMap::new(),
            pending_optimistic_prompt_by_req_id: HashMap::new(),
            unacked_optimistic_prompts_awaiting_catchup: HashMap::new(),
            replaced_optimistic_agents: HashMap::new(),
            last_created_agent_id: None,
            initial_agents_hydrated: false,
            host_sync_supported: false,
            host_sync_state: HostSyncState::default(),
            discovered_projects: Vec::new(),
            directory_listing: None,
            models_by_provider: default_client_models_map(),
            workspaces: Vec::new(),
            agents: HashMap::new(),
            timelines: HashMap::new(),
            full_outline_prompts: HashMap::new(),
            pending_epoch_outline_fallback: HashMap::new(),
            stage_cache: HashMap::new(),
            stage_access_order: VecDeque::new(),
            stage_dirty: HashMap::new(),
            stage_input_epoch: HashMap::new(),
            markdown_caches: Arc::new(Mutex::new(StageMarkdownCaches::default())),
            quotas: Vec::new(),
            last_quota_refresh_sent_at: None,
            provider_catalogs: Vec::new(),
            cached_effective_provider_catalogs: None,
            terminals: Vec::new(),
            active_terminal_id: None,
            active_terminal_slot: 1,
            slot_terminal_ids: HashMap::new(),
            slot_attach_dispatched_gen: HashMap::new(),
            slot_confirmed_gen: HashMap::new(),
            pending_slot_frames: HashMap::new(),
            next_terminal_slot_bind_gen: 0,
            pending_slot_create_by_slot: HashMap::new(),
            pending_slot_create_by_req: HashMap::new(),
            pending_slot_attach_by_slot: HashMap::new(),
            pending_slot_attach_by_req: HashMap::new(),
            rebinding_drop_slots: HashMap::new(),
            suppressed_legacy_temp_slots: HashMap::new(),
            blocked_terminal_slots: HashSet::new(),
            board_cas_supported: false,
            terminal_emulators,
            terminal_raw_history: HashMap::new(),
            pending_slot_raw_history: HashMap::new(),
            authoritative_home_dir: None,
            git_statuses: HashMap::new(),
            git_status_seq_by_cwd: HashMap::new(),
            next_git_status_req_seq: 0,
            pending_git_status_requests: HashMap::new(),
            git_status_revision_counter: 0,
            git_status_revision_by_cwd: HashMap::new(),
            git_status_identity_epoch_by_cwd: HashMap::new(),
            git_cwd_identity_epoch: HashMap::new(),
            git_cwd_identity_status_watermark: HashMap::new(),
            git_cwd_identity_established_status_seq: HashMap::new(),
            git_pending_mutation_reverify_by_cwd: HashMap::new(),
            git_diff_error_revision_counter: 0,
            last_git_diff_error_revision: HashMap::new(),
            git_repo_root_by_cwd: HashMap::new(),
            git_repo_prefix_by_cwd: HashMap::new(),
            git_cwd_identity_watermark: HashMap::new(),
            git_cwd_root_set_seq: HashMap::new(),
            latest_mutation_watermark_by_repo_root: HashMap::new(),
            latest_git_status_by_repo_root: HashMap::new(),
            git_diffs: HashMap::new(),
            pending_git_diff_requests: HashMap::new(),
            latest_dispatched_git_diff_req_seq: HashMap::new(),
            next_git_diff_req_seq: 0,
            git_diff_revision_counter: 0,
            last_git_diff_staged: HashMap::new(),
            git_repos_by_cwd: HashMap::new(),
            workspace_files: HashMap::new(),
            workspace_boards: HashMap::new(),
            workspace_events: HashMap::new(),
            workspace_organize_status: HashMap::new(),
            profiles: Vec::new(),
            schedules: Vec::new(),
            conditional_timers: Vec::new(),
            schedule_runs: HashMap::new(),
            connected_hosts: Vec::new(),
            mesh_label: None,
            orchestration_config: OrchestrationConfig::default(),
            orchestration_skills: Vec::new(),
            managed_skills: Vec::new(),
            external_mcp_servers: Vec::new(),
            keep_awake_status: None,
            workspace_scripts: HashMap::new(),
            next_workspace_scripts_ver: 0,
            workspace_scripts_snapshot_versions: HashMap::new(),
            pending_workspace_scripts_requests: HashMap::new(),
            applied_workspace_scripts_request_ids: HashSet::new(),
            workspace_script_live_versions: HashMap::new(),
            pending_permissions: Vec::new(),
            provider_subagents: HashMap::new(),
            provider_subagent_timelines: HashMap::new(),
            provider_subagent_access_order: VecDeque::new(),
            active_provider_subagent: None,
            subscribed_provider_subagents: HashMap::new(),
            acp_agents: Vec::new(),
            artifacts: Vec::new(),
            goal_runs: Vec::new(),
            monitor_watches: Vec::new(),
            workflow_runs: Vec::new(),
            task_routing_policy: None,
            effective_task_routes: Vec::new(),
            routing_ready_provider_count: 0,
            routing_distinct_family_count: 0,
            account_slots: Vec::new(),
            account_capabilities: Vec::new(),
            account_failover_policy: AccountFailoverPolicy::default(),
            active_failovers: Vec::new(),
            active_account_logins: Vec::new(),
            session_telemetry: HashMap::new(),
        }
    }

    pub(super) fn authoritative_home_dir(&self) -> Option<String> {
        if let Some(ref home) = self.authoritative_home_dir {
            return Some(home.clone());
        }
        if self.is_local {
            return crate::desktop_ops::resolve_user_home()
                .map(|p| p.to_string_lossy().into_owned());
        }
        None
    }

    pub(super) fn git_path_flavor(&self, home: Option<&str>) -> crate::viewmodel::GitPathFlavor {
        if let Some(h) = home {
            let bytes = h.as_bytes();
            let is_win_drive = bytes.len() >= 2
                && bytes[0].is_ascii_alphabetic()
                && bytes[1] == b':'
                && (bytes.len() == 2 || bytes[2] == b'\\' || bytes[2] == b'/');
            if h.starts_with(r"\\") || is_win_drive {
                return crate::viewmodel::GitPathFlavor::Windows;
            }
            if h.starts_with('/') && !(h.starts_with("//") && !h.starts_with("///")) {
                return crate::viewmodel::GitPathFlavor::Posix;
            }
        }
        if self.is_local {
            if cfg!(windows) {
                return crate::viewmodel::GitPathFlavor::Windows;
            }
            return crate::viewmodel::GitPathFlavor::Posix;
        }
        crate::viewmodel::GitPathFlavor::Unknown
    }

    pub(super) fn canonical_git_cwd(&self, raw_cwd: &str) -> String {
        let home = self.authoritative_home_dir();
        let flavor = self.git_path_flavor(home.as_deref());
        crate::viewmodel::canonical_git_cwd_key_for_flavor(raw_cwd, home.as_deref(), flavor)
    }

    /// Returns `true` when `pending_git_diff_requests` holds at least one non-stale in-flight
    /// request matching `slot_key` (`req_seq >= latest_dispatched_git_diff_req_seq[slot_key]`).
    pub(super) fn has_live_git_diff_in_flight(
        &self,
        slot_key: &(String, Option<String>, bool),
    ) -> bool {
        let latest_dispatched = self
            .latest_dispatched_git_diff_req_seq
            .get(slot_key)
            .copied()
            .unwrap_or(0);
        let cwd_identity_wm = self
            .git_cwd_identity_watermark
            .get(&slot_key.0)
            .copied()
            .unwrap_or(0);
        let min_live_seq = latest_dispatched.max(cwd_identity_wm);
        self.pending_git_diff_requests.values().any(|req| {
            req.norm_cwd == slot_key.0
                && req.path == slot_key.1
                && req.staged == slot_key.2
                && req.req_seq >= min_live_seq
        })
    }

    pub(super) fn bump_git_status_revision(&mut self, norm_cwd: &str) -> u64 {
        self.git_status_revision_counter = self.git_status_revision_counter.saturating_add(1);
        let rev = self.git_status_revision_counter;
        let cur_epoch = self
            .git_cwd_identity_epoch
            .get(norm_cwd)
            .copied()
            .unwrap_or(0);
        self.git_status_revision_by_cwd
            .insert(norm_cwd.to_string(), rev);
        self.git_status_identity_epoch_by_cwd
            .insert(norm_cwd.to_string(), cur_epoch);
        rev
    }

    pub(super) fn bump_git_cwd_identity_epoch(&mut self, norm_cwd: &str) -> u64 {
        let epoch = self
            .git_cwd_identity_epoch
            .entry(norm_cwd.to_string())
            .or_insert(0);
        *epoch = epoch.saturating_add(1);
        *epoch
    }

    pub(super) fn promote_pending_optimistic_prompts_to_catchup_check(&mut self) {
        for (_, (agent_id, msg_id)) in self.pending_optimistic_prompt_by_req_id.drain() {
            if !msg_id.is_empty() {
                self.unacked_optimistic_prompts_awaiting_catchup
                    .entry(agent_id)
                    .or_default()
                    .insert(msg_id);
            }
        }
    }

    pub(super) fn rollback_optimistic_prompt_by_message_id(
        &mut self,
        agent_id: &str,
        opt_msg_id: &str,
    ) -> (bool, bool) {
        if let Some(set) = self
            .unacked_optimistic_prompts_awaiting_catchup
            .get_mut(agent_id)
        {
            set.remove(opt_msg_id);
            if set.is_empty() {
                self.unacked_optimistic_prompts_awaiting_catchup
                    .remove(agent_id);
            }
        }
        let mut mutated_timeline = false;
        let mut mutated_host = false;
        if let Some(list) = self.timelines.get_mut(agent_id) {
            let before_len = list.len();
            list.retain_local(|ev| {
                !(ev.seq == 0
                    && matches!(
                        &ev.payload,
                        TimelinePayload::UserPrompt { message_id, .. } if message_id == opt_msg_id
                    ))
            });
            if list.len() != before_len {
                mutated_timeline = true;
                self.mark_stage_dirty(agent_id, 0, true);
                self.rewound_agents.insert(agent_id.to_string());
            }
        }
        if mutated_timeline
            && let Some(ag) = self.agents.get_mut(agent_id)
            && matches!(
                &ag.status,
                AgentStatus::Running { turn_id } if turn_id == "pending"
            )
        {
            ag.status = AgentStatus::Idle;
            self.mark_stage_meta_dirty(agent_id);
            mutated_host = true;
        }
        (mutated_timeline, mutated_host)
    }

    pub(super) fn prune_unacked_optimistic_prompts_after_catchup(
        &mut self,
        agent_id: &str,
        now: chrono::DateTime<Utc>,
    ) -> (bool, bool) {
        const ORPHAN_UNTRACKED_GRACE_SECS: i64 = 15;
        let awaiting = self
            .unacked_optimistic_prompts_awaiting_catchup
            .remove(agent_id)
            .unwrap_or_default();
        let active_tracked: HashSet<String> = self
            .pending_optimistic_prompt_by_req_id
            .values()
            .filter(|(aid, _)| aid == agent_id)
            .map(|(_, mid)| mid.clone())
            .collect();
        let mut mutated_timeline = false;
        let mut mutated_host = false;
        if let Some(list) = self.timelines.get_mut(agent_id) {
            let before_len = list.len();
            list.retain_local(|ev| {
                if ev.seq != 0 {
                    return true;
                }
                let TimelinePayload::UserPrompt { message_id, .. } = &ev.payload else {
                    return true;
                };
                if awaiting.contains(message_id) {
                    return false;
                }
                if !active_tracked.contains(message_id)
                    && now.signed_duration_since(ev.timestamp).num_seconds()
                        >= ORPHAN_UNTRACKED_GRACE_SECS
                {
                    return false;
                }
                true
            });
            if list.len() != before_len {
                mutated_timeline = true;
                self.mark_stage_dirty(agent_id, 0, true);
                self.rewound_agents.insert(agent_id.to_string());
            }
        }
        if mutated_timeline
            && let Some(ag) = self.agents.get_mut(agent_id)
            && matches!(
                &ag.status,
                AgentStatus::Running { turn_id } if turn_id == "pending"
            )
        {
            ag.status = AgentStatus::Idle;
            self.mark_stage_meta_dirty(agent_id);
            mutated_host = true;
        }
        (mutated_timeline, mutated_host)
    }

    pub(super) fn prune_orphaned_optimistic_prompts_on_committed_prompt(
        &mut self,
        agent_id: &str,
        now: chrono::DateTime<Utc>,
    ) -> bool {
        const ORPHAN_UNTRACKED_GRACE_SECS: i64 = 15;
        const STALE_UNACKED_PROMPT_SECS: i64 = 60;
        let active_tracked: HashSet<String> = self
            .pending_optimistic_prompt_by_req_id
            .values()
            .filter(|(aid, _)| aid == agent_id)
            .map(|(_, mid)| mid.clone())
            .collect();
        let awaiting = self
            .unacked_optimistic_prompts_awaiting_catchup
            .get(agent_id)
            .cloned()
            .unwrap_or_default();
        let mut stale_msg_ids: Vec<String> = Vec::new();
        let Some(list) = self.timelines.get_mut(agent_id) else {
            return false;
        };
        let before_len = list.len();
        list.retain_local(|ev| {
            if ev.seq != 0 {
                return true;
            }
            let TimelinePayload::UserPrompt { message_id, .. } = &ev.payload else {
                return true;
            };
            let age_secs = now.signed_duration_since(ev.timestamp).num_seconds();
            let drop_it = awaiting.contains(message_id)
                || (!active_tracked.contains(message_id)
                    && age_secs >= ORPHAN_UNTRACKED_GRACE_SECS)
                || age_secs >= STALE_UNACKED_PROMPT_SECS;
            if drop_it {
                stale_msg_ids.push(message_id.clone());
                return false;
            }
            true
        });
        if list.len() != before_len {
            if !stale_msg_ids.is_empty() {
                self.pending_optimistic_prompt_by_req_id
                    .retain(|_, (aid, mid)| !(aid == agent_id && stale_msg_ids.contains(mid)));
                if let Some(set) = self
                    .unacked_optimistic_prompts_awaiting_catchup
                    .get_mut(agent_id)
                {
                    for mid in &stale_msg_ids {
                        set.remove(mid);
                    }
                    if set.is_empty() {
                        self.unacked_optimistic_prompts_awaiting_catchup
                            .remove(agent_id);
                    }
                }
            }
            self.mark_stage_dirty(agent_id, 0, true);
            self.rewound_agents.insert(agent_id.to_string());
            true
        } else {
            false
        }
    }

    pub(super) fn outline_prompt_for_event(
        &self,
        agent_id: &str,
        event: &TimelineEvent,
    ) -> Option<TimelineOutlinePrompt> {
        if event.seq == 0 {
            return None;
        }
        match &event.payload {
            TimelinePayload::UserPrompt { text, badges, .. } => {
                TimelineOutlinePrompt::from_user_prompt(event.seq, text, badges)
            }
            TimelinePayload::AgentMessage {
                kind,
                source_agent_id,
                source_title,
                event: msg_event,
                text,
                permission_context,
                ..
            } => {
                let ctx = crate::stage::AgentMessageRenderContext::from_summary_iter(
                    self.agents.get(agent_id),
                    self.agents.values(),
                );
                let source_is_router = ctx.is_source_personal_router(source_agent_id.as_deref());
                TimelineOutlinePrompt::from_agent_message_in_session(
                    event.seq,
                    *kind,
                    text,
                    msg_event.as_deref(),
                    source_agent_id.as_deref(),
                    source_title.as_deref(),
                    permission_context.is_some(),
                    ctx.session_kind,
                    source_is_router,
                )
            }
            _ => None,
        }
    }

    pub(super) fn observe_outline_prompt(&mut self, event: &TimelineEvent) -> bool {
        if event.seq == 0 {
            return false;
        }
        if !matches!(
            event.payload,
            TimelinePayload::UserPrompt { .. } | TimelinePayload::AgentMessage { .. }
        ) {
            return false;
        }
        let next_prompt = self.outline_prompt_for_event(&event.agent_id, event);
        let prompts = self
            .full_outline_prompts
            .entry(event.agent_id.clone())
            .or_default();
        let position = prompts.binary_search_by_key(&event.seq, |prompt| prompt.seq);
        match (position, next_prompt) {
            (Ok(i), Some(prompt)) => {
                if prompts[i] != prompt {
                    prompts[i] = prompt;
                    true
                } else {
                    false
                }
            }
            (Err(i), Some(prompt)) => {
                prompts.insert(i, prompt);
                true
            }
            (Ok(i), None) => {
                prompts.remove(i);
                true
            }
            (Err(_), None) => false,
        }
    }

    pub(super) fn merge_outline_prompts(
        &mut self,
        agent_id: &str,
        incoming: &[TimelineOutlinePrompt],
    ) -> bool {
        if incoming.is_empty() {
            return false;
        }
        let prompts = self
            .full_outline_prompts
            .entry(agent_id.to_string())
            .or_default();
        let mut changed = false;
        for prompt in incoming {
            if prompt.seq == 0 {
                continue;
            }
            match prompts.binary_search_by_key(&prompt.seq, |p| p.seq) {
                Ok(i) => {
                    if prompts[i] != *prompt {
                        prompts[i] = prompt.clone();
                        changed = true;
                    }
                }
                Err(i) => {
                    prompts.insert(i, prompt.clone());
                    changed = true;
                }
            }
        }
        changed
    }

    pub(super) fn stash_epoch_outline_fallback(&mut self, agent_id: &str, max_seq: u64) {
        let mut combined = self
            .pending_epoch_outline_fallback
            .remove(agent_id)
            .unwrap_or_default();
        if let Some(existing) = self.full_outline_prompts.remove(agent_id) {
            combined.extend(existing);
        }
        if let Some(events) = self.timelines.get(agent_id) {
            for ev in events.iter() {
                if let Some(prompt) = self.outline_prompt_for_event(agent_id, ev) {
                    combined.push(prompt);
                }
            }
        }
        combined.retain(|p| p.seq > 0 && p.seq <= max_seq);
        combined.sort_by_key(|p| p.seq);
        combined.dedup_by_key(|p| p.seq);
        if !combined.is_empty() {
            self.pending_epoch_outline_fallback
                .insert(agent_id.to_string(), combined);
        }
    }

    pub(super) fn mark_stage_dirty(&mut self, agent_id: &str, event_idx: usize, force_full: bool) {
        self.mark_stage_dirty_with_aux(agent_id, event_idx, force_full, true);
    }

    pub(super) fn mark_stage_dirty_with_aux(
        &mut self,
        agent_id: &str,
        event_idx: usize,
        force_full: bool,
        aux_dirty: bool,
    ) {
        let ep = self
            .stage_input_epoch
            .entry(agent_id.to_string())
            .or_insert(0);
        *ep = ep.saturating_add(1);
        let entry = self.stage_dirty.entry(agent_id.to_string()).or_default();
        entry.force_full |= force_full;
        entry.aux_dirty |= force_full || aux_dirty;
        entry.dirty_from_event_idx = Some(match entry.dirty_from_event_idx {
            Some(prev) => prev.min(event_idx),
            None => event_idx,
        });
    }

    pub(super) fn mark_stage_meta_dirty(&mut self, agent_id: &str) {
        let ep = self
            .stage_input_epoch
            .entry(agent_id.to_string())
            .or_insert(0);
        *ep = ep.saturating_add(1);
        self.stage_dirty
            .entry(agent_id.to_string())
            .or_default()
            .meta_dirty = true;
    }

    pub(super) fn touch_stage_lru(&mut self, agent_id: &str) {
        if let Some(pos) = self.stage_access_order.iter().position(|id| id == agent_id) {
            self.stage_access_order.remove(pos);
        }
        self.stage_access_order.push_back(agent_id.to_string());
    }

    pub(super) fn is_agent_active_for_cache(&self, agent_id: &str) -> bool {
        self.agents.get(agent_id).is_some_and(|a| {
            matches!(
                a.status,
                AgentStatus::Initializing
                    | AgentStatus::Running { .. }
                    | AgentStatus::AutonomousWakeup { .. }
                    | AgentStatus::Waiting { .. }
                    | AgentStatus::AwaitingPermission { .. }
            )
        })
    }

    #[cfg(test)]
    pub(super) fn trim_for_memory_pressure(&mut self, critical: bool) {
        self.trim_for_memory_pressure_level(if critical { 2 } else { 1 });
    }

    /// Reclaim per-host caches according to severity:
    /// - `level == 0` (soft background / idle): keep active + running + up to 6 most-recent warm
    ///   sessions, preserve bounded markdown caches for instant switches on return, tighten
    ///   diffs/files, and prune `subscribed_timelines` for evicted idle agents.
    /// - `level == 1` (moderate pressure): keep active + running agents only, clear markdown caches.
    /// - `level >= 2` (critical pressure): keep active agent only, clear markdown/diff/file/board/
    ///   provider-subagent caches.
    pub(super) fn trim_for_memory_pressure_level(&mut self, level: u8) {
        let critical = level >= 2;
        let soft = level == 0;
        let keep_agent = self.active_timeline_agent_id.clone().unwrap_or_default();
        if !soft && let Ok(mut caches) = self.markdown_caches.lock() {
            caches.clear();
        }
        let warm_keep: HashSet<String> = if soft {
            self.stage_access_order
                .iter()
                .rev()
                .filter(|id| id.as_str() != keep_agent.as_str())
                .take(6)
                .cloned()
                .collect()
        } else {
            HashSet::new()
        };
        let agents = &self.agents;
        let is_active = |agent_id: &str| -> bool {
            agents.get(agent_id).is_some_and(|a| {
                matches!(
                    a.status,
                    AgentStatus::Initializing
                        | AgentStatus::Running { .. }
                        | AgentStatus::AutonomousWakeup { .. }
                        | AgentStatus::Waiting { .. }
                        | AgentStatus::AwaitingPermission { .. }
                )
            })
        };
        self.stage_cache.retain(|id, _| {
            id.as_str() == keep_agent.as_str()
                || warm_keep.contains(id.as_str())
                || (!critical && is_active(id))
        });
        self.stage_access_order
            .retain(|id| self.stage_cache.contains_key(id.as_str()));
        self.stage_dirty
            .retain(|id, _| self.stage_cache.contains_key(id.as_str()));
        let mut evicted_timeline_ids = Vec::new();
        self.timelines.retain(|id, _| {
            let keep = id.as_str() == keep_agent.as_str()
                || id.starts_with("opt_")
                || warm_keep.contains(id.as_str())
                || (!critical && is_active(id));
            if !keep {
                evicted_timeline_ids.push(id.clone());
            }
            keep
        });
        for id in evicted_timeline_ids {
            self.caught_up_agents.remove(&id);
            self.evicted_timelines.insert(id);
        }
        self.timeline_has_older
            .retain(|id, _| self.timelines.contains_key(id.as_str()));
        self.timeline_reached_origin
            .retain(|id| self.timelines.contains_key(id.as_str()));
        self.timeline_loading_older
            .retain(|id| self.timelines.contains_key(id.as_str()));
        // Prune evicted idle agents from `subscribed_timelines` so reconnects never resurrect
        // stale conversations back into RAM.
        self.subscribed_timelines.retain(|id| {
            id.as_str() == keep_agent.as_str()
                || self.timelines.contains_key(id.as_str())
                || (!critical && is_active(id))
        });
        if critical {
            self.git_diffs.clear();
            self.workspace_files.clear();
            self.workspace_boards.clear();
            self.provider_subagent_timelines.clear();
            for restart in self.subscribed_provider_subagents.values_mut() {
                *restart = Some(0);
            }
            self.provider_subagent_access_order.clear();
        } else {
            if soft {
                if self.git_diffs.len() > 8 {
                    type GitDiffKey = (String, Option<String>, bool);
                    let excess = self.git_diffs.len() - 8;
                    let mut by_rev: Vec<(GitDiffKey, u64)> = self
                        .git_diffs
                        .iter()
                        .map(|(k, v)| (k.clone(), v.diff_revision))
                        .collect();
                    by_rev.sort_by_key(|(_, rev)| *rev);
                    for (k, _) in by_rev.into_iter().take(excess) {
                        self.git_diffs.remove(&k);
                    }
                }
                if self.workspace_files.len() > 4 {
                    let excess = self.workspace_files.len() - 4;
                    let keys: Vec<String> =
                        self.workspace_files.keys().take(excess).cloned().collect();
                    for k in keys {
                        self.workspace_files.remove(&k);
                    }
                }
            }
            self.enforce_memory_cache_bounds(&keep_agent);
        }
    }

    pub(super) fn enforce_memory_cache_bounds(&mut self, keep_agent_id: &str) {
        const MAX_GIT_DIFFS_PER_HOST: usize = 24;
        const MAX_GIT_STATUSES_PER_HOST: usize = 32;
        const MAX_GIT_REPOS_PER_HOST: usize = 32;
        const MAX_WORKSPACE_FILES_PER_HOST: usize = 12;
        const MAX_WORKSPACE_ORGANIZE_STATUS_PER_HOST: usize = 32;
        const MAX_SESSION_TELEMETRY_PER_HOST: usize = 128;
        const MAX_FULL_OUTLINE_PROMPTS_PER_HOST: usize = 64;
        const MAX_WORKSPACE_BOARDS_PER_HOST: usize = 24;
        const MAX_WORKSPACE_EVENTS_WORKSPACES: usize = 32;
        const MAX_WORKSPACE_EVENTS_PER_WORKSPACE: usize = 200;
        const MAX_WORKSPACE_SCRIPTS_PER_HOST: usize = 32;
        const MAX_SCHEDULE_RUNS_PER_HOST: usize = 32;
        const MAX_SCHEDULE_RUNS_PER_SCHEDULE: usize = 100;
        const MAX_REPLACED_OPTIMISTIC_AGENTS: usize = 256;
        const MAX_CANCELLED_OPTIMISTIC_REQS: usize = 256;
        const MAX_SYNCED_COMPOSER_DRAFTS: usize = 128;

        if self.stage_cache.len() > MAX_CACHED_STAGES_PER_HOST {
            let mut idx = 0;
            while self.stage_cache.len() > MAX_CACHED_STAGES_PER_HOST
                && idx < self.stage_access_order.len()
            {
                let candidate = self.stage_access_order[idx].clone();
                if candidate == keep_agent_id
                    || self.active_timeline_agent_id.as_deref() == Some(candidate.as_str())
                    || self.is_agent_active_for_cache(&candidate)
                {
                    idx += 1;
                    continue;
                }
                self.stage_access_order.remove(idx);
                self.stage_cache.remove(&candidate);
                self.stage_dirty.remove(&candidate);
            }
        }

        if self.timelines.len() > MAX_CACHED_TIMELINES_PER_HOST {
            let evict_candidates: Vec<String> = self
                .timelines
                .keys()
                .filter(|id| {
                    id.as_str() != keep_agent_id
                        && self.active_timeline_agent_id.as_deref() != Some(id.as_str())
                        && !id.starts_with("opt_")
                        && !self.stage_cache.contains_key(id.as_str())
                        && !self.is_agent_active_for_cache(id.as_str())
                })
                .cloned()
                .collect();
            let mut to_remove = self
                .timelines
                .len()
                .saturating_sub(MAX_CACHED_TIMELINES_PER_HOST);
            for id in evict_candidates {
                if to_remove == 0 {
                    break;
                }
                self.timelines.remove(&id);
                self.timeline_has_older.remove(&id);
                self.timeline_reached_origin.remove(&id);
                self.timeline_loading_older.remove(&id);
                self.subscribed_timelines.remove(&id);
                self.caught_up_agents.remove(&id);
                self.evicted_timelines.insert(id);
                to_remove -= 1;
            }
        }

        // Bound `git_diffs` by evicting the oldest `diff_revision` entries first.
        if self.git_diffs.len() > MAX_GIT_DIFFS_PER_HOST {
            type GitDiffKey = (String, Option<String>, bool);
            let excess = self.git_diffs.len() - MAX_GIT_DIFFS_PER_HOST;
            let mut by_rev: Vec<(GitDiffKey, u64)> = self
                .git_diffs
                .iter()
                .map(|(k, v)| (k.clone(), v.diff_revision))
                .collect();
            by_rev.sort_by_key(|(_, rev)| *rev);
            for (k, _) in by_rev.into_iter().take(excess) {
                self.git_diffs.remove(&k);
            }
        }

        // Bound `git_statuses` by evicting lowest `git_status_revision_by_cwd` entries first.
        if self.git_statuses.len() > MAX_GIT_STATUSES_PER_HOST {
            let excess = self.git_statuses.len() - MAX_GIT_STATUSES_PER_HOST;
            let mut by_rev: Vec<(String, u64)> = self
                .git_statuses
                .keys()
                .map(|cwd| {
                    let rev = self
                        .git_status_revision_by_cwd
                        .get(cwd)
                        .copied()
                        .unwrap_or(0);
                    (cwd.clone(), rev)
                })
                .collect();
            by_rev.sort_by_key(|(_, rev)| *rev);
            for (cwd, _) in by_rev.into_iter().take(excess) {
                self.git_statuses.remove(&cwd);
                self.git_status_seq_by_cwd.remove(&cwd);
                self.git_status_revision_by_cwd.remove(&cwd);
                self.git_status_identity_epoch_by_cwd.remove(&cwd);
            }
        }

        // Bound pure `latest_git_status_by_repo_root` cache while preserving repo roots still
        // referenced by active `git_statuses` or in-flight git status/diff requests (never
        // touching `latest_mutation_watermark_by_repo_root` or identity epochs).
        if self.latest_git_status_by_repo_root.len() > MAX_GIT_STATUSES_PER_HOST {
            let mut pinned_roots: HashSet<&str> = HashSet::new();
            for cwd in self.git_statuses.keys() {
                if let Some(root) = self.git_repo_root_by_cwd.get(cwd) {
                    pinned_roots.insert(root.as_str());
                }
            }
            for (req_cwd, _, _, _) in self.pending_git_status_requests.values() {
                if let Some(root) = self.git_repo_root_by_cwd.get(req_cwd) {
                    pinned_roots.insert(root.as_str());
                }
            }
            for req in self.pending_git_diff_requests.values() {
                if let Some(root) = self.git_repo_root_by_cwd.get(&req.norm_cwd) {
                    pinned_roots.insert(root.as_str());
                }
            }
            let excess = self.latest_git_status_by_repo_root.len() - MAX_GIT_STATUSES_PER_HOST;
            let mut candidates: Vec<(String, u64)> = self
                .latest_git_status_by_repo_root
                .iter()
                .filter(|(root, _)| !pinned_roots.contains(root.as_str()))
                .map(|(root, (seq, _))| (root.clone(), *seq))
                .collect();
            candidates.sort_by_key(|(_, seq)| *seq);
            for (root, _) in candidates.into_iter().take(excess) {
                self.latest_git_status_by_repo_root.remove(&root);
            }
        }

        // Bound pure `git_repos_by_cwd` inspection cache, protecting active status/workspace cwds.
        if self.git_repos_by_cwd.len() > MAX_GIT_REPOS_PER_HOST {
            let known_ws_cwds: HashSet<String> = self
                .workspaces
                .iter()
                .map(|w| self.canonical_git_cwd(&w.cwd))
                .collect();
            let excess = self.git_repos_by_cwd.len() - MAX_GIT_REPOS_PER_HOST;
            let mut victims: Vec<String> = self
                .git_repos_by_cwd
                .keys()
                .filter(|cwd| {
                    !self.git_statuses.contains_key(cwd.as_str())
                        && !known_ws_cwds.contains(cwd.as_str())
                })
                .cloned()
                .collect();
            victims.sort();
            for cwd in victims.into_iter().take(excess) {
                self.git_repos_by_cwd.remove(&cwd);
            }
        }

        // Bound completed `workspace_organize_status` entries while strictly preserving any
        // `Running` or `Failed` organize status so active jobs and error banners are never lost.
        if self.workspace_organize_status.len() > MAX_WORKSPACE_ORGANIZE_STATUS_PER_HOST {
            let excess =
                self.workspace_organize_status.len() - MAX_WORKSPACE_ORGANIZE_STATUS_PER_HOST;
            let mut completed_victims: Vec<String> = self
                .workspace_organize_status
                .iter()
                .filter(|(_, ev)| ev.phase == orbit_protocol::WorkspaceOrganizePhase::Completed)
                .map(|(k, _)| k.clone())
                .collect();
            completed_victims.sort();
            for k in completed_victims.into_iter().take(excess) {
                self.workspace_organize_status.remove(&k);
            }
        }

        // Bound display-only `session_telemetry` cache while protecting active, cached, and
        // foreground-running sessions.
        if self.session_telemetry.len() > MAX_SESSION_TELEMETRY_PER_HOST {
            let excess = self.session_telemetry.len() - MAX_SESSION_TELEMETRY_PER_HOST;
            let mut victims: Vec<String> = self
                .session_telemetry
                .keys()
                .filter(|id| {
                    id.as_str() != keep_agent_id
                        && self.active_timeline_agent_id.as_deref() != Some(id.as_str())
                        && !self.stage_cache.contains_key(id.as_str())
                        && !self.timelines.contains_key(id.as_str())
                        && !self.is_agent_active_for_cache(id.as_str())
                })
                .cloned()
                .collect();
            victims.sort();
            for id in victims.into_iter().take(excess) {
                self.session_telemetry.remove(&id);
            }
        }

        // Bound `workspace_files`.
        if self.workspace_files.len() > MAX_WORKSPACE_FILES_PER_HOST {
            let excess = self.workspace_files.len() - MAX_WORKSPACE_FILES_PER_HOST;
            let keys: Vec<String> = self.workspace_files.keys().take(excess).cloned().collect();
            for k in keys {
                self.workspace_files.remove(&k);
            }
        }

        // Bound `full_outline_prompts`, retaining active / cached / known agents first.
        if self.full_outline_prompts.len() > MAX_FULL_OUTLINE_PROMPTS_PER_HOST {
            let mut to_remove = self.full_outline_prompts.len() - MAX_FULL_OUTLINE_PROMPTS_PER_HOST;
            let mut evict: Vec<String> = self
                .full_outline_prompts
                .keys()
                .filter(|id| {
                    id.as_str() != keep_agent_id
                        && self.active_timeline_agent_id.as_deref() != Some(id.as_str())
                        && !self.stage_cache.contains_key(id.as_str())
                        && !self.timelines.contains_key(id.as_str())
                        && !self.agents.contains_key(id.as_str())
                })
                .cloned()
                .collect();
            for id in evict.drain(..) {
                if to_remove == 0 {
                    break;
                }
                self.full_outline_prompts.remove(&id);
                to_remove -= 1;
            }
            if to_remove > 0 {
                let fallback: Vec<String> = self
                    .full_outline_prompts
                    .keys()
                    .filter(|id| {
                        id.as_str() != keep_agent_id
                            && self.active_timeline_agent_id.as_deref() != Some(id.as_str())
                            && !self.stage_cache.contains_key(id.as_str())
                    })
                    .take(to_remove)
                    .cloned()
                    .collect();
                for id in fallback {
                    self.full_outline_prompts.remove(&id);
                }
            }
        }

        // Bound workspace-keyed maps, preferring workspaces still present in `self.workspaces`.
        let known_workspaces: HashSet<&str> = self
            .workspaces
            .iter()
            .map(|w| w.workspace_id.as_str())
            .collect();
        let trim_workspace_map = |keys: Vec<String>, limit: usize| -> Vec<String> {
            if keys.len() <= limit {
                return Vec::new();
            }
            let mut to_remove = keys.len() - limit;
            let mut victims = Vec::with_capacity(to_remove);
            for k in &keys {
                if to_remove == 0 {
                    break;
                }
                if !known_workspaces.contains(k.as_str()) {
                    victims.push(k.clone());
                    to_remove -= 1;
                }
            }
            if to_remove > 0 {
                for k in &keys {
                    if to_remove == 0 {
                        break;
                    }
                    if known_workspaces.contains(k.as_str()) {
                        victims.push(k.clone());
                        to_remove -= 1;
                    }
                }
            }
            victims
        };

        if self.workspace_boards.len() > MAX_WORKSPACE_BOARDS_PER_HOST {
            let keys: Vec<String> = self.workspace_boards.keys().cloned().collect();
            for k in trim_workspace_map(keys, MAX_WORKSPACE_BOARDS_PER_HOST) {
                self.workspace_boards.remove(&k);
            }
        }

        if self.workspace_events.len() > MAX_WORKSPACE_EVENTS_WORKSPACES {
            let keys: Vec<String> = self.workspace_events.keys().cloned().collect();
            for k in trim_workspace_map(keys, MAX_WORKSPACE_EVENTS_WORKSPACES) {
                self.workspace_events.remove(&k);
            }
        }
        for evs in self.workspace_events.values_mut() {
            if evs.len() > MAX_WORKSPACE_EVENTS_PER_WORKSPACE {
                let excess = evs.len() - MAX_WORKSPACE_EVENTS_PER_WORKSPACE;
                evs.drain(..excess);
            }
        }

        if self.workspace_scripts.len() > MAX_WORKSPACE_SCRIPTS_PER_HOST {
            let keys: Vec<String> = self.workspace_scripts.keys().cloned().collect();
            for k in trim_workspace_map(keys, MAX_WORKSPACE_SCRIPTS_PER_HOST) {
                self.workspace_scripts.remove(&k);
            }
        }

        if self.schedule_runs.len() > MAX_SCHEDULE_RUNS_PER_HOST {
            let known_schedules: HashSet<&str> = self
                .schedules
                .iter()
                .map(|s| s.schedule_id.as_str())
                .collect();
            let mut to_remove = self.schedule_runs.len() - MAX_SCHEDULE_RUNS_PER_HOST;
            let keys: Vec<String> = self.schedule_runs.keys().cloned().collect();
            for k in &keys {
                if to_remove == 0 {
                    break;
                }
                if !known_schedules.contains(k.as_str()) {
                    self.schedule_runs.remove(k);
                    to_remove -= 1;
                }
            }
            if to_remove > 0 {
                for k in keys {
                    if to_remove == 0 {
                        break;
                    }
                    if self.schedule_runs.remove(&k).is_some() {
                        to_remove -= 1;
                    }
                }
            }
        }
        for runs in self.schedule_runs.values_mut() {
            if runs.len() > MAX_SCHEDULE_RUNS_PER_SCHEDULE {
                runs.truncate(MAX_SCHEDULE_RUNS_PER_SCHEDULE);
            }
        }

        if self.replaced_optimistic_agents.len() > MAX_REPLACED_OPTIMISTIC_AGENTS {
            let excess = self.replaced_optimistic_agents.len() - MAX_REPLACED_OPTIMISTIC_AGENTS;
            let victims: Vec<String> = self
                .replaced_optimistic_agents
                .keys()
                .take(excess)
                .cloned()
                .collect();
            for k in victims {
                self.replaced_optimistic_agents.remove(&k);
            }
        }

        if self.cancelled_optimistic_req_ids.len() > MAX_CANCELLED_OPTIMISTIC_REQS {
            let excess = self.cancelled_optimistic_req_ids.len() - MAX_CANCELLED_OPTIMISTIC_REQS;
            let victims: Vec<Uuid> = self
                .cancelled_optimistic_req_ids
                .iter()
                .take(excess)
                .copied()
                .collect();
            for id in victims {
                self.cancelled_optimistic_req_ids.remove(&id);
            }
        }

        if self.synced_composer_drafts.len() > MAX_SYNCED_COMPOSER_DRAFTS {
            let excess = self.synced_composer_drafts.len() - MAX_SYNCED_COMPOSER_DRAFTS;
            let mut by_updated: Vec<(String, i64)> = self
                .synced_composer_drafts
                .iter()
                .map(|(k, v)| (k.clone(), v.updated_at_ms))
                .collect();
            by_updated.sort_by_key(|(_, ts)| *ts);
            for (k, _) in by_updated.into_iter().take(excess) {
                self.synced_composer_drafts.remove(&k);
                self.composer_draft_client_seq.remove(&k);
                self.last_sent_composer_draft.remove(&k);
            }
        }

        // SettledMarkdownCache & StreamingMarkdownCache enforce bounded oldest-half eviction
        // internally on insert (no full `.clear()` cache-cliff).
        self.enforce_provider_subagent_timeline_bounds(None);
    }
}

/// Enforces cross-host global ceilings (`MAX_GLOBAL_CACHED_STAGES` / `MAX_GLOBAL_CACHED_TIMELINES`)
/// so pairing multiple hosts never multiplies cached stage/timeline memory linearly.
pub(super) fn enforce_global_memory_cache_bounds(
    hosts: &mut HashMap<String, HostMemoryState>,
    keep_host_id: &str,
    keep_agent_id: &str,
) {
    let mut total_stages: usize = hosts.values().map(|h| h.stage_cache.len()).sum();
    if total_stages > MAX_GLOBAL_CACHED_STAGES {
        let mut excess = total_stages - MAX_GLOBAL_CACHED_STAGES;
        let mut host_ids: Vec<String> = hosts.keys().cloned().collect();
        host_ids.sort_by_key(|hid| hid == keep_host_id);
        for hid in host_ids {
            if excess == 0 {
                break;
            }
            let Some(h) = hosts.get_mut(&hid) else {
                continue;
            };
            let mut idx = 0;
            while excess > 0 && idx < h.stage_access_order.len() {
                let candidate = h.stage_access_order[idx].clone();
                let is_kept = hid == keep_host_id && candidate == keep_agent_id;
                if is_kept
                    || h.active_timeline_agent_id.as_deref() == Some(candidate.as_str())
                    || h.is_agent_active_for_cache(&candidate)
                {
                    idx += 1;
                    continue;
                }
                h.stage_access_order.remove(idx);
                if h.stage_cache.remove(&candidate).is_some() {
                    h.stage_dirty.remove(&candidate);
                    excess -= 1;
                    total_stages = total_stages.saturating_sub(1);
                }
            }
        }
    }
    let _ = total_stages;

    let total_timelines: usize = hosts.values().map(|h| h.timelines.len()).sum();
    if total_timelines > MAX_GLOBAL_CACHED_TIMELINES {
        let mut excess = total_timelines - MAX_GLOBAL_CACHED_TIMELINES;
        let mut host_ids: Vec<String> = hosts.keys().cloned().collect();
        host_ids.sort_by_key(|hid| hid == keep_host_id);
        for hid in host_ids {
            if excess == 0 {
                break;
            }
            let Some(h) = hosts.get_mut(&hid) else {
                continue;
            };
            let victims: Vec<String> = h
                .timelines
                .keys()
                .filter(|id| {
                    !(hid == keep_host_id && id.as_str() == keep_agent_id)
                        && h.active_timeline_agent_id.as_deref() != Some(id.as_str())
                        && !id.starts_with("opt_")
                        && !h.stage_cache.contains_key(id.as_str())
                        && !h.is_agent_active_for_cache(id.as_str())
                })
                .take(excess)
                .cloned()
                .collect();
            for id in victims {
                h.timelines.remove(&id);
                h.timeline_has_older.remove(&id);
                h.timeline_reached_origin.remove(&id);
                h.timeline_loading_older.remove(&id);
                h.subscribed_timelines.remove(&id);
                h.caught_up_agents.remove(&id);
                h.evicted_timelines.insert(id);
                excess -= 1;
            }
        }
    }
}

impl HostMemoryState {
    pub(super) fn is_timeline_subscribed(&self, agent_id: &str) -> bool {
        !agent_id.starts_with("opt_")
            && (self.active_timeline_agent_id.as_deref() == Some(agent_id)
                || self.subscribed_timelines.contains(agent_id))
    }

    pub(super) fn outline_proves_older(&self, agent_id: &str, oldest_seq: u64) -> bool {
        oldest_seq > 1
            && self
                .full_outline_prompts
                .get(agent_id)
                .and_then(|prompts| prompts.first())
                .is_some_and(|first| first.seq > 0 && first.seq < oldest_seq)
    }

    pub(super) fn effective_timeline_has_older(&self, agent_id: &str, oldest_seq: u64) -> bool {
        if self
            .timeline_has_older
            .get(agent_id)
            .copied()
            .unwrap_or(false)
        {
            return true;
        }
        if self.timeline_reached_origin.contains(agent_id) {
            return false;
        }
        self.outline_proves_older(agent_id, oldest_seq)
    }

    pub(super) fn emulator_slot_mut(&mut self, slot: u8) -> &mut TerminalGridEmulator {
        self.terminal_emulators
            .entry(slot)
            .or_insert_with(|| TerminalGridEmulator::new(100, 30))
    }

    pub(super) fn to_stored_host(&self) -> StoredHostProfile {
        StoredHostProfile {
            host_id: self.profile.host_id.clone(),
            display_name: self.profile.hostname.clone(),
            daemon_pubkey_b64: self.profile.daemon_pubkey_b64.clone(),
            direct_endpoints: self.profile.direct_endpoints.clone(),
            relay_url: self.profile.relay_url.clone(),
            pairing_secret: self.profile.pairing_secret.clone(),
            mesh_participate: self.profile.mesh_participate,
            meta: StoredHostMeta {
                custom_name: self.profile.custom_name.clone(),
                ssh_alias: self.profile.ssh_alias.clone(),
                route_mode: Some(self.profile.route_mode.as_str().to_string()),
                remote_daemon_port: Some(self.profile.remote_daemon_port),
                custom_direct_endpoint: self.profile.custom_direct_endpoint.clone(),
                pairing_secret_updated_at_ms: self.profile.pairing_secret_updated_at_ms,
                bridge_host_ids: self.bridge_host_ids.clone(),
            },
        }
    }

    pub(super) fn effective_display_name(&self) -> String {
        self.profile
            .effective_display_name_with_fallback(self.mesh_label.as_deref())
    }

    pub(super) fn to_card(&self) -> HostCardView {
        let pending_approval_count = self
            .agents
            .values()
            .filter(|a| {
                a.archived_at.is_none()
                    && matches!(a.status, AgentStatus::AwaitingPermission { .. })
            })
            .count() as u32;
        let active_workspace_count = self
            .workspaces
            .iter()
            .filter(|w| w.archived_at.is_none() && !w.background)
            .count() as u32;
        let active_agent_count = self
            .agents
            .values()
            .filter(|a| a.archived_at.is_none() && !a.background && !a.is_subagent())
            .count() as u32;
        HostCardView {
            host_id: self.profile.host_id.clone(),
            display_name: self.effective_display_name(),
            hostname: self.profile.hostname.clone(),
            custom_name: self.profile.custom_name.clone(),
            ssh_alias: self.profile.ssh_alias.clone(),
            route_mode: self.profile.route_mode,
            remote_daemon_port: self.profile.remote_daemon_port,
            custom_direct_endpoint: self.profile.custom_direct_endpoint.clone(),
            via_ssh_tunnel: self.via_ssh_tunnel,
            last_ping_ms: self.last_ping_ms,
            daemon_version: self.daemon_version.clone(),
            daemon_protocol_version: self.daemon_protocol_version,
            client_protocol_version: orbit_protocol::PROTOCOL_VERSION,
            os_arch: self.os_arch.clone(),
            daemon_pubkey_b64: self.profile.daemon_pubkey_b64.clone(),
            direct_endpoints: self.profile.direct_endpoints.clone(),
            relay_url: self.profile.relay_url.clone(),
            connection_state: self.profile.state,
            last_error: self.last_error.clone(),
            available_providers: self.available_providers.clone(),
            workspace_count: active_workspace_count,
            agent_count: active_agent_count,
            pending_approval_count,
            supports_server_queue: self.daemon_protocol_version.is_some_and(|pv| pv >= 4),
            supports_safe_queue_flush: self.supports_safe_queue_flush,
            board_cas_supported: self.board_cas_supported,
            composer_draft_sync_supported: self.composer_draft_sync_supported,
            supports_rich_side_sessions: self.supports_rich_side_sessions,
            supports_cli_install: self.supports_cli_install,
            supports_command_kernel_v2: self.supports_command_kernel_v2,
            is_local: self.is_local,
            mesh_participate: self.profile.mesh_participate,
        }
    }

    /// Begin a new pending `CreateTerminal` bind generation on `slot`, immediately severing
    /// direct passthrough to any previously bound PTY and discarding stale queued frames from
    /// any earlier superseded create so early input can NEVER leak into the old PTY.
    pub(super) fn begin_pending_slot_create(
        &mut self,
        slot: u8,
        request_id: Uuid,
        explicit_slot: bool,
    ) -> u64 {
        self.next_terminal_slot_bind_gen = self.next_terminal_slot_bind_gen.saturating_add(1);
        let bind_gen = self.next_terminal_slot_bind_gen;
        let entry = PendingTerminalSlotBind {
            request_id,
            bind_gen,
            explicit_slot,
            expected_terminal_id: None,
            rebind_attempts: 0,
        };
        if let Some(old) = self.pending_slot_create_by_slot.insert(slot, entry) {
            self.pending_slot_create_by_req.remove(&old.request_id);
        }
        if let Some(old_attach) = self.pending_slot_attach_by_slot.remove(&slot) {
            self.pending_slot_attach_by_req
                .remove(&old_attach.request_id);
        }
        self.pending_slot_create_by_req
            .insert(request_id, (slot, bind_gen));
        self.rebinding_drop_slots.remove(&slot);
        self.suppressed_legacy_temp_slots.remove(&slot);
        self.slot_confirmed_gen.remove(&slot);
        self.slot_terminal_ids.remove(&slot);
        self.slot_attach_dispatched_gen.remove(&slot);
        self.pending_slot_frames.remove(&slot);
        self.pending_slot_raw_history.remove(&slot);
        self.blocked_terminal_slots.remove(&slot);
        bind_gen
    }

    /// Begin a tracked in-flight `AttachTerminal` request on `slot` with positive `request_id`
    /// correlation (`R4-P1-1`), releasing any prior legacy temporary-slot suppression (`R4-P0`).
    pub(super) fn begin_pending_slot_attach(
        &mut self,
        slot: u8,
        request_id: Uuid,
        terminal_id: String,
        silent: bool,
    ) -> u64 {
        self.next_terminal_slot_bind_gen = self.next_terminal_slot_bind_gen.saturating_add(1);
        let attach_gen = self.next_terminal_slot_bind_gen;
        let previous_id = self.slot_terminal_ids.get(&slot);
        if previous_id.is_some_and(|id| id != &terminal_id)
            || self.rebinding_drop_slots.contains_key(&slot)
        {
            // A superseding attach must keep dropping output until its own confirmation.
            self.rebinding_drop_slots.insert(slot, request_id);
        }
        if let Some(old_create) = self.pending_slot_create_by_slot.remove(&slot) {
            self.pending_slot_create_by_req
                .remove(&old_create.request_id);
        }
        if let Some(old_attach) = self.pending_slot_attach_by_slot.insert(
            slot,
            PendingTerminalSlotAttach {
                request_id,
                attach_gen,
                terminal_id,
                silent,
            },
        ) {
            self.pending_slot_attach_by_req
                .remove(&old_attach.request_id);
        }
        self.pending_slot_attach_by_req
            .insert(request_id, (slot, attach_gen));
        self.suppressed_legacy_temp_slots.remove(&slot);
        self.blocked_terminal_slots.remove(&slot);
        attach_gen
    }

    pub(super) fn cancel_pending_slot_create(&mut self, slot: u8) {
        if let Some(old) = self.pending_slot_create_by_slot.remove(&slot) {
            self.pending_slot_create_by_req.remove(&old.request_id);
        }
        if let Some(old_attach) = self.pending_slot_attach_by_slot.remove(&slot) {
            self.pending_slot_attach_by_req
                .remove(&old_attach.request_id);
        }
        self.rebinding_drop_slots.remove(&slot);
        self.pending_slot_frames.remove(&slot);
        self.blocked_terminal_slots.remove(&slot);
    }
}

pub(super) const THREAD_SYNC_PREFIX: &str = "orbit.thread_pref.v1/";
pub(super) fn thread_sync_key(pref: &ClientThreadPref) -> String {
    // A length prefix keeps arbitrary host and agent identifiers unambiguous.
    format!(
        "{THREAD_SYNC_PREFIX}{}:{}{}",
        pref.host_id.len(),
        pref.host_id,
        pref.agent_id
    )
}

pub(super) fn mask_push_token(token: &str) -> String {
    let chars: Vec<char> = token.trim().chars().collect();
    if chars.len() <= 12 {
        return "••••".to_string();
    }
    let prefix: String = chars.iter().take(6).collect();
    let suffix: String = chars[chars.len().saturating_sub(4)..].iter().collect();
    format!("{prefix}…{suffix}")
}

pub(super) fn host_agent_has_unresolved_questions(h: &HostMemoryState, agent_id: &str) -> bool {
    let Some(events) = h.timelines.get(agent_id) else {
        return false;
    };
    let mut resolved: HashSet<&str> = HashSet::new();
    for ev in events.iter() {
        if let TimelinePayload::QuestionResolved { request_id, .. } = &ev.payload {
            resolved.insert(request_id.as_str());
        }
    }
    events.iter().any(|ev| {
        matches!(
            &ev.payload,
            TimelinePayload::QuestionRequest { request_id, .. }
                if !resolved.contains(request_id.as_str())
        )
    })
}

pub(super) fn upsert_cached_artifact(list: &mut Vec<ArtifactSummary>, artifact: ArtifactSummary) {
    if let Some(slot) = list
        .iter_mut()
        .find(|existing| existing.artifact_id == artifact.artifact_id)
    {
        *slot = artifact;
    } else {
        list.insert(0, artifact);
    }
    list.sort_by(|a, b| {
        b.updated_at
            .cmp(&a.updated_at)
            .then_with(|| a.artifact_id.cmp(&b.artifact_id))
    });
}

pub(super) fn upsert_cached_goal(list: &mut Vec<GoalRunRecord>, goal: GoalRunRecord) {
    if let Some(slot) = list
        .iter_mut()
        .find(|existing| existing.goal_id == goal.goal_id)
    {
        *slot = goal;
    } else {
        list.insert(0, goal);
    }
    list.sort_by(|a, b| {
        b.updated_at_ms
            .cmp(&a.updated_at_ms)
            .then_with(|| b.goal_id.cmp(&a.goal_id))
    });
}

pub(super) fn upsert_cached_monitor(
    list: &mut Vec<MonitorWatchRecord>,
    monitor: MonitorWatchRecord,
) {
    if let Some(slot) = list
        .iter_mut()
        .find(|existing| existing.monitor_id == monitor.monitor_id)
    {
        *slot = monitor;
    } else {
        list.insert(0, monitor);
    }
    list.sort_by(|a, b| {
        b.created_at_ms
            .cmp(&a.created_at_ms)
            .then_with(|| b.monitor_id.cmp(&a.monitor_id))
    });
}

pub(super) fn upsert_cached_workflow_run(
    list: &mut Vec<WorkflowRunRecord>,
    run: WorkflowRunRecord,
) {
    if let Some(slot) = list
        .iter_mut()
        .find(|existing| existing.run_id == run.run_id)
    {
        *slot = run;
    } else {
        list.insert(0, run);
    }
    list.sort_by(|a, b| {
        b.updated_at_ms
            .cmp(&a.updated_at_ms)
            .then_with(|| b.run_id.cmp(&a.run_id))
    });
    list.truncate(100);
}

pub(super) fn prune_pending_git_diff_requests_not_queued(h: &mut HostMemoryState) {
    let queued_git_diff_ids: HashSet<Uuid> = h
        .transient_requests
        .iter()
        .filter_map(|msg| match msg {
            WireMessage::GetGitDiff { request_id, .. } => Some(*request_id),
            _ => None,
        })
        .collect();
    h.pending_git_diff_requests
        .retain(|req_id, _| queued_git_diff_ids.contains(req_id));
    let queued_git_status_ids: HashSet<Uuid> = h
        .transient_requests
        .iter()
        .filter_map(|msg| match msg {
            WireMessage::GetGitStatus { request_id, .. } => Some(*request_id),
            _ => None,
        })
        .collect();
    h.pending_git_status_requests
        .retain(|req_id, _| queued_git_status_ids.contains(req_id));
    h.git_pending_mutation_reverify_by_cwd
        .retain(|norm_cwd, reverify_wm| {
            h.pending_git_status_requests
                .values()
                .any(|(req_cwd, _, req_seq, _)| req_cwd == norm_cwd && *req_seq > *reverify_wm)
        });
}

pub(super) fn fail_pending_host_requests(h: &mut HostMemoryState, reason: &str) {
    prune_pending_git_diff_requests_not_queued(h);
    h.pending_rpcs.fail_all(reason);
    if let Some(ref session) = h.session {
        session.fail_pending_rpcs(reason);
    }

    for (_, pending) in h.pending_git_mutations.drain() {
        let _ = pending.tx.send(Err(reason.to_string()));
    }
    for (_, (_, tx)) in h.pending_artifact_lists.drain() {
        let _ = tx.send(Err(reason.to_string()));
    }
    h.unsolicited_unfiltered_artifact_reqs.clear();
    for (_, (_, tx)) in h.pending_managed_skills_lists.drain() {
        let _ = tx.send(Err(reason.to_string()));
    }
    h.background_managed_skills_reqs.clear();
    h.path_rules_by_cwd.clear();
    h.background_routing_account_reqs.clear();
    h.background_timer_list_reqs.clear();
    h.active_preview_tunnels.clear();
    for (_, listener) in h.active_preview_listeners.drain() {
        let _ = listener.shutdown_connections();
    }
    h.active_login_loopback_relays.clear();
    for (req_id, st) in h.pending_side_questions.drain() {
        st.finish(
            &req_id.to_string(),
            String::new(),
            Some(reason.to_string()),
            false,
            None,
        );
    }

    // Clean up stateful per-session maps for requests not queued in `transient_requests`
    // so disconnects never leak stale guards, queue removals, slot bindings, or permissions.
    let queued_terminal_req_ids: HashSet<Uuid> = h
        .transient_requests
        .iter()
        .filter_map(|m| match m {
            WireMessage::CreateTerminal { request_id, .. }
            | WireMessage::AttachTerminal { request_id, .. } => Some(*request_id),
            _ => None,
        })
        .collect();
    h.pending_slot_create_by_slot.retain(|slot, entry| {
        let keep = queued_terminal_req_ids.contains(&entry.request_id);
        if !keep {
            h.pending_slot_frames.remove(slot);
        }
        keep
    });
    h.pending_slot_create_by_req
        .retain(|req_id, _| queued_terminal_req_ids.contains(req_id));
    h.pending_slot_attach_by_slot.retain(|slot, entry| {
        let keep = queued_terminal_req_ids.contains(&entry.request_id);
        if !keep {
            h.pending_slot_frames.remove(slot);
        }
        keep
    });
    h.pending_slot_attach_by_req
        .retain(|req_id, _| queued_terminal_req_ids.contains(req_id));
    h.rebinding_drop_slots
        .retain(|_, req_id| queued_terminal_req_ids.contains(req_id));

    let queued_config_req_ids: HashSet<Uuid> = h
        .transient_requests
        .iter()
        .filter_map(|m| match m {
            WireMessage::SetAgentConfig { request_id, .. }
            | WireMessage::SetSessionMode { request_id, .. }
            | WireMessage::SetAgentModel { request_id, .. }
            | WireMessage::SwitchAgentProvider { request_id, .. } => Some(*request_id),
            WireMessage::UpdateAgent(req) => Some(req.request_id),
            _ => None,
        })
        .collect();
    h.pending_config_guards.retain(|_, guard| {
        (queued_config_req_ids.contains(&guard.req_id)
            || h.agent_req_by_req_id.contains_key(&guard.req_id))
            && guard.set_at.elapsed() < PENDING_CONFIG_GUARD_TTL
    });
    let queued_read_req_ids: HashSet<Uuid> = h
        .transient_requests
        .iter()
        .filter_map(|m| match m {
            WireMessage::MarkAgentRead { request_id, .. } => Some(*request_id),
            _ => None,
        })
        .collect();
    h.pending_read_guards.retain(|_, guard| {
        (queued_read_req_ids.contains(&guard.req_id)
            || h.agent_req_by_req_id.contains_key(&guard.req_id))
            && guard.set_at.elapsed() < PENDING_CONFIG_GUARD_TTL
    });

    let queued_queue_removal_req_ids: HashSet<Uuid> = h
        .transient_requests
        .iter()
        .filter_map(|m| match m {
            WireMessage::RemoveQueuedPrompt { request_id, .. } => Some(*request_id),
            _ => None,
        })
        .collect();
    h.pending_queue_removals.retain(|_, list| {
        list.retain(|(req_id, _, _)| {
            queued_queue_removal_req_ids.contains(req_id)
                || h.agent_req_by_req_id.contains_key(req_id)
        });
        !list.is_empty()
    });
    h.pending_permissions.clear();
    h.applied_workspace_scripts_request_ids.clear();
}
