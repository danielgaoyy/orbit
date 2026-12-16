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
    // until fixed point so any item in the replayed suffix whose authoritative
    // `turn_id` belongs to an earlier preserved turn pulls `replace_from_turn_idx`
    // back to that turn, keeping incremental projection identical to cold replay.
    let stage_turn_matches_id = |t: &stage::StageTurnView, tid: &str| -> bool {
        if t.user_prompt.as_ref().and_then(TimelineItemView::turn_id) == Some(tid)
            || t.agent_message.as_ref().and_then(TimelineItemView::turn_id) == Some(tid)
            || t.terminal_reply
                .as_ref()
                .and_then(TimelineItemView::turn_id)
                == Some(tid)
            || t.last_assistant_reply
                .as_ref()
                .and_then(TimelineItemView::turn_id)
                == Some(tid)
            || t.folded_steps.iter().any(|it| it.turn_id() == Some(tid))
            || t.notices.iter().any(|it| it.turn_id() == Some(tid))
        {
            return true;
        }
        t.live_segments.iter().any(|seg| match seg {
            stage::TurnLiveSegmentView::StepGroup { items, .. } => {
                items.iter().any(|it| it.turn_id() == Some(tid))
            }
            stage::TurnLiveSegmentView::AssistantMessage { item, .. }
            | stage::TurnLiveSegmentView::AgentMessage { item, .. }
            | stage::TurnLiveSegmentView::Notice { item, .. } => item.turn_id() == Some(tid),
            stage::TurnLiveSegmentView::Compaction { .. }
            | stage::TurnLiveSegmentView::Wakeup { .. } => false,
        })
    };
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
        for item in &cached.items[candidate_start..] {
            if let Some(tid) = item.turn_id()
                && let Some(earlier_idx) = cached.turns[..widened]
                    .iter()
                    .rposition(|t| stage_turn_matches_id(t.as_ref(), tid))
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
    cached.turns.extend(sliced.turns.into_iter().map(Arc::new));
    cached.turn_item_starts.extend(sliced.turn_item_starts);
    replace_from_turn_idx
}
