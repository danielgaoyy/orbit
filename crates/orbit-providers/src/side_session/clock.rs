//! Activity, hard limits and cancellation grace for a single side turn.

use std::time::Duration;

const INTERRUPT_GRACE_TIMEOUT: Duration = Duration::from_secs(2);

pub const DEFAULT_SIDE_TURN_IDLE_TIMEOUT: Duration = Duration::from_secs(120);
pub const DEFAULT_SIDE_TURN_MAX_TIMEOUT: Duration = Duration::from_secs(600);

/// Activity-aware timeout configuration for a `/btw` side turn.
///
/// Each streaming delta, tool lifecycle event, control request, or keepalive frame
/// resets the `idle` timer, while `max_total` bounds overall turn duration.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SideTurnTimeouts {
    pub idle: Duration,
    pub max_total: Duration,
}

impl SideTurnTimeouts {
    pub fn new(idle: Duration, max_total: Duration) -> Self {
        let clamped_idle = idle.max(Duration::from_millis(1));
        let clamped_max = max_total.max(clamped_idle);
        Self {
            idle: clamped_idle,
            max_total: clamped_max,
        }
    }
}

impl Default for SideTurnTimeouts {
    fn default() -> Self {
        Self {
            idle: DEFAULT_SIDE_TURN_IDLE_TIMEOUT,
            max_total: DEFAULT_SIDE_TURN_MAX_TIMEOUT,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum SideTurnDeadlineReason {
    CancelGrace,
    Idle,
    MaxTotal,
}

pub(super) struct SideTurnClock {
    idle_duration: Duration,
    max_duration: Duration,
    idle_deadline: tokio::time::Instant,
    hard_deadline: tokio::time::Instant,
    cancel_deadline: Option<tokio::time::Instant>,
}

impl SideTurnClock {
    pub(super) fn start(timeouts: SideTurnTimeouts) -> Self {
        Self::start_at(timeouts, tokio::time::Instant::now())
    }

    fn start_at(timeouts: SideTurnTimeouts, now: tokio::time::Instant) -> Self {
        let normalized = SideTurnTimeouts::new(timeouts.idle, timeouts.max_total);
        Self {
            idle_duration: normalized.idle,
            max_duration: normalized.max_total,
            idle_deadline: now + normalized.idle,
            hard_deadline: now + normalized.max_total,
            cancel_deadline: None,
        }
    }

    pub(super) fn note_activity(&mut self) {
        self.note_activity_at(tokio::time::Instant::now());
    }

    fn note_activity_at(&mut self, now: tokio::time::Instant) {
        if self.cancel_deadline.is_none() {
            self.idle_deadline = now + self.idle_duration;
        }
    }

    pub(super) fn cancel_requested(&self) -> bool {
        self.cancel_deadline.is_some()
    }

    pub(super) fn start_cancel_grace(&mut self) {
        self.cancel_deadline = Some(tokio::time::Instant::now() + INTERRUPT_GRACE_TIMEOUT);
    }

    pub(super) fn next_deadline(&self) -> (tokio::time::Instant, SideTurnDeadlineReason) {
        let (turn_dl, turn_reason) = if self.idle_deadline <= self.hard_deadline {
            (self.idle_deadline, SideTurnDeadlineReason::Idle)
        } else {
            (self.hard_deadline, SideTurnDeadlineReason::MaxTotal)
        };
        match self.cancel_deadline {
            Some(cd) if cd <= turn_dl => (cd, SideTurnDeadlineReason::CancelGrace),
            _ => (turn_dl, turn_reason),
        }
    }

    pub(super) fn format_timeout_error(
        &self,
        provider_prefix: &str,
        reason: SideTurnDeadlineReason,
        steps: usize,
    ) -> String {
        let step_suffix = match steps {
            0 => String::new(),
            1 => " (after 1 step)".to_string(),
            n => format!(" (after {n} steps)"),
        };
        match reason {
            SideTurnDeadlineReason::MaxTotal => format!(
                "{provider_prefix} reached the {}s maximum duration{step_suffix}",
                self.max_duration.as_secs()
            ),
            SideTurnDeadlineReason::Idle | SideTurnDeadlineReason::CancelGrace => format!(
                "{provider_prefix} timed out after {}s without activity{step_suffix}",
                self.idle_duration.as_secs()
            ),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn side_turn_clock_extends_idle_on_activity_and_enforces_hard_cap() {
        let start = tokio::time::Instant::now();
        let mut clock = SideTurnClock::start_at(
            SideTurnTimeouts::new(Duration::from_secs(120), Duration::from_secs(300)),
            start,
        );

        let (dl0, reason0) = clock.next_deadline();
        assert_eq!(reason0, SideTurnDeadlineReason::Idle);
        assert_eq!(dl0, start + Duration::from_secs(120));

        // Simulate active tool/delta progress at t=80s (pushes idle to t=200s < 300s cap).
        clock.note_activity_at(start + Duration::from_secs(80));
        let (dl1, reason1) = clock.next_deadline();
        assert_eq!(reason1, SideTurnDeadlineReason::Idle);
        assert_eq!(dl1, start + Duration::from_secs(200));

        // Simulate more progress at t=160s (> original 120s window! idle pushes to t=280s <= 300s).
        clock.note_activity_at(start + Duration::from_secs(160));
        let (dl2, reason2) = clock.next_deadline();
        assert_eq!(reason2, SideTurnDeadlineReason::Idle);
        assert_eq!(dl2, start + Duration::from_secs(280));

        // Progress at t=210s would push idle to 330s -> must clamp to hard 300s ceiling!
        clock.note_activity_at(start + Duration::from_secs(210));
        let (dl3, reason3) = clock.next_deadline();
        assert_eq!(reason3, SideTurnDeadlineReason::MaxTotal);
        assert_eq!(dl3, start + Duration::from_secs(300));

        assert_eq!(
            clock.format_timeout_error("Side question", SideTurnDeadlineReason::Idle, 0),
            "Side question timed out after 120s without activity"
        );
        assert_eq!(
            clock.format_timeout_error("Side question", SideTurnDeadlineReason::Idle, 1),
            "Side question timed out after 120s without activity (after 1 step)"
        );
        assert_eq!(
            clock.format_timeout_error("Side question", SideTurnDeadlineReason::Idle, 9),
            "Side question timed out after 120s without activity (after 9 steps)"
        );
        assert_eq!(
            clock.format_timeout_error("Side question", SideTurnDeadlineReason::MaxTotal, 3),
            "Side question reached the 300s maximum duration (after 3 steps)"
        );
    }

    #[test]
    fn cancellation_keeps_the_earliest_deadline_and_freezes_idle_time() {
        let start = tokio::time::Instant::now();
        let mut clock = SideTurnClock::start_at(SideTurnTimeouts::default(), start);
        assert!(!clock.cancel_requested());
        clock.start_cancel_grace();
        assert!(clock.cancel_requested());
        let grace = clock.next_deadline();
        assert_eq!(grace.1, SideTurnDeadlineReason::CancelGrace);
        clock.note_activity_at(start + Duration::from_secs(60));
        assert_eq!(clock.next_deadline(), grace);

        let mut short = SideTurnClock::start_at(
            SideTurnTimeouts::new(Duration::from_secs(1), Duration::from_secs(5)),
            start,
        );
        short.start_cancel_grace();
        short.note_activity_at(start + Duration::from_millis(500));
        assert!(short.cancel_requested());
        assert_eq!(
            short.next_deadline(),
            (start + Duration::from_secs(1), SideTurnDeadlineReason::Idle)
        );
    }
}
