use super::{OhosCoreFacade, parse_effort_opt, parse_mode_str};
use crate::dto::OhosUpdateAgentPayload;
use orbit_client_core::app_core::TimelineItemView;
use orbit_client_core::contract::{
    AgentStageDeltaRequest, AgentStagePrependRequest, ForkAgentRequest, RenderDiagramRequest,
};
use orbit_client_core::diagram::{
    DiagramKind, detect_diagram_kind as core_detect_diagram_kind,
    render_diagram as core_render_diagram,
};
use orbit_client_core::export::ExportOptions;
use orbit_client_core::stage::{StageTurnView, TurnLiveSegmentView, describe_tool_step};
use orbit_protocol::ToolCallDetail;

fn truncate_utf8_prefix_str(raw: &mut String, max_bytes: usize) {
    if raw.len() > max_bytes {
        let mut cut = max_bytes;
        while cut > 0 && !raw.is_char_boundary(cut) {
            cut -= 1;
        }
        raw.truncate(cut);
        raw.push_str("\n... (truncated)");
    }
}

fn truncate_utf8_tail_str(raw: &mut String, max_bytes: usize) {
    if raw.len() > max_bytes {
        let mut cut = raw.len().saturating_sub(max_bytes);
        while cut < raw.len() && !raw.is_char_boundary(cut) {
            cut += 1;
        }
        *raw = format!("... (truncated)\n{}", &raw[cut..]);
    }
}

fn slim_ohos_timeline_item(item: &mut TimelineItemView) {
    if let TimelineItemView::ToolCall {
        detail, diff_files, ..
    } = item
    {
        if !diff_files.is_empty() {
            // `StageToolRow` renders at most 16 mini-diff preview lines and does not consume
            // diff syntax tokens; full diffs remain available on demand via `getToolCallDiffJson`.
            let mut remaining = 16usize;
            for df in diff_files.iter_mut() {
                if df.lines.len() > remaining {
                    df.lines.truncate(remaining);
                }
                for ln in df.lines.iter_mut() {
                    ln.tokens.clear();
                }
                remaining = remaining.saturating_sub(df.lines.len());
            }
            if let ToolCallDetail::FileEdit { unified_diff, .. } = detail {
                *unified_diff = None;
            }
        }
        match detail {
            ToolCallDetail::Shell { output_preview, .. } => {
                if let Some(raw) = output_preview.as_mut() {
                    truncate_utf8_tail_str(raw, 2048);
                }
            }
            ToolCallDetail::Generic { arguments_json, .. } => {
                truncate_utf8_prefix_str(arguments_json, 1024);
            }
            ToolCallDetail::FileEdit { unified_diff, .. } => {
                if let Some(raw) = unified_diff.as_mut() {
                    truncate_utf8_prefix_str(raw, 2048);
                }
            }
            _ => {}
        }
    }
}

fn compact_stage_turn_for_ohos(turn: &mut StageTurnView) {
    let had_segments = !turn.live_segments.is_empty() || turn.display_segments.is_some();
    if let Some(ds) = turn.display_segments.take() {
        turn.live_segments = ds;
    }
    if had_segments {
        // Every visible step & reply is already in `live_segments` (and `footer_reply_text` is
        // precomputed by Rust). Clearing the duplicate projections cuts per-turn wire JSON by
        // ~50-65% while ArkTS view models fall back seamlessly to `displaySegments`.
        turn.folded_steps.clear();
        turn.terminal_reply = None;
        turn.last_assistant_reply = None;
    }
    for seg in turn.live_segments.iter_mut() {
        match seg {
            TurnLiveSegmentView::StepGroup { items, .. } => {
                for item in items.iter_mut() {
                    slim_ohos_timeline_item(item);
                }
            }
            TurnLiveSegmentView::AssistantMessage { item, .. }
            | TurnLiveSegmentView::AgentMessage { item, .. }
            | TurnLiveSegmentView::Notice { item, .. } => {
                slim_ohos_timeline_item(item);
            }
            TurnLiveSegmentView::Compaction { .. } | TurnLiveSegmentView::Wakeup { .. } => {}
        }
    }
}

impl OhosCoreFacade {
    pub fn agent_stage_turns_slice_json(
        &self,
        host_id: &str,
        agent_id: &str,
        start_turn_index: u32,
        count: u32,
    ) -> Result<String, String> {
        let mut turns = self.inner.agent_stage_turns_slice(
            host_id,
            agent_id,
            start_turn_index as usize,
            count as usize,
        );
        for turn in turns.iter_mut() {
            compact_stage_turn_for_ohos(turn);
        }
        serde_json::to_string(&turns).map_err(|error| error.to_string())
    }

    pub fn export_agent_transcript_json(
        &self,
        host_id: &str,
        agent_id: &str,
        options_json: &str,
    ) -> Result<String, String> {
        let opts: ExportOptions = if options_json.trim().is_empty() {
            ExportOptions::default()
        } else {
            serde_json::from_str(options_json).map_err(|e| e.to_string())?
        };
        let exported = self
            .inner
            .export_agent_transcript(host_id, agent_id, &opts)?;
        serde_json::to_string(&exported).map_err(|e| e.to_string())
    }

    pub fn list_agent_code_blocks_json(
        &self,
        host_id: &str,
        agent_id: &str,
    ) -> Result<String, String> {
        let blocks = self.inner.list_agent_code_blocks(host_id, agent_id)?;
        serde_json::to_string(&blocks).map_err(|e| e.to_string())
    }

    /// Play a performance recording through the existing event and delta-pull API.
    pub fn debug_replay_stage_deltas_json(
        &self,
        host_id: &str,
        agent_id: &str,
        frames_json: &str,
    ) -> Result<(), String> {
        #[cfg(feature = "perf-hooks")]
        {
            crate::replay::Replay::start(&self.replay, host_id, agent_id, frames_json)
        }
        #[cfg(not(feature = "perf-hooks"))]
        {
            let _ = (host_id, agent_id, frames_json);
            Err("perf hooks disabled".into())
        }
    }

    #[cfg(feature = "perf-hooks")]
    fn replay_delta_json(&self, req: &AgentStageDeltaRequest) -> Result<Option<String>, String> {
        let delta = self.replay.lock().map_err(|e| e.to_string())?.delta(req);
        delta
            .as_ref()
            .map(serde_json::to_string)
            .transpose()
            .map_err(|e| e.to_string())
    }

    pub fn agent_stage_delta_by_request_json(&self, req_json: &str) -> Result<String, String> {
        let req: AgentStageDeltaRequest =
            serde_json::from_str(req_json).map_err(|e| e.to_string())?;
        #[cfg(feature = "perf-hooks")]
        if let Some(json) = self.replay_delta_json(&req)? {
            return Ok(json);
        }
        let mut delta = self.inner.agent_stage_delta_by_request(&req);
        for turn in delta.changed_turns.iter_mut() {
            compact_stage_turn_for_ohos(turn);
        }
        serde_json::to_string(&delta).map_err(|e| e.to_string())
    }

    pub fn agent_stage_prepend_delta_json(&self, req_json: &str) -> Result<String, String> {
        let req: AgentStagePrependRequest =
            serde_json::from_str(req_json).map_err(|e| e.to_string())?;
        let mut delta = self.inner.agent_stage_prepend_delta(&req);
        for turn in delta.prepended_turns.iter_mut() {
            compact_stage_turn_for_ohos(turn);
        }
        for turn in delta.tail_changed_turns.iter_mut() {
            compact_stage_turn_for_ohos(turn);
        }
        serde_json::to_string(&delta).map_err(|e| e.to_string())
    }

    pub fn agent_stage_json(&self, host_id: &str, agent_id: &str) -> Result<String, String> {
        serde_json::to_string(&self.inner.agent_stage(host_id, agent_id)).map_err(|e| e.to_string())
    }

    pub fn agent_stage_delta_json(
        &self,
        host_id: &str,
        agent_id: &str,
        since_revision: u64,
    ) -> Result<String, String> {
        #[cfg(feature = "perf-hooks")]
        if let Some(json) = self.replay_delta_json(&AgentStageDeltaRequest {
            host_id: host_id.into(),
            agent_id: agent_id.into(),
            since_revision,
            ..Default::default()
        })? {
            return Ok(json);
        }
        serde_json::to_string(
            &self
                .inner
                .agent_stage_delta(host_id, agent_id, since_revision),
        )
        .map_err(|e| e.to_string())
    }

    pub fn agent_timeline_json(&self, host_id: &str, agent_id: &str) -> Result<String, String> {
        serde_json::to_string(&self.inner.agent_timeline(host_id, agent_id))
            .map_err(|e| e.to_string())
    }

    pub fn agent_timeline_delta_json(
        &self,
        host_id: &str,
        agent_id: &str,
        since_seq: u64,
    ) -> Result<String, String> {
        serde_json::to_string(
            &self
                .inner
                .agent_timeline_delta(host_id, agent_id, since_seq),
        )
        .map_err(|e| e.to_string())
    }

    pub fn describe_tool_item_json(
        &self,
        item_json: &str,
        cwd: Option<&str>,
    ) -> Result<Option<String>, String> {
        let item: TimelineItemView = serde_json::from_str(item_json).map_err(|e| e.to_string())?;
        match describe_tool_step(&item, cwd) {
            Some(desc) => serde_json::to_string(&desc)
                .map(Some)
                .map_err(|e| e.to_string()),
            None => Ok(None),
        }
    }

    pub fn open_agent_timeline(&self, host_id: &str, agent_id: &str) {
        self.inner.open_agent_timeline(host_id, agent_id);
    }

    pub fn prewarm_agent_timeline(
        &self,
        host_id: &str,
        agent_id: &str,
        fetch_remote: bool,
        warm_stage_cache: bool,
    ) -> bool {
        self.inner
            .prewarm_agent_timeline(host_id, agent_id, fetch_remote, warm_stage_cache)
    }

    pub fn load_older_agent_timeline(
        &self,
        host_id: &str,
        agent_id: &str,
        limit_events: u32,
    ) -> bool {
        self.inner
            .load_older_agent_timeline(host_id, agent_id, limit_events)
    }

    pub fn interrupt_agent(&self, host_id: &str, agent_id: &str) {
        self.inner.interrupt_agent(host_id, agent_id);
    }

    pub fn interrupt_agent_and_continue(&self, host_id: &str, agent_id: &str) {
        self.inner.interrupt_agent_and_continue(host_id, agent_id);
    }

    pub fn archive_agent(&self, host_id: &str, agent_id: &str) {
        self.inner.archive_agent(host_id, agent_id);
    }

    pub fn unarchive_agent(&self, host_id: &str, agent_id: &str) {
        self.inner.unarchive_agent(host_id, agent_id);
    }

    pub fn delete_agent(&self, host_id: &str, agent_id: &str) {
        self.inner.delete_agent(host_id, agent_id);
    }

    pub fn rewind_agent_json(
        &self,
        host_id: &str,
        agent_id: &str,
        to_before_seq: u64,
        restore_files: bool,
    ) -> Result<String, String> {
        let res =
            self.inner
                .rewind_agent_blocking(host_id, agent_id, to_before_seq, restore_files)?;
        serde_json::to_string(&res).map_err(|e| e.to_string())
    }

    pub fn fork_agent_json(&self, req_json: &str) -> Result<String, String> {
        let req: ForkAgentRequest =
            serde_json::from_str(req_json).map_err(|e| format!("invalid ForkAgentRequest: {e}"))?;
        let res = self.inner.fork_agent_blocking(req)?;
        serde_json::to_string(&res).map_err(|e| e.to_string())
    }

    pub fn detect_diagram_kind(&self, language: &str, source: &str) -> Option<String> {
        core_detect_diagram_kind(language, source).map(|kind| match kind {
            DiagramKind::Mermaid => "mermaid".to_string(),
            DiagramKind::Svg => "svg".to_string(),
            DiagramKind::Graphviz => "graphviz".to_string(),
        })
    }

    pub fn render_diagram_json(&self, req_json: &str) -> Result<String, String> {
        let req: RenderDiagramRequest =
            serde_json::from_str(req_json).map_err(|e| e.to_string())?;
        let rendered = core_render_diagram(&req);
        serde_json::to_string(&rendered).map_err(|e| e.to_string())
    }

    pub fn parse_markdown_preview_json(
        &self,
        markdown: &str,
        streaming: bool,
    ) -> Result<String, String> {
        serde_json::to_string(&orbit_client_core::render::parse_markdown_blocks(
            markdown, streaming,
        ))
        .map_err(|e| e.to_string())
    }

    pub fn detach_agent(&self, host_id: String, agent_id: String) {
        self.inner.detach_agent(&host_id, &agent_id);
    }

    pub fn summarize_agent(&self, host_id: String, agent_id: String) {
        self.inner.summarize_agent(&host_id, &agent_id);
    }

    pub fn list_provider_subagents(&self, host_id: String, parent_agent_id: String) {
        self.inner
            .list_provider_subagents(&host_id, &parent_agent_id);
    }

    pub fn open_provider_subagent_timeline(
        &self,
        host_id: String,
        parent_agent_id: String,
        subagent_id: String,
    ) {
        self.inner
            .open_provider_subagent_timeline(&host_id, &parent_agent_id, &subagent_id);
    }

    pub fn prewarm_provider_subagent_timeline(
        &self,
        host_id: String,
        parent_agent_id: String,
        subagent_id: String,
        only_if_empty: bool,
    ) -> bool {
        self.inner.prewarm_provider_subagent_timeline(
            &host_id,
            &parent_agent_id,
            &subagent_id,
            only_if_empty,
        )
    }

    pub fn provider_subagent_timeline_json(
        &self,
        host_id: String,
        parent_agent_id: String,
        subagent_id: String,
    ) -> Result<String, String> {
        serde_json::to_string(&self.inner.provider_subagent_timeline(
            &host_id,
            &parent_agent_id,
            &subagent_id,
        ))
        .map_err(|e| e.to_string())
    }

    pub fn provider_subagent_turns_json(
        &self,
        host_id: String,
        parent_agent_id: String,
        subagent_id: String,
        fallback_prompt: Option<String>,
    ) -> Result<String, String> {
        let mut turns = self.inner.provider_subagent_turns(
            &host_id,
            &parent_agent_id,
            &subagent_id,
            fallback_prompt.as_deref(),
        );
        for turn in turns.iter_mut() {
            compact_stage_turn_for_ohos(turn);
        }
        serde_json::to_string(&turns).map_err(|e| e.to_string())
    }

    pub fn rewind_agent_request_json(&self, req_json: String) -> Result<String, String> {
        let r: orbit_client_core::contract::RewindAgentRequest =
            serde_json::from_str(&req_json).map_err(|e| e.to_string())?;
        self.rewind_agent_json(&r.host_id, &r.agent_id, r.to_before_seq, r.restore_files)
    }

    pub fn compact_agent_context_json(&self, host_id: &str, agent_id: &str) -> Result<(), String> {
        self.inner
            .run_mobile_rpc(self.inner.compact_agent_context(host_id, agent_id))
    }

    pub fn get_context_occupancy_json(
        &self,
        host_id: &str,
        agent_id: &str,
    ) -> Result<String, String> {
        let breakdown = self
            .inner
            .run_mobile_rpc(self.inner.get_context_occupancy_on_host(host_id, agent_id))?;
        serde_json::to_string(&breakdown).map_err(|e| e.to_string())
    }

    pub fn preview_rewind_agent_json(
        &self,
        host_id: &str,
        agent_id: &str,
        to_seq: u64,
    ) -> Result<String, String> {
        let preview = self.inner.run_mobile_rpc(
            self.inner
                .preview_rewind_agent_on_host(host_id, agent_id, to_seq),
        )?;
        serde_json::to_string(&preview).map_err(|e| e.to_string())
    }

    pub fn update_agent_json(&self, req_json: &str) -> Result<(), String> {
        let payload: OhosUpdateAgentPayload = serde_json::from_str(req_json)
            .map_err(|e| format!("invalid update_agent payload: {e}"))?;
        let effort = parse_effort_opt(payload.effort.as_deref());
        let mode = payload.mode.as_deref().map(parse_mode_str);
        self.inner.update_agent_full(
            &payload.host_id,
            &payload.agent_id,
            payload.title,
            payload.model,
            effort,
            payload.fast_mode,
            mode,
            payload.labels,
            payload.handle,
        );
        Ok(())
    }
}
