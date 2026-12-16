//! Per-agent timeline rows and pagination metadata for one host.
use std::collections::BTreeMap;

use super::WasmHost;
use orbit_protocol::{TimelineEvent, TimelineOutlinePrompt};

#[derive(Default)]
pub(super) struct Timeline {
    pub(super) events: BTreeMap<u64, TimelineEvent>,
    pub(super) epoch: u32,
    pub(super) outline: Vec<TimelineOutlinePrompt>,
    pub(super) older: bool,
}

impl Timeline {
    // Empty pages still carry pagination metadata and have no event epoch.
    pub(super) fn is_stale_page(&self, events: &[TimelineEvent]) -> bool {
        !events.is_empty() && events.iter().all(|event| event.epoch < self.epoch)
    }

    pub(super) fn insert(&mut self, event: TimelineEvent) {
        if event.epoch < self.epoch {
            return;
        }
        if event.epoch > self.epoch {
            self.events.clear();
            self.outline.clear();
            self.older = false;
            self.epoch = event.epoch;
        }
        self.events.insert(event.seq, event);
    }
}

impl WasmHost {
    pub(super) fn event_list(&self, agent: &str) -> Vec<TimelineEvent> {
        self.timelines
            .get(agent)
            .map(|t| t.events.values().cloned().collect())
            .unwrap_or_default()
    }
}
