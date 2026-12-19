//! Deadlock-free bounded concurrency admission scheduler and launch-burst smoother for managed subagents.
//!
//! Inspired by Codex's `max_threads` / `max_depth` bounds while avoiding nested-wait deadlocks:
//! - Active concurrency slots are held only while a managed subagent is actively executing.
//! - Slots are automatically released on `Idle`, `AwaitingPermission`, `Error`, `Closed`,
//!   `archive`, `kill`, `delete`, or driver stop.
//! - Subagents parked inside `orbit_agent(action="wait")` temporarily yield their slot via an
//!   RAII guard so grandchildren can always make forward progress.
//! - A separate 3-permit launch-burst semaphore smooths simultaneous cold CLI/shim startups
//!   without capping steady-state parallel execution.

use std::collections::HashSet;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use orbit_protocol::OrchestrationConfig;
use tokio::sync::{Notify, RwLock, Semaphore};

/// Maximum simultaneous cold driver launches for managed subagents to avoid OAuth/PTY stampedes.
const SUBAGENT_LAUNCH_BURST_CONCURRENCY: usize = 3;

/// Hard upper bound for configurable `max_concurrent_subagents` (0 = unlimited).
pub const MAX_CONFIGURABLE_SUBAGENT_CONCURRENCY: u32 = 64;

/// Hard upper bound for configurable `max_subagent_depth` (0 = unlimited), matching UI lineage cap.
pub const MAX_CONFIGURABLE_SUBAGENT_DEPTH: u32 = 8;

#[derive(Debug, Default)]
struct SlotTracker {
    active: HashSet<String>,
    suspended: HashSet<String>,
}

/// Host-wide admission controller for managed subagents.
pub struct SubagentScheduler {
    config: Arc<RwLock<OrchestrationConfig>>,
    tracker: Mutex<SlotTracker>,
    notify: Notify,
    launch_burst: Arc<Semaphore>,
}

impl SubagentScheduler {
    pub fn new(config: Arc<RwLock<OrchestrationConfig>>) -> Arc<Self> {
        Arc::new(Self {
            config,
            tracker: Mutex::new(SlotTracker::default()),
            notify: Notify::new(),
            launch_burst: Arc::new(Semaphore::new(SUBAGENT_LAUNCH_BURST_CONCURRENCY)),
        })
    }

    /// Return the current effective concurrency limit (`0` = unlimited).
    pub async fn effective_limit(&self) -> usize {
        let raw = self.config.read().await.max_concurrent_subagents;
        if raw == 0 {
            0
        } else {
            raw.min(MAX_CONFIGURABLE_SUBAGENT_CONCURRENCY) as usize
        }
    }

    /// Return the number of currently active subagent execution slots.
    pub fn active_count(&self) -> usize {
        self.tracker.lock().map(|g| g.active.len()).unwrap_or(0)
    }

    /// Return `true` while `agent_id` has temporarily yielded its slot inside `orbit_agent(action="wait")`.
    pub fn is_suspended(&self, agent_id: &str) -> bool {
        self.tracker
            .lock()
            .map(|g| g.suspended.contains(agent_id))
            .unwrap_or(false)
    }

    /// Wake queued subagents (for example after `OrchestrationConfig` increases the limit).
    pub fn notify_config_updated(&self) {
        self.notify.notify_waiters();
    }

    /// Acquire a bounded execution slot for `agent_id`, waiting asynchronously when the host's
    /// `max_concurrent_subagents` limit is currently saturated.
    ///
    /// Returns `false` immediately if `is_cancelled()` becomes true while waiting.
    pub async fn acquire_slot<F>(&self, agent_id: &str, mut is_cancelled: F) -> bool
    where
        F: FnMut() -> bool,
    {
        loop {
            if is_cancelled() {
                return false;
            }
            let limit = self.effective_limit().await;
            let notified = self.notify.notified();
            {
                let Ok(mut guard) = self.tracker.lock() else {
                    return true;
                };
                if guard.active.contains(agent_id) {
                    guard.suspended.remove(agent_id);
                    return true;
                }
                if limit == 0 || guard.active.len() < limit {
                    guard.suspended.remove(agent_id);
                    guard.active.insert(agent_id.to_string());
                    return true;
                }
            }
            // Re-check cancellation periodically even if no slot releases yet.
            let _ = tokio::time::timeout(Duration::from_millis(150), notified).await;
        }
    }

    /// Acquire a launch-burst permit guarding cold driver/shim startup, returning `None` if cancelled.
    pub async fn acquire_launch_permit<F>(
        &self,
        mut is_cancelled: F,
    ) -> Option<tokio::sync::OwnedSemaphorePermit>
    where
        F: FnMut() -> bool,
    {
        loop {
            if is_cancelled() {
                return None;
            }
            match tokio::time::timeout(
                Duration::from_millis(150),
                Arc::clone(&self.launch_burst).acquire_owned(),
            )
            .await
            {
                Ok(Ok(permit)) => {
                    if is_cancelled() {
                        drop(permit);
                        return None;
                    }
                    return Some(permit);
                }
                Ok(Err(_)) => return None,
                Err(_) => continue,
            }
        }
    }

    /// Release any execution slot held by `agent_id` and wake waiting subagents.
    pub fn release_slot(&self, agent_id: &str) {
        let released = self
            .tracker
            .lock()
            .map(|mut g| g.active.remove(agent_id) | g.suspended.remove(agent_id))
            .unwrap_or(false);
        if released {
            self.notify.notify_waiters();
        }
    }

    /// Temporarily yield `agent_id`'s execution slot while it is parked in a blocking `wait`
    /// barrier so nested child/grandchild subagents can never deadlock waiting for a slot.
    pub fn suspend_for_wait(self: &Arc<Self>, agent_id: &str) -> SubagentWaitSlotGuard {
        let was_active = self
            .tracker
            .lock()
            .map(|mut g| {
                if g.active.remove(agent_id) {
                    g.suspended.insert(agent_id.to_string());
                    true
                } else {
                    false
                }
            })
            .unwrap_or(false);
        if was_active {
            self.notify.notify_waiters();
        }
        SubagentWaitSlotGuard {
            scheduler: Arc::clone(self),
            agent_id: agent_id.to_string(),
            restore_on_drop: was_active,
        }
    }
}

/// RAII guard restoring a subagent's active slot when it exits `orbit_agent(action="wait")`.
pub struct SubagentWaitSlotGuard {
    scheduler: Arc<SubagentScheduler>,
    agent_id: String,
    restore_on_drop: bool,
}

impl Drop for SubagentWaitSlotGuard {
    fn drop(&mut self) {
        if !self.restore_on_drop {
            return;
        }
        if let Ok(mut guard) = self.scheduler.tracker.lock()
            && guard.suspended.remove(&self.agent_id)
        {
            guard.active.insert(self.agent_id.clone());
        }
    }
}

/// Returns `true` when an initial driver startup error looks transient and safe to retry once or
/// twice with bounded backoff (never retrying permanent errors like missing binary or invalid mode).
pub fn is_transient_startup_error(err_msg: &str) -> bool {
    let lower = err_msg.to_ascii_lowercase();
    let permanent_markers = [
        "not found",
        "no such file",
        "executable",
        "permission denied",
        "blocked by",
        "unsupported",
        "invalid",
        "missing required",
        "mode_escalation_denied",
        "not installed",
        "unauthorized",
        "forbidden",
    ];
    if permanent_markers.iter().any(|m| lower.contains(m)) {
        return false;
    }
    let transient_markers = [
        "timed out",
        "timeout",
        "temporarily unavailable",
        "resource temporarily unavailable",
        "connection reset",
        "connection refused",
        "broken pipe",
        "busy",
        "overloaded",
        "rate limit",
        "too many requests",
        "429",
        "502",
        "503",
        "529",
        "eagain",
        "try again",
    ];
    transient_markers.iter().any(|m| lower.contains(m))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn admission_enforces_limit_releases_and_yields_on_wait_without_deadlock() {
        let cfg = Arc::new(RwLock::new(OrchestrationConfig {
            max_concurrent_subagents: 2,
            ..OrchestrationConfig::default()
        }));
        let sched = SubagentScheduler::new(Arc::clone(&cfg));

        assert!(sched.acquire_slot("sub_1", || false).await);
        assert!(sched.acquire_slot("sub_2", || false).await);
        assert_eq!(sched.active_count(), 2);

        // 3rd subagent blocks until a slot is released or suspended for wait.
        let sched_c = Arc::clone(&sched);
        let h = tokio::spawn(async move { sched_c.acquire_slot("sub_3", || false).await });
        tokio::time::sleep(Duration::from_millis(40)).await;
        assert!(
            !h.is_finished(),
            "sub_3 must queue while 2/2 slots are busy"
        );

        // Suspending sub_1 for wait immediately admits sub_3 (zero nested-wait deadlock).
        let guard = sched.suspend_for_wait("sub_1");
        assert!(
            tokio::time::timeout(Duration::from_secs(2), h)
                .await
                .expect("wait")
                .expect("join"),
            "sub_3 must be admitted when sub_1 yields slot for wait"
        );
        assert_eq!(sched.active_count(), 2);

        // Release sub_3 and drop wait guard to restore sub_1 cleanly.
        sched.release_slot("sub_3");
        drop(guard);
        assert_eq!(sched.active_count(), 2);

        // Cancelled waiter exits cleanly without acquiring a slot.
        let cancelled = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let cancel_flag = Arc::clone(&cancelled);
        let sched_c2 = Arc::clone(&sched);
        let h2 = tokio::spawn(async move {
            sched_c2
                .acquire_slot("sub_4", move || {
                    cancel_flag.load(std::sync::atomic::Ordering::Acquire)
                })
                .await
        });
        tokio::time::sleep(Duration::from_millis(40)).await;
        cancelled.store(true, std::sync::atomic::Ordering::Release);
        assert!(
            !tokio::time::timeout(Duration::from_secs(2), h2)
                .await
                .expect("cancel timeout")
                .expect("join"),
            "cancelled queued subagent must abort without acquiring a slot"
        );

        sched.release_slot("sub_1");
        sched.release_slot("sub_2");
        assert_eq!(sched.active_count(), 0);
    }

    #[test]
    fn transient_startup_error_classifier_rejects_permanent_and_allows_transient() {
        assert!(is_transient_startup_error("shim connect timed out"));
        assert!(is_transient_startup_error("HTTP 503 Service Overloaded"));
        assert!(is_transient_startup_error("429 Too Many Requests"));
        assert!(!is_transient_startup_error("claude executable not found"));
        assert!(!is_transient_startup_error("mode_escalation_denied: ..."));
        assert!(!is_transient_startup_error("Prompt blocked by hook"));
    }
}
