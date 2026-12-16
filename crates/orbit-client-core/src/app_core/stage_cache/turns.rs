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
