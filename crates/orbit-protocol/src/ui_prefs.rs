//! Strongly-typed, cross-device UI preference state, incremental patch DTOs, and
//! deterministic field-level Last-Write-Wins (LWW) merging shared by `orbit-daemon`,
//! `orbit-store`, `orbit-client-core`, and all four native Orbit clients
//! (Desktop, iOS, Android, HarmonyOS).

use std::collections::BTreeMap;

use serde::{Deserialize, Deserializer, Serialize};

/// SQLite `client_kv` / `host_kv` key storing the serialized [`ClientUiPrefsState`].
pub const KV_CLIENT_UI_PREFS_V2: &str = "client_ui_prefs_v2";

/// Prefix used inside `CloudVaultPayload.preferences` for strongly-typed v2 UI preferences.
pub const CLOUD_UI_PREF_V2_PREFIX: &str = "orbit.ui_pref.v2/";

/// Maps legacy camelCase Cloud Sync preference aliases onto their canonical `orbit.ui_pref.v2/*`
/// key so user-facing sync counters do not double-count dual-written backward-compatibility pairs.
pub fn canonical_cloud_pref_metric_key(key: &str) -> &str {
    match key {
        "sidebarProjectSort" => "orbit.ui_pref.v2/sidebar_sort_mode",
        "sidebarThreadFilter" => "orbit.ui_pref.v2/sidebar_filter_mode",
        "activeTurnSendBehavior" => "orbit.ui_pref.v2/active_turn_send_behavior",
        "stepDisplayMode" => "orbit.ui_pref.v2/step_display_mode",
        "coalesceExploration" => "orbit.ui_pref.v2/coalesce_exploration",
        "draftMode" | "draftModeUpdatedAtMs" => "orbit.ui_pref.v2/default_session_mode",
        "draftUseWorktree" => "orbit.ui_pref.v2/default_use_worktree",
        "worktreeBranchPrefix" => "orbit.ui_pref.v2/worktree_branch_prefix",
        "theme" => "orbit.ui_pref.v2/theme_mode",
        "locale" => "orbit.ui_pref.v2/locale",
        "enterToSend" => "orbit.ui_pref.v2/enter_to_send",
        "notifyOnApproval" => "orbit.ui_pref.v2/notify_on_approval",
        "notifyOnTurnComplete" => "orbit.ui_pref.v2/notify_on_turn_complete",
        "notifyOnAgentError" => "orbit.ui_pref.v2/notify_on_agent_error",
        "notifyOnGoalFinished" => "orbit.ui_pref.v2/notify_on_goal_finished",
        "notifySoundEnabled" => "orbit.ui_pref.v2/notify_sound_enabled",
        "notifyQuietHoursEnabled" => "orbit.ui_pref.v2/notify_quiet_hours_enabled",
        "notifyQuietStartHour" => "orbit.ui_pref.v2/notify_quiet_start_hour",
        "notifyQuietEndHour" => "orbit.ui_pref.v2/notify_quiet_end_hour",
        "customKeybindings" => "orbit.ui_pref.v2/custom_keybindings",
        other => other,
    }
}

/// Maximum entries retained in bounded map fields (`collapsed_*`, `hidden_project_keys`, etc.).
pub const MAX_UI_PREF_MAP_ENTRIES: usize = 512;
/// Maximum scope keys retained in `thread_manual_order`.
pub const MAX_THREAD_MANUAL_ORDER_SCOPES: usize = 256;
/// Maximum thread IDs retained per scope in `thread_manual_order`.
pub const MAX_THREAD_MANUAL_ORDER_ITEMS: usize = 256;
/// Maximum dismissed goal IDs retained across devices.
pub const MAX_DISMISSED_GOAL_IDS: usize = 64;
/// Maximum per-provider map entries (`default_model_by_provider`, etc.).
pub const MAX_PROVIDER_PREF_ENTRIES: usize = 32;

/// Behavior when the user submits a prompt while the active agent turn is running.
///
/// Aligned across all four Orbit clients with mature coding-agent workflows (Claude Code,
/// Codex, Cursor): mid-turn submission chooses between [`Self::Queue`] and [`Self::Steer`],
/// while aborting an in-flight turn remains an explicit Stop / Esc action. Legacy persisted
/// `"interrupt"` values from earlier mobile/HarmonyOS versions deserialize safely to [`Self::Queue`].
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ActiveTurnSendBehavior {
    #[default]
    Queue,
    Steer,
}

impl ActiveTurnSendBehavior {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Queue => "queue",
            Self::Steer => "steer",
        }
    }

    pub fn from_lossy_str(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "steer" => Self::Steer,
            _ => Self::Queue,
        }
    }
}

impl<'de> Deserialize<'de> for ActiveTurnSendBehavior {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let raw = String::deserialize(deserializer)?;
        Ok(Self::from_lossy_str(&raw))
    }
}

/// How outer thinking and tool-call step groups are expanded or collapsed in conversation stages.
///
/// Controls only the outer step-group container; inner long-list earlier-step folding (`fold_hint`)
/// and individual tool/thinking detail drawers remain collapsed unless explicitly toggled by the
/// user. Explicit per-group user toggles always override this mode, and trailing unrecovered
/// failure groups (`auto_open_for_error`) stay expanded when settled.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum StepDisplayMode {
    /// Keep all outer step groups collapsed unless a trailing unrecovered failure occurs.
    AlwaysCollapsed,
    /// Auto-expand only the latest actively running outer step group; auto-collapse after a brief
    /// debounce (~300ms) once settled, reply body text begins streaming, or a newer step group opens.
    #[default]
    ExpandActive,
    /// Keep all outer step groups expanded by default (inner earlier-step fold & details stay closed).
    AlwaysExpanded,
}

impl StepDisplayMode {
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::AlwaysCollapsed => "always_collapsed",
            Self::ExpandActive => "expand_active",
            Self::AlwaysExpanded => "always_expanded",
        }
    }

    #[must_use]
    pub fn from_lossy_str(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "always_collapsed" | "alwayscollapsed" | "collapsed" => Some(Self::AlwaysCollapsed),
            "expand_active" | "expandactive" | "active" | "auto" => Some(Self::ExpandActive),
            "always_expanded" | "alwaysexpanded" | "expanded" => Some(Self::AlwaysExpanded),
            _ => None,
        }
    }

    /// Legacy boolean projection retained for mixed-version daemon/client synchronization.
    #[must_use]
    pub fn coalesces_exploration(self) -> bool {
        !matches!(self, Self::AlwaysExpanded)
    }
}

impl<'de> Deserialize<'de> for StepDisplayMode {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let raw = String::deserialize(deserializer)?;
        Ok(Self::from_lossy_str(&raw).unwrap_or_default())
    }
}

/// Canonical sidebar thread/workspace sort mode synchronized across all four clients.
/// Accepts legacy HarmonyOS `"name"` as an alias for [`Self::Alphabetical`].
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SidebarSortMode {
    #[default]
    Recent,
    Alphabetical,
    Manual,
}

impl SidebarSortMode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Recent => "recent",
            Self::Alphabetical => "alphabetical",
            Self::Manual => "manual",
        }
    }

    pub fn from_lossy_str(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "recent" => Some(Self::Recent),
            "alphabetical" | "name" => Some(Self::Alphabetical),
            "manual" => Some(Self::Manual),
            _ => None,
        }
    }
}

impl<'de> Deserialize<'de> for SidebarSortMode {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let raw = String::deserialize(deserializer)?;
        Ok(Self::from_lossy_str(&raw).unwrap_or_default())
    }
}

/// Canonical sidebar conversation filter mode synchronized across all four clients.
/// Accepts both `"active_unread"` and legacy camelCase `"activeUnread"`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SidebarFilterMode {
    #[default]
    All,
    ActiveUnread,
}

impl SidebarFilterMode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::All => "all",
            Self::ActiveUnread => "active_unread",
        }
    }

    pub fn from_lossy_str(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "all" => Some(Self::All),
            "active_unread" | "activeunread" => Some(Self::ActiveUnread),
            _ => None,
        }
    }
}

impl<'de> Deserialize<'de> for SidebarFilterMode {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let raw = String::deserialize(deserializer)?;
        Ok(Self::from_lossy_str(&raw).unwrap_or_default())
    }
}

/// Timestamped wrapper used for field-level Last-Write-Wins (LWW) convergence.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TimedPref<T> {
    pub value: T,
    #[serde(default)]
    pub updated_at_ms: i64,
}

impl<T> TimedPref<T> {
    pub fn new(value: T, updated_at_ms: i64) -> Self {
        Self {
            value,
            updated_at_ms,
        }
    }
}

/// Authoritative timestamped preference bag persisted in `client_kv["client_ui_prefs_v2"]`,
/// mirrored in daemon `host_kv["client_ui_prefs_v2"]`, and projected into GitHub E2EE Cloud Vault.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClientUiPrefsState {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sidebar_sort_mode: Option<TimedPref<SidebarSortMode>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sidebar_filter_mode: Option<TimedPref<SidebarFilterMode>>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub collapsed_project_ids: BTreeMap<String, TimedPref<bool>>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub collapsed_workspace_ids: BTreeMap<String, TimedPref<bool>>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub hidden_project_keys: BTreeMap<String, TimedPref<bool>>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub thread_manual_order: BTreeMap<String, TimedPref<Vec<String>>>,

    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_turn_send_behavior: Option<TimedPref<ActiveTurnSendBehavior>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub step_display_mode: Option<TimedPref<StepDisplayMode>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub coalesce_exploration: Option<TimedPref<bool>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_session_mode: Option<TimedPref<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_provider: Option<TimedPref<String>>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub default_model_by_provider: BTreeMap<String, TimedPref<Option<String>>>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub default_effort_by_provider: BTreeMap<String, TimedPref<Option<String>>>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub default_fast_mode_by_provider: BTreeMap<String, TimedPref<bool>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_use_worktree: Option<TimedPref<bool>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worktree_branch_prefix: Option<TimedPref<String>>,

    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub theme_mode: Option<TimedPref<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub locale: Option<TimedPref<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enter_to_send: Option<TimedPref<bool>>,

    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notify_on_approval: Option<TimedPref<bool>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notify_on_turn_complete: Option<TimedPref<bool>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notify_on_agent_error: Option<TimedPref<bool>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notify_on_goal_finished: Option<TimedPref<bool>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notify_sound_enabled: Option<TimedPref<bool>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notify_quiet_hours_enabled: Option<TimedPref<bool>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notify_quiet_start_hour: Option<TimedPref<u8>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notify_quiet_end_hour: Option<TimedPref<u8>>,

    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub pa_last_visit_ms: BTreeMap<String, i64>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub dismissed_goal_ids: BTreeMap<String, i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub custom_keybindings: Option<TimedPref<BTreeMap<String, String>>>,
}

/// Flat, ready-to-render preference view projected by `OrbitAppCore` for all 4 clients.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClientUiPreferencesView {
    pub revision: u64,
    pub updated_at_ms: i64,

    pub sidebar_sort_mode: SidebarSortMode,
    pub sidebar_filter_mode: SidebarFilterMode,
    #[serde(default)]
    pub collapsed_project_ids: Vec<String>,
    #[serde(default)]
    pub collapsed_workspace_ids: Vec<String>,
    #[serde(default)]
    pub hidden_project_keys: Vec<String>,
    #[serde(default)]
    pub thread_manual_order: BTreeMap<String, Vec<String>>,

    pub active_turn_send_behavior: ActiveTurnSendBehavior,
    #[serde(default)]
    pub step_display_mode: StepDisplayMode,
    pub coalesce_exploration: bool,
    pub default_session_mode: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_provider: Option<String>,
    #[serde(default)]
    pub default_model_by_provider: BTreeMap<String, String>,
    #[serde(default)]
    pub default_effort_by_provider: BTreeMap<String, String>,
    #[serde(default)]
    pub default_fast_mode_by_provider: BTreeMap<String, bool>,
    pub default_use_worktree: bool,
    pub worktree_branch_prefix: String,

    pub theme_mode: String,
    pub locale: String,
    pub enter_to_send: bool,

    pub notify_on_approval: bool,
    pub notify_on_turn_complete: bool,
    pub notify_on_agent_error: bool,
    pub notify_on_goal_finished: bool,
    pub notify_sound_enabled: bool,
    pub notify_quiet_hours_enabled: bool,
    pub notify_quiet_start_hour: u8,
    pub notify_quiet_end_hour: u8,

    #[serde(default)]
    pub pa_last_visit_ms: BTreeMap<String, i64>,
    #[serde(default)]
    pub dismissed_goal_ids: Vec<String>,
    #[serde(default)]
    pub custom_keybindings: BTreeMap<String, String>,
}

/// Incremental partial update sent by any client when mutating one or more preferences.
/// Only supplied fields receive a fresh monotonic `updated_at_ms`, preserving concurrent
/// changes made to other fields on other devices.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClientUiPreferencesPatch {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sidebar_sort_mode: Option<SidebarSortMode>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sidebar_filter_mode: Option<SidebarFilterMode>,
    /// Incremental toggles (`project_id -> collapsed`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub collapsed_project_ids: Option<BTreeMap<String, bool>>,
    /// Incremental toggles (`workspace_id -> collapsed`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub collapsed_workspace_ids: Option<BTreeMap<String, bool>>,
    /// Incremental toggles (`"{host_id}::{norm_cwd}" -> hidden`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hidden_project_keys: Option<BTreeMap<String, bool>>,
    /// Per-scope ordered thread ID lists (`"proj:{host}::{cwd}"` or `"ws:{host}::{ws_id}"`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thread_manual_order: Option<BTreeMap<String, Vec<String>>>,

    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_turn_send_behavior: Option<ActiveTurnSendBehavior>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub step_display_mode: Option<StepDisplayMode>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub coalesce_exploration: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_session_mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_provider: Option<String>,
    /// Per-provider default model (`Some(id)` sets, `None` clears back to provider default).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_model_by_provider: Option<BTreeMap<String, Option<String>>>,
    /// Per-provider default reasoning effort (`Some(effort)` sets, `None` clears).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_effort_by_provider: Option<BTreeMap<String, Option<String>>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_fast_mode_by_provider: Option<BTreeMap<String, bool>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_use_worktree: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worktree_branch_prefix: Option<String>,

    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub theme_mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub locale: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enter_to_send: Option<bool>,

    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notify_on_approval: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notify_on_turn_complete: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notify_on_agent_error: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notify_on_goal_finished: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notify_sound_enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notify_quiet_hours_enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notify_quiet_start_hour: Option<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notify_quiet_end_hour: Option<u8>,

    /// Monotonic max updates (`"{host_id}::{agent_id}" -> epoch_ms`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pa_last_visit_ms: Option<BTreeMap<String, i64>>,
    /// Goal run IDs to append to the cross-device dismissed set.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dismissed_goal_ids_add: Option<Vec<String>>,
    /// Full custom keybinding map (Desktop-scoped; stored harmlessly across all devices).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub custom_keybindings: Option<BTreeMap<String, String>>,
}

/// Summary of which preference domains changed during a patch or remote merge.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct UiPrefsChangeMask {
    pub any_changed: bool,
    pub sidebar_changed: bool,
    pub default_mode_changed: bool,
}

impl UiPrefsChangeMask {
    fn mark_general(&mut self) {
        self.any_changed = true;
    }

    fn mark_sidebar(&mut self) {
        self.any_changed = true;
        self.sidebar_changed = true;
    }

    fn mark_default_mode(&mut self) {
        self.any_changed = true;
        self.default_mode_changed = true;
    }
}

pub fn normalize_default_session_mode(raw: &str) -> Option<String> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "default" => Some("default".to_string()),
        "auto" => Some("auto".to_string()),
        "accept_edits" | "acceptedits" => Some("accept_edits".to_string()),
        "full_access" | "fullaccess" => Some("full_access".to_string()),
        _ => None,
    }
}

pub fn normalize_theme_mode(raw: &str) -> Option<String> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "system" => Some("system".to_string()),
        "light" => Some("light".to_string()),
        "dark" | "graphite" | "oled" | "black" => Some("dark".to_string()),
        _ => None,
    }
}

pub fn normalize_locale(raw: &str) -> Option<String> {
    match raw.trim() {
        "system" | "System" => Some("system".to_string()),
        "en" | "en-US" | "en_US" => Some("en".to_string()),
        "zh-CN" | "zh_CN" | "zh-Hans" | "zh" => Some("zh-CN".to_string()),
        "ja" | "ja-JP" | "ja_JP" => Some("ja".to_string()),
        _ => None,
    }
}

fn sanitize_string_list(items: Vec<String>, max_len: usize) -> Vec<String> {
    let mut out = Vec::with_capacity(items.len().min(max_len));
    for raw in items {
        let trimmed = raw.trim();
        if trimmed.is_empty() || out.iter().any(|existing| existing == trimmed) {
            continue;
        }
        out.push(trimmed.to_string());
        if out.len() >= max_len {
            break;
        }
    }
    out
}

fn trim_timed_map<V>(map: &mut BTreeMap<String, TimedPref<V>>, max_len: usize) {
    if map.len() <= max_len {
        return;
    }
    let mut entries: Vec<(i64, String)> = map
        .iter()
        .map(|(k, v)| (v.updated_at_ms, k.clone()))
        .collect();
    entries.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    let drop_count = map.len().saturating_sub(max_len);
    for (_, key) in entries.into_iter().take(drop_count) {
        map.remove(&key);
    }
}

fn trim_ts_map(map: &mut BTreeMap<String, i64>, max_len: usize) {
    if map.len() <= max_len {
        return;
    }
    let mut entries: Vec<(i64, String)> = map.iter().map(|(k, &ts)| (ts, k.clone())).collect();
    entries.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    let drop_count = map.len().saturating_sub(max_len);
    for (_, key) in entries.into_iter().take(drop_count) {
        map.remove(&key);
    }
}

fn bump_ts(prev: Option<i64>, now_ms: i64) -> i64 {
    let base = now_ms.max(1);
    match prev {
        Some(p) => base.max(p.saturating_add(1)),
        None => base,
    }
}

/// Deterministic commutative/associative LWW merge for an optional field.
/// When timestamps tie on differing values, compares deterministic canonical serialization
/// so any peer merge order converges to the exact same value.
fn merge_opt_field<T: Clone + PartialEq + Serialize>(
    target: &mut Option<TimedPref<T>>,
    incoming: Option<&TimedPref<T>>,
) -> bool {
    let Some(inc) = incoming else {
        return false;
    };
    match target {
        None => {
            *target = Some(inc.clone());
            true
        }
        Some(cur) => {
            if inc.updated_at_ms > cur.updated_at_ms {
                let changed = cur.value != inc.value || cur.updated_at_ms != inc.updated_at_ms;
                *cur = inc.clone();
                changed
            } else if inc.updated_at_ms == cur.updated_at_ms && cur.value != inc.value {
                let inc_key = serde_json::to_string(&inc.value).unwrap_or_default();
                let cur_key = serde_json::to_string(&cur.value).unwrap_or_default();
                if inc_key > cur_key {
                    *cur = inc.clone();
                    true
                } else {
                    false
                }
            } else {
                false
            }
        }
    }
}

fn merge_timed_map<T: Clone + PartialEq + Serialize>(
    target: &mut BTreeMap<String, TimedPref<T>>,
    incoming: &BTreeMap<String, TimedPref<T>>,
    max_len: usize,
) -> bool {
    let mut candidate_change = false;
    let before = if target.len() >= max_len {
        Some(target.clone())
    } else {
        None
    };
    for (k, inc) in incoming {
        if k.trim().is_empty() {
            continue;
        }
        match target.get_mut(k.as_str()) {
            None => {
                target.insert(k.clone(), inc.clone());
                candidate_change = true;
            }
            Some(cur) => {
                if inc.updated_at_ms > cur.updated_at_ms {
                    if cur.value != inc.value || cur.updated_at_ms != inc.updated_at_ms {
                        *cur = inc.clone();
                        candidate_change = true;
                    }
                } else if inc.updated_at_ms == cur.updated_at_ms && cur.value != inc.value {
                    let inc_key = serde_json::to_string(&inc.value).unwrap_or_default();
                    let cur_key = serde_json::to_string(&cur.value).unwrap_or_default();
                    if inc_key > cur_key {
                        *cur = inc.clone();
                        candidate_change = true;
                    }
                }
            }
        }
    }
    if candidate_change {
        trim_timed_map(target, max_len);
        if let Some(prev) = before {
            return *target != prev;
        }
        return true;
    }
    false
}

fn merge_max_ts_map(
    target: &mut BTreeMap<String, i64>,
    incoming: &BTreeMap<String, i64>,
    max_len: usize,
) -> bool {
    let mut candidate_change = false;
    let before = if target.len() >= max_len {
        Some(target.clone())
    } else {
        None
    };
    for (k, &ts) in incoming {
        if k.trim().is_empty() || ts <= 0 {
            continue;
        }
        match target.get_mut(k.as_str()) {
            None => {
                target.insert(k.clone(), ts);
                candidate_change = true;
            }
            Some(cur) if ts > *cur => {
                *cur = ts;
                candidate_change = true;
            }
            _ => {}
        }
    }
    if candidate_change {
        trim_ts_map(target, max_len);
        if let Some(prev) = before {
            return *target != prev;
        }
        return true;
    }
    false
}

fn opt_has_newer<T: PartialEq + Serialize>(
    mine: Option<&TimedPref<T>>,
    other: Option<&TimedPref<T>>,
) -> bool {
    let Some(m) = mine else {
        return false;
    };
    match other {
        None => true,
        Some(o) => {
            m.updated_at_ms > o.updated_at_ms
                || (m.updated_at_ms == o.updated_at_ms
                    && m.value != o.value
                    && serde_json::to_string(&m.value).unwrap_or_default()
                        > serde_json::to_string(&o.value).unwrap_or_default())
        }
    }
}

fn timed_map_has_newer<T: PartialEq + Serialize>(
    mine: &BTreeMap<String, TimedPref<T>>,
    other: &BTreeMap<String, TimedPref<T>>,
) -> bool {
    mine.iter()
        .any(|(k, mv)| opt_has_newer(Some(mv), other.get(k)))
}

fn ts_map_has_newer(mine: &BTreeMap<String, i64>, other: &BTreeMap<String, i64>) -> bool {
    mine.iter()
        .any(|(k, &ts)| ts > 0 && other.get(k).is_none_or(|&ots| ts > ots))
}

impl ClientUiPrefsState {
    /// Resolves the canonical tri-state [`StepDisplayMode`], reconciling legacy `coalesce_exploration`
    /// writes from older clients/daemons without letting stale `true` defaults clobber
    /// [`StepDisplayMode::AlwaysCollapsed`].
    #[must_use]
    pub fn effective_step_display_mode(&self) -> StepDisplayMode {
        match (&self.step_display_mode, &self.coalesce_exploration) {
            (Some(mode), Some(legacy)) if legacy.updated_at_ms > mode.updated_at_ms => {
                if !legacy.value {
                    StepDisplayMode::AlwaysExpanded
                } else if mode.value == StepDisplayMode::AlwaysExpanded {
                    StepDisplayMode::ExpandActive
                } else {
                    mode.value
                }
            }
            (Some(mode), _) => mode.value,
            (None, Some(legacy)) if !legacy.value => StepDisplayMode::AlwaysExpanded,
            (None, _) => StepDisplayMode::ExpandActive,
        }
    }

    pub fn is_empty(&self) -> bool {
        self.sidebar_sort_mode.is_none()
            && self.sidebar_filter_mode.is_none()
            && self.collapsed_project_ids.is_empty()
            && self.collapsed_workspace_ids.is_empty()
            && self.hidden_project_keys.is_empty()
            && self.thread_manual_order.is_empty()
            && self.active_turn_send_behavior.is_none()
            && self.step_display_mode.is_none()
            && self.coalesce_exploration.is_none()
            && self.default_session_mode.is_none()
            && self.default_provider.is_none()
            && self.default_model_by_provider.is_empty()
            && self.default_effort_by_provider.is_empty()
            && self.default_fast_mode_by_provider.is_empty()
            && self.default_use_worktree.is_none()
            && self.worktree_branch_prefix.is_none()
            && self.theme_mode.is_none()
            && self.locale.is_none()
            && self.enter_to_send.is_none()
            && self.notify_on_approval.is_none()
            && self.notify_on_turn_complete.is_none()
            && self.notify_on_agent_error.is_none()
            && self.notify_on_goal_finished.is_none()
            && self.notify_sound_enabled.is_none()
            && self.notify_quiet_hours_enabled.is_none()
            && self.notify_quiet_start_hour.is_none()
            && self.notify_quiet_end_hour.is_none()
            && self.pa_last_visit_ms.is_empty()
            && self.dismissed_goal_ids.is_empty()
            && self.custom_keybindings.is_none()
    }

    /// Maximum `updated_at_ms` across all stored preference fields.
    pub fn max_updated_at_ms(&self) -> i64 {
        let mut max_ts = 0i64;
        let mut bump = |ts: i64| {
            if ts > max_ts {
                max_ts = ts;
            }
        };
        for ts in [
            self.sidebar_sort_mode.as_ref().map(|v| v.updated_at_ms),
            self.sidebar_filter_mode.as_ref().map(|v| v.updated_at_ms),
            self.active_turn_send_behavior
                .as_ref()
                .map(|v| v.updated_at_ms),
            self.step_display_mode.as_ref().map(|v| v.updated_at_ms),
            self.coalesce_exploration.as_ref().map(|v| v.updated_at_ms),
            self.default_session_mode.as_ref().map(|v| v.updated_at_ms),
            self.default_provider.as_ref().map(|v| v.updated_at_ms),
            self.default_use_worktree.as_ref().map(|v| v.updated_at_ms),
            self.worktree_branch_prefix
                .as_ref()
                .map(|v| v.updated_at_ms),
            self.theme_mode.as_ref().map(|v| v.updated_at_ms),
            self.locale.as_ref().map(|v| v.updated_at_ms),
            self.enter_to_send.as_ref().map(|v| v.updated_at_ms),
            self.notify_on_approval.as_ref().map(|v| v.updated_at_ms),
            self.notify_on_turn_complete
                .as_ref()
                .map(|v| v.updated_at_ms),
            self.notify_on_agent_error.as_ref().map(|v| v.updated_at_ms),
            self.notify_on_goal_finished
                .as_ref()
                .map(|v| v.updated_at_ms),
            self.notify_sound_enabled.as_ref().map(|v| v.updated_at_ms),
            self.notify_quiet_hours_enabled
                .as_ref()
                .map(|v| v.updated_at_ms),
            self.notify_quiet_start_hour
                .as_ref()
                .map(|v| v.updated_at_ms),
            self.notify_quiet_end_hour.as_ref().map(|v| v.updated_at_ms),
            self.custom_keybindings.as_ref().map(|v| v.updated_at_ms),
        ]
        .into_iter()
        .flatten()
        {
            bump(ts);
        }
        for v in self.collapsed_project_ids.values() {
            bump(v.updated_at_ms);
        }
        for v in self.collapsed_workspace_ids.values() {
            bump(v.updated_at_ms);
        }
        for v in self.hidden_project_keys.values() {
            bump(v.updated_at_ms);
        }
        for v in self.thread_manual_order.values() {
            bump(v.updated_at_ms);
        }
        for v in self.default_model_by_provider.values() {
            bump(v.updated_at_ms);
        }
        for v in self.default_effort_by_provider.values() {
            bump(v.updated_at_ms);
        }
        for v in self.default_fast_mode_by_provider.values() {
            bump(v.updated_at_ms);
        }
        for &ts in self.pa_last_visit_ms.values() {
            bump(ts);
        }
        for &ts in self.dismissed_goal_ids.values() {
            bump(ts);
        }
        max_ts
    }

    /// Apply a user mutation patch, stamping strictly monotonic `updated_at_ms` ONLY on supplied
    /// fields. When `only_if_unset` is `true` (used for one-time migration from legacy local
    /// storage), fields that already hold a persisted/synced value are left untouched and seeded
    /// values receive `ts = 1` so any real synced remote timestamp wins.
    pub fn apply_patch(
        &mut self,
        patch: ClientUiPreferencesPatch,
        now_ms: i64,
        only_if_unset: bool,
    ) -> UiPrefsChangeMask {
        let mut mask = UiPrefsChangeMask::default();
        let seed_ts = 1i64;

        macro_rules! apply_scalar {
            ($field:ident, $val:expr, $mark:ident) => {
                if let Some(next_val) = $val {
                    if only_if_unset {
                        if self.$field.is_none() {
                            self.$field = Some(TimedPref::new(next_val, seed_ts));
                            mask.$mark();
                        }
                    } else {
                        let prev_ts = self.$field.as_ref().map(|v| v.updated_at_ms);
                        let changed = self.$field.as_ref().is_none_or(|cur| cur.value != next_val);
                        if changed {
                            self.$field = Some(TimedPref::new(next_val, bump_ts(prev_ts, now_ms)));
                            mask.$mark();
                        }
                    }
                }
            };
        }

        apply_scalar!(sidebar_sort_mode, patch.sidebar_sort_mode, mark_sidebar);
        apply_scalar!(sidebar_filter_mode, patch.sidebar_filter_mode, mark_sidebar);

        if let Some(map) = patch.collapsed_project_ids {
            for (raw_k, val) in map {
                if raw_k.trim().is_empty() {
                    continue;
                }
                let k = raw_k.as_str();
                if only_if_unset {
                    if !self.collapsed_project_ids.contains_key(k) {
                        self.collapsed_project_ids
                            .insert(raw_k, TimedPref::new(val, seed_ts));
                        mask.mark_sidebar();
                    }
                } else {
                    let prev_ts = self.collapsed_project_ids.get(k).map(|v| v.updated_at_ms);
                    let changed = self
                        .collapsed_project_ids
                        .get(k)
                        .is_none_or(|cur| cur.value != val);
                    if changed {
                        self.collapsed_project_ids
                            .insert(raw_k, TimedPref::new(val, bump_ts(prev_ts, now_ms)));
                        mask.mark_sidebar();
                    }
                }
            }
            trim_timed_map(&mut self.collapsed_project_ids, MAX_UI_PREF_MAP_ENTRIES);
        }

        if let Some(map) = patch.collapsed_workspace_ids {
            for (raw_k, val) in map {
                if raw_k.trim().is_empty() {
                    continue;
                }
                let k = raw_k.as_str();
                if only_if_unset {
                    if !self.collapsed_workspace_ids.contains_key(k) {
                        self.collapsed_workspace_ids
                            .insert(raw_k, TimedPref::new(val, seed_ts));
                        mask.mark_sidebar();
                    }
                } else {
                    let prev_ts = self.collapsed_workspace_ids.get(k).map(|v| v.updated_at_ms);
                    let changed = self
                        .collapsed_workspace_ids
                        .get(k)
                        .is_none_or(|cur| cur.value != val);
                    if changed {
                        self.collapsed_workspace_ids
                            .insert(raw_k, TimedPref::new(val, bump_ts(prev_ts, now_ms)));
                        mask.mark_sidebar();
                    }
                }
            }
            trim_timed_map(&mut self.collapsed_workspace_ids, MAX_UI_PREF_MAP_ENTRIES);
        }

        if let Some(map) = patch.hidden_project_keys {
            for (raw_k, val) in map {
                if raw_k.trim().is_empty() {
                    continue;
                }
                let k = raw_k.as_str();
                if only_if_unset {
                    if !self.hidden_project_keys.contains_key(k) {
                        self.hidden_project_keys
                            .insert(raw_k, TimedPref::new(val, seed_ts));
                        mask.mark_sidebar();
                    }
                } else {
                    let prev_ts = self.hidden_project_keys.get(k).map(|v| v.updated_at_ms);
                    let changed = self
                        .hidden_project_keys
                        .get(k)
                        .is_none_or(|cur| cur.value != val);
                    if changed {
                        self.hidden_project_keys
                            .insert(raw_k, TimedPref::new(val, bump_ts(prev_ts, now_ms)));
                        mask.mark_sidebar();
                    }
                }
            }
            trim_timed_map(&mut self.hidden_project_keys, MAX_UI_PREF_MAP_ENTRIES);
        }

        if let Some(map) = patch.thread_manual_order {
            for (raw_scope, raw_ids) in map {
                if raw_scope.trim().is_empty() {
                    continue;
                }
                let scope = raw_scope.as_str();
                let clean_ids = sanitize_string_list(raw_ids, MAX_THREAD_MANUAL_ORDER_ITEMS);
                if only_if_unset {
                    if !self.thread_manual_order.contains_key(scope) && !clean_ids.is_empty() {
                        self.thread_manual_order
                            .insert(raw_scope, TimedPref::new(clean_ids, seed_ts));
                        mask.mark_sidebar();
                    }
                } else {
                    let prev_ts = self.thread_manual_order.get(scope).map(|v| v.updated_at_ms);
                    let changed = self
                        .thread_manual_order
                        .get(scope)
                        .is_none_or(|cur| cur.value != clean_ids);
                    if changed {
                        self.thread_manual_order.insert(
                            raw_scope,
                            TimedPref::new(clean_ids, bump_ts(prev_ts, now_ms)),
                        );
                        mask.mark_sidebar();
                    }
                }
            }
            trim_timed_map(
                &mut self.thread_manual_order,
                MAX_THREAD_MANUAL_ORDER_SCOPES,
            );
        }

        apply_scalar!(
            active_turn_send_behavior,
            patch.active_turn_send_behavior,
            mark_general
        );
        if let Some(next_mode) = patch.step_display_mode {
            let next_legacy = next_mode.coalesces_exploration();
            if only_if_unset {
                if self.step_display_mode.is_none() && self.coalesce_exploration.is_none() {
                    self.step_display_mode = Some(TimedPref::new(next_mode, seed_ts));
                    self.coalesce_exploration = Some(TimedPref::new(next_legacy, seed_ts));
                    mask.mark_general();
                }
            } else {
                let effective_before = self.effective_step_display_mode();
                let mode_unset_or_diff = self
                    .step_display_mode
                    .as_ref()
                    .is_none_or(|cur| cur.value != next_mode);
                let legacy_diff = self
                    .coalesce_exploration
                    .as_ref()
                    .is_none_or(|cur| cur.value != next_legacy);
                if effective_before != next_mode || mode_unset_or_diff || legacy_diff {
                    let prev_ts = match (
                        self.step_display_mode.as_ref().map(|v| v.updated_at_ms),
                        self.coalesce_exploration.as_ref().map(|v| v.updated_at_ms),
                    ) {
                        (Some(a), Some(b)) => Some(a.max(b)),
                        (a, b) => a.or(b),
                    };
                    let next_ts = bump_ts(prev_ts, now_ms);
                    self.step_display_mode = Some(TimedPref::new(next_mode, next_ts));
                    self.coalesce_exploration = Some(TimedPref::new(next_legacy, next_ts));
                    mask.mark_general();
                }
            }
        } else if let Some(next_legacy) = patch.coalesce_exploration {
            if only_if_unset {
                if self.coalesce_exploration.is_none() && self.step_display_mode.is_none() {
                    self.coalesce_exploration = Some(TimedPref::new(next_legacy, seed_ts));
                    mask.mark_general();
                }
            } else {
                let changed = self
                    .coalesce_exploration
                    .as_ref()
                    .is_none_or(|cur| cur.value != next_legacy);
                if changed {
                    let prev_ts = match (
                        self.step_display_mode.as_ref().map(|v| v.updated_at_ms),
                        self.coalesce_exploration.as_ref().map(|v| v.updated_at_ms),
                    ) {
                        (Some(a), Some(b)) => Some(a.max(b)),
                        (a, b) => a.or(b),
                    };
                    let next_ts = bump_ts(prev_ts, now_ms);
                    self.coalesce_exploration = Some(TimedPref::new(next_legacy, next_ts));
                    if !next_legacy {
                        self.step_display_mode =
                            Some(TimedPref::new(StepDisplayMode::AlwaysExpanded, next_ts));
                    } else if self
                        .step_display_mode
                        .as_ref()
                        .is_some_and(|cur| cur.value == StepDisplayMode::AlwaysExpanded)
                    {
                        self.step_display_mode =
                            Some(TimedPref::new(StepDisplayMode::ExpandActive, next_ts));
                    }
                    mask.mark_general();
                }
            }
        }
        apply_scalar!(
            default_session_mode,
            patch
                .default_session_mode
                .as_deref()
                .and_then(normalize_default_session_mode),
            mark_default_mode
        );
        apply_scalar!(
            default_provider,
            patch
                .default_provider
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty()),
            mark_general
        );

        if let Some(map) = patch.default_model_by_provider {
            for (raw_p, raw_m) in map {
                let p = raw_p.trim();
                if p.is_empty() {
                    continue;
                }
                let clean_m = raw_m
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty());
                if only_if_unset {
                    if !self.default_model_by_provider.contains_key(p) && clean_m.is_some() {
                        self.default_model_by_provider
                            .insert(p.to_string(), TimedPref::new(clean_m, seed_ts));
                        mask.mark_general();
                    }
                } else {
                    let prev_ts = self
                        .default_model_by_provider
                        .get(p)
                        .map(|v| v.updated_at_ms);
                    let changed = self
                        .default_model_by_provider
                        .get(p)
                        .is_none_or(|cur| cur.value != clean_m);
                    if changed {
                        self.default_model_by_provider.insert(
                            p.to_string(),
                            TimedPref::new(clean_m, bump_ts(prev_ts, now_ms)),
                        );
                        mask.mark_general();
                    }
                }
            }
            trim_timed_map(
                &mut self.default_model_by_provider,
                MAX_PROVIDER_PREF_ENTRIES,
            );
        }

        if let Some(map) = patch.default_effort_by_provider {
            for (raw_p, raw_e) in map {
                let p = raw_p.trim();
                if p.is_empty() {
                    continue;
                }
                let clean_e = raw_e
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty());
                if only_if_unset {
                    if !self.default_effort_by_provider.contains_key(p) && clean_e.is_some() {
                        self.default_effort_by_provider
                            .insert(p.to_string(), TimedPref::new(clean_e, seed_ts));
                        mask.mark_general();
                    }
                } else {
                    let prev_ts = self
                        .default_effort_by_provider
                        .get(p)
                        .map(|v| v.updated_at_ms);
                    let changed = self
                        .default_effort_by_provider
                        .get(p)
                        .is_none_or(|cur| cur.value != clean_e);
                    if changed {
                        self.default_effort_by_provider.insert(
                            p.to_string(),
                            TimedPref::new(clean_e, bump_ts(prev_ts, now_ms)),
                        );
                        mask.mark_general();
                    }
                }
            }
            trim_timed_map(
                &mut self.default_effort_by_provider,
                MAX_PROVIDER_PREF_ENTRIES,
            );
        }

        if let Some(map) = patch.default_fast_mode_by_provider {
            for (raw_p, val) in map {
                let p = raw_p.trim();
                if p.is_empty() {
                    continue;
                }
                if only_if_unset {
                    if !self.default_fast_mode_by_provider.contains_key(p) {
                        self.default_fast_mode_by_provider
                            .insert(p.to_string(), TimedPref::new(val, seed_ts));
                        mask.mark_general();
                    }
                } else {
                    let prev_ts = self
                        .default_fast_mode_by_provider
                        .get(p)
                        .map(|v| v.updated_at_ms);
                    let changed = self
                        .default_fast_mode_by_provider
                        .get(p)
                        .is_none_or(|cur| cur.value != val);
                    if changed {
                        self.default_fast_mode_by_provider
                            .insert(p.to_string(), TimedPref::new(val, bump_ts(prev_ts, now_ms)));
                        mask.mark_general();
                    }
                }
            }
            trim_timed_map(
                &mut self.default_fast_mode_by_provider,
                MAX_PROVIDER_PREF_ENTRIES,
            );
        }

        apply_scalar!(
            default_use_worktree,
            patch.default_use_worktree,
            mark_general
        );
        apply_scalar!(
            worktree_branch_prefix,
            patch.worktree_branch_prefix.map(|s| s.trim().to_string()),
            mark_general
        );

        apply_scalar!(
            theme_mode,
            patch.theme_mode.as_deref().and_then(normalize_theme_mode),
            mark_general
        );
        apply_scalar!(
            locale,
            patch.locale.as_deref().and_then(normalize_locale),
            mark_general
        );
        apply_scalar!(enter_to_send, patch.enter_to_send, mark_general);

        apply_scalar!(notify_on_approval, patch.notify_on_approval, mark_general);
        apply_scalar!(
            notify_on_turn_complete,
            patch.notify_on_turn_complete,
            mark_general
        );
        apply_scalar!(
            notify_on_agent_error,
            patch.notify_on_agent_error,
            mark_general
        );
        apply_scalar!(
            notify_on_goal_finished,
            patch.notify_on_goal_finished,
            mark_general
        );
        apply_scalar!(
            notify_sound_enabled,
            patch.notify_sound_enabled,
            mark_general
        );
        apply_scalar!(
            notify_quiet_hours_enabled,
            patch.notify_quiet_hours_enabled,
            mark_general
        );
        apply_scalar!(
            notify_quiet_start_hour,
            patch.notify_quiet_start_hour.map(|h| h.min(23)),
            mark_general
        );
        apply_scalar!(
            notify_quiet_end_hour,
            patch.notify_quiet_end_hour.map(|h| h.min(23)),
            mark_general
        );

        if let Some(map) = patch.pa_last_visit_ms
            && merge_max_ts_map(&mut self.pa_last_visit_ms, &map, MAX_UI_PREF_MAP_ENTRIES)
        {
            mask.mark_general();
        }

        if let Some(ids) = patch.dismissed_goal_ids_add {
            let ts = if only_if_unset {
                seed_ts
            } else {
                now_ms.max(1)
            };
            let mut added_any = false;
            for raw_id in ids {
                let id = raw_id.trim();
                if id.is_empty() {
                    continue;
                }
                match self.dismissed_goal_ids.get_mut(id) {
                    None => {
                        self.dismissed_goal_ids.insert(id.to_string(), ts);
                        added_any = true;
                    }
                    Some(cur) if ts > *cur => {
                        *cur = ts;
                        added_any = true;
                    }
                    _ => {}
                }
            }
            if added_any {
                trim_ts_map(&mut self.dismissed_goal_ids, MAX_DISMISSED_GOAL_IDS);
                mask.mark_general();
            }
        }

        apply_scalar!(custom_keybindings, patch.custom_keybindings, mark_general);

        mask
    }

    /// Merge another device's or daemon's [`ClientUiPrefsState`] into `self` using field-level LWW.
    pub fn merge_from(&mut self, incoming: &ClientUiPrefsState) -> UiPrefsChangeMask {
        let mut mask = UiPrefsChangeMask::default();

        if merge_opt_field(
            &mut self.sidebar_sort_mode,
            incoming.sidebar_sort_mode.as_ref(),
        ) {
            mask.mark_sidebar();
        }
        if merge_opt_field(
            &mut self.sidebar_filter_mode,
            incoming.sidebar_filter_mode.as_ref(),
        ) {
            mask.mark_sidebar();
        }
        if merge_timed_map(
            &mut self.collapsed_project_ids,
            &incoming.collapsed_project_ids,
            MAX_UI_PREF_MAP_ENTRIES,
        ) {
            mask.mark_sidebar();
        }
        if merge_timed_map(
            &mut self.collapsed_workspace_ids,
            &incoming.collapsed_workspace_ids,
            MAX_UI_PREF_MAP_ENTRIES,
        ) {
            mask.mark_sidebar();
        }
        if merge_timed_map(
            &mut self.hidden_project_keys,
            &incoming.hidden_project_keys,
            MAX_UI_PREF_MAP_ENTRIES,
        ) {
            mask.mark_sidebar();
        }
        if merge_timed_map(
            &mut self.thread_manual_order,
            &incoming.thread_manual_order,
            MAX_THREAD_MANUAL_ORDER_SCOPES,
        ) {
            mask.mark_sidebar();
        }

        if merge_opt_field(
            &mut self.active_turn_send_behavior,
            incoming.active_turn_send_behavior.as_ref(),
        ) {
            mask.mark_general();
        }
        if merge_opt_field(
            &mut self.step_display_mode,
            incoming.step_display_mode.as_ref(),
        ) {
            mask.mark_general();
        }
        if merge_opt_field(
            &mut self.coalesce_exploration,
            incoming.coalesce_exploration.as_ref(),
        ) {
            mask.mark_general();
        }
        if merge_opt_field(
            &mut self.default_session_mode,
            incoming.default_session_mode.as_ref(),
        ) {
            mask.mark_default_mode();
        }
        if merge_opt_field(
            &mut self.default_provider,
            incoming.default_provider.as_ref(),
        ) {
            mask.mark_general();
        }
        if merge_timed_map(
            &mut self.default_model_by_provider,
            &incoming.default_model_by_provider,
            MAX_PROVIDER_PREF_ENTRIES,
        ) {
            mask.mark_general();
        }
        if merge_timed_map(
            &mut self.default_effort_by_provider,
            &incoming.default_effort_by_provider,
            MAX_PROVIDER_PREF_ENTRIES,
        ) {
            mask.mark_general();
        }
        if merge_timed_map(
            &mut self.default_fast_mode_by_provider,
            &incoming.default_fast_mode_by_provider,
            MAX_PROVIDER_PREF_ENTRIES,
        ) {
            mask.mark_general();
        }
        if merge_opt_field(
            &mut self.default_use_worktree,
            incoming.default_use_worktree.as_ref(),
        ) {
            mask.mark_general();
        }
        if merge_opt_field(
            &mut self.worktree_branch_prefix,
            incoming.worktree_branch_prefix.as_ref(),
        ) {
            mask.mark_general();
        }

        if merge_opt_field(&mut self.theme_mode, incoming.theme_mode.as_ref()) {
            mask.mark_general();
        }
        if merge_opt_field(&mut self.locale, incoming.locale.as_ref()) {
            mask.mark_general();
        }
        if merge_opt_field(&mut self.enter_to_send, incoming.enter_to_send.as_ref()) {
            mask.mark_general();
        }
        if merge_opt_field(
            &mut self.notify_on_approval,
            incoming.notify_on_approval.as_ref(),
        ) {
            mask.mark_general();
        }
        if merge_opt_field(
            &mut self.notify_on_turn_complete,
            incoming.notify_on_turn_complete.as_ref(),
        ) {
            mask.mark_general();
        }
        if merge_opt_field(
            &mut self.notify_on_agent_error,
            incoming.notify_on_agent_error.as_ref(),
        ) {
            mask.mark_general();
        }
        if merge_opt_field(
            &mut self.notify_on_goal_finished,
            incoming.notify_on_goal_finished.as_ref(),
        ) {
            mask.mark_general();
        }
        if merge_opt_field(
            &mut self.notify_sound_enabled,
            incoming.notify_sound_enabled.as_ref(),
        ) {
            mask.mark_general();
        }
        if merge_opt_field(
            &mut self.notify_quiet_hours_enabled,
            incoming.notify_quiet_hours_enabled.as_ref(),
        ) {
            mask.mark_general();
        }
        if merge_opt_field(
            &mut self.notify_quiet_start_hour,
            incoming.notify_quiet_start_hour.as_ref(),
        ) {
            mask.mark_general();
        }
        if merge_opt_field(
            &mut self.notify_quiet_end_hour,
            incoming.notify_quiet_end_hour.as_ref(),
        ) {
            mask.mark_general();
        }
        if merge_max_ts_map(
            &mut self.pa_last_visit_ms,
            &incoming.pa_last_visit_ms,
            MAX_UI_PREF_MAP_ENTRIES,
        ) {
            mask.mark_general();
        }
        if merge_max_ts_map(
            &mut self.dismissed_goal_ids,
            &incoming.dismissed_goal_ids,
            MAX_DISMISSED_GOAL_IDS,
        ) {
            mask.mark_general();
        }
        if merge_opt_field(
            &mut self.custom_keybindings,
            incoming.custom_keybindings.as_ref(),
        ) {
            mask.mark_general();
        }

        mask
    }

    /// Returns `true` when `self` carries at least one field strictly newer than `other`,
    /// used on initial daemon connect to push local catch-up without triggering ping-pong loops.
    pub fn has_newer_than(&self, other: &ClientUiPrefsState) -> bool {
        opt_has_newer(
            self.sidebar_sort_mode.as_ref(),
            other.sidebar_sort_mode.as_ref(),
        ) || opt_has_newer(
            self.sidebar_filter_mode.as_ref(),
            other.sidebar_filter_mode.as_ref(),
        ) || timed_map_has_newer(&self.collapsed_project_ids, &other.collapsed_project_ids)
            || timed_map_has_newer(
                &self.collapsed_workspace_ids,
                &other.collapsed_workspace_ids,
            )
            || timed_map_has_newer(&self.hidden_project_keys, &other.hidden_project_keys)
            || timed_map_has_newer(&self.thread_manual_order, &other.thread_manual_order)
            || opt_has_newer(
                self.active_turn_send_behavior.as_ref(),
                other.active_turn_send_behavior.as_ref(),
            )
            || opt_has_newer(
                self.step_display_mode.as_ref(),
                other.step_display_mode.as_ref(),
            )
            || opt_has_newer(
                self.coalesce_exploration.as_ref(),
                other.coalesce_exploration.as_ref(),
            )
            || opt_has_newer(
                self.default_session_mode.as_ref(),
                other.default_session_mode.as_ref(),
            )
            || opt_has_newer(
                self.default_provider.as_ref(),
                other.default_provider.as_ref(),
            )
            || timed_map_has_newer(
                &self.default_model_by_provider,
                &other.default_model_by_provider,
            )
            || timed_map_has_newer(
                &self.default_effort_by_provider,
                &other.default_effort_by_provider,
            )
            || timed_map_has_newer(
                &self.default_fast_mode_by_provider,
                &other.default_fast_mode_by_provider,
            )
            || opt_has_newer(
                self.default_use_worktree.as_ref(),
                other.default_use_worktree.as_ref(),
            )
            || opt_has_newer(
                self.worktree_branch_prefix.as_ref(),
                other.worktree_branch_prefix.as_ref(),
            )
            || opt_has_newer(self.theme_mode.as_ref(), other.theme_mode.as_ref())
            || opt_has_newer(self.locale.as_ref(), other.locale.as_ref())
            || opt_has_newer(self.enter_to_send.as_ref(), other.enter_to_send.as_ref())
            || opt_has_newer(
                self.notify_on_approval.as_ref(),
                other.notify_on_approval.as_ref(),
            )
            || opt_has_newer(
                self.notify_on_turn_complete.as_ref(),
                other.notify_on_turn_complete.as_ref(),
            )
            || opt_has_newer(
                self.notify_on_agent_error.as_ref(),
                other.notify_on_agent_error.as_ref(),
            )
            || opt_has_newer(
                self.notify_on_goal_finished.as_ref(),
                other.notify_on_goal_finished.as_ref(),
            )
            || opt_has_newer(
                self.notify_sound_enabled.as_ref(),
                other.notify_sound_enabled.as_ref(),
            )
            || opt_has_newer(
                self.notify_quiet_hours_enabled.as_ref(),
                other.notify_quiet_hours_enabled.as_ref(),
            )
            || opt_has_newer(
                self.notify_quiet_start_hour.as_ref(),
                other.notify_quiet_start_hour.as_ref(),
            )
            || opt_has_newer(
                self.notify_quiet_end_hour.as_ref(),
                other.notify_quiet_end_hour.as_ref(),
            )
            || ts_map_has_newer(&self.pa_last_visit_ms, &other.pa_last_visit_ms)
            || ts_map_has_newer(&self.dismissed_goal_ids, &other.dismissed_goal_ids)
            || opt_has_newer(
                self.custom_keybindings.as_ref(),
                other.custom_keybindings.as_ref(),
            )
    }

    /// Project the timestamped internal state into a flat, default-populated view DTO.
    pub fn to_view(&self, revision: u64) -> ClientUiPreferencesView {
        let collapsed_project_ids: Vec<String> = self
            .collapsed_project_ids
            .iter()
            .filter(|(_, v)| v.value)
            .map(|(k, _)| k.clone())
            .collect();
        let collapsed_workspace_ids: Vec<String> = self
            .collapsed_workspace_ids
            .iter()
            .filter(|(_, v)| v.value)
            .map(|(k, _)| k.clone())
            .collect();
        let hidden_project_keys: Vec<String> = self
            .hidden_project_keys
            .iter()
            .filter(|(_, v)| v.value)
            .map(|(k, _)| k.clone())
            .collect();
        let thread_manual_order: BTreeMap<String, Vec<String>> = self
            .thread_manual_order
            .iter()
            .filter(|(_, v)| !v.value.is_empty())
            .map(|(k, v)| (k.clone(), v.value.clone()))
            .collect();
        let default_model_by_provider: BTreeMap<String, String> = self
            .default_model_by_provider
            .iter()
            .filter_map(|(k, v)| v.value.as_ref().map(|m| (k.clone(), m.clone())))
            .collect();
        let default_effort_by_provider: BTreeMap<String, String> = self
            .default_effort_by_provider
            .iter()
            .filter_map(|(k, v)| v.value.as_ref().map(|e| (k.clone(), e.clone())))
            .collect();
        let default_fast_mode_by_provider: BTreeMap<String, bool> = self
            .default_fast_mode_by_provider
            .iter()
            .map(|(k, v)| (k.clone(), v.value))
            .collect();
        let mut dismissed_pairs: Vec<(&String, i64)> = self
            .dismissed_goal_ids
            .iter()
            .map(|(k, &ts)| (k, ts))
            .collect();
        dismissed_pairs.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(b.0)));
        let dismissed_goal_ids: Vec<String> = dismissed_pairs
            .into_iter()
            .map(|(k, _)| k.clone())
            .collect();

        let effective_step_mode = self.effective_step_display_mode();
        ClientUiPreferencesView {
            revision,
            updated_at_ms: self.max_updated_at_ms(),
            sidebar_sort_mode: self
                .sidebar_sort_mode
                .as_ref()
                .map(|v| v.value)
                .unwrap_or_default(),
            sidebar_filter_mode: self
                .sidebar_filter_mode
                .as_ref()
                .map(|v| v.value)
                .unwrap_or_default(),
            collapsed_project_ids,
            collapsed_workspace_ids,
            hidden_project_keys,
            thread_manual_order,
            active_turn_send_behavior: self
                .active_turn_send_behavior
                .as_ref()
                .map(|v| v.value)
                .unwrap_or_default(),
            step_display_mode: effective_step_mode,
            coalesce_exploration: effective_step_mode.coalesces_exploration(),
            default_session_mode: self
                .default_session_mode
                .as_ref()
                .map(|v| v.value.clone())
                .unwrap_or_else(|| "accept_edits".to_string()),
            default_provider: self.default_provider.as_ref().map(|v| v.value.clone()),
            default_model_by_provider,
            default_effort_by_provider,
            default_fast_mode_by_provider,
            default_use_worktree: self
                .default_use_worktree
                .as_ref()
                .map(|v| v.value)
                .unwrap_or(false),
            worktree_branch_prefix: self
                .worktree_branch_prefix
                .as_ref()
                .map(|v| v.value.clone())
                .unwrap_or_else(|| "auto".to_string()),
            theme_mode: self
                .theme_mode
                .as_ref()
                .map(|v| v.value.clone())
                .unwrap_or_else(|| "system".to_string()),
            locale: self
                .locale
                .as_ref()
                .map(|v| v.value.clone())
                .unwrap_or_else(|| "system".to_string()),
            enter_to_send: self.enter_to_send.as_ref().map(|v| v.value).unwrap_or(true),
            notify_on_approval: self
                .notify_on_approval
                .as_ref()
                .map(|v| v.value)
                .unwrap_or(true),
            notify_on_turn_complete: self
                .notify_on_turn_complete
                .as_ref()
                .map(|v| v.value)
                .unwrap_or(true),
            notify_on_agent_error: self
                .notify_on_agent_error
                .as_ref()
                .map(|v| v.value)
                .unwrap_or(true),
            notify_on_goal_finished: self
                .notify_on_goal_finished
                .as_ref()
                .map(|v| v.value)
                .unwrap_or(true),
            notify_sound_enabled: self
                .notify_sound_enabled
                .as_ref()
                .map(|v| v.value)
                .unwrap_or(false),
            notify_quiet_hours_enabled: self
                .notify_quiet_hours_enabled
                .as_ref()
                .map(|v| v.value)
                .unwrap_or(false),
            notify_quiet_start_hour: self
                .notify_quiet_start_hour
                .as_ref()
                .map(|v| v.value)
                .unwrap_or(22),
            notify_quiet_end_hour: self
                .notify_quiet_end_hour
                .as_ref()
                .map(|v| v.value)
                .unwrap_or(8),
            pa_last_visit_ms: self.pa_last_visit_ms.clone(),
            dismissed_goal_ids,
            custom_keybindings: self
                .custom_keybindings
                .as_ref()
                .map(|v| v.value.clone())
                .unwrap_or_default(),
        }
    }

    /// Export all populated fields into `(key, value, updated_at_ms)` tuples suitable for
    /// `CloudVaultPayload.preferences` under `orbit.ui_pref.v2/*` plus legacy compatibility mirrors.
    pub fn to_cloud_pref_entries(&self) -> Vec<(String, serde_json::Value, i64)> {
        let mut out = Vec::new();
        fn push_v2(
            out: &mut Vec<(String, serde_json::Value, i64)>,
            name: &str,
            val: serde_json::Value,
            ts: i64,
        ) {
            if ts > 0 {
                out.push((format!("{CLOUD_UI_PREF_V2_PREFIX}{name}"), val, ts));
            }
        }
        fn push_legacy(
            out: &mut Vec<(String, serde_json::Value, i64)>,
            name: &str,
            val: serde_json::Value,
            ts: i64,
        ) {
            if ts > 0 {
                out.push((name.to_string(), val, ts));
            }
        }

        if let Some(ref v) = self.sidebar_sort_mode {
            push_v2(
                &mut out,
                "sidebar_sort_mode",
                serde_json::json!(v.value.as_str()),
                v.updated_at_ms,
            );
            push_legacy(
                &mut out,
                "sidebarProjectSort",
                serde_json::json!(v.value.as_str()),
                v.updated_at_ms,
            );
        }
        if let Some(ref v) = self.sidebar_filter_mode {
            push_v2(
                &mut out,
                "sidebar_filter_mode",
                serde_json::json!(v.value.as_str()),
                v.updated_at_ms,
            );
            let legacy_val = match v.value {
                SidebarFilterMode::All => "all",
                SidebarFilterMode::ActiveUnread => "activeUnread",
            };
            push_legacy(
                &mut out,
                "sidebarThreadFilter",
                serde_json::json!(legacy_val),
                v.updated_at_ms,
            );
        }
        for (k, v) in &self.collapsed_project_ids {
            push_v2(
                &mut out,
                &format!("collapsed_project/{k}"),
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        for (k, v) in &self.collapsed_workspace_ids {
            push_v2(
                &mut out,
                &format!("collapsed_workspace/{k}"),
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        for (k, v) in &self.hidden_project_keys {
            push_v2(
                &mut out,
                &format!("hidden_project/{k}"),
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        for (k, v) in &self.thread_manual_order {
            push_v2(
                &mut out,
                &format!("thread_order/{k}"),
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        if let Some(ref v) = self.active_turn_send_behavior {
            push_v2(
                &mut out,
                "active_turn_send_behavior",
                serde_json::json!(v.value.as_str()),
                v.updated_at_ms,
            );
            push_legacy(
                &mut out,
                "activeTurnSendBehavior",
                serde_json::json!(v.value.as_str()),
                v.updated_at_ms,
            );
        }
        if let Some(ref v) = self.step_display_mode {
            push_v2(
                &mut out,
                "step_display_mode",
                serde_json::json!(v.value.as_str()),
                v.updated_at_ms,
            );
            push_legacy(
                &mut out,
                "stepDisplayMode",
                serde_json::json!(v.value.as_str()),
                v.updated_at_ms,
            );
        }
        if let Some(ref v) = self.coalesce_exploration {
            push_v2(
                &mut out,
                "coalesce_exploration",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
            push_legacy(
                &mut out,
                "coalesceExploration",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        if let Some(ref v) = self.default_session_mode {
            push_v2(
                &mut out,
                "default_session_mode",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
            push_legacy(
                &mut out,
                "draftMode",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        if let Some(ref v) = self.default_provider {
            push_v2(
                &mut out,
                "default_provider",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        for (p, v) in &self.default_model_by_provider {
            push_v2(
                &mut out,
                &format!("default_model/{p}"),
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        for (p, v) in &self.default_effort_by_provider {
            push_v2(
                &mut out,
                &format!("default_effort/{p}"),
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        for (p, v) in &self.default_fast_mode_by_provider {
            push_v2(
                &mut out,
                &format!("default_fast_mode/{p}"),
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        if let Some(ref v) = self.default_use_worktree {
            push_v2(
                &mut out,
                "default_use_worktree",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
            push_legacy(
                &mut out,
                "draftUseWorktree",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        if let Some(ref v) = self.worktree_branch_prefix {
            push_v2(
                &mut out,
                "worktree_branch_prefix",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
            push_legacy(
                &mut out,
                "worktreeBranchPrefix",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        if let Some(ref v) = self.theme_mode {
            push_v2(
                &mut out,
                "theme_mode",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
            push_legacy(
                &mut out,
                "theme",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        if let Some(ref v) = self.locale {
            push_v2(
                &mut out,
                "locale",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
            if v.value != "system" {
                push_legacy(
                    &mut out,
                    "locale",
                    serde_json::json!(v.value),
                    v.updated_at_ms,
                );
            }
        }
        if let Some(ref v) = self.enter_to_send {
            push_v2(
                &mut out,
                "enter_to_send",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
            push_legacy(
                &mut out,
                "enterToSend",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        if let Some(ref v) = self.notify_on_approval {
            push_v2(
                &mut out,
                "notify_on_approval",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
            push_legacy(
                &mut out,
                "notifyOnApproval",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        if let Some(ref v) = self.notify_on_turn_complete {
            push_v2(
                &mut out,
                "notify_on_turn_complete",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
            push_legacy(
                &mut out,
                "notifyOnTurnComplete",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        if let Some(ref v) = self.notify_on_agent_error {
            push_v2(
                &mut out,
                "notify_on_agent_error",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
            push_legacy(
                &mut out,
                "notifyOnAgentError",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        if let Some(ref v) = self.notify_on_goal_finished {
            push_v2(
                &mut out,
                "notify_on_goal_finished",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
            push_legacy(
                &mut out,
                "notifyOnGoalFinished",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        if let Some(ref v) = self.notify_sound_enabled {
            push_v2(
                &mut out,
                "notify_sound_enabled",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
            push_legacy(
                &mut out,
                "notifySoundEnabled",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        if let Some(ref v) = self.notify_quiet_hours_enabled {
            push_v2(
                &mut out,
                "notify_quiet_hours_enabled",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
            push_legacy(
                &mut out,
                "notifyQuietHoursEnabled",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        if let Some(ref v) = self.notify_quiet_start_hour {
            push_v2(
                &mut out,
                "notify_quiet_start_hour",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
            push_legacy(
                &mut out,
                "notifyQuietStartHour",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        if let Some(ref v) = self.notify_quiet_end_hour {
            push_v2(
                &mut out,
                "notify_quiet_end_hour",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
            push_legacy(
                &mut out,
                "notifyQuietEndHour",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }
        for (k, &ts) in &self.pa_last_visit_ms {
            push_v2(
                &mut out,
                &format!("pa_last_visit/{k}"),
                serde_json::json!(ts),
                ts,
            );
        }
        for (k, &ts) in &self.dismissed_goal_ids {
            push_v2(
                &mut out,
                &format!("dismissed_goal/{k}"),
                serde_json::json!(ts),
                ts,
            );
        }
        if let Some(ref v) = self.custom_keybindings {
            push_v2(
                &mut out,
                "custom_keybindings",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
            push_legacy(
                &mut out,
                "customKeybindings",
                serde_json::json!(v.value),
                v.updated_at_ms,
            );
        }

        out
    }

    /// Merge a single `(key, value, updated_at_ms)` entry from `CloudVaultPayload.preferences`
    /// (supporting BOTH `orbit.ui_pref.v2/*` canonical keys and legacy Desktop/iOS camelCase keys).
    pub fn merge_cloud_pref_entry(
        &mut self,
        key: &str,
        value: &serde_json::Value,
        updated_at_ms: i64,
    ) -> UiPrefsChangeMask {
        let mut incoming = ClientUiPrefsState::default();
        let ts = updated_at_ms.max(1);

        if let Some(rest) = key.strip_prefix(CLOUD_UI_PREF_V2_PREFIX) {
            if let Some(k) = rest.strip_prefix("collapsed_project/") {
                if let Some(b) = value.as_bool() {
                    incoming
                        .collapsed_project_ids
                        .insert(k.to_string(), TimedPref::new(b, ts));
                }
            } else if let Some(k) = rest.strip_prefix("collapsed_workspace/") {
                if let Some(b) = value.as_bool() {
                    incoming
                        .collapsed_workspace_ids
                        .insert(k.to_string(), TimedPref::new(b, ts));
                }
            } else if let Some(k) = rest.strip_prefix("hidden_project/") {
                if let Some(b) = value.as_bool() {
                    incoming
                        .hidden_project_keys
                        .insert(k.to_string(), TimedPref::new(b, ts));
                }
            } else if let Some(k) = rest.strip_prefix("thread_order/") {
                if let Ok(ids) = serde_json::from_value::<Vec<String>>(value.clone()) {
                    incoming.thread_manual_order.insert(
                        k.to_string(),
                        TimedPref::new(
                            sanitize_string_list(ids, MAX_THREAD_MANUAL_ORDER_ITEMS),
                            ts,
                        ),
                    );
                }
            } else if let Some(p) = rest.strip_prefix("default_model/") {
                let opt = value
                    .as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToOwned::to_owned);
                incoming
                    .default_model_by_provider
                    .insert(p.to_string(), TimedPref::new(opt, ts));
            } else if let Some(p) = rest.strip_prefix("default_effort/") {
                let opt = value
                    .as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToOwned::to_owned);
                incoming
                    .default_effort_by_provider
                    .insert(p.to_string(), TimedPref::new(opt, ts));
            } else if let Some(p) = rest.strip_prefix("default_fast_mode/") {
                if let Some(b) = value.as_bool() {
                    incoming
                        .default_fast_mode_by_provider
                        .insert(p.to_string(), TimedPref::new(b, ts));
                }
            } else if let Some(k) = rest.strip_prefix("pa_last_visit/") {
                let v = value.as_i64().unwrap_or(ts);
                incoming.pa_last_visit_ms.insert(k.to_string(), v);
            } else if let Some(k) = rest.strip_prefix("dismissed_goal/") {
                let v = value.as_i64().unwrap_or(ts);
                incoming.dismissed_goal_ids.insert(k.to_string(), v);
            } else {
                match rest {
                    "sidebar_sort_mode" => {
                        if let Some(m) = value.as_str().and_then(SidebarSortMode::from_lossy_str) {
                            incoming.sidebar_sort_mode = Some(TimedPref::new(m, ts));
                        }
                    }
                    "sidebar_filter_mode" => {
                        if let Some(m) = value.as_str().and_then(SidebarFilterMode::from_lossy_str)
                        {
                            incoming.sidebar_filter_mode = Some(TimedPref::new(m, ts));
                        }
                    }
                    "active_turn_send_behavior" => {
                        if let Some(s) = value.as_str() {
                            incoming.active_turn_send_behavior = Some(TimedPref::new(
                                ActiveTurnSendBehavior::from_lossy_str(s),
                                ts,
                            ));
                        }
                    }
                    "step_display_mode" => {
                        if let Some(m) = value.as_str().and_then(StepDisplayMode::from_lossy_str) {
                            incoming.step_display_mode = Some(TimedPref::new(m, ts));
                        }
                    }
                    "coalesce_exploration" => {
                        if let Some(b) = value.as_bool() {
                            incoming.coalesce_exploration = Some(TimedPref::new(b, ts));
                        }
                    }
                    "default_session_mode" => {
                        if let Some(m) = value.as_str().and_then(normalize_default_session_mode) {
                            incoming.default_session_mode = Some(TimedPref::new(m, ts));
                        }
                    }
                    "default_provider" => {
                        if let Some(s) = value.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                            incoming.default_provider = Some(TimedPref::new(s.to_string(), ts));
                        }
                    }
                    "default_use_worktree" => {
                        if let Some(b) = value.as_bool() {
                            incoming.default_use_worktree = Some(TimedPref::new(b, ts));
                        }
                    }
                    "worktree_branch_prefix" => {
                        if let Some(s) = value.as_str() {
                            incoming.worktree_branch_prefix =
                                Some(TimedPref::new(s.trim().to_string(), ts));
                        }
                    }
                    "theme_mode" => {
                        if let Some(m) = value.as_str().and_then(normalize_theme_mode) {
                            incoming.theme_mode = Some(TimedPref::new(m, ts));
                        }
                    }
                    "locale" => {
                        if let Some(l) = value.as_str().and_then(normalize_locale) {
                            incoming.locale = Some(TimedPref::new(l, ts));
                        }
                    }
                    "enter_to_send" => {
                        if let Some(b) = value.as_bool() {
                            incoming.enter_to_send = Some(TimedPref::new(b, ts));
                        }
                    }
                    "notify_on_approval" => {
                        if let Some(b) = value.as_bool() {
                            incoming.notify_on_approval = Some(TimedPref::new(b, ts));
                        }
                    }
                    "notify_on_turn_complete" => {
                        if let Some(b) = value.as_bool() {
                            incoming.notify_on_turn_complete = Some(TimedPref::new(b, ts));
                        }
                    }
                    "notify_on_agent_error" => {
                        if let Some(b) = value.as_bool() {
                            incoming.notify_on_agent_error = Some(TimedPref::new(b, ts));
                        }
                    }
                    "notify_on_goal_finished" => {
                        if let Some(b) = value.as_bool() {
                            incoming.notify_on_goal_finished = Some(TimedPref::new(b, ts));
                        }
                    }
                    "notify_sound_enabled" => {
                        if let Some(b) = value.as_bool() {
                            incoming.notify_sound_enabled = Some(TimedPref::new(b, ts));
                        }
                    }
                    "notify_quiet_hours_enabled" => {
                        if let Some(b) = value.as_bool() {
                            incoming.notify_quiet_hours_enabled = Some(TimedPref::new(b, ts));
                        }
                    }
                    "notify_quiet_start_hour" => {
                        if let Some(h) = value.as_u64() {
                            incoming.notify_quiet_start_hour =
                                Some(TimedPref::new((h.min(23)) as u8, ts));
                        }
                    }
                    "notify_quiet_end_hour" => {
                        if let Some(h) = value.as_u64() {
                            incoming.notify_quiet_end_hour =
                                Some(TimedPref::new((h.min(23)) as u8, ts));
                        }
                    }
                    "custom_keybindings" => {
                        if let Ok(kb) =
                            serde_json::from_value::<BTreeMap<String, String>>(value.clone())
                        {
                            incoming.custom_keybindings = Some(TimedPref::new(kb, ts));
                        }
                    }
                    _ => {}
                }
            }
        } else {
            // Backward-compatible ingestion of pre-v2 Desktop / iOS flat camelCase keys
            match key {
                "sidebarProjectSort" => {
                    if let Some(m) = value.as_str().and_then(SidebarSortMode::from_lossy_str) {
                        incoming.sidebar_sort_mode = Some(TimedPref::new(m, ts));
                    }
                }
                "sidebarThreadFilter" => {
                    if let Some(m) = value.as_str().and_then(SidebarFilterMode::from_lossy_str) {
                        incoming.sidebar_filter_mode = Some(TimedPref::new(m, ts));
                    }
                }
                "activeTurnSendBehavior" => {
                    if let Some(s) = value.as_str() {
                        incoming.active_turn_send_behavior = Some(TimedPref::new(
                            ActiveTurnSendBehavior::from_lossy_str(s),
                            ts,
                        ));
                    }
                }
                "stepDisplayMode" => {
                    if let Some(m) = value.as_str().and_then(StepDisplayMode::from_lossy_str) {
                        incoming.step_display_mode = Some(TimedPref::new(m, ts));
                    }
                }
                "coalesceExploration" => {
                    if let Some(b) = value.as_bool() {
                        incoming.coalesce_exploration = Some(TimedPref::new(b, ts));
                    }
                }
                "draftMode" => {
                    if let Some(m) = value.as_str().and_then(normalize_default_session_mode) {
                        incoming.default_session_mode = Some(TimedPref::new(m, ts));
                    }
                }
                "draftUseWorktree" => {
                    if let Some(b) = value.as_bool() {
                        incoming.default_use_worktree = Some(TimedPref::new(b, ts));
                    }
                }
                "worktreeBranchPrefix" => {
                    if let Some(s) = value.as_str() {
                        incoming.worktree_branch_prefix =
                            Some(TimedPref::new(s.trim().to_string(), ts));
                    }
                }
                "theme" => {
                    if let Some(m) = value.as_str().and_then(normalize_theme_mode) {
                        incoming.theme_mode = Some(TimedPref::new(m, ts));
                    }
                }
                "locale" => {
                    if let Some(l) = value.as_str().and_then(normalize_locale) {
                        incoming.locale = Some(TimedPref::new(l, ts));
                    }
                }
                "enterToSend" => {
                    if let Some(b) = value.as_bool() {
                        incoming.enter_to_send = Some(TimedPref::new(b, ts));
                    }
                }
                "notifyOnApproval" => {
                    if let Some(b) = value.as_bool() {
                        incoming.notify_on_approval = Some(TimedPref::new(b, ts));
                    }
                }
                "notifyOnTurnComplete" => {
                    if let Some(b) = value.as_bool() {
                        incoming.notify_on_turn_complete = Some(TimedPref::new(b, ts));
                    }
                }
                "notifyOnAgentError" => {
                    if let Some(b) = value.as_bool() {
                        incoming.notify_on_agent_error = Some(TimedPref::new(b, ts));
                    }
                }
                "notifyOnGoalFinished" => {
                    if let Some(b) = value.as_bool() {
                        incoming.notify_on_goal_finished = Some(TimedPref::new(b, ts));
                    }
                }
                "notifySoundEnabled" => {
                    if let Some(b) = value.as_bool() {
                        incoming.notify_sound_enabled = Some(TimedPref::new(b, ts));
                    }
                }
                "notifyQuietHoursEnabled" => {
                    if let Some(b) = value.as_bool() {
                        incoming.notify_quiet_hours_enabled = Some(TimedPref::new(b, ts));
                    }
                }
                "notifyQuietStartHour" => {
                    if let Some(h) = value.as_u64() {
                        incoming.notify_quiet_start_hour =
                            Some(TimedPref::new((h.min(23)) as u8, ts));
                    }
                }
                "notifyQuietEndHour" => {
                    if let Some(h) = value.as_u64() {
                        incoming.notify_quiet_end_hour =
                            Some(TimedPref::new((h.min(23)) as u8, ts));
                    }
                }
                "customKeybindings" => {
                    if let Ok(kb) =
                        serde_json::from_value::<BTreeMap<String, String>>(value.clone())
                    {
                        incoming.custom_keybindings = Some(TimedPref::new(kb, ts));
                    }
                }
                _ => return UiPrefsChangeMask::default(),
            }
        }

        self.merge_from(&incoming)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lossy_deserialization_normalizes_legacy_interrupt_name_and_camel_case_filter() {
        let b: ActiveTurnSendBehavior =
            serde_json::from_str("\"interrupt\"").expect("deserialize interrupt");
        assert_eq!(b, ActiveTurnSendBehavior::Queue);

        let s: SidebarSortMode = serde_json::from_str("\"name\"").expect("deserialize name");
        assert_eq!(s, SidebarSortMode::Alphabetical);

        let f: SidebarFilterMode =
            serde_json::from_str("\"activeUnread\"").expect("deserialize camelCase");
        assert_eq!(f, SidebarFilterMode::ActiveUnread);
    }

    #[test]
    fn field_level_lww_merge_is_commutative_and_preserves_independent_edits() {
        let mut device_a = ClientUiPrefsState::default();
        device_a.apply_patch(
            ClientUiPreferencesPatch {
                sidebar_sort_mode: Some(SidebarSortMode::Alphabetical),
                collapsed_project_ids: Some(BTreeMap::from([("p1".to_string(), true)])),
                ..Default::default()
            },
            1000,
            false,
        );

        let mut device_b = ClientUiPrefsState::default();
        device_b.apply_patch(
            ClientUiPreferencesPatch {
                sidebar_filter_mode: Some(SidebarFilterMode::ActiveUnread),
                collapsed_project_ids: Some(BTreeMap::from([("p2".to_string(), true)])),
                active_turn_send_behavior: Some(ActiveTurnSendBehavior::Steer),
                ..Default::default()
            },
            1050,
            false,
        );

        let mut ab = device_a.clone();
        let mask_ab = ab.merge_from(&device_b);
        assert!(mask_ab.any_changed && mask_ab.sidebar_changed);

        let mut ba = device_b.clone();
        ba.merge_from(&device_a);

        assert_eq!(ab, ba);
        let view = ab.to_view(1);
        assert_eq!(view.sidebar_sort_mode, SidebarSortMode::Alphabetical);
        assert_eq!(view.sidebar_filter_mode, SidebarFilterMode::ActiveUnread);
        assert_eq!(
            view.active_turn_send_behavior,
            ActiveTurnSendBehavior::Steer
        );
        assert_eq!(view.collapsed_project_ids, vec!["p1", "p2"]);
        assert!(!ab.has_newer_than(&ba));
        assert!(!ba.has_newer_than(&ab));
    }

    #[test]
    fn seed_if_unset_never_overwrites_synced_fields() {
        let mut state = ClientUiPrefsState::default();
        state.apply_patch(
            ClientUiPreferencesPatch {
                sidebar_sort_mode: Some(SidebarSortMode::Manual),
                ..Default::default()
            },
            5000,
            false,
        );

        state.apply_patch(
            ClientUiPreferencesPatch {
                sidebar_sort_mode: Some(SidebarSortMode::Recent),
                sidebar_filter_mode: Some(SidebarFilterMode::ActiveUnread),
                ..Default::default()
            },
            6000,
            true,
        );

        let view = state.to_view(2);
        assert_eq!(view.sidebar_sort_mode, SidebarSortMode::Manual);
        assert_eq!(view.sidebar_filter_mode, SidebarFilterMode::ActiveUnread);
        assert_eq!(
            state.sidebar_filter_mode.as_ref().map(|v| v.updated_at_ms),
            Some(1)
        );
    }

    #[test]
    fn cloud_pref_round_trip_and_legacy_keys_converge() {
        let mut src = ClientUiPrefsState::default();
        src.apply_patch(
            ClientUiPreferencesPatch {
                sidebar_sort_mode: Some(SidebarSortMode::Manual),
                sidebar_filter_mode: Some(SidebarFilterMode::ActiveUnread),
                collapsed_project_ids: Some(BTreeMap::from([("proj-1".to_string(), true)])),
                collapsed_workspace_ids: Some(BTreeMap::from([("ws-1".to_string(), true)])),
                hidden_project_keys: Some(BTreeMap::from([("h1::/tmp".to_string(), true)])),
                thread_manual_order: Some(BTreeMap::from([(
                    "proj:h1::/repo".to_string(),
                    vec!["ag-2".to_string(), "ag-1".to_string()],
                )])),
                active_turn_send_behavior: Some(ActiveTurnSendBehavior::Steer),
                pa_last_visit_ms: Some(BTreeMap::from([("h1::pa".to_string(), 9999)])),
                dismissed_goal_ids_add: Some(vec!["goal-1".to_string()]),
                ..Default::default()
            },
            2000,
            false,
        );

        let mut dst = ClientUiPrefsState::default();
        for (k, v, ts) in src.to_cloud_pref_entries() {
            dst.merge_cloud_pref_entry(&k, &v, ts);
        }
        assert_eq!(src.to_view(1), dst.to_view(1));

        // Legacy iOS key with newer timestamp also wins
        dst.merge_cloud_pref_entry(
            "sidebarProjectSort",
            &serde_json::json!("alphabetical"),
            3000,
        );
        assert_eq!(
            dst.to_view(2).sidebar_sort_mode,
            SidebarSortMode::Alphabetical
        );
    }

    #[test]
    fn step_display_mode_defaults_lossy_serde_and_legacy_coalesce_interop() {
        // Default is ExpandActive with coalesce_exploration == true.
        let empty = ClientUiPrefsState::default();
        let empty_view = empty.to_view(1);
        assert_eq!(empty_view.step_display_mode, StepDisplayMode::ExpandActive);
        assert!(empty_view.coalesce_exploration);

        // Lossy deserialization handles aliases and unknown future values safely.
        assert_eq!(
            serde_json::from_str::<StepDisplayMode>("\"collapsed\"").expect("collapsed"),
            StepDisplayMode::AlwaysCollapsed
        );
        assert_eq!(
            serde_json::from_str::<StepDisplayMode>("\"auto\"").expect("auto"),
            StepDisplayMode::ExpandActive
        );
        assert_eq!(
            serde_json::from_str::<StepDisplayMode>("\"expanded\"").expect("expanded"),
            StepDisplayMode::AlwaysExpanded
        );
        assert_eq!(
            serde_json::from_str::<StepDisplayMode>("\"future_mode\"").expect("unknown"),
            StepDisplayMode::ExpandActive
        );

        // Existing user who explicitly disabled coalesce_exploration maps to AlwaysExpanded,
        // and seed_only with default ExpandActive must NOT clobber their preference.
        let mut legacy_expanded = ClientUiPrefsState::default();
        legacy_expanded.apply_patch(
            ClientUiPreferencesPatch {
                coalesce_exploration: Some(false),
                ..Default::default()
            },
            1000,
            false,
        );
        legacy_expanded.apply_patch(
            ClientUiPreferencesPatch {
                step_display_mode: Some(StepDisplayMode::ExpandActive),
                ..Default::default()
            },
            1000,
            true,
        );
        assert_eq!(
            legacy_expanded.to_view(1).step_display_mode,
            StepDisplayMode::AlwaysExpanded
        );
        assert!(!legacy_expanded.to_view(1).coalesce_exploration);

        // Explicit new-client write dominates legacy timestamp even on backward clock skew.
        legacy_expanded.apply_patch(
            ClientUiPreferencesPatch {
                step_display_mode: Some(StepDisplayMode::AlwaysCollapsed),
                ..Default::default()
            },
            500,
            false,
        );
        let collapsed_view = legacy_expanded.to_view(2);
        assert_eq!(
            collapsed_view.step_display_mode,
            StepDisplayMode::AlwaysCollapsed
        );
        assert!(collapsed_view.coalesce_exploration);

        // Stale older client emitting coalesce_exploration=true at a higher timestamp
        // must preserve AlwaysCollapsed instead of silently reverting to ExpandActive.
        let mut stale_legacy = ClientUiPrefsState::default();
        stale_legacy.apply_patch(
            ClientUiPreferencesPatch {
                coalesce_exploration: Some(true),
                ..Default::default()
            },
            5000,
            false,
        );
        let mut ab = legacy_expanded.clone();
        ab.merge_from(&stale_legacy);
        let mut ba = stale_legacy.clone();
        ba.merge_from(&legacy_expanded);
        assert_eq!(ab, ba);
        assert_eq!(
            ab.to_view(3).step_display_mode,
            StepDisplayMode::AlwaysCollapsed
        );

        // Newer legacy client toggling coalesce_exploration=false switches view to AlwaysExpanded.
        ab.apply_patch(
            ClientUiPreferencesPatch {
                coalesce_exploration: Some(false),
                ..Default::default()
            },
            5000,
            false,
        );
        assert_eq!(
            ab.to_view(4).step_display_mode,
            StepDisplayMode::AlwaysExpanded
        );
        assert!(!ab.to_view(4).coalesce_exploration);

        // Newer legacy client toggling coalesce_exploration=true from AlwaysExpanded moves to ExpandActive.
        ab.apply_patch(
            ClientUiPreferencesPatch {
                coalesce_exploration: Some(true),
                ..Default::default()
            },
            5000,
            false,
        );
        assert_eq!(
            ab.to_view(5).step_display_mode,
            StepDisplayMode::ExpandActive
        );
        assert!(ab.to_view(5).coalesce_exploration);

        // Cloud preference roundtrip preserves AlwaysCollapsed & canonical metric key.
        assert_eq!(
            canonical_cloud_pref_metric_key("stepDisplayMode"),
            "orbit.ui_pref.v2/step_display_mode"
        );
        let mut cloud_dst = ClientUiPrefsState::default();
        for (k, v, ts) in legacy_expanded.to_cloud_pref_entries() {
            cloud_dst.merge_cloud_pref_entry(&k, &v, ts);
        }
        assert_eq!(
            cloud_dst.to_view(1).step_display_mode,
            StepDisplayMode::AlwaysCollapsed
        );
    }
}
