use std::collections::{HashMap, HashSet, VecDeque};

pub(crate) const MAX_MEMORY_CWD_CACHE_ENTRIES: usize = 2048;
pub(crate) const MAX_KNOWN_AMBIGUOUS_MEMORIES: usize = 2048;
pub(crate) const MAX_DELETED_MEMORY_HISTORY: usize = 2048;
pub(crate) const MAX_WORKSPACE_ALIAS_ENTRIES: usize = 2048;
pub(crate) const MAX_TRACKED_MEMORY_HOSTS: usize = 2048;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum CachedMemoryCwd {
    Unique(String),
    Ambiguous,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum DeletedWorkspace {
    /// Canonical `workspace_root` proven by a daemon list/confirm response.
    Canonical(String),
    /// Raw request `cwd` passed directly to explicit 3-arg delete without prior daemon resolution.
    UnresolvedRaw(String),
}

impl DeletedWorkspace {
    fn as_str(&self) -> &str {
        match self {
            Self::Canonical(s) | Self::UnresolvedRaw(s) => s.as_str(),
        }
    }
}

#[derive(Clone, Debug)]
struct HostWorkspaceHistory {
    first_cwd: String,
    has_multiple_workspaces: bool,
    had_lru_eviction: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum HostTwoArgDegradeReason {
    MultiWorkspaceCacheEviction,
    AmbiguityHistoryCapacityExceeded,
    DeletedHistoryCapacityExceeded,
    WorkspaceAliasCapacityExceeded,
}

impl HostTwoArgDegradeReason {
    fn error_message(self) -> &'static str {
        match self {
            Self::MultiWorkspaceCacheEviction => {
                "project memory workspace cwd is ambiguous after multi-workspace cache eviction on this host; provide explicit cwd"
            }
            Self::AmbiguityHistoryCapacityExceeded => {
                "project memory ambiguity history capacity (2048) exceeded on this host; provide explicit cwd"
            }
            Self::DeletedHistoryCapacityExceeded => {
                "project memory deletion history capacity (2048) exceeded on this host; provide explicit cwd"
            }
            Self::WorkspaceAliasCapacityExceeded => {
                "project memory workspace alias capacity (2048) exceeded on this host; provide explicit cwd"
            }
        }
    }
}

type CacheKey = (String, String);

struct BoundedLru<V, const CAP: usize> {
    map: HashMap<CacheKey, (V, u64)>,
    order: VecDeque<(CacheKey, u64)>,
    next_seq: u64,
}

impl<V, const CAP: usize> Default for BoundedLru<V, CAP> {
    fn default() -> Self {
        Self {
            map: HashMap::new(),
            order: VecDeque::new(),
            next_seq: 0,
        }
    }
}

impl<V, const CAP: usize> BoundedLru<V, CAP> {
    fn get(&self, key: &CacheKey) -> Option<&V> {
        self.map.get(key).map(|(v, _)| v)
    }

    fn get_mut(&mut self, key: &CacheKey) -> Option<&mut V> {
        self.map.get_mut(key).map(|(v, _)| v)
    }

    fn bump_existing(&mut self, key: &CacheKey, f: impl FnOnce(&mut V)) -> bool {
        let Some((val, prev_seq)) = self.map.get_mut(key) else {
            return false;
        };
        self.next_seq = self.next_seq.wrapping_add(1);
        let seq = self.next_seq;
        f(val);
        *prev_seq = seq;
        self.order.push_back((key.clone(), seq));
        self.maybe_compact();
        true
    }

    fn insert_new(&mut self, key: CacheKey, val: V, mut on_evict: impl FnMut(&CacheKey)) {
        while self.map.len() >= CAP {
            let Some((oldest_key, oldest_seq)) = self.order.pop_front() else {
                break;
            };
            if self
                .map
                .get(&oldest_key)
                .is_some_and(|(_, cur_seq)| *cur_seq == oldest_seq)
            {
                self.map.remove(&oldest_key);
                on_evict(&oldest_key);
            }
        }
        self.next_seq = self.next_seq.wrapping_add(1);
        let seq = self.next_seq;
        self.map.insert(key.clone(), (val, seq));
        self.order.push_back((key, seq));
        self.maybe_compact();
    }

    fn remove(&mut self, key: &CacheKey) {
        if self.map.remove(key).is_some() {
            self.maybe_compact();
        }
    }

    #[cfg(test)]
    fn len(&self) -> usize {
        self.map.len()
    }

    fn maybe_compact(&mut self) {
        if self.order.len() <= CAP.saturating_mul(4) {
            return;
        }
        let map = &self.map;
        self.order
            .retain(|(k, seq)| map.get(k).is_some_and(|(_, cur_seq)| *cur_seq == *seq));
    }
}

/// Strictly bounded LRU `(host_id, memory_id) -> CachedMemoryCwd` cache with fail-closed
/// multi-workspace ambiguity protection and authoritative daemon workspace-root correlation.
#[derive(Default)]
pub(crate) struct BoundedMemoryCwdCache {
    entries: BoundedLru<CachedMemoryCwd, MAX_MEMORY_CWD_CACHE_ENTRIES>,
    known_ambiguous: HashSet<CacheKey>,
    known_ambiguous_order: VecDeque<CacheKey>,
    deleted_memory_history: BoundedLru<DeletedWorkspace, MAX_DELETED_MEMORY_HISTORY>,
    request_cwd_to_workspace_root: BoundedLru<String, MAX_WORKSPACE_ALIAS_ENTRIES>,
    host_history: HashMap<String, HostWorkspaceHistory>,
    legacy_two_arg_degraded_hosts: HashMap<String, HostTwoArgDegradeReason>,
    global_two_arg_degraded: bool,
}

impl BoundedMemoryCwdCache {
    fn mark_host_degraded(&mut self, host_id: &str, reason: HostTwoArgDegradeReason) {
        if self.legacy_two_arg_degraded_hosts.contains_key(host_id) {
            return;
        }
        if self.legacy_two_arg_degraded_hosts.len() >= MAX_TRACKED_MEMORY_HOSTS {
            self.global_two_arg_degraded = true;
            return;
        }
        self.legacy_two_arg_degraded_hosts
            .insert(host_id.to_string(), reason);
    }

    fn record_known_ambiguous(&mut self, key: &CacheKey) {
        if self.known_ambiguous.contains(key) {
            return;
        }
        while self.known_ambiguous.len() >= MAX_KNOWN_AMBIGUOUS_MEMORIES {
            let Some(oldest) = self.known_ambiguous_order.pop_front() else {
                break;
            };
            if self.known_ambiguous.remove(&oldest) {
                self.mark_host_degraded(
                    &oldest.0,
                    HostTwoArgDegradeReason::AmbiguityHistoryCapacityExceeded,
                );
            }
        }
        self.known_ambiguous.insert(key.clone());
        self.known_ambiguous_order.push_back(key.clone());
    }

    fn note_host_workspace(&mut self, host_id: &str, canonical_or_raw_cwd: &str) {
        if let Some(hist) = self.host_history.get_mut(host_id) {
            if hist.first_cwd != canonical_or_raw_cwd {
                hist.has_multiple_workspaces = true;
            }
            if hist.has_multiple_workspaces && hist.had_lru_eviction {
                self.mark_host_degraded(
                    host_id,
                    HostTwoArgDegradeReason::MultiWorkspaceCacheEviction,
                );
            }
            return;
        }
        if self.host_history.len() >= MAX_TRACKED_MEMORY_HOSTS {
            self.global_two_arg_degraded = true;
            return;
        }
        self.host_history.insert(
            host_id.to_string(),
            HostWorkspaceHistory {
                first_cwd: canonical_or_raw_cwd.to_string(),
                has_multiple_workspaces: false,
                had_lru_eviction: false,
            },
        );
    }

    fn note_host_lru_eviction(&mut self, evicted_host: &str) {
        if let Some(hist) = self.host_history.get_mut(evicted_host) {
            hist.had_lru_eviction = true;
            if hist.has_multiple_workspaces {
                self.mark_host_degraded(
                    evicted_host,
                    HostTwoArgDegradeReason::MultiWorkspaceCacheEviction,
                );
            }
        } else {
            self.mark_host_degraded(
                evicted_host,
                HostTwoArgDegradeReason::MultiWorkspaceCacheEviction,
            );
        }
    }

    pub(crate) fn record_workspace_alias(
        &mut self,
        host_id: &str,
        raw_request_cwd: &str,
        canonical_workspace_root: &str,
    ) {
        if raw_request_cwd.trim().is_empty() || canonical_workspace_root.trim().is_empty() {
            return;
        }
        self.note_host_workspace(host_id, canonical_workspace_root);
        let key = (host_id.to_string(), raw_request_cwd.to_string());
        if self
            .request_cwd_to_workspace_root
            .bump_existing(&key, |prev| {
                if prev.as_str() != canonical_workspace_root {
                    *prev = canonical_workspace_root.to_string();
                }
            })
        {
            return;
        }
        let mut evicted_hosts = Vec::new();
        self.request_cwd_to_workspace_root.insert_new(
            key,
            canonical_workspace_root.to_string(),
            |evicted| evicted_hosts.push(evicted.0.clone()),
        );
        for host in evicted_hosts {
            self.mark_host_degraded(
                &host,
                HostTwoArgDegradeReason::WorkspaceAliasCapacityExceeded,
            );
        }
    }

    pub(crate) fn record(&mut self, host_id: &str, memory_id: &str, canonical_cwd: &str) {
        self.note_host_workspace(host_id, canonical_cwd);
        let key = (host_id.to_string(), memory_id.to_string());
        let deleted_in_other_workspace = self
            .deleted_memory_history
            .get(&key)
            .is_some_and(|deleted_ws| deleted_ws.as_str() != canonical_cwd);
        if deleted_in_other_workspace {
            self.record_known_ambiguous(&key);
        }
        let known_ambig = self.known_ambiguous.contains(&key);
        let mut became_ambiguous = false;
        if self.entries.bump_existing(&key, |state| {
            became_ambiguous = matches!(state, CachedMemoryCwd::Unique(p) if p != canonical_cwd);
            if became_ambiguous || deleted_in_other_workspace || known_ambig {
                *state = CachedMemoryCwd::Ambiguous;
            }
        }) {
            if became_ambiguous {
                self.record_known_ambiguous(&key);
            }
            return;
        }

        let state = if deleted_in_other_workspace || known_ambig {
            CachedMemoryCwd::Ambiguous
        } else {
            CachedMemoryCwd::Unique(canonical_cwd.to_string())
        };
        let mut evicted_hosts = Vec::new();
        self.entries
            .insert_new(key, state, |evicted| evicted_hosts.push(evicted.0.clone()));
        for host in evicted_hosts {
            self.note_host_lru_eviction(&host);
        }
    }

    pub(crate) fn resolve_legacy_two_arg(
        &self,
        host_id: &str,
        memory_id: &str,
    ) -> Result<String, String> {
        let key = (host_id.to_string(), memory_id.to_string());
        if self.known_ambiguous.contains(&key) {
            return Err(
                "project memory workspace cwd is ambiguous across multiple workspaces; provide explicit cwd"
                    .to_string(),
            );
        }
        if let Some(reason) = self.legacy_two_arg_degraded_hosts.get(host_id) {
            return Err(reason.error_message().to_string());
        }
        if self.global_two_arg_degraded {
            return Err(
                "project memory host tracking capacity (2048 hosts) saturated; provide explicit cwd"
                    .to_string(),
            );
        }
        match self.entries.get(&key) {
            Some(CachedMemoryCwd::Unique(cwd)) => Ok(cwd.clone()),
            Some(CachedMemoryCwd::Ambiguous) => Err(
                "project memory workspace cwd is ambiguous across multiple workspaces; provide explicit cwd"
                    .to_string(),
            ),
            None => Err(
                "project memory workspace cwd unknown; list project memories first or provide cwd"
                    .to_string(),
            ),
        }
    }

    /// Records a daemon-confirmed deletion for `(host_id, memory_id)`.
    pub(crate) fn record_deleted_for_workspace(
        &mut self,
        host_id: &str,
        memory_id: &str,
        raw_request_cwd: &str,
        was_explicit_cwd: bool,
    ) {
        let key = (host_id.to_string(), memory_id.to_string());
        let deleted_workspace = if !was_explicit_cwd {
            DeletedWorkspace::Canonical(raw_request_cwd.to_string())
        } else if let Some(canonical_root) = self
            .request_cwd_to_workspace_root
            .get(&(host_id.to_string(), raw_request_cwd.to_string()))
        {
            DeletedWorkspace::Canonical(canonical_root.clone())
        } else if self
            .entries
            .get(&key)
            .is_some_and(|s| matches!(s, CachedMemoryCwd::Unique(r) if r == raw_request_cwd))
            || self.deleted_memory_history.get(&key).is_some_and(
                |ws| matches!(ws, DeletedWorkspace::Canonical(r) if r == raw_request_cwd),
            )
        {
            DeletedWorkspace::Canonical(raw_request_cwd.to_string())
        } else {
            DeletedWorkspace::UnresolvedRaw(raw_request_cwd.to_string())
        };

        self.note_host_workspace(host_id, deleted_workspace.as_str());

        let cross_workspace_with_cached = self.entries.get(&key).is_some_and(|s| {
            matches!(s, CachedMemoryCwd::Unique(cached_root) if cached_root != deleted_workspace.as_str())
        });
        if cross_workspace_with_cached {
            self.record_known_ambiguous(&key);
            if let Some(state) = self.entries.get_mut(&key) {
                *state = CachedMemoryCwd::Ambiguous;
            }
        } else if matches!(self.entries.get(&key), Some(CachedMemoryCwd::Unique(_))) {
            self.entries.remove(&key);
        }

        let mut cross_workspace = false;
        if self.deleted_memory_history.bump_existing(&key, |prev| {
            cross_workspace = *prev != deleted_workspace;
        }) {
            if cross_workspace {
                self.record_known_ambiguous(&key);
            }
            return;
        }

        let mut evicted_hosts = Vec::new();
        self.deleted_memory_history
            .insert_new(key, deleted_workspace, |evicted| {
                evicted_hosts.push(evicted.0.clone())
            });
        for host in evicted_hosts {
            self.mark_host_degraded(
                &host,
                HostTwoArgDegradeReason::DeletedHistoryCapacityExceeded,
            );
        }
    }

    #[cfg(test)]
    pub(crate) fn evict_for_workspace(&mut self, host_id: &str, memory_id: &str, exact_cwd: &str) {
        let key = (host_id.to_string(), memory_id.to_string());
        if self
            .entries
            .get(&key)
            .is_some_and(|s| matches!(s, CachedMemoryCwd::Unique(c) if c == exact_cwd))
        {
            self.entries.remove(&key);
        }
    }

    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.entries.len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn explicit_alias_delete_revokes_unique_and_same_dir_relist_avoids_false_ambiguity() {
        let mut cache = BoundedMemoryCwdCache::default();
        // Simulate listing `/tmp/east/` where daemon canonical root is `/private/tmp/east`
        cache.record_workspace_alias("h1", "/tmp/east/", "/private/tmp/east");
        cache.record("h1", "m1", "/private/tmp/east");
        assert_eq!(
            cache.resolve_legacy_two_arg("h1", "m1").expect("cached"),
            "/private/tmp/east"
        );

        // Explicit delete via alias `/tmp/east/` revokes active `Unique` entry unconditionally
        cache.record_deleted_for_workspace("h1", "m1", "/tmp/east/", true);
        let err = cache
            .resolve_legacy_two_arg("h1", "m1")
            .expect_err("explicit alias delete must revoke cached 2-arg permission");
        assert!(err.contains("unknown"), "got: {err}");

        // Re-listing same dir `/tmp/east/` restores `Unique("/private/tmp/east")` without false ambiguity
        cache.record_workspace_alias("h1", "/tmp/east/", "/private/tmp/east");
        cache.record("h1", "m1", "/private/tmp/east");
        assert_eq!(
            cache
                .resolve_legacy_two_arg("h1", "m1")
                .expect("same-dir relist must not falsely mark ambiguous"),
            "/private/tmp/east"
        );

        // Unlisted explicit delete targeting another workspace while `m1` is cached fails closed
        cache.record_deleted_for_workspace("h1", "m1", "/tmp/west", true);
        cache.record("h1", "m1", "/tmp/west");
        let ambig = cache
            .resolve_legacy_two_arg("h1", "m1")
            .expect_err("cross-workspace delete must mark ambiguous");
        assert!(ambig.contains("ambiguous"), "got: {ambig}");
    }

    #[test]
    fn per_host_degrade_reasons_are_distinct_across_all_bounded_tables() {
        // 1. DeletedHistoryCapacityExceeded (single-workspace host, 2049 explicit deletes)
        let mut del_cache = BoundedMemoryCwdCache::default();
        for i in 0..2049 {
            del_cache.record_deleted_for_workspace("h-del", &format!("d-{i}"), "/repo", true);
        }
        del_cache.record("h-del", "fresh", "/repo");
        let del_err = del_cache
            .resolve_legacy_two_arg("h-del", "fresh")
            .expect_err("deleted history overflow");
        assert!(
            del_err.contains("deletion history capacity"),
            "got: {del_err}"
        );
        assert!(!del_err.contains("multi-workspace"), "got: {del_err}");

        // 2. WorkspaceAliasCapacityExceeded (2049 aliases on one host)
        let mut alias_cache = BoundedMemoryCwdCache::default();
        for i in 0..2049 {
            alias_cache.record_workspace_alias("h-alias", &format!("/link/{i}"), "/private/repo");
        }
        alias_cache.record("h-alias", "fresh", "/private/repo");
        let alias_err = alias_cache
            .resolve_legacy_two_arg("h-alias", "fresh")
            .expect_err("workspace alias overflow");
        assert!(
            alias_err.contains("workspace alias capacity"),
            "got: {alias_err}"
        );
        assert!(!alias_err.contains("multi-workspace"), "got: {alias_err}");

        // 3. AmbiguityHistoryCapacityExceeded (`h-ambig` evicted from `known_ambiguous` without main-LRU eviction)
        let mut ambig_cache = BoundedMemoryCwdCache::default();
        ambig_cache.record("h-ambig", "a-0", "/east");
        ambig_cache.record("h-ambig", "a-0", "/west");
        for i in 0..2048 {
            let id = format!("other-{i}");
            ambig_cache.record("h-other", &id, "/east");
            ambig_cache.record("h-other", &id, "/west");
            if i % 1024 == 0 {
                // Keep `h-ambig`'s entry hot in `entries` so ONLY `known_ambiguous` evicts `h-ambig`
                ambig_cache.record("h-ambig", "a-0", "/east");
            }
        }
        ambig_cache.record("h-ambig", "fresh", "/east");
        let ambig_err = ambig_cache
            .resolve_legacy_two_arg("h-ambig", "fresh")
            .expect_err("ambiguity history overflow");
        assert!(
            ambig_err.contains("ambiguity history capacity"),
            "got: {ambig_err}"
        );
        assert!(!ambig_err.contains("multi-workspace"), "got: {ambig_err}");

        // 4. MultiWorkspaceCacheEviction (2 workspaces + main LRU eviction)
        let mut lru_cache = BoundedMemoryCwdCache::default();
        lru_cache.record("h-lru", "e0", "/east");
        for i in 0..2050 {
            lru_cache.record("h-lru", &format!("w-{i}"), "/west");
        }
        let lru_err = lru_cache
            .resolve_legacy_two_arg("h-lru", "w-2049")
            .expect_err("multi-workspace LRU eviction");
        assert!(
            lru_err.contains("multi-workspace cache eviction"),
            "got: {lru_err}"
        );
    }
}
