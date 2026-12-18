macro_rules! ffi_from_struct {
    ($from:ty => $to:ty { $($body:tt)* }) => {
        impl From<$from> for $to {
            fn from(v: $from) -> Self {
                ffi_from_struct!(@build v, [], $($body)*)
            }
        }
    };
    ($from:ty => $to:ty | $v:ident | { $($body:tt)* }) => {
        impl From<$from> for $to {
            fn from($v: $from) -> Self {
                ffi_from_struct!(@build $v, [], $($body)*)
            }
        }
    };
    (@build $v:ident, [$($acc:tt)*],) => { Self { $($acc)* } };
    (@build $v:ident, [$($acc:tt)*], ..Default::default() $(,)?) => {
        Self { $($acc)* ..Default::default() }
    };
    (@build $v:ident, [$($acc:tt)*], opt $f:ident $(, $($rest:tt)*)?) => {
        ffi_from_struct!(@build $v, [$($acc)* $f: $v.$f.map(Into::into),], $($($rest)*)?)
    };
    (@build $v:ident, [$($acc:tt)*], vec $f:ident $(, $($rest:tt)*)?) => {
        ffi_from_struct!(@build $v, [$($acc)* $f: $v.$f.into_iter().map(Into::into).collect(),], $($($rest)*)?)
    };
    (@build $v:ident, [$($acc:tt)*], opt_vec $f:ident $(, $($rest:tt)*)?) => {
        ffi_from_struct!(@build $v, [$($acc)* $f: $v.$f.map(|xs| xs.into_iter().map(Into::into).collect()),], $($($rest)*)?)
    };
    (@build $v:ident, [$($acc:tt)*], col $f:ident $(, $($rest:tt)*)?) => {
        ffi_from_struct!(@build $v, [$($acc)* $f: $v.$f.into_iter().collect(),], $($($rest)*)?)
    };
    (@build $v:ident, [$($acc:tt)*], opt_col $f:ident $(, $($rest:tt)*)?) => {
        ffi_from_struct!(@build $v, [$($acc)* $f: $v.$f.map(|m| m.into_iter().collect()),], $($($rest)*)?)
    };
    (@build $v:ident, [$($acc:tt)*], $f:ident as $ty:ty $(, $($rest:tt)*)?) => {
        ffi_from_struct!(@build $v, [$($acc)* $f: $v.$f as $ty,], $($($rest)*)?)
    };
    (@build $v:ident, [$($acc:tt)*], $f:ident : $e:expr $(, $($rest:tt)*)?) => {
        ffi_from_struct!(@build $v, [$($acc)* $f: $e,], $($($rest)*)?)
    };
    (@build $v:ident, [$($acc:tt)*], $f:ident $(, $($rest:tt)*)?) => {
        ffi_from_struct!(@build $v, [$($acc)* $f: $v.$f.into(),], $($($rest)*)?)
    };
}

macro_rules! ffi_bi_struct {
    ($($a:ident)::+ <=> $($b:ident)::+ { $($body:tt)* }) => {
        ffi_from_struct!($($a)::+ => $($b)::+ { $($body)* });
        ffi_from_struct!($($b)::+ => $($a)::+ { $($body)* });
    };
}

macro_rules! ffi_from_enum {
    ($from:ty => $to:ty { $($var:ident),* $(,)? }) => {
        impl From<$from> for $to {
            fn from(v: $from) -> Self {
                type __From = $from;
                match v {
                    $(__From::$var => Self::$var,)*
                }
            }
        }
    };
}

macro_rules! ffi_bi_enum {
    ($($a:ident)::+ <=> $($b:ident)::+ { $($var:ident),* $(,)? }) => {
        ffi_from_enum!($($a)::+ => $($b)::+ { $($var),* });
        ffi_from_enum!($($b)::+ => $($a)::+ { $($var),* });
    };
}

macro_rules! ffi_from_data_enum {
    ($($from:ident)::+ => $to:ty { $($body:tt)* }) => {
        impl From<$($from)::+> for $to {
            fn from(v: $($from)::+) -> Self {
                ffi_from_data_enum!(@arms [$($from)::+], v, [], $($body)*)
            }
        }
    };
    (@arms [$($from:tt)+], $v:ident, [$($arms:tt)*],) => {
        match $v { $($arms)* }
    };
    (@arms [$($from:tt)+], $v:ident, [$($arms:tt)*], $var:ident { $($fields:tt)* } $(, $($rest:tt)*)?) => {
        ffi_from_data_enum!(@fields [$($from)+], $v, [$($arms)*], $var, [], [], [$($($rest)*)?], $($fields)*)
    };
    (@arms [$($from:tt)+], $v:ident, [$($arms:tt)*], $var:ident $(, $($rest:tt)*)?) => {
        ffi_from_data_enum!(@arms [$($from)+], $v, [$($arms)* $($from)+::$var => Self::$var,], $($($rest)*)?)
    };
    (@fields [$($from:tt)+], $v:ident, [$($arms:tt)*], $var:ident, [$($pat:tt)*], [$($out:tt)*], [$($rest:tt)*], ..) => {
        ffi_from_data_enum!(@arms [$($from)+], $v, [$($arms)* $($from)+::$var { $($pat)* .. } => Self::$var { $($out)* },], $($rest)*)
    };
    (@fields [$($from:tt)+], $v:ident, [$($arms:tt)*], $var:ident, [$($pat:tt)*], [$($out:tt)*], [$($rest:tt)*],) => {
        ffi_from_data_enum!(@arms [$($from)+], $v, [$($arms)* $($from)+::$var { $($pat)* } => Self::$var { $($out)* },], $($rest)*)
    };
    (@fields [$($from:tt)+], $v:ident, [$($arms:tt)*], $var:ident, [$($pat:tt)*], [$($out:tt)*], [$($rest:tt)*], opt $f:ident $(, $($frest:tt)*)?) => {
        ffi_from_data_enum!(@fields [$($from)+], $v, [$($arms)*], $var, [$($pat)* $f,], [$($out)* $f: $f.map(Into::into),], [$($rest)*], $($($frest)*)?)
    };
    (@fields [$($from:tt)+], $v:ident, [$($arms:tt)*], $var:ident, [$($pat:tt)*], [$($out:tt)*], [$($rest:tt)*], vec $f:ident $(, $($frest:tt)*)?) => {
        ffi_from_data_enum!(@fields [$($from)+], $v, [$($arms)*], $var, [$($pat)* $f,], [$($out)* $f: $f.into_iter().map(Into::into).collect(),], [$($rest)*], $($($frest)*)?)
    };
    (@fields [$($from:tt)+], $v:ident, [$($arms:tt)*], $var:ident, [$($pat:tt)*], [$($out:tt)*], [$($rest:tt)*], col $f:ident $(, $($frest:tt)*)?) => {
        ffi_from_data_enum!(@fields [$($from)+], $v, [$($arms)*], $var, [$($pat)* $f,], [$($out)* $f: $f.into_iter().collect(),], [$($rest)*], $($($frest)*)?)
    };
    (@fields [$($from:tt)+], $v:ident, [$($arms:tt)*], $var:ident, [$($pat:tt)*], [$($out:tt)*], [$($rest:tt)*], $f:ident $(, $($frest:tt)*)?) => {
        ffi_from_data_enum!(@fields [$($from)+], $v, [$($arms)*], $var, [$($pat)* $f,], [$($out)* $f: $f.into(),], [$($rest)*], $($($frest)*)?)
    };
}

macro_rules! ffi_to_json {
    ($v:expr) => {
        serde_json::to_string(&$v).map_err(crate::conversions::ffi_err)
    };
}

macro_rules! ffi_from_json {
    ($raw:expr, $ty:ty) => {
        serde_json::from_str::<$ty>($raw).map_err(crate::conversions::ffi_err)
    };
    ($raw:expr, $ty:ty, $label:expr) => {
        serde_json::from_str::<$ty>($raw).map_err(|e| crate::FfiOrbitError::Core {
            detail: format!("invalid {}: {e}", $label),
        })
    };
}

pub(crate) fn ffi_err(e: impl std::fmt::Display) -> crate::FfiOrbitError {
    crate::FfiOrbitError::Core {
        detail: e.to_string(),
    }
}

/// Format a [`orbit_client_core::ClientCoreError`] using stable machine-readable prefixes
/// (`DATABASE_LOCKED:`, `MASTER_KEY_REQUIRED:`, `SEED_FAILED:`) without breaking the existing
/// single-variant `FfiOrbitError::Core` ABI across Swift and Kotlin.
#[cfg(feature = "desktop-ffi")]
pub(crate) fn ffi_core_err(e: orbit_client_core::ClientCoreError) -> crate::FfiOrbitError {
    let prefix = if e.is_database_locked() {
        "DATABASE_LOCKED: "
    } else if e.is_master_key_required() {
        "MASTER_KEY_REQUIRED: "
    } else if e.is_seed_failed() {
        "SEED_FAILED: "
    } else {
        ""
    };
    crate::FfiOrbitError::Core {
        detail: format!("{prefix}{e}"),
    }
}

pub(crate) fn ffi_res<T, U: From<T>, E: std::fmt::Display>(
    r: Result<T, E>,
) -> Result<U, crate::FfiOrbitError> {
    r.map(Into::into).map_err(ffi_err)
}

pub(crate) fn ffi_vec<T, U: From<T>>(v: Vec<T>) -> Vec<U> {
    v.into_iter().map(Into::into).collect()
}

pub(crate) fn ffi_res_vec<T, U: From<T>, E: std::fmt::Display>(
    r: Result<Vec<T>, E>,
) -> Result<Vec<U>, crate::FfiOrbitError> {
    r.map(ffi_vec).map_err(ffi_err)
}

pub(crate) fn opt_trimmed(v: Option<String>) -> Option<String> {
    v.as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

pub(crate) fn parse_provider(
    raw: &str,
) -> Result<orbit_protocol::ProviderKind, crate::FfiOrbitError> {
    orbit_protocol::ProviderKind::from_slug(raw.trim()).ok_or_else(|| crate::FfiOrbitError::Core {
        detail: format!("unknown provider `{raw}`"),
    })
}

pub(crate) fn ffi_map_vals<K: Eq + std::hash::Hash, V, U: From<V>>(
    m: impl IntoIterator<Item = (K, V)>,
) -> std::collections::HashMap<K, U> {
    m.into_iter().map(|(k, v)| (k, v.into())).collect()
}

pub(crate) fn ffi_map_vecs<K: Eq + std::hash::Hash, V, U: From<V>>(
    m: impl IntoIterator<Item = (K, Vec<V>)>,
) -> std::collections::HashMap<K, Vec<U>> {
    m.into_iter().map(|(k, v)| (k, ffi_vec(v))).collect()
}

mod automation;
mod composer_requests;
pub(crate) mod core;
mod fleet;
mod stage_sidebar;
mod timeline;
mod usage_sync_push;
mod workspace_tools;

pub(crate) use core::BridgeSubscriber;
