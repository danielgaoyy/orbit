//! Generation-counted Multi-Host Fleet Slot Interner (`(HostSlot, HostGen)`, `AgentHandle`,
//! `TurnSlot`) preventing ABA collisions across host unpair/re-pair and subagent churn.

use std::collections::HashMap;

use orbit_ffi_c::{OrbitRecordHeaderC, OrbitStreamKind, ScopedStreamTarget};

#[derive(Debug, Clone)]
struct HostSlotEntry {
    host_id: Option<String>,
    host_gen: u16,
}

#[derive(Debug, Clone)]
struct AgentSlotEntry {
    scoped_key: Option<(u16, u16, String)>,
    agent_gen: u8,
}

#[derive(Debug, Default)]
pub struct FleetSlotInterner {
    host_by_id: HashMap<String, u16>,
    host_slots: Vec<HostSlotEntry>,
    free_host_slots: Vec<u16>,

    agent_by_key: HashMap<(u16, u16, String), u32>,
    agent_slots: Vec<AgentSlotEntry>,
    free_agent_slots: Vec<u32>,

    turn_by_key: HashMap<(u32, String), u32>,
    turn_id_by_slot: HashMap<(u32, u32), String>,
    next_turn_slot: u32,
}

impl FleetSlotInterner {
    pub fn new() -> Self {
        Self {
            next_turn_slot: 1,
            ..Default::default()
        }
    }

    #[inline]
    fn bump_gen_u16(prev: u16) -> u16 {
        let next = prev.wrapping_add(1);
        if next == 0 { 1 } else { next }
    }

    #[inline]
    fn bump_gen_u8(prev: u8) -> u8 {
        let next = prev.wrapping_add(1);
        if next == 0 { 1 } else { next }
    }

    /// Intern `host_id` into a generation-safe `(host_slot, host_gen)` pair.
    pub fn intern_host(&mut self, host_id: &str) -> (u16, u16) {
        if let Some(&slot) = self.host_by_id.get(host_id) {
            let gen_id = self.host_slots[slot as usize].host_gen;
            return (slot, gen_id);
        }
        if let Some(reused) = self.free_host_slots.pop() {
            let entry = &mut self.host_slots[reused as usize];
            entry.host_id = Some(host_id.to_owned());
            entry.host_gen = Self::bump_gen_u16(entry.host_gen);
            let gen_id = entry.host_gen;
            self.host_by_id.insert(host_id.to_owned(), reused);
            (reused, gen_id)
        } else {
            let slot = self.host_slots.len() as u16;
            self.host_slots.push(HostSlotEntry {
                host_id: Some(host_id.to_owned()),
                host_gen: 1,
            });
            self.host_by_id.insert(host_id.to_owned(), slot);
            (slot, 1)
        }
    }

    /// Unregister `host_id`, recycling its `host_slot` so any future host reusing that slot gets a
    /// strictly incremented `host_gen` (invalidating stale async callbacks from the old host!).
    pub fn release_host(&mut self, host_id: &str) -> bool {
        let Some(slot) = self.host_by_id.remove(host_id) else {
            return false;
        };
        let old_gen = self.host_slots[slot as usize].host_gen;
        self.host_slots[slot as usize].host_id = None;
        self.free_host_slots.push(slot);

        let stale_agents: Vec<(u16, u16, String)> = self
            .agent_by_key
            .keys()
            .filter(|(hs, hg, _)| *hs == slot && *hg == old_gen)
            .cloned()
            .collect();
        for key in stale_agents {
            if let Some(a_slot) = self.agent_by_key.remove(&key) {
                self.agent_slots[a_slot as usize].scoped_key = None;
                self.free_agent_slots.push(a_slot);
                self.turn_by_key.retain(|(handle, _), _| {
                    let (_, s) = OrbitRecordHeaderC::unpack_agent_handle(*handle);
                    s != a_slot
                });
                self.turn_id_by_slot.retain(|(handle, _), _| {
                    let (_, s) = OrbitRecordHeaderC::unpack_agent_handle(*handle);
                    s != a_slot
                });
            }
        }
        true
    }

    pub fn resolve_host_id(&self, host_slot: u16, host_gen: u16) -> Option<&str> {
        let entry = self.host_slots.get(host_slot as usize)?;
        if entry.host_gen != host_gen {
            return None;
        }
        entry.host_id.as_deref()
    }

    /// Intern `(host_id, agent_id)` into a packed 32-bit `agent_handle = (agent_gen << 24) | slot`.
    pub fn intern_agent(&mut self, host_id: &str, agent_id: &str) -> (u16, u16, u32) {
        let (host_slot, host_gen) = self.intern_host(host_id);
        let key = (host_slot, host_gen, agent_id.to_owned());
        if let Some(&a_slot) = self.agent_by_key.get(&key) {
            let a_gen = self.agent_slots[a_slot as usize].agent_gen;
            return (
                host_slot,
                host_gen,
                OrbitRecordHeaderC::pack_agent_handle(a_gen, a_slot),
            );
        }

        let (a_slot, a_gen) = if let Some(reused) = self.free_agent_slots.pop() {
            let entry = &mut self.agent_slots[reused as usize];
            entry.scoped_key = Some(key.clone());
            entry.agent_gen = Self::bump_gen_u8(entry.agent_gen);
            (reused, entry.agent_gen)
        } else {
            let slot = (self.agent_slots.len() as u32) & 0x00FF_FFFF;
            self.agent_slots.push(AgentSlotEntry {
                scoped_key: Some(key.clone()),
                agent_gen: 1,
            });
            (slot, 1)
        };
        self.agent_by_key.insert(key, a_slot);
        (
            host_slot,
            host_gen,
            OrbitRecordHeaderC::pack_agent_handle(a_gen, a_slot),
        )
    }

    pub fn release_agent(&mut self, host_id: &str, agent_id: &str) -> bool {
        let Some(&host_slot) = self.host_by_id.get(host_id) else {
            return false;
        };
        let host_gen = self.host_slots[host_slot as usize].host_gen;
        let key = (host_slot, host_gen, agent_id.to_owned());
        let Some(a_slot) = self.agent_by_key.remove(&key) else {
            return false;
        };
        let a_gen = self.agent_slots[a_slot as usize].agent_gen;
        let handle = OrbitRecordHeaderC::pack_agent_handle(a_gen, a_slot);
        self.agent_slots[a_slot as usize].scoped_key = None;
        self.free_agent_slots.push(a_slot);
        self.turn_by_key.retain(|(h, _), _| *h != handle);
        self.turn_id_by_slot.retain(|(h, _), _| *h != handle);
        true
    }

    pub fn resolve_agent_id(
        &self,
        host_slot: u16,
        host_gen: u16,
        agent_handle: u32,
    ) -> Option<&str> {
        let _ = self.resolve_host_id(host_slot, host_gen)?;
        let (a_gen, a_slot) = OrbitRecordHeaderC::unpack_agent_handle(agent_handle);
        let entry = self.agent_slots.get(a_slot as usize)?;
        if entry.agent_gen != a_gen {
            return None;
        }
        let (hs, hg, ref aid) = *entry.scoped_key.as_ref()?;
        (hs == host_slot && hg == host_gen).then_some(aid.as_str())
    }

    pub fn intern_turn(&mut self, agent_handle: u32, turn_id: Option<&str>) -> u32 {
        let Some(tid) = turn_id.filter(|s| !s.is_empty()) else {
            return 0;
        };
        let key = (agent_handle, tid.to_owned());
        if let Some(&slot) = self.turn_by_key.get(&key) {
            return slot;
        }
        if self.next_turn_slot == 0 {
            self.next_turn_slot = 1;
        }
        let slot = self.next_turn_slot;
        self.next_turn_slot = self.next_turn_slot.wrapping_add(1);
        self.turn_by_key.insert(key, slot);
        self.turn_id_by_slot
            .insert((agent_handle, slot), tid.to_owned());
        slot
    }

    pub fn resolve_turn_id(&self, agent_handle: u32, turn_slot: u32) -> Option<&str> {
        if turn_slot == 0 {
            return None;
        }
        self.turn_id_by_slot
            .get(&(agent_handle, turn_slot))
            .map(String::as_str)
    }

    pub fn resolve_target(
        &mut self,
        host_id: &str,
        agent_id: &str,
        turn_id: Option<&str>,
        stream_kind: OrbitStreamKind,
    ) -> ScopedStreamTarget {
        let (host_slot, host_gen, agent_handle) = self.intern_agent(host_id, agent_id);
        let turn_slot = self.intern_turn(agent_handle, turn_id);
        ScopedStreamTarget {
            host_slot,
            host_gen,
            agent_handle,
            turn_slot,
            stream_kind,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn slot_interner_bumps_host_and_agent_generations_preventing_aba_collisions() {
        let mut interner = FleetSlotInterner::new();
        let (hs1, hg1, ah1) = interner.intern_agent("host_alpha", "ag_1");
        assert_eq!(hs1, 0);
        assert_eq!(hg1, 1);
        assert_eq!(interner.resolve_agent_id(hs1, hg1, ah1), Some("ag_1"));

        // Unpair `host_alpha` and pair `host_beta` -> reuses slot 0 with `host_gen = 2`!
        assert!(interner.release_host("host_alpha"));
        assert_eq!(interner.resolve_host_id(hs1, hg1), None);
        assert_eq!(interner.resolve_agent_id(hs1, hg1, ah1), None);

        let (hs2, hg2, ah2) = interner.intern_agent("host_beta", "ag_1");
        assert_eq!(hs2, hs1, "recycled host slot 0");
        assert_eq!(hg2, 2, "incremented host_gen");
        assert_ne!(ah2, ah1, "incremented agent_gen");
        assert_eq!(interner.resolve_agent_id(hs2, hg2, ah1), None);
        assert_eq!(interner.resolve_agent_id(hs2, hg2, ah2), Some("ag_1"));
    }
}
