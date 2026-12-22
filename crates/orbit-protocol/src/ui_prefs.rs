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

macro_rules! impl_lossy_enum_deserialize {
    ($ty:ty, opt) => {
        impl<'de> Deserialize<'de> for $ty {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                Ok(Self::from_lossy_str(&String::deserialize(d)?).unwrap_or_default())
            }
        }
    };
    ($ty:ty, direct) => {
        impl<'de> Deserialize<'de> for $ty {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                Ok(Self::from_lossy_str(&String::deserialize(d)?))
            }
        }
    };
}

/// Behavior when the user submits a prompt while the active agent turn is running.
/// Legacy persisted `"interrupt"` values deserialize safely to [`Self::Queue`].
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
impl_lossy_enum_deserialize!(ActiveTurnSendBehavior, direct);

/// How outer thinking and tool-call step groups are expanded or collapsed in conversation stages.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum StepDisplayMode {
    AlwaysCollapsed,
    #[default]
    ExpandActive,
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
impl_lossy_enum_deserialize!(StepDisplayMode, opt);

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
impl_lossy_enum_deserialize!(SidebarSortMode, opt);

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
impl_lossy_enum_deserialize!(SidebarFilterMode, opt);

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
    #[serde(default)]
    pub project_account_slots: BTreeMap<String, String>,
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

fn trim_non_empty_opt(raw: Option<String>) -> Option<String> {
    raw.map(|s| s.trim().to_string()).filter(|s| !s.is_empty())
}

fn parse_cloud_opt_str(value: &serde_json::Value) -> Option<String> {
    value
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

fn trim_map_by_ts<V>(map: &mut BTreeMap<String, V>, max_len: usize, ts_of: impl Fn(&V) -> i64) {
    if map.len() <= max_len {
        return;
    }
    let mut entries: Vec<(i64, String)> = map.iter().map(|(k, v)| (ts_of(v), k.clone())).collect();
    entries.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    for (_, key) in entries.into_iter().take(map.len().saturating_sub(max_len)) {
        map.remove(&key);
    }
}

fn bump_ts(prev: Option<i64>, now_ms: i64) -> i64 {
    let base = now_ms.max(1);
    prev.map_or(base, |p| base.max(p.saturating_add(1)))
}

/// Deterministic commutative/associative LWW tie-break comparison.
fn lww_wins<T: PartialEq + Serialize>(cur: &TimedPref<T>, inc: &TimedPref<T>) -> bool {
    inc.updated_at_ms > cur.updated_at_ms
        || (inc.updated_at_ms == cur.updated_at_ms
            && cur.value != inc.value
            && serde_json::to_string(&inc.value).unwrap_or_default()
                > serde_json::to_string(&cur.value).unwrap_or_default())
}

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
        Some(cur) if lww_wins(cur, inc) => {
            *cur = inc.clone();
            true
        }
        _ => false,
    }
}

fn merge_timed_map<T: Clone + PartialEq + Serialize>(
    target: &mut BTreeMap<String, TimedPref<T>>,
    incoming: &BTreeMap<String, TimedPref<T>>,
    max_len: usize,
) -> bool {
    let mut changed = false;
    let before = (target.len() >= max_len).then(|| target.clone());
    for (k, inc) in incoming {
        if k.trim().is_empty() {
            continue;
        }
        match target.get_mut(k.as_str()) {
            None => {
                target.insert(k.clone(), inc.clone());
                changed = true;
            }
            Some(cur) if lww_wins(cur, inc) => {
                *cur = inc.clone();
                changed = true;
            }
            _ => {}
        }
    }
    if changed {
        trim_map_by_ts(target, max_len, |v| v.updated_at_ms);
        return before.is_none_or(|prev| *target != prev);
    }
    false
}

fn merge_max_ts_map(
    target: &mut BTreeMap<String, i64>,
    incoming: &BTreeMap<String, i64>,
    max_len: usize,
) -> bool {
    let mut changed = false;
    let before = (target.len() >= max_len).then(|| target.clone());
    for (k, &ts) in incoming {
        if k.trim().is_empty() || ts <= 0 {
            continue;
        }
        match target.get_mut(k.as_str()) {
            None => {
                target.insert(k.clone(), ts);
                changed = true;
            }
            Some(cur) if ts > *cur => {
                *cur = ts;
                changed = true;
            }
            _ => {}
        }
    }
    if changed {
        trim_map_by_ts(target, max_len, |&ts| ts);
        return before.is_none_or(|prev| *target != prev);
    }
    false
}

fn opt_has_newer<T: PartialEq + Serialize>(
    mine: Option<&TimedPref<T>>,
    other: Option<&TimedPref<T>>,
) -> bool {
    mine.is_some_and(|m| other.is_none_or(|o| lww_wins(o, m)))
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

fn apply_scalar_patch<T: PartialEq>(
    target: &mut Option<TimedPref<T>>,
    next: Option<T>,
    now_ms: i64,
    only_if_unset: bool,
) -> bool {
    let Some(next_val) = next else {
        return false;
    };
    if only_if_unset {
        if target.is_none() {
            *target = Some(TimedPref::new(next_val, 1));
            return true;
        }
        return false;
    }
    let prev_ts = target.as_ref().map(|v| v.updated_at_ms);
    if target.as_ref().is_none_or(|cur| cur.value != next_val) {
        *target = Some(TimedPref::new(next_val, bump_ts(prev_ts, now_ms)));
        return true;
    }
    false
}

#[allow(clippy::too_many_arguments)]
fn apply_timed_map_patch<V: PartialEq>(
    target: &mut BTreeMap<String, TimedPref<V>>,
    patch: Option<BTreeMap<String, V>>,
    now_ms: i64,
    only_if_unset: bool,
    max_len: usize,
    trim_key: bool,
    transform: impl Fn(V) -> V,
    accept_seed: impl Fn(&V) -> bool,
) -> bool {
    let Some(map) = patch else {
        return false;
    };
    let mut changed = false;
    for (raw_k, raw_v) in map {
        let key_ref = if trim_key {
            raw_k.trim()
        } else {
            raw_k.as_str()
        };
        if key_ref.trim().is_empty() {
            continue;
        }
        let val = transform(raw_v);
        if only_if_unset {
            if !target.contains_key(key_ref) && accept_seed(&val) {
                let k = if trim_key { key_ref.to_string() } else { raw_k };
                target.insert(k, TimedPref::new(val, 1));
                changed = true;
            }
        } else if target.get(key_ref).is_none_or(|cur| cur.value != val) {
            let prev_ts = target.get(key_ref).map(|v| v.updated_at_ms);
            let k = if trim_key { key_ref.to_string() } else { raw_k };
            target.insert(k, TimedPref::new(val, bump_ts(prev_ts, now_ms)));
            changed = true;
        }
    }
    trim_map_by_ts(target, max_len, |v| v.updated_at_ms);
    changed
}

/// Default JSON codec for Cloud Sync scalar preference entries.
trait CloudScalar: Sized {
    fn to_v2_json(&self) -> serde_json::Value;
    fn to_legacy_json(&self) -> Option<serde_json::Value> {
        Some(self.to_v2_json())
    }
    fn from_cloud_json(val: &serde_json::Value) -> Option<Self>;
}

macro_rules! impl_cloud_scalar {
    ($($ty:ty => |$v:ident| $emit:expr , |$j:ident| $parse:expr $(, legacy |$lv:ident| $leg:expr)?;)*) => {
        $(
            impl CloudScalar for $ty {
                fn to_v2_json(&self) -> serde_json::Value {
                    let $v = self;
                    $emit
                }
                $(
                    fn to_legacy_json(&self) -> Option<serde_json::Value> {
                        let $lv = self;
                        $leg
                    }
                )?
                fn from_cloud_json($j: &serde_json::Value) -> Option<Self> {
                    $parse
                }
            }
        )*
    };
}

impl_cloud_scalar! {
    bool => |v| serde_json::json!(v) , |j| j.as_bool();
    u8 => |v| serde_json::json!(v) , |j| j.as_u64().map(|h| h.min(23) as u8);
    String => |v| serde_json::json!(v) , |j| j.as_str().map(|s| s.trim().to_string());
    BTreeMap<String, String> => |v| serde_json::json!(v) , |j| serde_json::from_value(j.clone()).ok();
    SidebarSortMode => |v| serde_json::json!(v.as_str()) , |j| j.as_str().and_then(Self::from_lossy_str);
    SidebarFilterMode => |v| serde_json::json!(v.as_str()) , |j| j.as_str().and_then(Self::from_lossy_str)
        , legacy |v| Some(serde_json::json!(match v { Self::All => "all", Self::ActiveUnread => "activeUnread" }));
    ActiveTurnSendBehavior => |v| serde_json::json!(v.as_str()) , |j| j.as_str().map(Self::from_lossy_str);
    StepDisplayMode => |v| serde_json::json!(v.as_str()) , |j| j.as_str().and_then(Self::from_lossy_str);
}

fn active_bool_keys(map: &BTreeMap<String, TimedPref<bool>>) -> Vec<String> {
    map.iter()
        .filter(|(_, v)| v.value)
        .map(|(k, _)| k.clone())
        .collect()
}

fn flatten_opt_string_map(
    map: &BTreeMap<String, TimedPref<Option<String>>>,
) -> BTreeMap<String, String> {
    map.iter()
        .filter_map(|(k, v)| v.value.as_ref().map(|val| (k.clone(), val.clone())))
        .collect()
}

fn timed_copy_or<T: Copy>(opt: &Option<TimedPref<T>>, default: T) -> T {
    opt.as_ref().map(|v| v.value).unwrap_or(default)
}

fn timed_str_or(opt: &Option<TimedPref<String>>, default: &str) -> String {
    opt.as_ref()
        .map(|v| v.value.clone())
        .unwrap_or_else(|| default.to_string())
}

/// Single declarative schema generator producing [`ClientUiPrefsState`], [`ClientUiPreferencesPatch`],
/// [`canonical_cloud_pref_metric_key`], and all LWW / patch / cloud-sync methods without manual
/// field unrolling.
macro_rules! define_ui_prefs {
    (
        scalars: [
            $(
                $s_field:ident : $s_ty:ty => $s_mark:ident,
                v2 = $s_v2:literal,
                legacy = [ $($s_leg:literal)? ]
                $(, patch = $s_patch:expr)?
                $(, parse = $s_parse:expr)?
                $(, legacy_emit = $s_leg_emit:expr)?
                $(, custom_patch = $s_custom_patch:ident)?
            );* $(;)?
        ],
        timed_maps: [
            $(
                $m_field:ident : $m_val:ty => $m_mark:ident,
                max = $m_max:expr,
                trim_key = $m_trim:expr,
                prefix = $m_prefix:literal,
                tx = $m_tx:expr,
                seed = $m_seed:expr,
                parse = $m_parse:expr
            );* $(;)?
        ],
        ts_maps: [
            $(
                $t_field:ident ($t_patch_field:ident : $t_patch_ty:ty) => $t_mark:ident,
                max = $t_max:expr,
                prefix = $t_prefix:literal
            );* $(;)?
        ]
    ) => {
        /// Authoritative timestamped preference bag persisted in `client_kv["client_ui_prefs_v2"]`,
        /// mirrored in daemon `host_kv["client_ui_prefs_v2"]`, and projected into GitHub E2EE Cloud Vault.
        #[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
        pub struct ClientUiPrefsState {
            $(
                #[serde(default, skip_serializing_if = "Option::is_none")]
                pub $s_field: Option<TimedPref<$s_ty>>,
            )*
            $(
                #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
                pub $m_field: BTreeMap<String, TimedPref<$m_val>>,
            )*
            $(
                #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
                pub $t_field: BTreeMap<String, i64>,
            )*
        }

        /// Incremental partial update sent by any client when mutating one or more preferences.
        /// Only supplied fields receive a fresh monotonic `updated_at_ms`, preserving concurrent
        /// changes made to other fields on other devices.
        #[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
        pub struct ClientUiPreferencesPatch {
            $(
                #[serde(default, skip_serializing_if = "Option::is_none")]
                pub $s_field: Option<$s_ty>,
            )*
            $(
                #[serde(default, skip_serializing_if = "Option::is_none")]
                pub $m_field: Option<BTreeMap<String, $m_val>>,
            )*
            $(
                #[serde(default, skip_serializing_if = "Option::is_none")]
                pub $t_patch_field: Option<$t_patch_ty>,
            )*
        }

        /// Maps legacy camelCase Cloud Sync preference aliases onto their canonical
        /// `orbit.ui_pref.v2/*` key so sync counters do not double-count dual-written pairs.
        pub fn canonical_cloud_pref_metric_key(key: &str) -> &str {
            match key {
                "draftModeUpdatedAtMs" => "orbit.ui_pref.v2/default_session_mode",
                $( $($s_leg => concat!("orbit.ui_pref.v2/", $s_v2),)? )*
                other => other,
            }
        }

        impl ClientUiPrefsState {
            pub fn is_empty(&self) -> bool {
                $(self.$s_field.is_none())&&*
                    && $(self.$m_field.is_empty())&&*
                    && $(self.$t_field.is_empty())&&*
            }

            /// Maximum `updated_at_ms` across all stored preference fields.
            pub fn max_updated_at_ms(&self) -> i64 {
                let mut max_ts = 0i64;
                $( if let Some(ref v) = self.$s_field { max_ts = max_ts.max(v.updated_at_ms); } )*
                $( for v in self.$m_field.values() { max_ts = max_ts.max(v.updated_at_ms); } )*
                $( for &ts in self.$t_field.values() { max_ts = max_ts.max(ts); } )*
                max_ts
            }

            /// Apply a user mutation patch, stamping strictly monotonic `updated_at_ms` ONLY on
            /// supplied fields. When `only_if_unset` is `true`, populated fields are left untouched
            /// and seeded values receive `ts = 1` so any real synced remote timestamp wins.
            pub fn apply_patch(
                &mut self,
                patch: ClientUiPreferencesPatch,
                now_ms: i64,
                only_if_unset: bool,
            ) -> UiPrefsChangeMask {
                let mut mask = UiPrefsChangeMask::default();
                $(
                    define_ui_prefs!(
                        @patch_scalar self, patch, mask, now_ms, only_if_unset,
                        $s_field, $s_mark $(, patch = $s_patch)? $(, custom = $s_custom_patch)?
                    );
                )*
                self.apply_step_display_patch(
                    patch.step_display_mode,
                    patch.coalesce_exploration,
                    now_ms,
                    only_if_unset,
                    &mut mask,
                );
                $(
                    if apply_timed_map_patch(
                        &mut self.$m_field, patch.$m_field, now_ms, only_if_unset,
                        $m_max, $m_trim, $m_tx, $m_seed,
                    ) {
                        mask.$m_mark();
                    }
                )*
                if let Some(map) = patch.pa_last_visit_ms
                    && merge_max_ts_map(&mut self.pa_last_visit_ms, &map, MAX_UI_PREF_MAP_ENTRIES)
                {
                    mask.mark_general();
                }
                if let Some(ids) = patch.dismissed_goal_ids_add {
                    let ts = if only_if_unset { 1 } else { now_ms.max(1) };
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
                        trim_map_by_ts(&mut self.dismissed_goal_ids, MAX_DISMISSED_GOAL_IDS, |&t| t);
                        mask.mark_general();
                    }
                }
                mask
            }

            /// Merge another device's or daemon's [`ClientUiPrefsState`] into `self` using field-level LWW.
            pub fn merge_from(&mut self, incoming: &ClientUiPrefsState) -> UiPrefsChangeMask {
                let mut mask = UiPrefsChangeMask::default();
                $( if merge_opt_field(&mut self.$s_field, incoming.$s_field.as_ref()) { mask.$s_mark(); } )*
                $( if merge_timed_map(&mut self.$m_field, &incoming.$m_field, $m_max) { mask.$m_mark(); } )*
                $( if merge_max_ts_map(&mut self.$t_field, &incoming.$t_field, $t_max) { mask.$t_mark(); } )*
                mask
            }

            /// Returns `true` when `self` carries at least one field strictly newer than `other`.
            pub fn has_newer_than(&self, other: &ClientUiPrefsState) -> bool {
                $(opt_has_newer(self.$s_field.as_ref(), other.$s_field.as_ref()))||*
                    || $(timed_map_has_newer(&self.$m_field, &other.$m_field))||*
                    || $(ts_map_has_newer(&self.$t_field, &other.$t_field))||*
            }

            /// Export all populated fields into `(key, value, updated_at_ms)` tuples suitable for
            /// `CloudVaultPayload.preferences` under `orbit.ui_pref.v2/*` plus legacy mirrors.
            pub fn to_cloud_pref_entries(&self) -> Vec<(String, serde_json::Value, i64)> {
                let mut out = Vec::new();
                $(
                    if let Some(ref v) = self.$s_field && v.updated_at_ms > 0 {
                        out.push((
                            concat!("orbit.ui_pref.v2/", $s_v2).to_string(),
                            CloudScalar::to_v2_json(&v.value),
                            v.updated_at_ms,
                        ));
                        define_ui_prefs!(
                            @push_legacy out, v, [ $($s_leg)? ] $(, $s_leg_emit)?
                        );
                    }
                )*
                $(
                    for (k, v) in &self.$m_field {
                        if v.updated_at_ms > 0 {
                            out.push((
                                format!("{CLOUD_UI_PREF_V2_PREFIX}{}{k}", $m_prefix),
                                serde_json::json!(v.value),
                                v.updated_at_ms,
                            ));
                        }
                    }
                )*
                $(
                    for (k, &ts) in &self.$t_field {
                        if ts > 0 {
                            out.push((
                                format!("{CLOUD_UI_PREF_V2_PREFIX}{}{k}", $t_prefix),
                                serde_json::json!(ts),
                                ts,
                            ));
                        }
                    }
                )*
                out
            }

            /// Merge a single `(key, value, updated_at_ms)` entry from `CloudVaultPayload.preferences`
            /// (supporting BOTH `orbit.ui_pref.v2/*` canonical keys and legacy camelCase keys).
            pub fn merge_cloud_pref_entry(
                &mut self,
                key: &str,
                value: &serde_json::Value,
                updated_at_ms: i64,
            ) -> UiPrefsChangeMask {
                let mut incoming = ClientUiPrefsState::default();
                let ts = updated_at_ms.max(1);

                if let Some(rest) = key.strip_prefix(CLOUD_UI_PREF_V2_PREFIX) {
                    $(
                        if let Some(k) = rest.strip_prefix($m_prefix) {
                            let parse_fn = $m_parse;
                            if let Some(parsed) = parse_fn(value) {
                                incoming.$m_field.insert(k.to_string(), TimedPref::new(parsed, ts));
                            }
                            return self.merge_from(&incoming);
                        }
                    )*
                    $(
                        if let Some(k) = rest.strip_prefix($t_prefix) {
                            incoming.$t_field.insert(k.to_string(), value.as_i64().unwrap_or(ts));
                            return self.merge_from(&incoming);
                        }
                    )*
                    match rest {
                        $(
                            $s_v2 => {
                                if let Some(parsed) = define_ui_prefs!(@cloud_parse value $(, $s_parse)?) {
                                    incoming.$s_field = Some(TimedPref::new(parsed, ts));
                                }
                            }
                        )*
                        _ => {}
                    }
                } else {
                    let mut matched = false;
                    $(
                        define_ui_prefs!(
                            @ingest_legacy key, value, incoming, ts, matched,
                            $s_field, [ $($s_leg)? ] $(, $s_parse)?
                        );
                    )*
                    if !matched {
                        return UiPrefsChangeMask::default();
                    }
                }

                self.merge_from(&incoming)
            }
        }
    };
    (@patch_scalar $self:ident, $patch:ident, $mask:ident, $now:ident, $unset:ident, $f:ident, $m:ident, custom = $skip:ident) => {};
    (@patch_scalar $self:ident, $patch:ident, $mask:ident, $now:ident, $unset:ident, $f:ident, $m:ident, patch = $norm:expr) => {
        let norm_fn = $norm;
        if apply_scalar_patch(&mut $self.$f, $patch.$f.and_then(norm_fn), $now, $unset) {
            $mask.$m();
        }
    };
    (@patch_scalar $self:ident, $patch:ident, $mask:ident, $now:ident, $unset:ident, $f:ident, $m:ident) => {
        if apply_scalar_patch(&mut $self.$f, $patch.$f, $now, $unset) {
            $mask.$m();
        }
    };
    (@push_legacy $out:ident, $v:ident, []) => {};
    (@push_legacy $out:ident, $v:ident, [$leg:literal]) => {
        if let Some(leg_val) = CloudScalar::to_legacy_json(&$v.value) {
            $out.push(($leg.to_string(), leg_val, $v.updated_at_ms));
        }
    };
    (@push_legacy $out:ident, $v:ident, [$leg:literal], $emit:expr) => {
        let emit_fn = $emit;
        if let Some(leg_val) = emit_fn(&$v.value) {
            $out.push(($leg.to_string(), leg_val, $v.updated_at_ms));
        }
    };
    (@cloud_parse $val:expr, $parse:expr) => { ($parse)($val) };
    (@cloud_parse $val:expr) => { CloudScalar::from_cloud_json($val) };
    (@ingest_legacy $key:ident, $val:ident, $inc:ident, $ts:ident, $matched:ident, $f:ident, [] $(, $parse:expr)?) => {};
    (@ingest_legacy $key:ident, $val:ident, $inc:ident, $ts:ident, $matched:ident, $f:ident, [$leg:literal] $(, $parse:expr)?) => {
        if $key == $leg {
            if let Some(parsed) = define_ui_prefs!(@cloud_parse $val $(, $parse)?) {
                $inc.$f = Some(TimedPref::new(parsed, $ts));
            }
            $matched = true;
        }
    };
}

define_ui_prefs! {
    scalars: [
        sidebar_sort_mode: SidebarSortMode => mark_sidebar, v2 = "sidebar_sort_mode", legacy = ["sidebarProjectSort"];
        sidebar_filter_mode: SidebarFilterMode => mark_sidebar, v2 = "sidebar_filter_mode", legacy = ["sidebarThreadFilter"];
        active_turn_send_behavior: ActiveTurnSendBehavior => mark_general, v2 = "active_turn_send_behavior", legacy = ["activeTurnSendBehavior"];
        step_display_mode: StepDisplayMode => mark_general, v2 = "step_display_mode", legacy = ["stepDisplayMode"], custom_patch = paired;
        coalesce_exploration: bool => mark_general, v2 = "coalesce_exploration", legacy = ["coalesceExploration"], custom_patch = paired;
        default_session_mode: String => mark_default_mode, v2 = "default_session_mode", legacy = ["draftMode"],
            patch = |s: String| normalize_default_session_mode(&s),
            parse = |v: &serde_json::Value| v.as_str().and_then(normalize_default_session_mode);
        default_provider: String => mark_general, v2 = "default_provider", legacy = [],
            patch = |s: String| trim_non_empty_opt(Some(s)),
            parse = parse_cloud_opt_str;
        default_use_worktree: bool => mark_general, v2 = "default_use_worktree", legacy = ["draftUseWorktree"];
        worktree_branch_prefix: String => mark_general, v2 = "worktree_branch_prefix", legacy = ["worktreeBranchPrefix"],
            patch = |s: String| Some(s.trim().to_string());
        theme_mode: String => mark_general, v2 = "theme_mode", legacy = ["theme"],
            patch = |s: String| normalize_theme_mode(&s),
            parse = |v: &serde_json::Value| v.as_str().and_then(normalize_theme_mode);
        locale: String => mark_general, v2 = "locale", legacy = ["locale"],
            patch = |s: String| normalize_locale(&s),
            parse = |v: &serde_json::Value| v.as_str().and_then(normalize_locale),
            legacy_emit = |s: &String| (s != "system").then(|| serde_json::json!(s));
        enter_to_send: bool => mark_general, v2 = "enter_to_send", legacy = ["enterToSend"];
        notify_on_approval: bool => mark_general, v2 = "notify_on_approval", legacy = ["notifyOnApproval"];
        notify_on_turn_complete: bool => mark_general, v2 = "notify_on_turn_complete", legacy = ["notifyOnTurnComplete"];
        notify_on_agent_error: bool => mark_general, v2 = "notify_on_agent_error", legacy = ["notifyOnAgentError"];
        notify_on_goal_finished: bool => mark_general, v2 = "notify_on_goal_finished", legacy = ["notifyOnGoalFinished"];
        notify_sound_enabled: bool => mark_general, v2 = "notify_sound_enabled", legacy = ["notifySoundEnabled"];
        notify_quiet_hours_enabled: bool => mark_general, v2 = "notify_quiet_hours_enabled", legacy = ["notifyQuietHoursEnabled"];
        notify_quiet_start_hour: u8 => mark_general, v2 = "notify_quiet_start_hour", legacy = ["notifyQuietStartHour"],
            patch = |h: u8| Some(h.min(23));
        notify_quiet_end_hour: u8 => mark_general, v2 = "notify_quiet_end_hour", legacy = ["notifyQuietEndHour"],
            patch = |h: u8| Some(h.min(23));
        custom_keybindings: BTreeMap<String, String> => mark_general, v2 = "custom_keybindings", legacy = ["customKeybindings"];
    ],
    timed_maps: [
        collapsed_project_ids: bool => mark_sidebar, max = MAX_UI_PREF_MAP_ENTRIES, trim_key = false,
            prefix = "collapsed_project/", tx = |v| v, seed = |_| true, parse = serde_json::Value::as_bool;
        collapsed_workspace_ids: bool => mark_sidebar, max = MAX_UI_PREF_MAP_ENTRIES, trim_key = false,
            prefix = "collapsed_workspace/", tx = |v| v, seed = |_| true, parse = serde_json::Value::as_bool;
        hidden_project_keys: bool => mark_sidebar, max = MAX_UI_PREF_MAP_ENTRIES, trim_key = false,
            prefix = "hidden_project/", tx = |v| v, seed = |_| true, parse = serde_json::Value::as_bool;
        thread_manual_order: Vec<String> => mark_sidebar, max = MAX_THREAD_MANUAL_ORDER_SCOPES, trim_key = false,
            prefix = "thread_order/",
            tx = |ids| sanitize_string_list(ids, MAX_THREAD_MANUAL_ORDER_ITEMS),
            seed = |ids: &Vec<String>| !ids.is_empty(),
            parse = |v: &serde_json::Value| serde_json::from_value::<Vec<String>>(v.clone())
                .ok()
                .map(|ids| sanitize_string_list(ids, MAX_THREAD_MANUAL_ORDER_ITEMS));
        default_model_by_provider: Option<String> => mark_general, max = MAX_PROVIDER_PREF_ENTRIES, trim_key = true,
            prefix = "default_model/", tx = trim_non_empty_opt, seed = Option::is_some,
            parse = |v: &serde_json::Value| Some(parse_cloud_opt_str(v));
        default_effort_by_provider: Option<String> => mark_general, max = MAX_PROVIDER_PREF_ENTRIES, trim_key = true,
            prefix = "default_effort/", tx = trim_non_empty_opt, seed = Option::is_some,
            parse = |v: &serde_json::Value| Some(parse_cloud_opt_str(v));
        default_fast_mode_by_provider: bool => mark_general, max = MAX_PROVIDER_PREF_ENTRIES, trim_key = true,
            prefix = "default_fast_mode/", tx = |v| v, seed = |_| true, parse = serde_json::Value::as_bool;
        project_account_slots: Option<String> => mark_general, max = MAX_UI_PREF_MAP_ENTRIES, trim_key = true,
            prefix = "project_account_slot/", tx = trim_non_empty_opt, seed = Option::is_some,
            parse = |v: &serde_json::Value| Some(parse_cloud_opt_str(v));
    ],
    ts_maps: [
        pa_last_visit_ms (pa_last_visit_ms: BTreeMap<String, i64>) => mark_general, max = MAX_UI_PREF_MAP_ENTRIES, prefix = "pa_last_visit/";
        dismissed_goal_ids (dismissed_goal_ids_add: Vec<String>) => mark_general, max = MAX_DISMISSED_GOAL_IDS, prefix = "dismissed_goal/";
    ]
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

    fn apply_step_display_patch(
        &mut self,
        step_display_mode: Option<StepDisplayMode>,
        coalesce_exploration: Option<bool>,
        now_ms: i64,
        only_if_unset: bool,
        mask: &mut UiPrefsChangeMask,
    ) {
        let combined_prev_ts = || match (
            self.step_display_mode.as_ref().map(|v| v.updated_at_ms),
            self.coalesce_exploration.as_ref().map(|v| v.updated_at_ms),
        ) {
            (Some(a), Some(b)) => Some(a.max(b)),
            (a, b) => a.or(b),
        };

        if let Some(next_mode) = step_display_mode {
            let next_legacy = next_mode.coalesces_exploration();
            if only_if_unset {
                if self.step_display_mode.is_none() && self.coalesce_exploration.is_none() {
                    self.step_display_mode = Some(TimedPref::new(next_mode, 1));
                    self.coalesce_exploration = Some(TimedPref::new(next_legacy, 1));
                    mask.mark_general();
                }
            } else {
                let effective_before = self.effective_step_display_mode();
                let mode_diff = self
                    .step_display_mode
                    .as_ref()
                    .is_none_or(|cur| cur.value != next_mode);
                let legacy_diff = self
                    .coalesce_exploration
                    .as_ref()
                    .is_none_or(|cur| cur.value != next_legacy);
                if effective_before != next_mode || mode_diff || legacy_diff {
                    let next_ts = bump_ts(combined_prev_ts(), now_ms);
                    self.step_display_mode = Some(TimedPref::new(next_mode, next_ts));
                    self.coalesce_exploration = Some(TimedPref::new(next_legacy, next_ts));
                    mask.mark_general();
                }
            }
        } else if let Some(next_legacy) = coalesce_exploration {
            if only_if_unset {
                if self.coalesce_exploration.is_none() && self.step_display_mode.is_none() {
                    self.coalesce_exploration = Some(TimedPref::new(next_legacy, 1));
                    mask.mark_general();
                }
            } else if self
                .coalesce_exploration
                .as_ref()
                .is_none_or(|cur| cur.value != next_legacy)
            {
                let next_ts = bump_ts(combined_prev_ts(), now_ms);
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

    /// Project the timestamped internal state into a flat, default-populated view DTO.
    pub fn to_view(&self, revision: u64) -> ClientUiPreferencesView {
        let mut dismissed_pairs: Vec<(&String, i64)> = self
            .dismissed_goal_ids
            .iter()
            .map(|(k, &ts)| (k, ts))
            .collect();
        dismissed_pairs.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(b.0)));

        let effective_step_mode = self.effective_step_display_mode();
        ClientUiPreferencesView {
            revision,
            updated_at_ms: self.max_updated_at_ms(),
            sidebar_sort_mode: timed_copy_or(&self.sidebar_sort_mode, SidebarSortMode::default()),
            sidebar_filter_mode: timed_copy_or(
                &self.sidebar_filter_mode,
                SidebarFilterMode::default(),
            ),
            collapsed_project_ids: active_bool_keys(&self.collapsed_project_ids),
            collapsed_workspace_ids: active_bool_keys(&self.collapsed_workspace_ids),
            hidden_project_keys: active_bool_keys(&self.hidden_project_keys),
            thread_manual_order: self
                .thread_manual_order
                .iter()
                .filter(|(_, v)| !v.value.is_empty())
                .map(|(k, v)| (k.clone(), v.value.clone()))
                .collect(),
            active_turn_send_behavior: timed_copy_or(
                &self.active_turn_send_behavior,
                ActiveTurnSendBehavior::default(),
            ),
            step_display_mode: effective_step_mode,
            coalesce_exploration: effective_step_mode.coalesces_exploration(),
            default_session_mode: timed_str_or(&self.default_session_mode, "accept_edits"),
            default_provider: self.default_provider.as_ref().map(|v| v.value.clone()),
            default_model_by_provider: flatten_opt_string_map(&self.default_model_by_provider),
            default_effort_by_provider: flatten_opt_string_map(&self.default_effort_by_provider),
            default_fast_mode_by_provider: self
                .default_fast_mode_by_provider
                .iter()
                .map(|(k, v)| (k.clone(), v.value))
                .collect(),
            project_account_slots: flatten_opt_string_map(&self.project_account_slots),
            default_use_worktree: timed_copy_or(&self.default_use_worktree, false),
            worktree_branch_prefix: timed_str_or(&self.worktree_branch_prefix, "auto"),
            theme_mode: timed_str_or(&self.theme_mode, "system"),
            locale: timed_str_or(&self.locale, "system"),
            enter_to_send: timed_copy_or(&self.enter_to_send, true),
            notify_on_approval: timed_copy_or(&self.notify_on_approval, true),
            notify_on_turn_complete: timed_copy_or(&self.notify_on_turn_complete, true),
            notify_on_agent_error: timed_copy_or(&self.notify_on_agent_error, true),
            notify_on_goal_finished: timed_copy_or(&self.notify_on_goal_finished, true),
            notify_sound_enabled: timed_copy_or(&self.notify_sound_enabled, false),
            notify_quiet_hours_enabled: timed_copy_or(&self.notify_quiet_hours_enabled, false),
            notify_quiet_start_hour: timed_copy_or(&self.notify_quiet_start_hour, 22),
            notify_quiet_end_hour: timed_copy_or(&self.notify_quiet_end_hour, 8),
            pa_last_visit_ms: self.pa_last_visit_ms.clone(),
            dismissed_goal_ids: dismissed_pairs
                .into_iter()
                .map(|(k, _)| k.clone())
                .collect(),
            custom_keybindings: self
                .custom_keybindings
                .as_ref()
                .map(|v| v.value.clone())
                .unwrap_or_default(),
        }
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
        let empty = ClientUiPrefsState::default();
        let empty_view = empty.to_view(1);
        assert_eq!(empty_view.step_display_mode, StepDisplayMode::ExpandActive);
        assert!(empty_view.coalesce_exploration);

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

    #[test]
    fn all_30_fields_round_trip_through_cloud_v2_and_legacy_keys() {
        let mut state = ClientUiPrefsState::default();
        assert!(state.is_empty());

        let mask = state.apply_patch(
            ClientUiPreferencesPatch {
                sidebar_sort_mode: Some(SidebarSortMode::Alphabetical),
                sidebar_filter_mode: Some(SidebarFilterMode::ActiveUnread),
                collapsed_project_ids: Some(BTreeMap::from([("p1".into(), true)])),
                collapsed_workspace_ids: Some(BTreeMap::from([("w1".into(), true)])),
                hidden_project_keys: Some(BTreeMap::from([("h1::/a".into(), true)])),
                thread_manual_order: Some(BTreeMap::from([(
                    "proj:h1::/a".into(),
                    vec!["a1".into(), "a2".into()],
                )])),
                active_turn_send_behavior: Some(ActiveTurnSendBehavior::Steer),
                step_display_mode: Some(StepDisplayMode::AlwaysCollapsed),
                coalesce_exploration: None,
                default_session_mode: Some("full_access".into()),
                default_provider: Some("codex".into()),
                default_model_by_provider: Some(BTreeMap::from([
                    ("codex".into(), Some("gpt-5".into())),
                    ("claude_code".into(), None),
                ])),
                default_effort_by_provider: Some(BTreeMap::from([(
                    "codex".into(),
                    Some("high".into()),
                )])),
                default_fast_mode_by_provider: Some(BTreeMap::from([("codex".into(), true)])),
                project_account_slots: Some(BTreeMap::from([(
                    "h1::/repo::antigravity".into(),
                    Some("slot_2".into()),
                )])),
                default_use_worktree: Some(true),
                worktree_branch_prefix: Some("feat/".into()),
                theme_mode: Some("oled".into()),
                locale: Some("zh_CN".into()),
                enter_to_send: Some(false),
                notify_on_approval: Some(false),
                notify_on_turn_complete: Some(false),
                notify_on_agent_error: Some(false),
                notify_on_goal_finished: Some(false),
                notify_sound_enabled: Some(true),
                notify_quiet_hours_enabled: Some(true),
                notify_quiet_start_hour: Some(25),
                notify_quiet_end_hour: Some(7),
                pa_last_visit_ms: Some(BTreeMap::from([("h1::pa".into(), 4321)])),
                dismissed_goal_ids_add: Some(vec!["g1".into()]),
                custom_keybindings: Some(BTreeMap::from([("send".into(), "Cmd+Enter".into())])),
            },
            10_000,
            false,
        );
        assert!(mask.any_changed && mask.sidebar_changed && mask.default_mode_changed);
        assert!(!state.is_empty());
        assert_eq!(state.max_updated_at_ms(), 10_000);

        let view = state.to_view(7);
        assert_eq!(view.theme_mode, "dark");
        assert_eq!(view.locale, "zh-CN");
        assert_eq!(view.notify_quiet_start_hour, 23);
        assert_eq!(view.notify_quiet_end_hour, 7);
        assert_eq!(view.default_provider.as_deref(), Some("codex"));
        assert_eq!(
            view.default_model_by_provider
                .get("codex")
                .map(String::as_str),
            Some("gpt-5")
        );
        assert!(!view.default_model_by_provider.contains_key("claude_code"));

        let entries = state.to_cloud_pref_entries();
        let mut from_v2 = ClientUiPrefsState::default();
        for (k, v, ts) in &entries {
            if k.starts_with(CLOUD_UI_PREF_V2_PREFIX) {
                from_v2.merge_cloud_pref_entry(k, v, *ts);
            }
        }
        assert_eq!(state, from_v2);
        assert!(!state.has_newer_than(&from_v2));
        assert!(!from_v2.has_newer_than(&state));

        let mut from_legacy = ClientUiPrefsState::default();
        for (k, v, ts) in &entries {
            if !k.starts_with(CLOUD_UI_PREF_V2_PREFIX) {
                assert!(
                    canonical_cloud_pref_metric_key(k).starts_with(CLOUD_UI_PREF_V2_PREFIX),
                    "legacy key {k} must map to canonical v2 metric key"
                );
                from_legacy.merge_cloud_pref_entry(k, v, *ts);
            }
        }
        assert_eq!(
            canonical_cloud_pref_metric_key("draftModeUpdatedAtMs"),
            "orbit.ui_pref.v2/default_session_mode"
        );
        let mut expected_legacy = state.clone();
        expected_legacy.default_provider = None;
        expected_legacy.collapsed_project_ids.clear();
        expected_legacy.collapsed_workspace_ids.clear();
        expected_legacy.hidden_project_keys.clear();
        expected_legacy.thread_manual_order.clear();
        expected_legacy.default_model_by_provider.clear();
        expected_legacy.default_effort_by_provider.clear();
        expected_legacy.default_fast_mode_by_provider.clear();
        expected_legacy.project_account_slots.clear();
        expected_legacy.pa_last_visit_ms.clear();
        expected_legacy.dismissed_goal_ids.clear();
        assert_eq!(from_legacy, expected_legacy);

        let mut sys_locale = ClientUiPrefsState::default();
        sys_locale.apply_patch(
            ClientUiPreferencesPatch {
                locale: Some("system".into()),
                ..Default::default()
            },
            2000,
            false,
        );
        let sys_keys: Vec<String> = sys_locale
            .to_cloud_pref_entries()
            .into_iter()
            .map(|(k, _, _)| k)
            .collect();
        assert_eq!(sys_keys, vec!["orbit.ui_pref.v2/locale"]);
    }

    #[test]
    fn project_account_slots_patch_clear_and_cloud_roundtrip() {
        let key_a = "host_1::/Users/dev/work::antigravity".to_string();
        let key_b = "host_1::/Users/dev/personal::codex".to_string();
        let mut state = ClientUiPrefsState::default();
        let mask = state.apply_patch(
            ClientUiPreferencesPatch {
                project_account_slots: Some(BTreeMap::from([
                    (key_a.clone(), Some("slot_2".into())),
                    (key_b.clone(), Some("default".into())),
                ])),
                ..Default::default()
            },
            5_000,
            false,
        );
        assert!(mask.any_changed);
        let view = state.to_view(1);
        assert_eq!(
            view.project_account_slots.get(&key_a).map(String::as_str),
            Some("slot_2")
        );
        assert_eq!(
            view.project_account_slots.get(&key_b).map(String::as_str),
            Some("default")
        );

        // Clearing key_a via None tombstones it and removes it from the projected map.
        state.apply_patch(
            ClientUiPreferencesPatch {
                project_account_slots: Some(BTreeMap::from([(key_a.clone(), None)])),
                ..Default::default()
            },
            6_000,
            false,
        );
        let view2 = state.to_view(2);
        assert!(!view2.project_account_slots.contains_key(&key_a));
        assert_eq!(
            view2.project_account_slots.get(&key_b).map(String::as_str),
            Some("default")
        );

        // Cloud v2 export/import preserves both the tombstone and the remaining pin.
        let mut synced = ClientUiPrefsState::default();
        for (k, v, ts) in state.to_cloud_pref_entries() {
            if k.starts_with(CLOUD_UI_PREF_V2_PREFIX) {
                synced.merge_cloud_pref_entry(&k, &v, ts);
            }
        }
        assert_eq!(state, synced);
    }
}
