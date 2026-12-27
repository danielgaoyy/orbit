//! Stage turn projection when rebuilding the cache.

use super::*;

pub(super) fn project_rebuilt_turns(
    items: &[Arc<TimelineItemView>],
    suffix_reuse_prefix: Option<(usize, &CachedAgentStage)>,
    cwd: Option<&str>,
    split_finish_reports: bool,
) -> (Vec<Arc<StageTurnView>>, Vec<usize>) {
    // Incremental head-prepend turn reuse: when older history events were prepended
    // onto an unchanged suffix, only re-project the newly prepended prefix + Turn 0
    // boundary and reuse `prev.turns[1..]` via O(1) `Arc::clone` (normalizing
    // `turn_index` lazily on the sliced views returned to callers).
    if !split_finish_reports
        && let Some((_, prev)) = suffix_reuse_prefix
        && prev.turns.len() > 1
        && prev.turn_item_starts.len() == prev.turns.len()
        && items.len() >= prev.items.len()
        && prev.turns[1..]
            .iter()
            .all(|t| !t.key.starts_with("turn-init-idx-"))
    {
        let prefix_items = items.len() - prev.items.len();
        let old_t1_start = prev.turn_item_starts[1];
        let boundary_item_end = prefix_items + old_t1_start;
        let suffix_items_match = boundary_item_end <= items.len()
            && items[boundary_item_end..]
                .iter()
                .zip(prev.items[old_t1_start..].iter())
                .all(|(a, b)| Arc::ptr_eq(a, b));
        let prefix_turn_ids: HashSet<&str> = items[..boundary_item_end]
            .iter()
            .filter_map(|it| it.turn_id())
            .collect();
        let no_cross_turn_id = suffix_items_match
            && (prefix_turn_ids.is_empty()
                || !items[boundary_item_end..].iter().any(|it| {
                    it.turn_id()
                        .is_some_and(|tid| prefix_turn_ids.contains(tid))
                }));
        if no_cross_turn_id {
            let head_sliced = stage::process_timeline_turns_slice_borrowed(
                &items[..boundary_item_end],
                0,
                0,
                cwd,
                false,
            );
            let mut merged_turns =
                Vec::with_capacity(head_sliced.turns.len() + prev.turns.len().saturating_sub(1));
            merged_turns.extend(head_sliced.turns.into_iter().map(Arc::new));
            merged_turns.extend(prev.turns[1..].iter().cloned());

            let mut merged_starts = Vec::with_capacity(
                head_sliced.turn_item_starts.len() + prev.turn_item_starts.len().saturating_sub(1),
            );
            merged_starts.extend(head_sliced.turn_item_starts);
            merged_starts.extend(prev.turn_item_starts[1..].iter().map(|&s| s + prefix_items));
            (merged_turns, merged_starts)
        } else {
            let sliced = stage::process_timeline_turns_slice_borrowed(
                items,
                0,
                0,
                cwd,
                split_finish_reports,
            );
            (
                sliced.turns.into_iter().map(Arc::new).collect(),
                sliced.turn_item_starts,
            )
        }
    } else {
        let sliced =
            stage::process_timeline_turns_slice_borrowed(items, 0, 0, cwd, split_finish_reports);
        (
            sliced.turns.into_iter().map(Arc::new).collect(),
            sliced.turn_item_starts,
        )
    }
}

fn collect_turn_ids_for_stage_turn(t: &stage::StageTurnView) -> Vec<String> {
    let mut ids: Vec<String> = Vec::new();
    let mut push_id = |tid: Option<&str>| {
        if let Some(s) = tid
            && !s.is_empty()
            && !ids.iter().any(|existing| existing == s)
        {
            ids.push(s.to_string());
        }
    };
    push_id(t.user_prompt.as_ref().and_then(TimelineItemView::turn_id));
    push_id(t.agent_message.as_ref().and_then(TimelineItemView::turn_id));
    push_id(
        t.terminal_reply
            .as_ref()
            .and_then(TimelineItemView::turn_id),
    );
    push_id(
        t.last_assistant_reply
            .as_ref()
            .and_then(TimelineItemView::turn_id),
    );
    for it in &t.folded_steps {
        push_id(it.turn_id());
    }
    for it in &t.notices {
        push_id(it.turn_id());
    }
    for seg in &t.live_segments {
        match seg {
            stage::TurnLiveSegmentView::StepGroup { items, .. } => {
                for it in items {
                    push_id(it.turn_id());
                }
            }
            stage::TurnLiveSegmentView::AssistantMessage { item, .. }
            | stage::TurnLiveSegmentView::AgentMessage { item, .. }
            | stage::TurnLiveSegmentView::Notice { item, .. } => push_id(item.turn_id()),
            stage::TurnLiveSegmentView::Compaction { .. }
            | stage::TurnLiveSegmentView::Wakeup { .. } => {}
        }
    }
    ids
}

pub(super) fn build_turn_id_lookup(
    turns: &[Arc<stage::StageTurnView>],
) -> (Vec<Vec<String>>, HashMap<String, Vec<usize>>) {
    let mut turn_ids_by_turn = Vec::with_capacity(turns.len());
    let mut turn_id_to_indices: HashMap<String, Vec<usize>> = HashMap::with_capacity(turns.len());
    for (idx, turn) in turns.iter().enumerate() {
        let ids = collect_turn_ids_for_stage_turn(turn.as_ref());
        for id in &ids {
            turn_id_to_indices.entry(id.clone()).or_default().push(idx);
        }
        turn_ids_by_turn.push(ids);
    }
    (turn_ids_by_turn, turn_id_to_indices)
}

pub(super) fn reproject_changed_turns(
    cached: &mut CachedAgentStage,
    base_item_idx: usize,
    cwd: Option<&str>,
    split_finish_reports: bool,
) -> usize {
    let mut replace_from_turn_idx = if cached.turn_item_starts.is_empty() {
        0
    } else {
        cached
            .turn_item_starts
            .partition_point(|&start| start <= base_item_idx)
            .saturating_sub(1)
    };
    while replace_from_turn_idx > 0
        && cached.turn_item_starts[replace_from_turn_idx]
            == cached.turn_item_starts[replace_from_turn_idx - 1]
    {
        replace_from_turn_idx -= 1;
    }
    // Fixpoint widening (R8-02 / R9-02): scan the ENTIRE replay range
    // `cached.items[start_item_idx..]` (not just newly appended `base_item_idx..`)
    // until fixed point using the O(1) `turn_id_to_indices` reverse index so an
    // ordinary current-turn `turn_id` never linearly scans all preserved historical turns.
    let mut seen_suffix_turn_ids: HashSet<&str> = HashSet::new();
    let start_item_idx = loop {
        while replace_from_turn_idx > 0
            && cached.turn_item_starts[replace_from_turn_idx]
                == cached.turn_item_starts[replace_from_turn_idx - 1]
        {
            replace_from_turn_idx -= 1;
        }
        let candidate_start = if replace_from_turn_idx == 0 {
            0
        } else {
            cached.turn_item_starts[replace_from_turn_idx]
        };
        let mut widened = replace_from_turn_idx;
        seen_suffix_turn_ids.clear();
        for item in &cached.items[candidate_start..] {
            if let Some(tid) = item.turn_id()
                && seen_suffix_turn_ids.insert(tid)
                && let Some(indices) = cached.turn_id_to_indices.get(tid)
                && let Some(earlier_idx) = indices.iter().rev().copied().find(|&idx| idx < widened)
            {
                widened = earlier_idx;
            }
        }
        if widened == replace_from_turn_idx {
            break candidate_start;
        }
        replace_from_turn_idx = widened;
    };
    cached.turns.truncate(replace_from_turn_idx);
    cached.turn_item_starts.truncate(replace_from_turn_idx);

    let sliced = stage::process_timeline_turns_slice_borrowed(
        &cached.items,
        start_item_idx,
        replace_from_turn_idx as u32,
        cwd,
        split_finish_reports,
    );
    // Fast-path for 33ms single-tail-turn streaming deltas: when replacing only the active tail
    // turn with 1 turn carrying the exact same `turn_id` set, `turn_ids_by_turn` and
    // `turn_id_to_indices` are 100% invariant — skip `Arc::make_mut` deep-cloning entirely!
    let single_tail_turn_ids_unchanged = sliced.turns.len() == 1
        && replace_from_turn_idx + 1 == cached.turn_ids_by_turn.len()
        && collect_turn_ids_for_stage_turn(&sliced.turns[0])
            == cached.turn_ids_by_turn[replace_from_turn_idx];

    if single_tail_turn_ids_unchanged {
        for turn in sliced.turns {
            cached.turns.push(Arc::new(turn));
        }
    } else {
        let turn_ids_by_turn = Arc::make_mut(&mut cached.turn_ids_by_turn);
        let turn_id_to_indices = Arc::make_mut(&mut cached.turn_id_to_indices);
        for removed_ids in turn_ids_by_turn.drain(replace_from_turn_idx..) {
            for id in removed_ids {
                if let Some(indices) = turn_id_to_indices.get_mut(&id) {
                    while indices.last().is_some_and(|&i| i >= replace_from_turn_idx) {
                        indices.pop();
                    }
                    if indices.is_empty() {
                        turn_id_to_indices.remove(&id);
                    }
                }
            }
        }
        let base_new_idx = cached.turns.len();
        for (offset, turn) in sliced.turns.into_iter().enumerate() {
            let idx = base_new_idx + offset;
            let ids = collect_turn_ids_for_stage_turn(&turn);
            for id in &ids {
                turn_id_to_indices.entry(id.clone()).or_default().push(idx);
            }
            turn_ids_by_turn.push(ids);
            cached.turns.push(Arc::new(turn));
        }
    }
    cached.turn_item_starts.extend(sliced.turn_item_starts);
    replace_from_turn_idx
}
