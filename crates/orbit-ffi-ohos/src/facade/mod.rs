use orbit_client_core::app_core::OrbitAppCore;
use orbit_client_core::composer::ClientPlatform;
use orbit_client_core::sidebar::{SidebarProjectSort, SidebarThreadFilter};
use orbit_protocol::{PromptBadge, ProviderKind, ReasoningEffort, SessionMode};
use std::sync::{Arc, Mutex};

macro_rules! ohos_forward {
    ($(
        $(#[$meta:meta])*
        pub fn $name:ident(&$this:ident $(, $arg:ident : $ty:ty)* $(,)?) $(-> $ret:ty)? => $expr:expr;
    )*) => {
        $(
            $(#[$meta])*
            pub fn $name(&$this $(, $arg: $ty)*) $(-> $ret)? {
                $expr
            }
        )*
    };
}

macro_rules! ohos_sync_json {
    ($(
        pub fn $name:ident(&$this:ident $(, $arg:ident : $ty:ty)* $(,)?) => $expr:expr;
    )*) => {
        $(
            pub fn $name(&$this $(, $arg: $ty)*) -> Result<String, String> {
                $crate::facade::to_json(&$expr)
            }
        )*
    };
}

macro_rules! ohos_res_json {
    ($(
        $(#[$meta:meta])*
        pub fn $name:ident(&$this:ident $(, $arg:ident : $ty:ty)* $(,)?) => $expr:expr;
    )*) => {
        $(
            $(#[$meta])*
            pub fn $name(&$this $(, $arg: $ty)*) -> Result<String, String> {
                $crate::facade::to_json_res($expr)
            }
        )*
    };
}

macro_rules! ohos_rpc_json {
    ($(
        $(#[$meta:meta])*
        pub fn $name:ident(&$this:ident $(, $arg:ident : $ty:ty)* $(,)?) => $expr:expr;
    )*) => {
        $(
            $(#[$meta])*
            pub fn $name(&$this $(, $arg: $ty)*) -> Result<String, String> {
                $this.rpc_json($expr)
            }
        )*
    };
}

macro_rules! ohos_req_rpc_json {
    (@parse $raw:expr,) => { $crate::facade::from_json($raw)? };
    (@parse $raw:expr, $ctx:expr) => { $crate::facade::from_json_ctx($raw, $ctx)? };
    ($(
        pub fn $name:ident(&$this:ident, $arg:ident : $arg_ty:ty) : $req_ty:ty $(, $ctx:expr)? => |$req:ident| $fut:expr;
    )*) => {
        $(
            pub fn $name(&$this, $arg: $arg_ty) -> Result<String, String> {
                let $req: $req_ty = ohos_req_rpc_json!(@parse &$arg, $($ctx)?);
                $this.rpc_json($fut)
            }
        )*
    };
}

macro_rules! ohos_req_blocking_json {
    ($(
        pub fn $name:ident(&$this:ident, $arg:ident : $arg_ty:ty) : $req_ty:ty $(, $ctx:expr)? => |$req:ident| $call:expr;
    )*) => {
        $(
            pub fn $name(&$this, $arg: $arg_ty) -> Result<String, String> {
                let $req: $req_ty = ohos_req_rpc_json!(@parse &$arg, $($ctx)?);
                $crate::facade::to_json_res($call)
            }
        )*
    };
}

mod automation;
mod binary_stage;
mod cloud_sync;
mod command_kernel;
mod composer;
mod files_workspace;
mod fleet;
mod git_terminal;
#[cfg(test)]
pub(crate) use git_terminal::validate_ohos_git_discard_path;
mod links_composer;
mod memory_cwd_cache;
mod routing_accounts;
mod safety;
mod settings;
mod settings_ext;
mod stage;
mod stage_helpers;
mod workbench_math;

pub(super) fn to_json<T: serde::Serialize>(v: &T) -> Result<String, String> {
    serde_json::to_string(v).map_err(|e| e.to_string())
}

pub(super) fn to_json_res<T: serde::Serialize, E: std::fmt::Display>(
    r: Result<T, E>,
) -> Result<String, String> {
    to_json(&r.map_err(|e| e.to_string())?)
}

pub(super) fn from_json<T: serde::de::DeserializeOwned>(raw: &str) -> Result<T, String> {
    serde_json::from_str(raw).map_err(|e| e.to_string())
}

pub(super) fn from_json_ctx<T: serde::de::DeserializeOwned>(
    raw: &str,
    ctx: &str,
) -> Result<T, String> {
    serde_json::from_str(raw).map_err(|e| format!("invalid {ctx}: {e}"))
}

pub(super) fn opt_trimmed(v: Option<String>) -> Option<String> {
    v.as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

pub(super) fn require_non_empty(op: &str, val: &str, field: &str) -> Result<(), String> {
    if val.trim().is_empty() {
        Err(format!("{op} requires non-empty {field}"))
    } else {
        Ok(())
    }
}

pub(super) fn normalize_required_id(value: &str, field: &str) -> Result<String, String> {
    if value.contains('\0') {
        return Err(format!("{field} cannot contain NUL bytes"));
    }
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return Err(format!("{field} cannot be empty"));
    }
    Ok(trimmed.to_string())
}

pub(super) fn validate_required_path(value: &str, field: &str) -> Result<String, String> {
    if value.contains('\0') {
        return Err(format!("{field} cannot contain NUL bytes"));
    }
    if value.trim().is_empty() {
        return Err(format!("{field} cannot be empty"));
    }
    Ok(value.to_string())
}

fn parse_provider_str(raw: &str) -> ProviderKind {
    ProviderKind::from_slug(raw).unwrap_or(ProviderKind::Antigravity)
}

pub(crate) fn parse_mode_str(raw: &str) -> SessionMode {
    match raw.trim() {
        "default" | "" => SessionMode::Default,
        "auto" => SessionMode::Auto,
        "plan" => SessionMode::Plan,
        "accept_edits" => SessionMode::AcceptEdits,
        "full_access" => SessionMode::FullAccess,
        custom => SessionMode::Custom(custom.to_string()),
    }
}

fn parse_effort_opt(raw: Option<&str>) -> Option<ReasoningEffort> {
    raw.and_then(ReasoningEffort::from_slug)
}

fn effort_to_slug(effort: ReasoningEffort) -> &'static str {
    match effort {
        ReasoningEffort::Off => "off",
        ReasoningEffort::Low => "low",
        ReasoningEffort::Medium => "medium",
        ReasoningEffort::High => "high",
        ReasoningEffort::Xhigh => "xhigh",
        ReasoningEffort::Max => "max",
        ReasoningEffort::Ultra => "ultra",
    }
}

fn parse_sidebar_sort(raw: Option<&str>) -> SidebarProjectSort {
    match raw.unwrap_or("").trim().to_ascii_lowercase().as_str() {
        "alphabetical" | "name" => SidebarProjectSort::Alphabetical,
        "manual" | "custom" => SidebarProjectSort::Manual,
        _ => SidebarProjectSort::Recent,
    }
}

fn parse_sidebar_filter(raw: Option<&str>) -> SidebarThreadFilter {
    match raw.unwrap_or("").trim().to_ascii_lowercase().as_str() {
        "active_unread" | "activeunread" | "unread" | "needs_attention" | "needsattention"
        | "active" | "running" => SidebarThreadFilter::ActiveUnread,
        _ => SidebarThreadFilter::All,
    }
}

fn parse_client_platform(raw: Option<&str>) -> ClientPlatform {
    match raw
        .unwrap_or("harmony")
        .trim()
        .to_ascii_lowercase()
        .as_str()
    {
        "desktop" => ClientPlatform::Desktop,
        "ios" => ClientPlatform::Ios,
        "android" => ClientPlatform::Android,
        _ => ClientPlatform::Harmony,
    }
}

fn parse_opt_vec_json<T: serde::de::DeserializeOwned>(raw: Option<&str>) -> Result<Vec<T>, String> {
    match raw.map(str::trim).filter(|s| !s.is_empty()) {
        Some(trimmed) => from_json(trimmed),
        None => Ok(Vec::new()),
    }
}

fn parse_string_vec_json(raw: Option<&str>) -> Result<Vec<String>, String> {
    parse_opt_vec_json(raw)
}

fn parse_badges_json(raw: Option<&str>) -> Result<Vec<PromptBadge>, String> {
    parse_opt_vec_json(raw)
}

/// Pure-Rust JSON & binary hot-path facade shared by both host unit tests and the HarmonyOS N-API wrapper.
#[derive(Clone)]
pub struct OhosCoreFacade {
    #[cfg(feature = "perf-hooks")]
    pub(crate) replay: Arc<std::sync::Mutex<crate::replay::Replay>>,
    pub(crate) inner: Arc<OrbitAppCore>,
    pub(crate) stage_binary_channel: Arc<orbit_ffi_c::OrbitDualPriorityChannel>,
    pub(crate) memory_cwd_by_host_and_id: Arc<Mutex<settings_ext::BoundedMemoryCwdCache>>,
}

impl OhosCoreFacade {
    fn from_core(inner: Arc<OrbitAppCore>) -> Self {
        Self {
            inner,
            #[cfg(feature = "perf-hooks")]
            replay: Default::default(),
            stage_binary_channel: Arc::new(orbit_ffi_c::OrbitDualPriorityChannel::default()),
            memory_cwd_by_host_and_id: Arc::new(Mutex::new(
                settings_ext::BoundedMemoryCwdCache::default(),
            )),
        }
    }

    pub fn spawn_mobile_job(&self, job: impl FnOnce(Self) + Send + 'static) {
        let facade = self.clone();
        self.inner.spawn_mobile_blocking(move || job(facade));
    }

    pub(super) fn rpc_json<F, T>(&self, fut: F) -> Result<String, String>
    where
        F: std::future::Future<Output = Result<T, String>> + Send,
        T: serde::Serialize + Send,
    {
        to_json(&self.inner.run_mobile_rpc(fut)?)
    }

    pub fn open(db_path: &str) -> Result<Self, String> {
        Self::open_with_options(db_path, false)
    }

    pub fn open_with_options(db_path: &str, auto_discover_local: bool) -> Result<Self, String> {
        Ok(Self::from_core(
            OrbitAppCore::open(db_path, auto_discover_local).map_err(|e| e.to_string())?,
        ))
    }

    pub fn open_in_memory() -> Result<Self, String> {
        Ok(Self::from_core(
            OrbitAppCore::open_in_memory().map_err(|e| e.to_string())?,
        ))
    }

    ohos_forward! {
        pub fn on_app_foreground(&self) => self.inner.on_app_foreground();
        pub fn on_app_background(&self) => self.inner.on_app_background();
        pub fn mark_app_background(&self) => self.inner.mark_app_background();
        pub fn flush_mobile_replica(&self) => self.inner.flush_mobile_replica();
        pub fn on_network_changed(&self) => self.inner.on_network_changed();
        pub fn on_network_state_changed(&self, is_online: bool, is_cellular: bool) =>
            self.inner.on_network_state_changed(is_online, is_cellular);
        pub fn on_memory_pressure(&self, level: u8) => self.inner.on_memory_pressure(level);
    }

    pub fn new_with_master_key(db_path: String, master_key_b64: String) -> Result<Self, String> {
        use base64::Engine as _;
        let master_key_b64 = zeroize::Zeroizing::new(master_key_b64);
        let bytes = zeroize::Zeroizing::new(
            base64::engine::general_purpose::STANDARD
                .decode(master_key_b64.as_str())
                .map_err(|_| "invalid master key base64")?,
        );
        let key: [u8; 32] = bytes
            .as_slice()
            .try_into()
            .map_err(|_| "expected a 32-byte master key")?;
        let key = zeroize::Zeroizing::new(key);
        Ok(Self::from_core(
            OrbitAppCore::open_with_master_key(db_path, Some(*key)).map_err(|e| e.to_string())?,
        ))
    }
}
