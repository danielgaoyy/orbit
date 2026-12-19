//! Dedicated lazy 2-lane Noise E2EE Relay media tunnel pool.
//!
//! Keeps control traffic (LLM streaming, approvals, interactive PTYs) 100% free of media
//! head-of-line blocking while striping bulk image/video chunks across up to 2 parallel
//! E2EE Relay connections with zero cold-start penalty and automatic idle teardown.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::app_core::OrbitAppCore;
use crate::native::{HostSessionHandle, connect_media_lane_via_relay};

const MEDIA_LANE_IDLE_TTL: Duration = Duration::from_secs(90);
const MEDIA_LANE_DIAL_COOLDOWN: Duration = Duration::from_secs(15);
const MEDIA_LANE_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);

/// Relay connection details needed to lazily spin up dedicated E2EE media tunnels for a host.
#[derive(Clone)]
pub(crate) struct MediaLaneRelayTarget {
    pub host_id: String,
    pub relay_urls: Vec<String>,
    pub daemon_pubkey_b64: String,
    pub pairing_secret: String,
    pub mesh_id: Option<String>,
    pub session_gen: u64,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum LaneSlot {
    Fast,
    Bulk,
}

#[derive(Default)]
struct LaneSlotState {
    session: Option<HostSessionHandle>,
    session_gen: u64,
    last_used: Option<Instant>,
    dialing: bool,
    last_failed_at: Option<Instant>,
}

impl LaneSlotState {
    fn clear(&mut self) {
        if let Some(sess) = self.session.take() {
            sess.close_gracefully();
        }
        self.session_gen = 0;
        self.last_used = None;
        self.dialing = false;
    }

    fn live_session(&mut self, expected_gen: u64) -> Option<HostSessionHandle> {
        let valid = self
            .session
            .as_ref()
            .is_some_and(|s| self.session_gen == expected_gen && s.is_alive());
        if valid {
            self.last_used = Some(Instant::now());
            self.session.clone()
        } else {
            if self.session.is_some() {
                self.clear();
            }
            None
        }
    }

    fn can_dial(&self) -> bool {
        if self.dialing || self.session.is_some() {
            return false;
        }
        self.last_failed_at
            .is_none_or(|ts| ts.elapsed() >= MEDIA_LANE_DIAL_COOLDOWN)
    }
}

#[derive(Default)]
struct HostMediaLanes {
    fast: LaneSlotState,
    bulk: LaneSlotState,
}

impl HostMediaLanes {
    fn clear_all(&mut self) {
        self.fast.clear();
        self.bulk.clear();
    }
}

/// Per-host lazy pool of dedicated E2EE Relay media lanes.
#[derive(Default)]
pub(crate) struct MediaLanePool {
    hosts: Mutex<HashMap<String, HostMediaLanes>>,
}

impl MediaLanePool {
    /// Select the best live session for a media RPC, lazily warming dedicated Relay media lanes
    /// in the background with zero cold-start wait (falling back immediately to the active main
    /// session while lanes complete their 1-RTT Noise handshake).
    pub(crate) fn select_session(
        self: &Arc<Self>,
        core: &Arc<OrbitAppCore>,
        host_id: &str,
        high_priority: bool,
        stripe_index: u64,
    ) -> Option<HostSessionHandle> {
        let Some(target) = core.media_lane_relay_target(host_id) else {
            return core.connected_session_for_host(host_id);
        };

        let mut dial_fast = false;
        let mut dial_bulk = false;
        let selected = if let Ok(mut map) = self.hosts.lock() {
            let entry = map.entry(host_id.to_string()).or_default();
            let fast = entry.fast.live_session(target.session_gen);
            let bulk = entry.bulk.live_session(target.session_gen);

            if fast.is_none() && entry.fast.can_dial() {
                entry.fast.dialing = true;
                entry.fast.session_gen = target.session_gen;
                dial_fast = true;
            }
            if !high_priority && bulk.is_none() && entry.bulk.can_dial() {
                entry.bulk.dialing = true;
                entry.bulk.session_gen = target.session_gen;
                dial_bulk = true;
            }

            if high_priority {
                fast.or(bulk)
            } else {
                match (bulk, fast) {
                    (Some(b), Some(f)) => {
                        if stripe_index.is_multiple_of(2) {
                            Some(b)
                        } else {
                            Some(f)
                        }
                    }
                    (Some(b), None) => Some(b),
                    (None, Some(f)) => Some(f),
                    (None, None) => None,
                }
            }
        } else {
            None
        };

        if dial_fast {
            self.spawn_dial(target.clone(), LaneSlot::Fast);
        }
        if dial_bulk {
            self.spawn_dial(target, LaneSlot::Bulk);
        }

        selected.or_else(|| core.connected_session_for_host(host_id))
    }

    /// Tear down all dedicated media lanes for `host_id` (on reconnect, disconnect, or key rotation).
    pub(crate) fn invalidate_host(&self, host_id: &str) {
        if let Ok(mut map) = self.hosts.lock()
            && let Some(mut entry) = map.remove(host_id)
        {
            entry.clear_all();
        }
    }

    /// Broadcast best-effort `CancelMediaStream` to every active session (primary + media lanes)
    /// for `host_id` so orphaned video/image chunks stop immediately on the daemon.
    pub(crate) fn cancel_stream(&self, core: &Arc<OrbitAppCore>, host_id: &str, stream_id: u64) {
        if stream_id == 0 {
            return;
        }
        if let Some(primary) = core.connected_session_for_host(host_id) {
            primary.send_cancel_media_stream_nonblocking(stream_id);
        }
        let lane_sessions: Vec<HostSessionHandle> = if let Ok(map) = self.hosts.lock() {
            map.get(host_id)
                .map(|entry| {
                    let mut out = Vec::with_capacity(2);
                    if let Some(ref s) = entry.fast.session
                        && s.is_alive()
                    {
                        out.push(s.clone());
                    }
                    if let Some(ref s) = entry.bulk.session
                        && s.is_alive()
                    {
                        out.push(s.clone());
                    }
                    out
                })
                .unwrap_or_default()
        } else {
            Vec::new()
        };
        for sess in lane_sessions {
            sess.send_cancel_media_stream_nonblocking(stream_id);
        }
    }

    fn spawn_dial(self: &Arc<Self>, target: MediaLaneRelayTarget, slot: LaneSlot) {
        let pool = Arc::clone(self);
        tokio::spawn(async move {
            let mut connected: Option<HostSessionHandle> = None;
            for relay_url in &target.relay_urls {
                match tokio::time::timeout(
                    MEDIA_LANE_CONNECT_TIMEOUT,
                    connect_media_lane_via_relay(
                        &target.host_id,
                        relay_url,
                        &target.daemon_pubkey_b64,
                        &target.pairing_secret,
                        target.mesh_id.as_deref(),
                    ),
                )
                .await
                {
                    Ok(Ok(handle)) => {
                        connected = Some(handle);
                        break;
                    }
                    _ => continue,
                }
            }

            let mut installed = false;
            if let Ok(mut map) = pool.hosts.lock() {
                let entry = map.entry(target.host_id.clone()).or_default();
                let lane = match slot {
                    LaneSlot::Fast => &mut entry.fast,
                    LaneSlot::Bulk => &mut entry.bulk,
                };
                lane.dialing = false;
                if lane.session_gen == target.session_gen {
                    if let Some(handle) = connected.take() {
                        if let Some(prev) = lane.session.replace(handle) {
                            prev.close_gracefully();
                        }
                        lane.last_used = Some(Instant::now());
                        lane.last_failed_at = None;
                        installed = true;
                    } else {
                        lane.last_failed_at = Some(Instant::now());
                    }
                }
            }
            if let Some(stale) = connected {
                stale.close_gracefully();
            }
            if installed {
                pool.spawn_idle_reaper(target.host_id, target.session_gen, slot);
            }
        });
    }

    fn spawn_idle_reaper(self: &Arc<Self>, host_id: String, session_gen: u64, slot: LaneSlot) {
        let pool = Arc::clone(self);
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_secs(30)).await;
                let mut should_stop = false;
                if let Ok(mut map) = pool.hosts.lock() {
                    if let Some(entry) = map.get_mut(&host_id) {
                        let lane = match slot {
                            LaneSlot::Fast => &mut entry.fast,
                            LaneSlot::Bulk => &mut entry.bulk,
                        };
                        if lane.session_gen != session_gen || lane.session.is_none() {
                            should_stop = true;
                        } else if !lane
                            .session
                            .as_ref()
                            .is_some_and(HostSessionHandle::is_alive)
                            || lane
                                .last_used
                                .is_some_and(|ts| ts.elapsed() >= MEDIA_LANE_IDLE_TTL)
                        {
                            lane.clear();
                            should_stop = true;
                        }
                    } else {
                        should_stop = true;
                    }
                } else {
                    should_stop = true;
                }
                if should_stop {
                    break;
                }
            }
        });
    }
}
