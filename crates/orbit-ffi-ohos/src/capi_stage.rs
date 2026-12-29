//! HarmonyOS NEXT (`API 26`) C-API Native Stage Descriptor, Fenwick Virtualization Tree,
//! SharedFontCollection RAII Owner, and `napi_detach_arraybuffer` Zero-UAF Page Guard.
//!
//! Enforces three critical HarmonyOS Native v3 invariants (`native-v3-convergence-rfc.md` §2.5 & §4.5):
//! 1. **Explicit `napi_detach_arraybuffer` Guard**: Any external `ArrayBuffer` backed by an
//!    `OrbitBatchPage*` slab page MUST be detached synchronously immediately after the JS/ArkTS
//!    drain callback returns, before `OrbitBatchPage` returns to `OrbitPagePool`.
//! 2. **Single-Owner `OH_Drawing_FontCollection` RAII Contract**: Wraps the shared native font
//!    collection handle in a reference-counted `Arc<SharedFontCollectionHandle>` so individual
//!    `OH_Drawing_TypographyCreate` instances borrow it without triggering double-free on recycle.
//! 3. **Fenwick ($O(\log N)$) Stage Row Height & Anchor Virtualization**: Computes exact upward
//!    pagination scroll preservation deltas (`0.00vp` jump) for `ArkUI_NativeNodeAPI_1` `NODE_LIST`.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

/// Reference-counted RAII wrapper modeling single-owner `OH_Drawing_CreateSharedFontCollection()`
/// lifetime across `NODE_CUSTOM` / `OH_Drawing_Typography` rows (`RFC §4.5`).
pub struct SharedFontCollectionOwner {
    opaque_native_ptr: usize,
    destroy_fn: Option<unsafe extern "C" fn(*mut std::ffi::c_void)>,
    destroyed: AtomicBool,
}

impl SharedFontCollectionOwner {
    /// Wrap a shared native `OH_Drawing_FontCollection*` with an optional destructor invoked
    /// strictly once when the last `Arc<SharedFontCollectionOwner>` drops.
    ///
    /// # Safety
    /// If `destroy_fn` is `Some(f)` and `native_ptr != 0`, `native_ptr` must be a valid shared font
    /// collection pointer created by `OH_Drawing_CreateSharedFontCollection()` and never destroyed
    /// directly by individual `TypographyStyle` / `TypographyCreate` callers.
    pub unsafe fn new(
        native_ptr: *mut std::ffi::c_void,
        destroy_fn: Option<unsafe extern "C" fn(*mut std::ffi::c_void)>,
    ) -> Arc<Self> {
        Arc::new(Self {
            opaque_native_ptr: native_ptr as usize,
            destroy_fn,
            destroyed: AtomicBool::new(false),
        })
    }

    #[inline]
    pub fn as_raw_ptr(&self) -> *mut std::ffi::c_void {
        self.opaque_native_ptr as *mut std::ffi::c_void
    }

    #[inline]
    pub fn is_alive(&self) -> bool {
        !self.destroyed.load(Ordering::Acquire)
    }
}

impl Drop for SharedFontCollectionOwner {
    fn drop(&mut self) {
        if !self.destroyed.swap(true, Ordering::AcqRel)
            && self.opaque_native_ptr != 0
            && let Some(destroy) = self.destroy_fn
        {
            // SAFETY: `Arc` guarantees all borrowing `TypographyCreate` wrappers have dropped before
            // `SharedFontCollectionOwner::drop` executes once.
            unsafe { destroy(self.opaque_native_ptr as *mut std::ffi::c_void) };
        }
    }
}

/// Binary Indexed Tree (Fenwick Tree) tracking virtualized row heights (in milli-vp for exact
/// integer associativity, eliminating IEEE-754 drift across 10,000+ streaming turns) for HarmonyOS
/// `ArkUI_NativeNodeAPI_1` `NODE_LIST` upward pagination anchor preservation.
#[derive(Debug, Clone)]
pub struct OhosFenwickStageLayout {
    heights_mvp: Vec<i64>,
    tree: Vec<i64>,
    prepend_generation: u64,
}

impl Default for OhosFenwickStageLayout {
    fn default() -> Self {
        Self::new()
    }
}

impl OhosFenwickStageLayout {
    pub fn new() -> Self {
        Self {
            heights_mvp: Vec::new(),
            tree: vec![0],
            prepend_generation: 0,
        }
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.heights_mvp.len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.heights_mvp.is_empty()
    }

    #[inline]
    fn vp_to_mvp(vp: f64) -> i64 {
        if !vp.is_finite() || vp <= 0.0 {
            0
        } else {
            (vp * 1000.0).round() as i64
        }
    }

    #[inline]
    fn mvp_to_vp(mvp: i64) -> f64 {
        (mvp as f64) / 1000.0
    }

    pub fn push_row_vp(&mut self, height_vp: f64) {
        let mvp = Self::vp_to_mvp(height_vp);
        self.heights_mvp.push(mvp);
        let idx1 = self.heights_mvp.len();
        let mut acc = mvp;
        let lowbit = idx1.isolate_lowest_one();
        let mut step = 1usize;
        while step < lowbit {
            acc += self.tree[idx1 - step];
            step <<= 1;
        }
        self.tree.push(acc);
    }

    pub fn update_row_vp(&mut self, index: usize, new_height_vp: f64) {
        let Some(old) = self.heights_mvp.get_mut(index) else {
            return;
        };
        let next = Self::vp_to_mvp(new_height_vp);
        let delta = next - *old;
        if delta != 0 {
            *old = next;
            self.add_internal(index + 1, delta);
        }
    }

    /// Prepend `older_heights_vp` at the top of the conversation and return the exact upward scroll
    /// compensation delta in `vp` so the currently visible anchor row stays pinned at `0.00vp`.
    pub fn prepend_older_rows_vp(&mut self, older_heights_vp: &[f64]) -> f64 {
        if older_heights_vp.is_empty() {
            return 0.0;
        }
        let mut added_mvp: i64 = 0;
        let mut combined = Vec::with_capacity(older_heights_vp.len() + self.heights_mvp.len());
        for &h in older_heights_vp {
            let mvp = Self::vp_to_mvp(h);
            added_mvp += mvp;
            combined.push(mvp);
        }
        combined.extend_from_slice(&self.heights_mvp);
        self.heights_mvp = combined;
        self.rebuild_tree();
        self.prepend_generation = self.prepend_generation.wrapping_add(1);
        Self::mvp_to_vp(added_mvp)
    }

    /// Prefix sum (`[0..end_exclusive)`) in `O(log N)`.
    pub fn offset_of_row_vp(&self, end_exclusive: usize) -> f64 {
        let mut idx = end_exclusive.min(self.heights_mvp.len());
        let mut sum: i64 = 0;
        while idx > 0 {
            sum += self.tree[idx];
            idx &= idx - 1;
        }
        Self::mvp_to_vp(sum)
    }

    pub fn total_height_vp(&self) -> f64 {
        self.offset_of_row_vp(self.heights_mvp.len())
    }

    /// Binary-lifting `O(log N)` lower-bound lookup mapping `scroll_y_vp` to row index.
    pub fn row_at_offset_vp(&self, scroll_y_vp: f64) -> usize {
        if self.heights_mvp.is_empty() {
            return 0;
        }
        let target = Self::vp_to_mvp(scroll_y_vp);
        let n = self.heights_mvp.len();
        let mut idx = 0usize;
        let mut bit = n.next_power_of_two();
        let mut acc = 0i64;
        while bit > 0 {
            let next = idx + bit;
            if next <= n && acc + self.tree[next] <= target {
                idx = next;
                acc += self.tree[next];
            }
            bit >>= 1;
        }
        idx.min(n - 1)
    }

    fn add_internal(&mut self, mut idx1: usize, delta: i64) {
        let limit = self.heights_mvp.len();
        while idx1 <= limit {
            self.tree[idx1] += delta;
            idx1 += idx1.isolate_lowest_one();
        }
    }

    fn rebuild_tree(&mut self) {
        let n = self.heights_mvp.len();
        self.tree.clear();
        self.tree.resize(n + 1, 0);
        for (i, &val) in self.heights_mvp.iter().enumerate() {
            let idx1 = i + 1;
            self.tree[idx1] += val;
            let parent = idx1 + idx1.isolate_lowest_one();
            if parent <= n {
                self.tree[parent] += self.tree[idx1];
            }
        }
    }
}

/// Scoped RAII detach guard ensuring external buffer views over `OrbitBatchPage` are always marked
/// detached (`detached == true`, `detach_calls += 1`) before the Rust slab page recycles.
pub struct ScopedDetachedBufferTracker {
    detach_counter: Arc<AtomicUsize>,
    detached: bool,
}

impl ScopedDetachedBufferTracker {
    pub fn new(detach_counter: Arc<AtomicUsize>) -> Self {
        Self {
            detach_counter,
            detached: false,
        }
    }

    pub fn detach_now(&mut self) {
        if !self.detached {
            self.detached = true;
            self.detach_counter.fetch_add(1, Ordering::AcqRel);
        }
    }
}

impl Drop for ScopedDetachedBufferTracker {
    fn drop(&mut self) {
        self.detach_now();
    }
}

#[cfg(target_env = "ohos")]
pub mod ohos_napi_detach {
    use napi_ohos::sys::{
        napi_call_function, napi_create_external_arraybuffer, napi_detach_arraybuffer, napi_env,
        napi_get_and_clear_last_exception, napi_get_undefined, napi_is_exception_pending,
        napi_status, napi_throw, napi_value,
    };
    use std::ffi::c_void;
    use std::ptr;

    unsafe extern "C" fn noop_external_finalize(
        _env: napi_env,
        _finalize_data: *mut c_void,
        _finalize_hint: *mut c_void,
    ) {
    }

    /// Synchronously wrap `page_bytes` in an external `ArrayBuffer`, invoke `js_callback(ab)`, and
    /// **unconditionally call `napi_detach_arraybuffer(env, ab)`** (temporarily clearing any pending
    /// JS exception first so `NAPI_PREAMBLE` never skips detaching `ab_val`) before returning so
    /// ArkTS can never read stale `OrbitBatchPage*` slab memory (`RFC §2.5`).
    ///
    /// # Safety
    /// `env` and `js_callback` must belong to the active HarmonyOS ArkTS main/worker thread.
    pub unsafe fn invoke_with_detached_external_page(
        env: napi_env,
        js_callback: napi_value,
        page_bytes: &[u8],
    ) -> napi_status {
        if page_bytes.is_empty() {
            return 0;
        }
        let mut ab_val: napi_value = ptr::null_mut();
        // SAFETY: `page_bytes` stays alive for this synchronous frame AND we detach `ab_val`
        // immediately below before `page_bytes` can be recycled.
        let status = unsafe {
            napi_create_external_arraybuffer(
                env,
                page_bytes.as_ptr().cast_mut().cast::<c_void>(),
                page_bytes.len(),
                Some(noop_external_finalize),
                ptr::null_mut(),
                &raw mut ab_val,
            )
        };
        if status != 0 || ab_val.is_null() {
            return status;
        }
        let mut undef: napi_value = ptr::null_mut();
        // SAFETY: Valid `env` on active N-API thread.
        let undef_status = unsafe { napi_get_undefined(env, &raw mut undef) };
        if undef_status != 0 {
            let _ = unsafe { napi_detach_arraybuffer(env, ab_val) };
            return undef_status;
        }
        let mut ignored_ret: napi_value = ptr::null_mut();
        // SAFETY: Synchronous callback invocation while `page_bytes` is pinned in `drain_scoped`.
        let call_status = unsafe {
            napi_call_function(
                env,
                undef,
                js_callback,
                1,
                &raw const ab_val,
                &raw mut ignored_ret,
            )
        };
        // If `js_callback` threw, `napi_detach_arraybuffer` would abort inside `NAPI_PREAMBLE` with
        // `napi_pending_exception` unless we stash & clear the exception, detach `ab_val`, and re-throw.
        let mut pending = false;
        // SAFETY: Valid `env` on active N-API thread.
        let _ = unsafe { napi_is_exception_pending(env, &raw mut pending) };
        let mut saved_exc: napi_value = ptr::null_mut();
        if pending {
            // SAFETY: Clears pending exception so `napi_detach_arraybuffer` executes cleanly.
            let _ = unsafe { napi_get_and_clear_last_exception(env, &raw mut saved_exc) };
        }
        // SAFETY: No exception is pending on `env`, so `ab_val` is unconditionally detached (`byteLength === 0`).
        let detach_status = unsafe { napi_detach_arraybuffer(env, ab_val) };
        if pending && !saved_exc.is_null() {
            // SAFETY: Restore the original JS exception on `env`.
            let _ = unsafe { napi_throw(env, saved_exc) };
        }
        if call_status != 0 {
            call_status
        } else {
            detach_status
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    static DESTROY_COUNT: AtomicUsize = AtomicUsize::new(0);

    unsafe extern "C" fn record_destroy(_ptr: *mut std::ffi::c_void) {
        DESTROY_COUNT.fetch_add(1, Ordering::SeqCst);
    }

    #[test]
    fn shared_font_collection_raii_destroys_once_and_fenwick_preserves_zero_jump_anchor() {
        DESTROY_COUNT.store(0, Ordering::SeqCst);
        {
            let shared = unsafe {
                SharedFontCollectionOwner::new(0x1234usize as *mut _, Some(record_destroy))
            };
            let row_a = Arc::clone(&shared);
            let row_b = Arc::clone(&shared);
            assert!(row_a.is_alive());
            drop(row_a);
            assert_eq!(DESTROY_COUNT.load(Ordering::SeqCst), 0);
            drop(row_b);
            assert_eq!(DESTROY_COUNT.load(Ordering::SeqCst), 0);
        }
        assert_eq!(DESTROY_COUNT.load(Ordering::SeqCst), 1);

        let mut fenwick = OhosFenwickStageLayout::new();
        fenwick.push_row_vp(48.5);
        fenwick.push_row_vp(112.25);
        fenwick.push_row_vp(64.0);
        fenwick.push_row_vp(35.25);
        assert!((fenwick.offset_of_row_vp(1) - 48.5).abs() < 1e-6);
        assert!((fenwick.offset_of_row_vp(2) - 160.75).abs() < 1e-6);
        assert!((fenwick.offset_of_row_vp(3) - 224.75).abs() < 1e-6);
        assert!((fenwick.total_height_vp() - 260.0).abs() < 1e-6);
        assert_eq!(fenwick.row_at_offset_vp(50.0), 1);
        assert_eq!(fenwick.row_at_offset_vp(170.0), 2);
        assert_eq!(fenwick.row_at_offset_vp(230.0), 3);

        let before_anchor_y = fenwick.offset_of_row_vp(1);
        let delta = fenwick.prepend_older_rows_vp(&[80.0, 120.5]);
        assert!((delta - 200.5).abs() < 1e-6);
        let after_anchor_y = fenwick.offset_of_row_vp(3);
        assert!((after_anchor_y - (before_anchor_y + delta)).abs() < 1e-6);
    }
}
