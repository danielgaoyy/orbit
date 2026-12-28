//! Read full stages, incremental windows and prepended history from the same cached projection.

use super::*;

enum DeltaWindow {
    /// Desktop reports absolute replacement indices. The limit only caps a reset.
    Absolute { tail_limit: Option<usize> },
    /// Mobile reports replacements relative to the client's loaded window.
    Relative {
        limit: usize,
        previous_start: Option<usize>,
    },
}

struct TailPatchHint<'a> {
    turn_key: &'a str,
    live_count: u32,
    display_count: Option<u32>,
}

struct StageDeltaQuery<'a> {
    since_revision: u64,
    since_aux_revision: Option<u64>,
    window: DeltaWindow,
    mode: stage::StageTurnCloneMode,
    tail_hint: Option<&'a TailPatchHint<'a>>,
}

impl CachedAgentStage {
    fn resolve_tail_segment_patch(
        &self,
        since_revision: u64,
        hint: &TailPatchHint<'_>,
        tail_turn: &stage::StageTurnView,
    ) -> Option<stage::StageTailSegmentPatchView> {
        if since_revision == 0
            || since_revision >= self.stage_revision
            || self.turns.is_empty()
            || tail_turn.key != hint.turn_key
        {
            return None;
        }
        let tail_idx = self.turns.len() - 1;
        let mut min_live_keep = usize::MAX;
        let mut min_disp_keep: Option<usize> = None;
        let mut expect_disp = tail_turn.display_segments.is_some();
        if expect_disp != hint.display_count.is_some() {
            return None;
        }
        let mut all_opening_unchanged = true;
        let mut matched_any = false;

        for &(rev, changed_idx) in &self.delta_history {
            if rev <= since_revision || changed_idx >= self.turns.len() {
                continue;
            }
            if changed_idx != tail_idx {
                return None;
            }
            let rec = self
                .tail_segment_history
                .iter()
                .find(|r| r.revision == rev)?;
            if rec.turn_key != hint.turn_key {
                return None;
            }
            if !matched_any
                && (rec.prev_live_count != hint.live_count as usize
                    || rec.prev_display_count != hint.display_count.map(|c| c as usize))
            {
                return None;
            }
            min_live_keep = min_live_keep.min(rec.keep_live_prefix);
            match (expect_disp, rec.keep_display_prefix) {
                (false, None) => {}
                (true, Some(dk)) => {
                    min_disp_keep = Some(min_disp_keep.map_or(dk, |cur| cur.min(dk)));
                }
                _ => {
                    expect_disp = false;
                    let _ = expect_disp;
                    return None;
                }
            }
            all_opening_unchanged &= rec.opening_items_unchanged;
            matched_any = true;
        }

        if !matched_any || min_live_keep == 0 || min_live_keep == usize::MAX {
            return None;
        }
        if min_live_keep > hint.live_count as usize || min_live_keep > tail_turn.live_segments.len()
        {
            return None;
        }
        let resolved_disp_keep = match (
            &tail_turn.display_segments,
            hint.display_count,
            min_disp_keep,
        ) {
            (None, None, None) => None,
            (Some(cur_ds), Some(hint_ds), Some(dk)) => {
                if dk == 0 || dk > hint_ds as usize || dk > cur_ds.len() {
                    return None;
                }
                Some(dk as u32)
            }
            _ => return None,
        };

        Some(stage::StageTailSegmentPatchView {
            turn_key: tail_turn.key.clone(),
            keep_live_prefix: min_live_keep as u32,
            keep_display_prefix: resolved_disp_keep,
            preserve_opening_items: all_opening_unchanged,
        })
    }

    fn active_turn_key(&self, agent: Option<&AgentCardView>) -> Option<String> {
        stage::resolve_active_turn_key_borrowed(
            &self.turns,
            agent,
            &self.pending_permissions,
            &self.pending_questions,
        )
    }

    // A reused turn can shift when older history arrives. Stamp the outgoing copy only.
    fn indexed_turns_with_mode(
        &self,
        range: std::ops::Range<usize>,
        mode: stage::StageTurnCloneMode,
    ) -> Vec<StageTurnView> {
        self.turns
            .iter()
            .enumerate()
            .take(range.end)
            .skip(range.start)
            .map(|(idx, turn)| turn.clone_indexed_with_mode(idx as u32, mode))
            .collect()
    }

    fn needs_reset(&self, since: u64) -> bool {
        since == 0
            || since > self.stage_revision
            || since < self.last_reset_revision
            || since < self.history_floor_revision
    }

    fn first_changed_turn(&self, since: u64) -> usize {
        let total = self.turns.len();
        if since == self.stage_revision {
            return total;
        }
        self.delta_history
            .iter()
            .filter(|(rev, _)| *rev > since)
            .map(|(_, idx)| *idx)
            .min()
            .unwrap_or(total)
            .min(total)
    }
}

impl OrbitAppCore {
    fn stage_history(&self, host_id: &str, agent_id: &str) -> Option<(u64, bool)> {
        let guard = self.hosts.read().ok()?;
        let host = guard.get(host_id)?;
        let oldest = host.timelines.get(agent_id).map_or(0, |tl| tl.min_seq);
        Some((oldest, host.effective_timeline_has_older(agent_id, oldest)))
    }

    fn apply_foreground_trailing_anchor(
        turns: &mut [stage::StageTurnView],
        active_turn_key: Option<&str>,
        agent: Option<&AgentCardView>,
    ) {
        let Some(fg_ms) = agent.and_then(|a| {
            a.is_foreground_running
                .then_some(a.foreground_started_at_ms)
                .flatten()
        }) else {
            return;
        };
        if let Some(key) = active_turn_key {
            if let Some(target) = turns.iter_mut().find(|t| t.key == key) {
                target.trailing_activity_started_at_ms = Some(fg_ms);
            }
        } else if let Some(last) = turns.last_mut() {
            last.trailing_activity_started_at_ms = Some(fg_ms);
        }
    }

    pub fn agent_stage(&self, host_id: &str, agent_id: &str) -> stage::AgentStageView {
        self.agent_stage_with_mode(host_id, agent_id, stage::StageTurnCloneMode::Full)
    }

    pub fn agent_stage_for_mobile(&self, host_id: &str, agent_id: &str) -> stage::AgentStageView {
        self.agent_stage_with_mode(
            host_id,
            agent_id,
            stage::StageTurnCloneMode::MobileSegmented,
        )
    }

    fn agent_stage_with_mode(
        &self,
        host_id: &str,
        agent_id: &str,
        mode: stage::StageTurnCloneMode,
    ) -> stage::AgentStageView {
        self.ensure_stage_fresh_and_read(host_id, agent_id, |agent, cached| match cached {
            Some(c) => {
                let active_turn_key = c.active_turn_key(agent);
                let mut turns = c.indexed_turns_with_mode(0..c.turns.len(), mode);
                Self::apply_foreground_trailing_anchor(
                    &mut turns,
                    active_turn_key.as_deref(),
                    agent,
                );
                stage::AgentStageView {
                    revision: c.stage_revision,
                    host_id: host_id.to_string(),
                    agent: agent.cloned(),
                    turns,
                    pending_permissions: (*c.pending_permissions).clone(),
                    pending_questions: (*c.pending_questions).clone(),
                    pending_plan_approval: (*c.pending_plan_approval).clone(),
                    session_turn_diffs: (*c.session_turn_diffs).clone(),
                    insights: (*c.insights).clone(),
                    latest_seq: c.latest_seq,
                }
            }
            None => stage::AgentStageView {
                revision: 0,
                host_id: host_id.to_string(),
                agent: agent.cloned(),
                turns: Vec::new(),
                pending_permissions: Vec::new(),
                pending_questions: Vec::new(),
                pending_plan_approval: None,
                session_turn_diffs: Vec::new(),
                insights: stage::SessionInsightsView::default(),
                latest_seq: agent.map(|a| a.latest_seq).unwrap_or(0),
            },
        })
    }

    pub fn agent_stage_delta(
        &self,
        host_id: &str,
        agent_id: &str,
        since_revision: u64,
    ) -> stage::AgentStageDeltaView {
        self.agent_stage_delta_with_options(host_id, agent_id, since_revision, None, None)
    }

    pub fn agent_stage_delta_for_mobile(
        &self,
        host_id: &str,
        agent_id: &str,
        since_revision: u64,
    ) -> stage::AgentStageDeltaView {
        self.read_stage_delta(
            host_id,
            agent_id,
            StageDeltaQuery {
                since_revision,
                since_aux_revision: None,
                window: DeltaWindow::Absolute { tail_limit: None },
                mode: stage::StageTurnCloneMode::MobileSegmented,
                tail_hint: None,
            },
        )
    }

    pub fn agent_stage_delta_with_aux(
        &self,
        host_id: &str,
        agent_id: &str,
        since_revision: u64,
        since_aux_revision: Option<u64>,
    ) -> stage::AgentStageDeltaView {
        self.agent_stage_delta_with_options(
            host_id,
            agent_id,
            since_revision,
            since_aux_revision,
            None,
        )
    }

    pub fn agent_stage_delta_with_aux_for_mobile(
        &self,
        host_id: &str,
        agent_id: &str,
        since_revision: u64,
        since_aux_revision: Option<u64>,
    ) -> stage::AgentStageDeltaView {
        self.read_stage_delta(
            host_id,
            agent_id,
            StageDeltaQuery {
                since_revision,
                since_aux_revision,
                window: DeltaWindow::Absolute { tail_limit: None },
                mode: stage::StageTurnCloneMode::MobileSegmented,
                tail_hint: None,
            },
        )
    }

    pub fn agent_stage_delta_with_options(
        &self,
        host_id: &str,
        agent_id: &str,
        since_revision: u64,
        since_aux_revision: Option<u64>,
        tail_turn_limit: Option<usize>,
    ) -> stage::AgentStageDeltaView {
        self.read_stage_delta(
            host_id,
            agent_id,
            StageDeltaQuery {
                since_revision,
                since_aux_revision,
                window: DeltaWindow::Absolute {
                    tail_limit: tail_turn_limit.filter(|&n| n > 0),
                },
                mode: stage::StageTurnCloneMode::Full,
                tail_hint: None,
            },
        )
    }

    pub fn agent_stage_delta_for_desktop(
        &self,
        host_id: &str,
        agent_id: &str,
        since_revision: u64,
        since_aux_revision: Option<u64>,
        tail_turn_limit: Option<usize>,
    ) -> stage::AgentStageDeltaView {
        self.agent_stage_delta_for_desktop_with_tail_hint(
            host_id,
            agent_id,
            since_revision,
            since_aux_revision,
            tail_turn_limit,
            None,
            None,
            None,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn agent_stage_delta_for_desktop_with_tail_hint(
        &self,
        host_id: &str,
        agent_id: &str,
        since_revision: u64,
        since_aux_revision: Option<u64>,
        tail_turn_limit: Option<usize>,
        known_tail_turn_key: Option<&str>,
        known_tail_live_segment_count: Option<u32>,
        known_tail_display_segment_count: Option<u32>,
    ) -> stage::AgentStageDeltaView {
        let hint =
            known_tail_turn_key
                .zip(known_tail_live_segment_count)
                .map(|(turn_key, live_count)| TailPatchHint {
                    turn_key,
                    live_count,
                    display_count: known_tail_display_segment_count,
                });
        self.read_stage_delta(
            host_id,
            agent_id,
            StageDeltaQuery {
                since_revision,
                since_aux_revision,
                window: DeltaWindow::Absolute {
                    tail_limit: tail_turn_limit.filter(|&n| n > 0),
                },
                mode: stage::StageTurnCloneMode::DesktopSegmented,
                tail_hint: hint.as_ref(),
            },
        )
    }

    pub fn agent_stage_delta_by_request(
        &self,
        req: &crate::contract::AgentStageDeltaRequest,
    ) -> stage::AgentStageDeltaView {
        let hint = req
            .known_tail_turn_key
            .as_deref()
            .zip(req.known_tail_live_segment_count)
            .map(|(turn_key, live_count)| TailPatchHint {
                turn_key,
                live_count,
                display_count: req.known_tail_display_segment_count,
            });
        self.agent_stage_delta_windowed_with_mode(
            &req.host_id,
            &req.agent_id,
            req.since_revision,
            req.since_aux_revision,
            req.turn_limit,
            req.since_window_start_turn_index,
            stage::StageTurnCloneMode::Full,
            hint.as_ref(),
        )
    }

    pub fn agent_stage_delta_by_request_for_mobile(
        &self,
        req: &crate::contract::AgentStageDeltaRequest,
    ) -> stage::AgentStageDeltaView {
        let hint = req
            .known_tail_turn_key
            .as_deref()
            .zip(req.known_tail_live_segment_count)
            .map(|(turn_key, live_count)| TailPatchHint {
                turn_key,
                live_count,
                display_count: req.known_tail_display_segment_count,
            });
        self.agent_stage_delta_windowed_with_mode(
            &req.host_id,
            &req.agent_id,
            req.since_revision,
            req.since_aux_revision,
            req.turn_limit,
            req.since_window_start_turn_index,
            stage::StageTurnCloneMode::MobileSegmented,
            hint.as_ref(),
        )
    }

    pub fn agent_stage_delta_windowed(
        &self,
        host_id: &str,
        agent_id: &str,
        since_revision: u64,
        since_aux_revision: Option<u64>,
        turn_limit: Option<u32>,
        since_window_start_turn_index: Option<u32>,
    ) -> stage::AgentStageDeltaView {
        self.agent_stage_delta_windowed_with_mode(
            host_id,
            agent_id,
            since_revision,
            since_aux_revision,
            turn_limit,
            since_window_start_turn_index,
            stage::StageTurnCloneMode::Full,
            None,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn agent_stage_delta_windowed_with_mode(
        &self,
        host_id: &str,
        agent_id: &str,
        since_revision: u64,
        since_aux_revision: Option<u64>,
        turn_limit: Option<u32>,
        since_window_start_turn_index: Option<u32>,
        mode: stage::StageTurnCloneMode,
        tail_hint: Option<&TailPatchHint<'_>>,
    ) -> stage::AgentStageDeltaView {
        let Some(limit) = turn_limit.filter(|&n| n > 0) else {
            return self.read_stage_delta(
                host_id,
                agent_id,
                StageDeltaQuery {
                    since_revision,
                    since_aux_revision,
                    window: DeltaWindow::Absolute { tail_limit: None },
                    mode,
                    tail_hint,
                },
            );
        };
        self.read_stage_delta(
            host_id,
            agent_id,
            StageDeltaQuery {
                since_revision,
                since_aux_revision,
                window: DeltaWindow::Relative {
                    limit: limit as usize,
                    previous_start: since_window_start_turn_index.map(|n| n as usize),
                },
                mode,
                tail_hint,
            },
        )
    }

    fn read_stage_delta(
        &self,
        host_id: &str,
        agent_id: &str,
        query: StageDeltaQuery<'_>,
    ) -> stage::AgentStageDeltaView {
        let StageDeltaQuery {
            since_revision,
            since_aux_revision,
            window,
            mode,
            tail_hint,
        } = query;
        let mut delta = self.ensure_stage_fresh_and_read(host_id, agent_id, |agent, cached| {
            let Some(c) = cached else {
                return stage::AgentStageDeltaView {
                    revision: 0,
                    host_id: host_id.to_string(),
                    agent: agent.cloned(),
                    replace_from_turn_index: 0,
                    window_start_turn_index: 0,
                    changed_turns: Vec::new(),
                    total_turn_count: 0,
                    pending_permissions: Vec::new(),
                    pending_questions: Vec::new(),
                    pending_plan_approval: None,
                    session_turn_diffs: Vec::new(),
                    insights: stage::SessionInsightsView::default(),
                    latest_seq: agent.map(|a| a.latest_seq).unwrap_or(0),
                    reset: since_revision > 0,
                    aux_revision: 0,
                    aux_unchanged: false,
                    has_older_turns: false,
                    has_older_history: false,
                    oldest_loaded_seq: 0,
                    active_turn_key: None,
                    tail_segment_patch: None,
                };
            };

            let total = c.turns.len();
            let needs_reset = c.needs_reset(since_revision);
            let (window_start, changed_from, reset) = match window {
                DeltaWindow::Absolute { tail_limit } => {
                    if needs_reset {
                        let start = tail_limit.map_or(0, |limit| total.saturating_sub(limit));
                        (start, start, true)
                    } else {
                        (0, c.first_changed_turn(since_revision), false)
                    }
                }
                DeltaWindow::Relative {
                    limit,
                    previous_start,
                } => {
                    let start = total.saturating_sub(limit);
                    // Keep an expanded client window unless the request widens it again
                    // or an edit precedes its first turn. Initial sync is never a reset.
                    let from = if needs_reset {
                        0
                    } else {
                        c.first_changed_turn(since_revision)
                    };
                    if !needs_reset
                        && let Some(prev) = previous_start
                        && prev <= start
                        && prev <= from
                    {
                        (prev, from, false)
                    } else {
                        (start, start, since_revision > 0)
                    }
                }
            };
            let replace_from = match window {
                DeltaWindow::Absolute { .. } => changed_from,
                DeltaWindow::Relative { .. } => changed_from - window_start,
            };
            let aux_unchanged = !reset && since_aux_revision == Some(c.aux_revision);
            let active_turn_key = c.active_turn_key(agent);
            let tail_segment_patch = if !reset && changed_from + 1 == total {
                tail_hint.and_then(|hint| {
                    c.resolve_tail_segment_patch(since_revision, hint, &c.turns[changed_from])
                })
            } else {
                None
            };
            let mut changed_turns = if let Some(ref patch) = tail_segment_patch {
                vec![c.turns[changed_from].clone_tail_patched_with_mode(
                    changed_from as u32,
                    patch.keep_live_prefix as usize,
                    patch.keep_display_prefix.map(|k| k as usize),
                    patch.preserve_opening_items,
                    mode,
                )]
            } else {
                c.indexed_turns_with_mode(changed_from..total, mode)
            };
            Self::apply_foreground_trailing_anchor(
                &mut changed_turns,
                active_turn_key.as_deref(),
                agent,
            );

            let aux = (!aux_unchanged).then_some(c);
            stage::AgentStageDeltaView {
                revision: c.stage_revision,
                host_id: host_id.to_string(),
                agent: agent.cloned(),
                replace_from_turn_index: replace_from as u32,
                window_start_turn_index: window_start as u32,
                changed_turns,
                total_turn_count: total as u32,
                pending_permissions: aux
                    .map(|c| (*c.pending_permissions).clone())
                    .unwrap_or_default(),
                pending_questions: aux
                    .map(|c| (*c.pending_questions).clone())
                    .unwrap_or_default(),
                pending_plan_approval: aux
                    .map(|c| (*c.pending_plan_approval).clone())
                    .unwrap_or_default(),
                session_turn_diffs: aux
                    .map(|c| (*c.session_turn_diffs).clone())
                    .unwrap_or_default(),
                insights: aux.map(|c| (*c.insights).clone()).unwrap_or_default(),
                latest_seq: c.latest_seq,
                reset,
                aux_revision: c.aux_revision,
                aux_unchanged,
                has_older_turns: window_start > 0,
                has_older_history: false,
                oldest_loaded_seq: 0,
                active_turn_key,
                tail_segment_patch,
            }
        });
        if delta.revision > 0
            && let Some((oldest, has_older)) = self.stage_history(host_id, agent_id)
        {
            delta.oldest_loaded_seq = oldest;
            delta.has_older_history = has_older;
            delta.has_older_turns |= has_older;
        }
        delta
    }

    pub fn agent_stage_turns_slice(
        &self,
        host_id: &str,
        agent_id: &str,
        start_turn_index: usize,
        count: usize,
    ) -> Vec<stage::StageTurnView> {
        self.agent_stage_turns_slice_with_mode(
            host_id,
            agent_id,
            start_turn_index,
            count,
            stage::StageTurnCloneMode::Full,
        )
    }

    pub fn agent_stage_turns_slice_for_desktop(
        &self,
        host_id: &str,
        agent_id: &str,
        start_turn_index: usize,
        count: usize,
    ) -> Vec<stage::StageTurnView> {
        self.agent_stage_turns_slice_with_mode(
            host_id,
            agent_id,
            start_turn_index,
            count,
            stage::StageTurnCloneMode::DesktopSegmented,
        )
    }

    pub fn agent_stage_turns_slice_for_mobile(
        &self,
        host_id: &str,
        agent_id: &str,
        start_turn_index: usize,
        count: usize,
    ) -> Vec<stage::StageTurnView> {
        self.agent_stage_turns_slice_with_mode(
            host_id,
            agent_id,
            start_turn_index,
            count,
            stage::StageTurnCloneMode::MobileSegmented,
        )
    }

    fn agent_stage_turns_slice_with_mode(
        &self,
        host_id: &str,
        agent_id: &str,
        start_turn_index: usize,
        count: usize,
        mode: stage::StageTurnCloneMode,
    ) -> Vec<stage::StageTurnView> {
        if count == 0 {
            return Vec::new();
        }
        self.ensure_stage_fresh_and_read(host_id, agent_id, |_agent, cached| {
            let Some(c) = cached else {
                return Vec::new();
            };
            c.indexed_turns_with_mode(
                start_turn_index..start_turn_index.saturating_add(count),
                mode,
            )
        })
    }

    /// Prepend-only stage synchronization for clients that already hold `[0..known_turn_count]`
    /// and loaded an older history page (`TimelineHistoryPage` / local SQLite replica).
    /// Returns ONLY the newly prepended turns (plus the boundary turn if updated and any concurrent
    /// live tail turns) instead of re-serializing all `0..total_turns` turns.
    pub fn agent_stage_prepend_delta(
        &self,
        req: &crate::contract::AgentStagePrependRequest,
    ) -> stage::AgentStagePrependDeltaView {
        self.agent_stage_prepend_delta_with_mode(req, stage::StageTurnCloneMode::Full)
    }

    pub fn agent_stage_prepend_delta_for_desktop(
        &self,
        req: &crate::contract::AgentStagePrependRequest,
    ) -> stage::AgentStagePrependDeltaView {
        self.agent_stage_prepend_delta_with_mode(req, stage::StageTurnCloneMode::DesktopSegmented)
    }

    pub fn agent_stage_prepend_delta_for_mobile(
        &self,
        req: &crate::contract::AgentStagePrependRequest,
    ) -> stage::AgentStagePrependDeltaView {
        self.agent_stage_prepend_delta_with_mode(req, stage::StageTurnCloneMode::MobileSegmented)
    }

    fn agent_stage_prepend_delta_with_mode(
        &self,
        req: &crate::contract::AgentStagePrependRequest,
        mode: stage::StageTurnCloneMode,
    ) -> stage::AgentStagePrependDeltaView {
        let host_id = req.host_id.as_str();
        let agent_id = req.agent_id.as_str();
        let mut out = self.ensure_stage_fresh_and_read(host_id, agent_id, |agent, cached| {
            let make_fallback =
                |rev: u64, total: u32, latest: u64, aux_rev: u64, active_key: Option<String>| {
                    stage::AgentStagePrependDeltaView {
                        revision: rev,
                        host_id: host_id.to_string(),
                        agent: agent.cloned(),
                        fallback_full: true,
                        replace_head_count: 0,
                        prepended_turns: Vec::new(),
                        tail_replace_from_turn_index: total,
                        tail_changed_turns: Vec::new(),
                        total_turn_count: total,
                        window_start_turn_index: 0,
                        has_older_turns: false,
                        has_older_history: false,
                        oldest_loaded_seq: 0,
                        latest_seq: latest,
                        aux_revision: aux_rev,
                        aux_unchanged: true,
                        pending_permissions: Vec::new(),
                        pending_questions: Vec::new(),
                        pending_plan_approval: None,
                        session_turn_diffs: Vec::new(),
                        insights: stage::SessionInsightsView::default(),
                        active_turn_key: active_key,
                    }
                };

            let Some(c) = cached else {
                return make_fallback(0, 0, agent.map(|a| a.latest_seq).unwrap_or(0), 0, None);
            };
            let total = c.turns.len();
            let active_turn_key = c.active_turn_key(agent);
            let fallback = |active_turn_key| {
                make_fallback(
                    c.stage_revision,
                    total as u32,
                    c.latest_seq,
                    c.aux_revision,
                    active_turn_key,
                )
            };
            let known_count = req.known_turn_count as usize;
            if req.known_first_turn_key.is_empty() || total == 0 || known_count == 0 {
                return fallback(active_turn_key);
            }

            let aux_unchanged = req.since_aux_revision == Some(c.aux_revision);
            let full_reset = c.needs_reset(req.since_revision);

            // Locate the client's previous first (or second, if first merged across page boundary) turn.
            let first_pos = c
                .turns
                .iter()
                .position(|t| t.key == req.known_first_turn_key);

            let resolved: Option<(u32, usize, usize)> = if let Some(idx) = first_pos {
                // Verify second turn still aligns immediately after `idx` when client has >= 2 turns.
                let second_ok = req.known_second_turn_key.is_empty()
                    || c.turns
                        .get(idx + 1)
                        .is_some_and(|t| t.key == req.known_second_turn_key);
                if !second_ok {
                    None
                } else if idx == 0 {
                    if full_reset {
                        // Zero turns were prepended while delta history was invalidated (e.g.
                        // catchup backfill or >64 delta eviction): fall back to a full stage delta
                        // so live progress updates in the tail/middle turns are never dropped.
                        None
                    } else {
                        // Pure tail update while waiting for remote history page (0 head turns changed).
                        Some((0, 0, 0))
                    }
                } else {
                    // `idx` new turns prepended + refresh boundary turn at `idx` in place.
                    Some((1, idx + 1, idx))
                }
            } else if !req.known_second_turn_key.is_empty() {
                // Old first turn merged with newly loaded earlier events, changing its key.
                c.turns
                    .iter()
                    .position(|t| t.key == req.known_second_turn_key)
                    .and_then(|s_idx| {
                        if s_idx >= 1 {
                            Some((1, s_idx, s_idx - 1))
                        } else {
                            None
                        }
                    })
            } else {
                None
            };

            let Some((replace_head_count, head_slice_end, shift)) = resolved else {
                return fallback(active_turn_key);
            };

            let expected_shifted_len = shift.saturating_add(known_count);
            if total < expected_shifted_len {
                // Timeline shrank (e.g. rewind/clear) — fall back to full delta.
                return fallback(active_turn_key);
            }

            let mut prepended_turns = c.indexed_turns_with_mode(0..head_slice_end, mode);
            let tail_replace_from = if replace_head_count == 0 {
                c.first_changed_turn(req.since_revision)
            } else {
                let last_key_matches = c
                    .turns
                    .last()
                    .is_some_and(|t| t.key == req.known_tail_turn_key);
                let tail_seq_changed = req.known_latest_seq.is_none_or(|seq| c.latest_seq > seq);
                let tail_content_changed = c.tail_content_revision > req.since_revision;
                let tail_dirty = total > expected_shifted_len
                    || !last_key_matches
                    || tail_seq_changed
                    || tail_content_changed;
                if tail_dirty {
                    expected_shifted_len
                        .saturating_sub(1)
                        .max(head_slice_end)
                        .min(total)
                } else {
                    total
                }
            };
            let mut tail_changed_turns = c.indexed_turns_with_mode(tail_replace_from..total, mode);
            if head_slice_end == total {
                Self::apply_foreground_trailing_anchor(
                    &mut prepended_turns,
                    active_turn_key.as_deref(),
                    agent,
                );
            }
            Self::apply_foreground_trailing_anchor(
                &mut tail_changed_turns,
                active_turn_key.as_deref(),
                agent,
            );

            let aux = (!aux_unchanged).then_some(c);
            stage::AgentStagePrependDeltaView {
                revision: c.stage_revision,
                host_id: host_id.to_string(),
                agent: agent.cloned(),
                fallback_full: false,
                replace_head_count,
                prepended_turns,
                tail_replace_from_turn_index: tail_replace_from as u32,
                tail_changed_turns,
                total_turn_count: total as u32,
                window_start_turn_index: 0,
                has_older_turns: false,
                has_older_history: false,
                oldest_loaded_seq: 0,
                latest_seq: c.latest_seq,
                aux_revision: c.aux_revision,
                aux_unchanged,
                pending_permissions: aux
                    .map(|c| (*c.pending_permissions).clone())
                    .unwrap_or_default(),
                pending_questions: aux
                    .map(|c| (*c.pending_questions).clone())
                    .unwrap_or_default(),
                pending_plan_approval: aux
                    .map(|c| (*c.pending_plan_approval).clone())
                    .unwrap_or_default(),
                session_turn_diffs: aux
                    .filter(|_| !req.omit_session_diffs)
                    .map(|c| (*c.session_turn_diffs).clone())
                    .unwrap_or_default(),
                insights: aux.map(|c| (*c.insights).clone()).unwrap_or_default(),
                active_turn_key,
            }
        });

        if out.revision > 0
            && let Some((oldest, has_older)) = self.stage_history(host_id, agent_id)
        {
            out.oldest_loaded_seq = oldest;
            out.has_older_history = has_older;
            out.has_older_turns = has_older;
        }
        out
    }
}
