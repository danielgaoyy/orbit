use super::{
    OhosCoreFacade, from_json, from_json_ctx, parse_effort_opt, parse_mode_str, to_json,
    to_json_res,
};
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
    let TimelineItemView::ToolCall {
        detail, diff_files, ..
    } = item
    else {
        return;
    };
    if !diff_files.is_empty() {
        // `StageToolRow` renders at most 16 mini-diff preview lines and does not consume
        // diff syntax tokens; full diffs remain available on demand via `getToolCallDiffJson`.
        let mut remaining = 16usize;
        for df in diff_files.iter_mut() {
            let lines = std::sync::Arc::make_mut(&mut df.lines);
            lines.truncate(remaining);
            for ln in lines.iter_mut() {
                ln.tokens.clear();
            }
            remaining = remaining.saturating_sub(lines.len());
        }
        if let ToolCallDetail::FileEdit { unified_diff, .. } = detail {
            *unified_diff = None;
        }
    }
    match detail {
        ToolCallDetail::Shell {
            output_preview: Some(raw),
            ..
        } => truncate_utf8_tail_str(raw, 2048),
        ToolCallDetail::Generic { arguments_json, .. } => {
            truncate_utf8_prefix_str(arguments_json, 1024);
        }
        ToolCallDetail::FileEdit {
            unified_diff: Some(raw),
            ..
        } => truncate_utf8_prefix_str(raw, 2048),
        _ => {}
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
                items.iter_mut().for_each(slim_ohos_timeline_item);
            }
            TurnLiveSegmentView::AssistantMessage { item, .. }
            | TurnLiveSegmentView::AgentMessage { item, .. }
            | TurnLiveSegmentView::Notice { item, .. } => slim_ohos_timeline_item(item),
            TurnLiveSegmentView::Compaction { .. } | TurnLiveSegmentView::Wakeup { .. } => {}
        }
    }
}

fn compact_turns_to_json(mut turns: Vec<StageTurnView>) -> Result<String, String> {
    turns.iter_mut().for_each(compact_stage_turn_for_ohos);
    to_json(&turns)
}

impl OhosCoreFacade {
    ohos_sync_json! {
        pub fn agent_stage_json(&self, host_id: &str, agent_id: &str) =>
            self.inner.agent_stage(host_id, agent_id);
        pub fn agent_timeline_json(&self, host_id: &str, agent_id: &str) =>
            self.inner.agent_timeline(host_id, agent_id);
        pub fn agent_timeline_delta_json(&self, host_id: &str, agent_id: &str, since_seq: u64) =>
            self.inner.agent_timeline_delta(host_id, agent_id, since_seq);
        pub fn parse_markdown_preview_json(&self, markdown: &str, streaming: bool) =>
            orbit_client_core::render::parse_markdown_blocks(markdown, streaming);
        pub fn provider_subagent_timeline_json(&self, host_id: String, parent_agent_id: String, subagent_id: String) =>
            self.inner.provider_subagent_timeline(&host_id, &parent_agent_id, &subagent_id);
    }

    ohos_res_json! {
        pub fn list_agent_code_blocks_json(&self, host_id: &str, agent_id: &str) =>
            self.inner.list_agent_code_blocks(host_id, agent_id);
        pub fn rewind_agent_json(&self, host_id: &str, agent_id: &str, to_before_seq: u64, restore_files: bool) =>
            self.inner.rewind_agent_blocking(host_id, agent_id, to_before_seq, restore_files);
    }

    ohos_req_blocking_json! {
        pub fn fork_agent_json(&self, req_json: &str): ForkAgentRequest, "ForkAgentRequest" =>
            |req| self.inner.fork_agent_blocking(req);
    }

    ohos_rpc_json! {
        pub fn get_context_occupancy_json(&self, host_id: &str, agent_id: &str) =>
            self.inner.get_context_occupancy_on_host(host_id, agent_id);
        pub fn preview_rewind_agent_json(&self, host_id: &str, agent_id: &str, to_seq: u64) =>
            self.inner.preview_rewind_agent_on_host(host_id, agent_id, to_seq);
    }

    ohos_forward! {
        pub fn open_agent_timeline(&self, host_id: &str, agent_id: &str) =>
            self.inner.open_agent_timeline(host_id, agent_id);
        pub fn prewarm_agent_timeline(&self, host_id: &str, agent_id: &str, fetch_remote: bool, warm_stage_cache: bool) -> bool =>
            self.inner.prewarm_agent_timeline(host_id, agent_id, fetch_remote, warm_stage_cache);
        pub fn load_older_agent_timeline(&self, host_id: &str, agent_id: &str, limit_events: u32) -> bool =>
            self.inner.load_older_agent_timeline(host_id, agent_id, limit_events);
        pub fn interrupt_agent(&self, host_id: &str, agent_id: &str) => self.inner.interrupt_agent(host_id, agent_id);
        pub fn interrupt_agent_and_continue(&self, host_id: &str, agent_id: &str) =>
            self.inner.interrupt_agent_and_continue(host_id, agent_id);
        pub fn archive_agent(&self, host_id: &str, agent_id: &str) => self.inner.archive_agent(host_id, agent_id);
        pub fn unarchive_agent(&self, host_id: &str, agent_id: &str) => self.inner.unarchive_agent(host_id, agent_id);
        pub fn delete_agent(&self, host_id: &str, agent_id: &str) => self.inner.delete_agent(host_id, agent_id);
        pub fn detach_agent(&self, host_id: String, agent_id: String) => self.inner.detach_agent(&host_id, &agent_id);
        pub fn summarize_agent(&self, host_id: String, agent_id: String) => self.inner.summarize_agent(&host_id, &agent_id);
        pub fn list_provider_subagents(&self, host_id: String, parent_agent_id: String) =>
            self.inner.list_provider_subagents(&host_id, &parent_agent_id);
        pub fn open_provider_subagent_timeline(&self, host_id: String, parent_agent_id: String, subagent_id: String) =>
            self.inner.open_provider_subagent_timeline(&host_id, &parent_agent_id, &subagent_id);
        pub fn prewarm_provider_subagent_timeline(&self, host_id: String, parent_agent_id: String, subagent_id: String, only_if_empty: bool) -> bool =>
            self.inner.prewarm_provider_subagent_timeline(&host_id, &parent_agent_id, &subagent_id, only_if_empty);
        pub fn compact_agent_context_json(&self, host_id: &str, agent_id: &str) -> Result<(), String> =>
            self.inner.run_mobile_rpc(self.inner.compact_agent_context(host_id, agent_id));
        pub fn restart_agent_runtime_json(&self, host_id: &str, agent_id: &str) -> Result<(), String> =>
            self.inner.run_mobile_rpc(self.inner.restart_agent_runtime(host_id, agent_id));
    }

    pub fn agent_stage_turns_slice_json(
        &self,
        host_id: &str,
        agent_id: &str,
        start_turn_index: u32,
        count: u32,
    ) -> Result<String, String> {
        compact_turns_to_json(self.inner.agent_stage_turns_slice_for_mobile(
            host_id,
            agent_id,
            start_turn_index as usize,
            count as usize,
        ))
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
            from_json(options_json)?
        };
        to_json_res(self.inner.export_agent_transcript(host_id, agent_id, &opts))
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
        self.replay
            .lock()
            .map_err(|e| e.to_string())?
            .delta(req)
            .as_ref()
            .map(to_json)
            .transpose()
    }

    pub fn agent_stage_delta_by_request_json(&self, req_json: &str) -> Result<String, String> {
        let req: AgentStageDeltaRequest = from_json(req_json)?;
        #[cfg(feature = "perf-hooks")]
        if let Some(json) = self.replay_delta_json(&req)? {
            return Ok(json);
        }
        let mut delta = self.inner.agent_stage_delta_by_request_for_mobile(&req);
        delta
            .changed_turns
            .iter_mut()
            .for_each(compact_stage_turn_for_ohos);
        to_json(&delta)
    }

    pub fn agent_stage_prepend_delta_json(&self, req_json: &str) -> Result<String, String> {
        let req: AgentStagePrependRequest = from_json(req_json)?;
        let mut delta = self.inner.agent_stage_prepend_delta_for_mobile(&req);
        delta
            .prepended_turns
            .iter_mut()
            .chain(delta.tail_changed_turns.iter_mut())
            .for_each(compact_stage_turn_for_ohos);
        to_json(&delta)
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
        to_json(
            &self
                .inner
                .agent_stage_delta(host_id, agent_id, since_revision),
        )
    }

    pub fn describe_tool_item_json(
        &self,
        item_json: &str,
        cwd: Option<&str>,
    ) -> Result<Option<String>, String> {
        let item: TimelineItemView = from_json(item_json)?;
        describe_tool_step(&item, cwd)
            .map(|d| to_json(&d))
            .transpose()
    }

    pub fn detect_diagram_kind(&self, language: &str, source: &str) -> Option<String> {
        core_detect_diagram_kind(language, source).map(|kind| {
            match kind {
                DiagramKind::Mermaid => "mermaid",
                DiagramKind::Svg => "svg",
                DiagramKind::Graphviz => "graphviz",
            }
            .to_string()
        })
    }

    pub fn render_diagram_json(&self, req_json: &str) -> Result<String, String> {
        let req: RenderDiagramRequest = from_json(req_json)?;
        to_json(&core_render_diagram(&req))
    }

    pub fn provider_subagent_turns_json(
        &self,
        host_id: String,
        parent_agent_id: String,
        subagent_id: String,
        fallback_prompt: Option<String>,
    ) -> Result<String, String> {
        compact_turns_to_json(self.inner.provider_subagent_turns(
            &host_id,
            &parent_agent_id,
            &subagent_id,
            fallback_prompt.as_deref(),
        ))
    }

    pub fn rewind_agent_request_json(&self, req_json: String) -> Result<String, String> {
        let r: orbit_client_core::contract::RewindAgentRequest = from_json(&req_json)?;
        to_json_res(self.inner.run_mobile_rpc(self.inner.rewind_agent_on_host(
            &r.host_id,
            &r.agent_id,
            r.to_before_seq,
            r.restore_files,
            r.restore_paths,
        )))
    }

    pub fn update_agent_json(&self, req_json: &str) -> Result<(), String> {
        let payload: OhosUpdateAgentPayload = from_json_ctx(req_json, "update_agent payload")?;
        self.inner.update_agent_full(
            &payload.host_id,
            &payload.agent_id,
            payload.title,
            payload.model,
            parse_effort_opt(payload.effort.as_deref()),
            payload.fast_mode,
            payload.mode.as_deref().map(parse_mode_str),
            payload.labels,
            payload.handle,
        );
        Ok(())
    }
}
