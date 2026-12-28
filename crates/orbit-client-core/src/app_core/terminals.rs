//! Multi-slot VT100 terminal screen views, binary streams, input, resize, and attach lifecycle.

use super::*;

pub(super) fn allocate_free_terminal_slot(h: &HostMemoryState) -> Option<u8> {
    (1u8..=250u8).find(|s| {
        !h.slot_terminal_ids.contains_key(s)
            && !h.pending_slot_create_by_slot.contains_key(s)
            && !h.pending_slot_attach_by_slot.contains_key(s)
            && !h.blocked_terminal_slots.contains(s)
            && !h.suppressed_legacy_temp_slots.contains_key(s)
    })
}

impl OrbitAppCore {
    /// Success means the live transport accepted the frame. There is no PTY acknowledgement.
    pub async fn write_terminal_input_checked(
        &self,
        host_id: &str,
        terminal_id: &str,
        data: &[u8],
    ) -> Result<(), String> {
        type Queue = tokio::sync::Mutex<()>;
        type Queues = HashMap<(usize, String, String), std::sync::Weak<Queue>>;
        static QUEUES: std::sync::LazyLock<std::sync::Mutex<Queues>> =
            std::sync::LazyLock::new(Default::default);
        if terminal_id.is_empty() || data.is_empty() {
            return Err("empty terminal id or input".into());
        }
        let queue = {
            let mut queues = QUEUES.lock().map_err(|_| "terminal queues unavailable")?;
            queues.retain(|_, v| v.strong_count() > 0);
            let entry = queues
                .entry((
                    std::ptr::from_ref(self) as usize,
                    host_id.into(),
                    terminal_id.into(),
                ))
                .or_default();
            entry.upgrade().unwrap_or_else(|| {
                let q = Arc::new(Queue::new(()));
                *entry = Arc::downgrade(&q);
                q
            })
        };
        let destination = |h: &HostMemoryState| -> Result<_, String> {
            if !matches!(
                h.profile.state,
                HostConnectionState::OnlineDirect | HostConnectionState::OnlineRelay
            ) {
                return Err("host disconnected".into());
            }
            let slot = h
                .slot_terminal_ids
                .iter()
                .find_map(|(&slot, id)| {
                    (id == terminal_id
                        && slot != 0
                        && h.slot_confirmed_gen.get(&slot) == Some(&h.session_gen)
                        && !h.blocked_terminal_slots.contains(&slot)
                        && !h.pending_slot_create_by_slot.contains_key(&slot)
                        && !h.suppressed_legacy_temp_slots.contains_key(&slot))
                    .then_some(slot)
                })
                .ok_or("terminal not attached")?;
            Ok((
                h.session.clone().ok_or("no live session")?,
                slot,
                h.session_gen,
            ))
        };
        let (handle, slot, generation) = {
            let hosts = self.hosts.read().map_err(|_| "host unavailable")?;
            destination(hosts.get(host_id).ok_or("unknown host")?)?
        };
        let _turn = queue.lock().await;
        // Reserve capacity asynchronously, then revalidate under the host lock.
        // A blocked send must never follow a slot reassignment or reconnect.
        let permit = handle
            .reserve_wire_permit()
            .await
            .map_err(|_| "terminal attachment changed")?;
        let hosts = self.hosts.read().map_err(|_| "host unavailable")?;
        let (current, current_slot, current_gen) =
            destination(hosts.get(host_id).ok_or("terminal attachment changed")?)
                .map_err(|_| "terminal attachment changed")?;
        if generation != current_gen
            || current_slot != slot
            || !current.same_channel(&handle)
            || handle.is_closed()
        {
            return Err("terminal attachment changed".into());
        }
        permit.send(crate::OutboundPayload::Terminal(
            TerminalBinaryFrame::Input {
                slot,
                data: data.to_vec(),
            },
        ));
        Ok(())
    }

    pub async fn write_terminal_input_slot_checked(
        &self,
        host_id: &str,
        slot: u8,
        data: &[u8],
    ) -> Result<(), String> {
        type Queue = tokio::sync::Mutex<()>;
        type Queues = HashMap<(usize, String, u8), std::sync::Weak<Queue>>;
        static SLOT_QUEUES: std::sync::LazyLock<std::sync::Mutex<Queues>> =
            std::sync::LazyLock::new(Default::default);
        if data.is_empty() {
            return Err("empty terminal input".into());
        }
        if slot == 0 {
            return Err("invalid terminal slot".into());
        }
        let queue = {
            let mut queues = SLOT_QUEUES
                .lock()
                .map_err(|_| "terminal queues unavailable")?;
            queues.retain(|_, v| v.strong_count() > 0);
            let entry = queues
                .entry((std::ptr::from_ref(self) as usize, host_id.into(), slot))
                .or_default();
            entry.upgrade().unwrap_or_else(|| {
                let q = Arc::new(Queue::new(()));
                *entry = Arc::downgrade(&q);
                q
            })
        };
        let destination = |h: &HostMemoryState| -> Result<_, String> {
            if !matches!(
                h.profile.state,
                HostConnectionState::OnlineDirect | HostConnectionState::OnlineRelay
            ) {
                return Err("host disconnected".into());
            }
            if h.suppressed_legacy_temp_slots.contains_key(&slot)
                || h.blocked_terminal_slots.contains(&slot)
                || h.pending_slot_create_by_slot.contains_key(&slot)
            {
                return Err("terminal slot unavailable".into());
            }
            if !h.slot_terminal_ids.contains_key(&slot)
                || h.slot_confirmed_gen.get(&slot) != Some(&h.session_gen)
            {
                return Err("terminal not attached".into());
            }
            Ok((
                h.session.clone().ok_or("no live session")?,
                h.session_gen,
                h.slot_terminal_ids
                    .get(&slot)
                    .ok_or("terminal not attached")?
                    .clone(),
            ))
        };
        let (handle, generation, bound_tid) = {
            let hosts = self.hosts.read().map_err(|_| "host unavailable")?;
            destination(hosts.get(host_id).ok_or("unknown host")?)?
        };
        let _turn = queue.lock().await;
        let permit = handle
            .reserve_wire_permit()
            .await
            .map_err(|_| "terminal attachment changed")?;
        let hosts = self.hosts.read().map_err(|_| "host unavailable")?;
        let (current, current_gen, current_tid) =
            destination(hosts.get(host_id).ok_or("terminal attachment changed")?)
                .map_err(|_| "terminal attachment changed")?;
        if generation != current_gen
            || current_tid != bound_tid
            || !current.same_channel(&handle)
            || handle.is_closed()
        {
            return Err("terminal attachment changed".into());
        }
        permit.send(crate::OutboundPayload::Terminal(
            TerminalBinaryFrame::Input {
                slot,
                data: data.to_vec(),
            },
        ));
        Ok(())
    }

    pub fn terminal_screen(&self, host_id: &str) -> Option<TerminalScreenView> {
        let guard = self.hosts.read().ok()?;
        let state = guard.get(host_id)?;
        if state.terminals.is_empty() && state.active_terminal_id.is_none() {
            return None;
        }
        let slot = state.active_terminal_slot;
        Some(
            state
                .terminal_emulators
                .get(&slot)
                .map(TerminalGridEmulator::snapshot)
                .unwrap_or_else(|| TerminalGridEmulator::new(100, 30).snapshot()),
        )
    }

    pub fn terminal_scrollback(&self, host_id: &str) -> Vec<String> {
        let Ok(guard) = self.hosts.read() else {
            return Vec::new();
        };
        let Some(state) = guard.get(host_id) else {
            return Vec::new();
        };
        if state.terminals.is_empty() && state.active_terminal_id.is_none() {
            return Vec::new();
        }
        let slot = state.active_terminal_slot;
        state
            .terminal_emulators
            .get(&slot)
            .map(|emu| emu.scrollback_lines().to_vec())
            .unwrap_or_default()
    }

    pub fn terminal_screen_slot(&self, host_id: &str, slot: u8) -> Option<TerminalScreenView> {
        let guard = self.hosts.read().ok()?;
        let state = guard.get(host_id)?;
        Some(
            state
                .terminal_emulators
                .get(&slot.max(1))
                .map(TerminalGridEmulator::snapshot)
                .unwrap_or_else(|| TerminalGridEmulator::new(100, 30).snapshot()),
        )
    }

    pub fn terminal_screen_delta_slot(
        &self,
        host_id: &str,
        slot: u8,
        since_revision: u64,
    ) -> Option<TerminalScreenDeltaView> {
        let mut guard = self.hosts.write().ok()?;
        let state = guard.get_mut(host_id)?;
        let normalized_slot = slot.max(1);
        let emu = state.emulator_slot_mut(normalized_slot);
        Some(emu.snapshot_with_delta_for_slot(normalized_slot, since_revision))
    }

    pub fn start_terminal(self: &Arc<Self>, host_id: &str, cwd: &str, cols: u16, rows: u16) {
        let request_id = Uuid::new_v4();
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            let slot = h.active_terminal_slot.max(1);
            let emu = h.emulator_slot_mut(slot);
            emu.clear();
            emu.resize(cols, rows);
            h.begin_pending_slot_create(slot, request_id, false);
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::CreateTerminal {
                request_id,
                cwd: cwd.to_string(),
                title: Some("Orbit PTY".to_string()),
                cols,
                rows,
                slot: None,
            },
        );
    }

    /// Start a new PTY terminal explicitly bound to `slot` (`1..=250`), without mutating or
    /// depending on host-global `active_terminal_slot`.
    pub fn start_terminal_slot(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        cols: u16,
        rows: u16,
        slot: u8,
    ) {
        let normalized_slot = slot.clamp(1, 250);
        let request_id = Uuid::new_v4();
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            let emu = h.emulator_slot_mut(normalized_slot);
            emu.clear();
            emu.resize(cols, rows);
            h.begin_pending_slot_create(normalized_slot, request_id, true);
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::CreateTerminal {
                request_id,
                cwd: cwd.to_string(),
                title: Some("Orbit PTY".to_string()),
                cols,
                rows,
                slot: Some(normalized_slot),
            },
        );
    }

    pub fn attach_terminal(self: &Arc<Self>, host_id: &str, terminal_id: &str, slot: u8) {
        let slot = slot.max(1);
        let request_id = Uuid::new_v4();
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            let prev_id = h.slot_terminal_ids.get(&slot).map(String::as_str);
            if prev_id != Some(terminal_id) {
                h.emulator_slot_mut(slot).clear();
                h.pending_slot_frames.remove(&slot);
            }
            h.begin_pending_slot_attach(slot, request_id, terminal_id.to_string(), false);
            h.slot_terminal_ids.insert(slot, terminal_id.to_string());
            h.slot_confirmed_gen.remove(&slot);
            if h.session.is_some() {
                h.slot_attach_dispatched_gen.insert(slot, h.session_gen);
            }
            h.active_terminal_id = Some(terminal_id.to_string());
            h.active_terminal_slot = slot;
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::AttachTerminal {
                request_id,
                terminal_id: terminal_id.to_string(),
                slot,
            },
        );
    }

    /// Subscribe to a dedicated low-latency binary PTY byte stream for `(host_id, terminal_id)`.
    pub fn subscribe_terminal_binary(
        &self,
        host_id: &str,
        terminal_id: &str,
    ) -> TerminalBinaryReceiver {
        self.subscribe_terminal_binary_with_slot(host_id, terminal_id, None)
    }

    /// Subscribe to a dedicated binary PTY stream with an optional fallback wire slot when
    /// `terminal_id` is empty. Atomically seeds any buffered raw scrollback history before live
    /// bytes so late mounts and detached windows never miss output or observe duplicates.
    pub fn subscribe_terminal_binary_with_slot(
        &self,
        host_id: &str,
        terminal_id: &str,
        slot_fallback: Option<u8>,
    ) -> TerminalBinaryReceiver {
        let seq = self.terminal_binary_sub_seq.fetch_add(1, Ordering::Relaxed);
        let subscription_id = format!("term-bin-{seq}");
        let trimmed_tid = terminal_id.trim().to_string();
        let norm_slot = slot_fallback.map(|s| s.max(1));

        // Strict lock order: `hosts` -> `terminal_binary_subscribers` to prevent gaps or races
        // between history replay and incoming live PTY frames.
        let hosts_guard = self.hosts.read().ok();
        let replay = hosts_guard
            .as_ref()
            .and_then(|g| g.get(host_id))
            .and_then(|h| {
                if !trimmed_tid.is_empty() {
                    h.terminal_raw_history.get(&trimmed_tid).cloned()
                } else if let Some(slot) = norm_slot {
                    if h.suppressed_legacy_temp_slots.contains_key(&slot) {
                        None
                    } else {
                        h.slot_terminal_ids
                            .get(&slot)
                            .and_then(|tid| h.terminal_raw_history.get(tid))
                            .or_else(|| h.pending_slot_raw_history.get(&slot))
                            .cloned()
                    }
                } else {
                    None
                }
            })
            .unwrap_or_default();

        let queue = Arc::new(TerminalBinaryQueue::new(replay));
        if let Ok(mut subs) = self.terminal_binary_subscribers.lock() {
            subs.retain(|s| !s.queue.is_closed());
            subs.push(TerminalBinarySubscriberEntry {
                subscription_id: subscription_id.clone(),
                host_id: host_id.to_string(),
                terminal_id: trimmed_tid,
                slot_fallback: norm_slot,
                queue: Arc::clone(&queue),
            });
        }
        drop(hosts_guard);

        TerminalBinaryReceiver {
            subscription_id,
            queue,
        }
    }

    /// Unsubscribe and immediately close a binary PTY stream by `subscription_id`.
    pub fn unsubscribe_terminal_binary(&self, subscription_id: &str) -> bool {
        let mut removed = false;
        if let Ok(mut subs) = self.terminal_binary_subscribers.lock() {
            subs.retain(|sub| {
                if sub.subscription_id == subscription_id {
                    sub.queue.close();
                    removed = true;
                    false
                } else {
                    !sub.queue.is_closed()
                }
            });
        }
        removed
    }

    /// Count active (non-closed) binary PTY subscribers.
    pub fn active_terminal_binary_subscriber_count(&self) -> usize {
        self.terminal_binary_subscribers
            .lock()
            .map(|mut subs| {
                subs.retain(|s| !s.queue.is_closed());
                subs.len()
            })
            .unwrap_or(0)
    }

    /// Collect all live terminal bindings (existing slots + active binary PTY subscribers) that
    /// must be reattached after a host reconnects on a fresh `conn_gen`.
    /// Must be invoked while `self.hosts` write lock is held (maintains `hosts -> subscribers` order).
    pub(super) fn collect_reconnect_terminal_attaches(
        &self,
        host_id: &str,
        h: &mut HostMemoryState,
        conn_gen: u64,
        outbox: &[WireMessage],
    ) -> Vec<(Uuid, u8, String)> {
        let mut already_queued: HashSet<(u8, String)> = HashSet::new();
        for msg in outbox {
            if let WireMessage::AttachTerminal {
                terminal_id, slot, ..
            } = msg
            {
                let norm_slot = (*slot).max(1);
                already_queued.insert((norm_slot, terminal_id.clone()));
                h.slot_attach_dispatched_gen.insert(norm_slot, conn_gen);
            }
        }

        // Gather active binary subscriber terminal IDs for this host
        let active_sub_tids: Vec<String> = self
            .terminal_binary_subscribers
            .lock()
            .map(|mut subs| {
                subs.retain(|s| !s.queue.is_closed());
                subs.iter()
                    .filter(|s| s.host_id == host_id && !s.terminal_id.is_empty())
                    .map(|s| s.terminal_id.clone())
                    .collect()
            })
            .unwrap_or_default();

        // Ensure every active binary subscriber has a bound slot
        for tid in active_sub_tids {
            let already_mapped = h
                .slot_terminal_ids
                .values()
                .any(|mapped| mapped.as_str() == tid.as_str());
            if !already_mapped {
                let Some(slot) = allocate_free_terminal_slot(h) else {
                    tracing::warn!(%host_id, terminal_id = %tid, "Skipping reconnect attachment: no available terminal slot");
                    continue;
                };
                h.slot_terminal_ids.insert(slot, tid);
            }
        }

        let mut attaches: Vec<(Uuid, u8, String)> = Vec::new();
        let bound: Vec<(u8, String)> = h
            .slot_terminal_ids
            .iter()
            .map(|(&slot, tid)| (slot.max(1), tid.clone()))
            .collect();
        for (slot, tid) in bound {
            if already_queued.contains(&(slot, tid.clone()))
                || h.pending_slot_create_by_slot.contains_key(&slot)
            {
                continue;
            }
            let req_id = Uuid::new_v4();
            h.slot_attach_dispatched_gen.insert(slot, conn_gen);
            h.begin_pending_slot_attach(slot, req_id, tid.clone(), true);
            attaches.push((req_id, slot, tid));
        }
        attaches
    }

    /// Ensure `terminal_id` is bound to a wire slot on `host_id` for the current `session_gen`
    /// without disturbing the main window's active terminal slot if already mapped.
    pub fn ensure_terminal_attached(
        self: &Arc<Self>,
        host_id: &str,
        terminal_id: &str,
    ) -> Option<u8> {
        self.ensure_terminal_attached_checked(host_id, terminal_id)
            .ok()
    }

    pub fn ensure_terminal_attached_checked(
        self: &Arc<Self>,
        host_id: &str,
        terminal_id: &str,
    ) -> Result<u8, String> {
        let tid = terminal_id.trim();
        if host_id.trim().is_empty() || tid.is_empty() {
            return Err("host_id and terminal_id are required".into());
        }
        let mut attach_req: Option<(Uuid, u8)> = None;
        let resolved_slot = {
            let Ok(mut guard) = self.hosts.write() else {
                return Err("host state unavailable".into());
            };
            let h = guard
                .get_mut(host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            if let Some((&existing_slot, _)) = h
                .slot_terminal_ids
                .iter()
                .find(|(_, mapped_tid)| mapped_tid.as_str() == tid)
            {
                let attached_for_live_gen = h.session.is_some()
                    && h.slot_attach_dispatched_gen.get(&existing_slot) == Some(&h.session_gen);
                if !attached_for_live_gen {
                    let req_id = Uuid::new_v4();
                    h.slot_confirmed_gen.remove(&existing_slot);
                    if h.session.is_some() {
                        h.slot_attach_dispatched_gen
                            .insert(existing_slot, h.session_gen);
                    }
                    h.begin_pending_slot_attach(existing_slot, req_id, tid.to_string(), true);
                    attach_req = Some((req_id, existing_slot));
                }
                existing_slot
            } else {
                let slot = allocate_free_terminal_slot(h).ok_or("no available terminal slot")?;
                let req_id = Uuid::new_v4();
                h.emulator_slot_mut(slot).clear();
                h.pending_slot_frames.remove(&slot);
                h.slot_confirmed_gen.remove(&slot);
                h.begin_pending_slot_attach(slot, req_id, tid.to_string(), true);
                h.slot_terminal_ids.insert(slot, tid.to_string());
                if h.session.is_some() {
                    h.slot_attach_dispatched_gen.insert(slot, h.session_gen);
                }
                attach_req = Some((req_id, slot));
                slot
            }
        };
        if let Some((request_id, slot)) = attach_req {
            self.dispatch_wire_queued(
                host_id,
                WireMessage::AttachTerminal {
                    request_id,
                    terminal_id: tid.to_string(),
                    slot,
                },
            );
        }
        Ok(resolved_slot)
    }

    pub fn kill_terminal(self: &Arc<Self>, host_id: &str, terminal_id: &str) {
        let _ = self.store.delete_terminal(terminal_id);
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            h.terminals.retain(|t| t.terminal_id != terminal_id);
            h.terminal_raw_history.remove(terminal_id);
            let removed_slots: Vec<u8> = h
                .slot_terminal_ids
                .iter()
                .filter_map(|(&slot, mapped_tid)| (mapped_tid == terminal_id).then_some(slot))
                .collect();
            for slot in removed_slots {
                h.cancel_pending_slot_create(slot);
                h.slot_terminal_ids.remove(&slot);
                h.slot_attach_dispatched_gen.remove(&slot);
                h.slot_confirmed_gen.remove(&slot);
                h.pending_slot_frames.remove(&slot);
                if let Some(emu) = h.terminal_emulators.get_mut(&slot) {
                    emu.clear();
                }
            }
            if h.terminals.is_empty()
                && let Some(emu) = h.terminal_emulators.get_mut(&h.active_terminal_slot)
            {
                emu.clear();
            }
            if h.active_terminal_id.as_deref() == Some(terminal_id) {
                h.active_terminal_id = h.terminals.first().map(|t| t.terminal_id.clone());
            }
            if let Ok(mut subs) = self.terminal_binary_subscribers.lock() {
                subs.retain(|sub| {
                    if sub.host_id == host_id && sub.terminal_id == terminal_id {
                        sub.queue.close();
                        false
                    } else {
                        !sub.queue.is_closed()
                    }
                });
            }
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::KillTerminal {
                request_id: Uuid::new_v4(),
                terminal_id: terminal_id.to_string(),
            },
        );
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
    }

    /// Sends a terminal binary frame immediately when `slot` is confirmed attached on the active
    /// `session_gen`, or queues it in strict FIFO order on `pending_slot_frames[slot]` until
    /// `WireMessage::TerminalAttached` confirms the daemon has bound the slot.
    pub(super) fn enqueue_or_send_terminal_frame(
        &self,
        host_id: &str,
        slot: u8,
        frame: TerminalBinaryFrame,
    ) {
        let slot = slot.max(1);
        let mut send_now: Option<(HostSessionHandle, TerminalBinaryFrame)> = None;
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            if h.suppressed_legacy_temp_slots.contains_key(&slot) {
                // R4-P0: Reject all input and resize frames targeting an unclaimed
                // legacy-daemon temporary slot so nothing leaks into the rebound PTY.
                return;
            }
            if let TerminalBinaryFrame::Resize { cols, rows, .. } = frame {
                h.emulator_slot_mut(slot).resize(cols, rows);
            }
            let has_pending_create = h.pending_slot_create_by_slot.contains_key(&slot);
            let slot_blocked = h.blocked_terminal_slots.contains(&slot);
            let slot_confirmed = !has_pending_create
                && !slot_blocked
                && h.slot_confirmed_gen.get(&slot) == Some(&h.session_gen);
            if slot_confirmed && let Some(handle) = h.session.clone() {
                send_now = Some((handle, frame));
            } else if has_pending_create || h.slot_terminal_ids.contains_key(&slot) {
                let q = h.pending_slot_frames.entry(slot).or_default();
                push_pending_slot_frame(q, frame);
            } else if slot_blocked {
                // Previous `CreateTerminal` replacement failed on this slot; refuse to leak
                // keystrokes into the previously bound PTY until a new attach/create succeeds.
            } else if let Some(handle) = h.session.clone() {
                // Legacy slot-only call with no tracked terminal_id binding
                send_now = Some((handle, frame));
            }
        }
        if let Some((handle, frame)) = send_now {
            self.runtime.spawn(async move {
                let _ = handle.send_terminal(frame).await;
            });
        }
    }

    pub fn send_terminal_input(&self, host_id: &str, input_bytes: Vec<u8>) {
        let slot = self
            .hosts
            .read()
            .ok()
            .and_then(|g| g.get(host_id).map(|h| h.active_terminal_slot));
        if let Some(s) = slot {
            self.send_terminal_input_slot(host_id, s, input_bytes);
        }
    }

    pub fn send_terminal_input_by_id(
        self: &Arc<Self>,
        host_id: &str,
        terminal_id: &str,
        input_bytes: Vec<u8>,
    ) {
        if let Some(slot) = self.ensure_terminal_attached(host_id, terminal_id) {
            self.send_terminal_input_slot(host_id, slot, input_bytes);
        }
    }

    pub fn send_terminal_input_slot(&self, host_id: &str, slot: u8, input_bytes: Vec<u8>) {
        let slot = slot.max(1);
        self.enqueue_or_send_terminal_frame(
            host_id,
            slot,
            TerminalBinaryFrame::Input {
                slot,
                data: input_bytes,
            },
        );
    }

    pub fn resize_terminal(&self, host_id: &str, cols: u16, rows: u16) {
        let slot = self
            .hosts
            .read()
            .ok()
            .and_then(|g| g.get(host_id).map(|h| h.active_terminal_slot));
        if let Some(s) = slot {
            self.resize_terminal_slot(host_id, s, cols, rows);
        }
    }

    pub fn resize_terminal_by_id(
        self: &Arc<Self>,
        host_id: &str,
        terminal_id: &str,
        cols: u16,
        rows: u16,
    ) {
        if let Some(slot) = self.ensure_terminal_attached(host_id, terminal_id) {
            self.resize_terminal_slot(host_id, slot, cols, rows);
        }
    }

    pub fn resize_terminal_slot(&self, host_id: &str, slot: u8, cols: u16, rows: u16) {
        let slot = slot.max(1);
        self.enqueue_or_send_terminal_frame(
            host_id,
            slot,
            TerminalBinaryFrame::Resize { slot, cols, rows },
        );
    }

    pub(super) fn dispatch_terminal_binary_bytes(
        &self,
        host_id: &str,
        slot: u8,
        resolved_terminal_id: Option<&str>,
        data: &[u8],
        is_snapshot: bool,
        make_resync: impl Fn() -> Vec<u8>,
    ) {
        if data.is_empty() {
            return;
        }
        if let Ok(mut subs) = self.terminal_binary_subscribers.lock() {
            subs.retain(|sub| {
                if sub.queue.is_closed() {
                    return false;
                }
                if matches_terminal_binary_subscriber(sub, host_id, slot, resolved_terminal_id) {
                    sub.queue.push_frame(data, is_snapshot, &make_resync)
                } else {
                    true
                }
            });
        }
    }

    pub(super) fn handle_inbound_terminal(&self, host_id: &str, frame: TerminalBinaryFrame) {
        let mut raw_out: Option<(u8, Vec<u8>)> = None;
        if let Ok(mut guard) = self.hosts.write()
            && let Some(state) = guard.get_mut(host_id)
        {
            match frame {
                TerminalBinaryFrame::Output { slot, data } => {
                    raw_out = self.apply_terminal_frame(host_id, state, slot, data, false);
                }
                TerminalBinaryFrame::Snapshot { slot, data } => {
                    raw_out = self.apply_terminal_frame(host_id, state, slot, data, true);
                }
                TerminalBinaryFrame::Resize { slot, cols, rows } => {
                    let slot = slot.max(1);
                    if state.suppressed_legacy_temp_slots.contains_key(&slot) {
                        return;
                    }
                    state.emulator_slot_mut(slot).resize(cols, rows);
                }
                TerminalBinaryFrame::Input { .. } => {}
            }
        }

        if let Some((slot, raw_bytes)) = raw_out {
            self.emit(|revision| CoreNotification::TerminalChanged {
                revision,
                host_id: host_id.to_string(),
                slot,
                raw_bytes,
            });
        }
    }

    fn apply_terminal_frame(
        &self,
        host_id: &str,
        state: &mut HostMemoryState,
        slot: u8,
        data: Vec<u8>,
        is_snapshot: bool,
    ) -> Option<(u8, Vec<u8>)> {
        let slot = slot.max(1);
        if state.suppressed_legacy_temp_slots.contains_key(&slot)
            || (!is_snapshot && state.rebinding_drop_slots.contains_key(&slot))
        {
            return None;
        }
        let emu = state.emulator_slot_mut(slot);
        if is_snapshot {
            emu.clear();
        }
        emu.process(&data);
        let resync_fn = || {
            state
                .terminal_emulators
                .get(&slot)
                .map(TerminalGridEmulator::render_resync_bytes)
                .unwrap_or_else(|| TERMINAL_RESYNC_RESET_SEQ.to_vec())
        };
        let resolved_tid = state.slot_terminal_ids.get(&slot).cloned();
        let hist = if let Some(ref tid) = resolved_tid {
            state.terminal_raw_history.entry(tid.clone()).or_default()
        } else {
            state.pending_slot_raw_history.entry(slot).or_default()
        };
        if is_snapshot {
            hist.clear();
        }
        append_terminal_history_or_resync(hist, &data, MAX_TERMINAL_RAW_HISTORY_BYTES, resync_fn);
        self.dispatch_terminal_binary_bytes(
            host_id,
            slot,
            resolved_tid.as_deref(),
            &data,
            is_snapshot,
            resync_fn,
        );
        Some((slot, data))
    }
}

#[cfg(test)]
mod checked_tests {
    use super::*;
    fn terminal_fixture() -> (
        Arc<OrbitAppCore>,
        String,
        tokio::sync::mpsc::Receiver<crate::OutboundPayload>,
    ) {
        let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
        let host_id = "host_git_test".to_string();
        let (handle, rx) = crate::HostSessionHandle::new_test_channel();
        let mut mem = HostMemoryState::new(SavedHostProfile {
            host_id: host_id.clone(),
            hostname: "git-test-host".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::DirectOnly,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "test-key".into(),
            direct_endpoints: Vec::new(),
            relay_url: None,
            pairing_secret: "secret".into(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        mem.session_gen = 1;
        mem.session = Some(handle);
        core.hosts
            .write()
            .expect("hosts")
            .insert(host_id.clone(), mem);
        (core, host_id, rx)
    }

    #[test]
    fn checked_fifo_and_reconnect() {
        let (core, id, mut rx) = terminal_fixture();
        let welcome = WireMessage::Welcome {
            host: Box::new(orbit_protocol::HostInfo {
                host_id: id.clone(),
                hostname: "upgraded-box".into(),
                os: "macos".into(),
                arch: "aarch64".into(),
                public_key_b64: "pk".into(),
                protocol_version: orbit_protocol::PROTOCOL_VERSION,
                daemon_version: "0.12.0".into(),
                available_providers: vec![],
                relay_url: None,
                direct_endpoints: vec![],
                board_cas_supported: true,
                supports_safe_queue_flush: false,
                composer_draft_sync_supported: false,
                supports_rich_side_sessions: false,
                supports_exact_create_mode: false,
                supports_media_preview: false,
                supports_cli_install: false,
                supports_command_kernel_v2: false,
            }),
        };
        for _ in 0..2 {
            {
                let mut hosts = core.hosts.write().expect("hosts");
                let host = hosts.get_mut(&id).expect("host");
                host.profile.state = HostConnectionState::ConnectingDirect;
                host.session_gen += 1;
            }
            let before = core.fleet_overview().revision;
            core.handle_inbound_wire(&id, welcome.clone());
            assert!(core.fleet_overview().revision > before);
            let hosts = core.hosts.read().expect("hosts");
            let host = hosts.get(&id).expect("host");
            assert_eq!(host.daemon_version.as_deref(), Some("0.12.0"));
            assert_eq!(host.profile.state, HostConnectionState::OnlineDirect);
        }
        core.runtime.block_on(async {
            let send = |bytes: &'static [u8]| core.write_terminal_input_checked(&id, "term", bytes);
            assert!(send(b"x").await.is_err());
            {
                let mut hosts = core.hosts.write().expect("hosts");
                let h = hosts.get_mut(&id).expect("host");
                h.slot_terminal_ids.insert(1, "term".into());
                h.slot_confirmed_gen.insert(1, h.session_gen);
            }
            let (a, b) = tokio::join!(send(b"a"), send(b"b"));
            assert!(a.is_ok() && b.is_ok());
            for expected in [b"a", b"b"] {
                let frame = rx.recv().await;
                assert!(matches!(frame, Some(crate::OutboundPayload::Terminal(
                    TerminalBinaryFrame::Input { data, .. }
                )) if data == expected));
            }
            for _ in 0..32 {
                send(b"full").await.expect("fill channel");
            }
            let pending = send(b"stale");
            tokio::pin!(pending);
            tokio::select! {
                biased;
                _ = &mut pending => panic!("full channel must wait"),
                _ = tokio::task::yield_now() => {}
            }
            {
                let mut hosts = core.hosts.write().expect("hosts");
                let h = hosts.get_mut(&id).expect("host");
                h.session_gen += 1;
                h.slot_confirmed_gen.insert(1, h.session_gen);
            }
            assert!(rx.recv().await.is_some());
            assert!(pending.await.is_err());
            drop(rx);
            assert!(send(b"x").await.is_err());
            core.hosts
                .write()
                .expect("hosts")
                .get_mut(&id)
                .expect("host")
                .profile
                .state = HostConnectionState::Disconnected;
            assert!(send(b"x").await.is_err());
        });
    }
}
