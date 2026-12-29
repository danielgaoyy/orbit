//! Confined `extern "C"` FFI entry points matching `include/orbit_engine.h` 1:1.
//!
//! Every `unsafe` block in this module carries an explicit `// SAFETY:` proof, enforces the
//! Scoped-Borrow Transit contract (`OrbitBatchPage` pointers are valid strictly for the duration of
//! `page_cb` and recycled immediately upon return), uses `MaybeUninit` for caller output buffers
//! (eliminating UB on uninitialized C/Swift arrays), and wraps every `extern "C"` boundary in
//! `std::panic::catch_unwind` so panics can never unwind across C-ABI.

use std::ffi::c_void;
use std::mem::{MaybeUninit, size_of};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;
use std::sync::Arc;

use orbit_protocol::{OrbitAuxCodec, OrbitRecordKind};
use orbit_syntax::{
    OrbitLineLexState, OrbitMarkdownSpanC, OrbitSyntaxLang, OrbitSyntaxTokenC,
    compile_latex_math_to_display_list, compile_svg_to_display_list, highlight_code_into_uninit,
    scan_markdown_spans_uninit,
};

use crate::abi::{ORBIT_ABI_MAJOR, ORBIT_ABI_MINOR, OrbitStreamKind};
use crate::ring::OrbitDualPriorityChannel;

pub struct OrbitChannelHandle {
    pub channel: Arc<OrbitDualPriorityChannel>,
}

pub type OrbitWakeCallbackC = Option<unsafe extern "C" fn(user_ctx: *mut c_void)>;
pub type OrbitBatchPageCallbackC =
    Option<unsafe extern "C" fn(page_ptr: *const u8, page_len: u32, user_ctx: *mut c_void)>;

#[derive(Clone, Copy)]
struct SendableOpaqueCtx(*mut c_void);

// SAFETY: `user_ctx` is an opaque context token registered by a native UI runtime (e.g.
// `CFRunLoopSourceRef` / `HWND` / `ALooper*`) solely to pass verbatim back into the thread-safe
// `wake_cb` function pointer. Rust never dereferences `0`.
unsafe impl Send for SendableOpaqueCtx {}
// SAFETY: See above; `0` is never dereferenced by Rust.
unsafe impl Sync for SendableOpaqueCtx {}

#[inline]
fn valid_out_buffer_cap<T>(ptr: *mut T, cap: u32) -> Option<usize> {
    if ptr.is_null() || cap == 0 {
        return None;
    }
    let n = cap as usize;
    if !ptr.is_aligned() {
        return None;
    }
    if n > (isize::MAX as usize) / size_of::<T>().max(1) {
        return None;
    }
    Some(n)
}

#[unsafe(no_mangle)]
pub extern "C" fn orbit_abi_version() -> u32 {
    (u32::from(ORBIT_ABI_MAJOR) << 16) | u32::from(ORBIT_ABI_MINOR)
}

/// Create a new [`OrbitChannelHandle`] with an optional cross-thread wakeup callback.
///
/// # Safety
/// If `wake_cb` is `Some(cb)`, `cb(wake_ctx)` must be safe to invoke from arbitrary producer
/// threads until `orbit_channel_destroy(handle)` returns (and `wake_cb` must not re-entrantly call
/// `orbit_channel_destroy` on the same handle).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn orbit_channel_create(
    wake_cb: OrbitWakeCallbackC,
    wake_ctx: *mut c_void,
) -> *mut OrbitChannelHandle {
    catch_unwind(AssertUnwindSafe(|| {
        let channel = Arc::new(OrbitDualPriorityChannel::default());
        if let Some(cb) = wake_cb {
            let ctx = SendableOpaqueCtx(wake_ctx);
            channel.eventcount().set_wake_hook(Some(Arc::new(move || {
                let raw_ctx = ctx;
                // SAFETY: Caller of `orbit_channel_create` guaranteed `cb(raw_ctx.0)` is
                // thread-safe until `orbit_channel_destroy` acquires the write lock on `wake_hook`.
                unsafe { cb(raw_ctx.0) };
            })));
        }
        Box::into_raw(Box::new(OrbitChannelHandle { channel }))
    }))
    .unwrap_or(ptr::null_mut())
}

/// Destroy an [`OrbitChannelHandle`] previously created by [`orbit_channel_create`].
///
/// # Safety
/// `handle` must be either null or a valid owned pointer returned by `orbit_channel_create` with
/// no concurrent `orbit_channel_drain_pages` call in flight.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn orbit_channel_destroy(handle: *mut OrbitChannelHandle) {
    if handle.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `handle` is non-null and uniquely owned by the caller at teardown; acquiring the
        // `RwLock` write lock in `set_wake_hook(None)` blocks until any in-flight `wake_cb` returns,
        // guaranteeing zero UAF on `wake_ctx` after `orbit_channel_destroy` returns.
        let boxed = unsafe { Box::from_raw(handle) };
        boxed.channel.eventcount().set_wake_hook(None);
        drop(boxed);
    }));
}

/// Synchronously drain up to `max_pages` ready batch pages, invoking `page_cb(ptr, len, cb_ctx)`
/// for each page and **immediately recycling the page** as soon as `page_cb` returns.
///
/// # Safety
/// - `handle` must be a valid pointer from `orbit_channel_create` (or null, returning `0`).
/// - `page_cb` must NOT retain `page_ptr` after returning (Scoped-Borrow Transit invariant).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn orbit_channel_drain_pages(
    handle: *mut OrbitChannelHandle,
    max_pages: u32,
    page_cb: OrbitBatchPageCallbackC,
    cb_ctx: *mut c_void,
) -> u32 {
    if handle.is_null() || max_pages == 0 {
        return 0;
    }
    let Some(cb) = page_cb else {
        return 0;
    };
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller guarantees `handle` is valid for the duration of this synchronous call.
        let h = unsafe { &*handle };
        let count = h.channel.drain_scoped(max_pages as usize, |page| {
            let bytes = page.as_bytes();
            debug_assert_eq!(
                (bytes.as_ptr() as usize) % 8,
                0,
                "OrbitBatchPage base pointer must be 8-byte aligned for OrbitRecordHeaderC"
            );
            // SAFETY: `bytes` stays pinned and immutable for the entire synchronous `cb` call and
            // is only returned to `OrbitPagePool` after `cb` returns.
            unsafe { cb(bytes.as_ptr(), bytes.len() as u32, cb_ctx) };
        });
        count as u32
    }))
    .unwrap_or(0)
}

/// Read an oversized (`> 4 MiB`) external blob payload (`is_aux == 0` for primary, `!= 0` for aux)
/// into `out_ptr[..out_cap]`, returning the full blob byte length (`0` if `blob_id` was evicted).
///
/// # Safety
/// - `handle` must be null or a valid pointer from `orbit_channel_create`.
/// - If `out_cap > 0` and `!out_ptr.is_null()`, `out_ptr` must reference `out_cap` writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn orbit_channel_read_blob(
    handle: *mut OrbitChannelHandle,
    blob_id: u64,
    is_aux: u8,
    out_ptr: *mut u8,
    out_cap: u32,
) -> u32 {
    if handle.is_null() {
        return 0;
    }
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller guarantees `handle` is valid for this synchronous call.
        let h = unsafe { &*handle };
        if let Some(n) = valid_out_buffer_cap(out_ptr, out_cap) {
            // Initialize caller byte buffer safely via `MaybeUninit<u8>` / `ptr::copy_nonoverlapping`
            let mut tmp = vec![0u8; n];
            let total = h
                .channel
                .pool()
                .read_external_blob(blob_id, is_aux != 0, &mut tmp);
            let copy_len = total.min(n);
            if copy_len > 0 {
                // SAFETY: `out_ptr` is non-null, aligned, and points to `n >= copy_len` writable bytes.
                unsafe { ptr::copy_nonoverlapping(tmp.as_ptr(), out_ptr, copy_len) };
            }
            total as u32
        } else {
            h.channel
                .pool()
                .read_external_blob(blob_id, is_aux != 0, &mut []) as u32
        }
    }))
    .unwrap_or(0)
}

fn copy_utf8_result_to_c(resolved: Option<String>, out_ptr: *mut u8, out_cap: u32) -> u32 {
    let Some(s) = resolved else {
        return 0;
    };
    let bytes = s.as_bytes();
    if let Some(n) = valid_out_buffer_cap(out_ptr, out_cap) {
        let copy_len = bytes.len().min(n);
        if copy_len > 0 {
            // SAFETY: `out_ptr` is non-null, aligned, and points to `n >= copy_len` writable bytes.
            unsafe { ptr::copy_nonoverlapping(bytes.as_ptr(), out_ptr, copy_len) };
        }
    }
    bytes.len() as u32
}

/// Resolve an interned `(host_slot, host_gen)` pair back to its UTF-8 `host_id` string.
/// Returns the full UTF-8 byte length (`0` if invalid or ABA-expired).
///
/// # Safety
/// - `handle` must be null or a valid pointer from `orbit_channel_create`.
/// - If `out_cap > 0` and `!out_ptr.is_null()`, `out_ptr` must reference `out_cap` writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn orbit_channel_resolve_host(
    handle: *mut OrbitChannelHandle,
    host_slot: u16,
    host_gen: u16,
    out_ptr: *mut u8,
    out_cap: u32,
) -> u32 {
    if handle.is_null() {
        return 0;
    }
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller guarantees `handle` is valid for this synchronous call.
        let h = unsafe { &*handle };
        copy_utf8_result_to_c(
            h.channel.resolve_host_id(host_slot, host_gen),
            out_ptr,
            out_cap,
        )
    }))
    .unwrap_or(0)
}

/// Resolve a packed `agent_handle` (`(agent_gen << 24) | agent_slot`) back to its UTF-8 `agent_id`.
/// Returns the full UTF-8 byte length (`0` if invalid or ABA-expired).
///
/// # Safety
/// - `handle` must be null or a valid pointer from `orbit_channel_create`.
/// - If `out_cap > 0` and `!out_ptr.is_null()`, `out_ptr` must reference `out_cap` writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn orbit_channel_resolve_agent(
    handle: *mut OrbitChannelHandle,
    agent_handle: u32,
    out_ptr: *mut u8,
    out_cap: u32,
) -> u32 {
    if handle.is_null() {
        return 0;
    }
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller guarantees `handle` is valid for this synchronous call.
        let h = unsafe { &*handle };
        copy_utf8_result_to_c(h.channel.resolve_agent_id(agent_handle), out_ptr, out_cap)
    }))
    .unwrap_or(0)
}

/// Resolve an interned `turn_slot` back to its UTF-8 `turn_id` (`0` if `turn_slot == 0` or evicted).
///
/// # Safety
/// - `handle` must be null or a valid pointer from `orbit_channel_create`.
/// - If `out_cap > 0` and `!out_ptr.is_null()`, `out_ptr` must reference `out_cap` writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn orbit_channel_resolve_turn(
    handle: *mut OrbitChannelHandle,
    turn_slot: u32,
    out_ptr: *mut u8,
    out_cap: u32,
) -> u32 {
    if handle.is_null() {
        return 0;
    }
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller guarantees `handle` is valid for this synchronous call.
        let h = unsafe { &*handle };
        copy_utf8_result_to_c(h.channel.resolve_turn_id(turn_slot), out_ptr, out_cap)
    }))
    .unwrap_or(0)
}

/// Push a raw binary timeline/control record directly into `handle` (`1` on success, `0` on invalid input).
///
/// # Safety
/// - `handle` must be null or a valid pointer from `orbit_channel_create`.
/// - Every non-zero-length `(ptr, len)` byte slice must reference `len` readable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn orbit_channel_push_raw_record(
    handle: *mut OrbitChannelHandle,
    host_utf8_ptr: *const u8,
    host_utf8_len: u32,
    agent_utf8_ptr: *const u8,
    agent_utf8_len: u32,
    stream_kind: u8,
    seq: u64,
    timestamp_ms: i64,
    epoch: u32,
    turn_utf8_ptr: *const u8,
    turn_utf8_len: u32,
    record_kind: u16,
    aux_codec: u16,
    flags: u32,
    metric_a: u32,
    primary_ptr: *const u8,
    primary_len: u32,
    aux_ptr: *const u8,
    aux_len: u32,
) -> u32 {
    if handle.is_null()
        || host_utf8_ptr.is_null()
        || host_utf8_len == 0
        || agent_utf8_ptr.is_null()
        || agent_utf8_len == 0
    {
        return 0;
    }
    let Some(sk) = OrbitStreamKind::from_u8(stream_kind) else {
        return 0;
    };
    let Some(rk) = OrbitRecordKind::from_u16(record_kind) else {
        return 0;
    };
    let Some(ac) = OrbitAuxCodec::from_u16(aux_codec) else {
        return 0;
    };
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller guarantees non-null pointers and lengths for `host` and `agent`.
        let host_raw = unsafe { std::slice::from_raw_parts(host_utf8_ptr, host_utf8_len as usize) };
        let agent_raw =
            unsafe { std::slice::from_raw_parts(agent_utf8_ptr, agent_utf8_len as usize) };
        let (Ok(host_id), Ok(agent_id)) = (
            std::str::from_utf8(host_raw),
            std::str::from_utf8(agent_raw),
        ) else {
            return 0;
        };
        let turn_id = if !turn_utf8_ptr.is_null() && turn_utf8_len > 0 {
            // SAFETY: Non-null `turn_utf8_ptr` with `turn_utf8_len > 0`.
            let turn_raw =
                unsafe { std::slice::from_raw_parts(turn_utf8_ptr, turn_utf8_len as usize) };
            std::str::from_utf8(turn_raw).ok()
        } else {
            None
        };
        let primary_bytes: &[u8] = if !primary_ptr.is_null() && primary_len > 0 {
            // SAFETY: Non-null `primary_ptr` with `primary_len > 0`.
            unsafe { std::slice::from_raw_parts(primary_ptr, primary_len as usize) }
        } else {
            &[]
        };
        let aux_bytes: &[u8] = if !aux_ptr.is_null() && aux_len > 0 {
            // SAFETY: Non-null `aux_ptr` with `aux_len > 0`.
            unsafe { std::slice::from_raw_parts(aux_ptr, aux_len as usize) }
        } else {
            &[]
        };
        // SAFETY: Caller guarantees `handle` is valid for this synchronous call.
        let h = unsafe { &*handle };
        let _ = h.channel.push_raw_named_record(
            host_id,
            agent_id,
            sk,
            seq,
            timestamp_ms,
            epoch,
            turn_id,
            rk,
            ac,
            flags,
            metric_a,
            primary_bytes,
            aux_bytes,
        );
        1
    }))
    .unwrap_or(0)
}

/// Zero-allocation C-ABI Markdown scanner writing flat `OrbitMarkdownSpanC` entries into
/// potentially uninitialized `out_ptr` (`MaybeUninit`-safe) and returning total spans discovered.
///
/// # Safety
/// - `utf8_ptr` must reference `utf8_len` readable bytes (or `utf8_len == 0`).
/// - If `out_cap > 0` and `!out_ptr.is_null()`, `out_ptr` must be properly aligned and reference
///   `out_cap` writable (possibly uninitialized) `OrbitMarkdownSpanC` slots.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn orbit_syntax_scan_markdown_utf8(
    utf8_ptr: *const u8,
    utf8_len: u32,
    is_streaming: u8,
    out_ptr: *mut OrbitMarkdownSpanC,
    out_cap: u32,
) -> u32 {
    if utf8_len == 0 || utf8_ptr.is_null() {
        return 0;
    }
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller guarantees `utf8_ptr` points to `utf8_len` readable bytes.
        let raw_bytes = unsafe { std::slice::from_raw_parts(utf8_ptr, utf8_len as usize) };
        let Ok(text) = std::str::from_utf8(raw_bytes) else {
            return 0;
        };
        let mut empty: [MaybeUninit<OrbitMarkdownSpanC>; 0] = [];
        let out_slice: &mut [MaybeUninit<OrbitMarkdownSpanC>] =
            if let Some(n) = valid_out_buffer_cap(out_ptr, out_cap) {
                // SAFETY: `MaybeUninit<OrbitMarkdownSpanC>` places zero initialization requirements
                // on the caller's C/Swift stack or heap buffer, and alignment + `isize::MAX` bounds
                // were verified by `valid_out_buffer_cap`.
                unsafe { std::slice::from_raw_parts_mut(out_ptr.cast(), n) }
            } else {
                &mut empty
            };
        let stats = scan_markdown_spans_uninit(text, is_streaming != 0, out_slice);
        stats.total_spans as u32
    }))
    .unwrap_or(0)
}

/// Zero-allocation C-ABI syntax highlighter writing flat `OrbitSyntaxTokenC` entries into
/// potentially uninitialized `out_ptr` (`MaybeUninit`-safe) and returning total tokens discovered.
///
/// # Safety
/// - `utf8_ptr` must reference `utf8_len` readable bytes (or `utf8_len == 0`).
/// - If `out_cap > 0` and `!out_ptr.is_null()`, `out_ptr` must be properly aligned and reference
///   `out_cap` writable (possibly uninitialized) `OrbitSyntaxTokenC` slots.
/// - If `!out_end_state.is_null()`, it must point to an aligned writable `u32`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn orbit_syntax_highlight_utf8(
    lang_id: u16,
    utf8_ptr: *const u8,
    utf8_len: u32,
    initial_line_state: u32,
    out_ptr: *mut OrbitSyntaxTokenC,
    out_cap: u32,
    out_end_state: *mut u32,
) -> u32 {
    if utf8_len == 0 || utf8_ptr.is_null() {
        if !out_end_state.is_null() && out_end_state.is_aligned() {
            // SAFETY: Non-null aligned `out_end_state` verified above.
            unsafe { *out_end_state = initial_line_state };
        }
        return 0;
    }
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller guarantees `utf8_ptr` points to `utf8_len` readable bytes.
        let raw_bytes = unsafe { std::slice::from_raw_parts(utf8_ptr, utf8_len as usize) };
        let Ok(text) = std::str::from_utf8(raw_bytes) else {
            return 0;
        };
        let mut empty: [MaybeUninit<OrbitSyntaxTokenC>; 0] = [];
        let out_slice: &mut [MaybeUninit<OrbitSyntaxTokenC>] =
            if let Some(n) = valid_out_buffer_cap(out_ptr, out_cap) {
                // SAFETY: `MaybeUninit<OrbitSyntaxTokenC>` is valid for uninitialized C/Swift
                // buffers; alignment and `isize::MAX` bounds were verified above.
                unsafe { std::slice::from_raw_parts_mut(out_ptr.cast(), n) }
            } else {
                &mut empty
            };
        let stats = highlight_code_into_uninit(
            OrbitSyntaxLang::from_u16(lang_id),
            text,
            OrbitLineLexState(initial_line_state),
            0,
            0,
            out_slice,
        );
        if !out_end_state.is_null() && out_end_state.is_aligned() {
            // SAFETY: Non-null aligned `out_end_state` verified above.
            unsafe { *out_end_state = stats.end_state.0 };
        }
        stats.total_tokens as u32
    }))
    .unwrap_or(0)
}

fn leak_boxed_byte_slice(bytes: Vec<u8>, out_byte_len: *mut u32) -> *mut u8 {
    let boxed: Box<[u8]> = bytes.into_boxed_slice();
    let len = boxed.len() as u32;
    let raw_slice = Box::into_raw(boxed);
    if !out_byte_len.is_null() && out_byte_len.is_aligned() {
        // SAFETY: Non-null aligned `out_byte_len` verified above.
        unsafe { *out_byte_len = len };
    }
    raw_slice.cast::<u8>()
}

/// Compile an SVG document (`svg_utf8_ptr[..svg_utf8_len]`) into a binary `OVDL` v1 buffer
/// (32-byte `OrbitVectorHeaderC` + commands + path segments + UTF-8 string pool).
/// Free the returned buffer via [`orbit_syntax_free_ovdl`]. Returns null on error.
///
/// # Safety
/// - `svg_utf8_ptr` must reference `svg_utf8_len` readable bytes.
/// - `out_byte_len` must be null or point to an aligned writable `u32`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn orbit_syntax_compile_svg_ovdl(
    svg_utf8_ptr: *const u8,
    svg_utf8_len: u32,
    dark_mode: u8,
    out_byte_len: *mut u32,
) -> *mut u8 {
    if !out_byte_len.is_null() && out_byte_len.is_aligned() {
        // SAFETY: Non-null aligned `out_byte_len`.
        unsafe { *out_byte_len = 0 };
    }
    if svg_utf8_ptr.is_null() || svg_utf8_len == 0 {
        return ptr::null_mut();
    }
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller guarantees `svg_utf8_ptr` points to `svg_utf8_len` readable bytes.
        let raw = unsafe { std::slice::from_raw_parts(svg_utf8_ptr, svg_utf8_len as usize) };
        let Ok(svg) = std::str::from_utf8(raw) else {
            return ptr::null_mut();
        };
        let Ok(dl) = compile_svg_to_display_list(svg, dark_mode != 0) else {
            return ptr::null_mut();
        };
        leak_boxed_byte_slice(dl.encode_binary(), out_byte_len)
    }))
    .unwrap_or(ptr::null_mut())
}

/// Compile a 2D TeX / LaTeX Math expression (`latex_utf8_ptr[..latex_utf8_len]`) into a binary
/// `OVDL` v1 buffer. Free via [`orbit_syntax_free_ovdl`]. Returns null on error.
///
/// # Safety
/// - `latex_utf8_ptr` must reference `latex_utf8_len` readable bytes.
/// - `out_byte_len` must be null or point to an aligned writable `u32`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn orbit_syntax_compile_math_ovdl(
    latex_utf8_ptr: *const u8,
    latex_utf8_len: u32,
    display_mode: u8,
    base_font_size: f32,
    rgba: u32,
    out_byte_len: *mut u32,
) -> *mut u8 {
    if !out_byte_len.is_null() && out_byte_len.is_aligned() {
        // SAFETY: Non-null aligned `out_byte_len`.
        unsafe { *out_byte_len = 0 };
    }
    if latex_utf8_ptr.is_null() || latex_utf8_len == 0 {
        return ptr::null_mut();
    }
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller guarantees `latex_utf8_ptr` points to `latex_utf8_len` readable bytes.
        let raw = unsafe { std::slice::from_raw_parts(latex_utf8_ptr, latex_utf8_len as usize) };
        let Ok(latex) = std::str::from_utf8(raw) else {
            return ptr::null_mut();
        };
        let Ok(dl) =
            compile_latex_math_to_display_list(latex, display_mode != 0, base_font_size, rgba)
        else {
            return ptr::null_mut();
        };
        leak_boxed_byte_slice(dl.encode_binary(), out_byte_len)
    }))
    .unwrap_or(ptr::null_mut())
}

/// Free a buffer previously returned by [`orbit_syntax_compile_svg_ovdl`] or
/// [`orbit_syntax_compile_math_ovdl`].
///
/// # Safety
/// `ptr` and `byte_len` must match a single un-freed allocation returned by
/// `orbit_syntax_compile_*_ovdl` (or `ptr` may be null).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn orbit_syntax_free_ovdl(ptr: *mut u8, byte_len: u32) {
    if ptr.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Reconstructs the exact `Box<[u8]>` leaked by `leak_boxed_byte_slice`.
        let slice_ptr = ptr::slice_from_raw_parts_mut(ptr, byte_len as usize);
        unsafe {
            drop(Box::from_raw(slice_ptr));
        }
    }));
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::abi::OrbitStreamKind;
    use crate::slab::read_page_header_le;
    use chrono::Utc;
    use orbit_protocol::{TimelineEvent, TimelinePayload};
    use orbit_syntax::OrbitVectorDisplayList;
    use std::sync::atomic::{AtomicUsize, Ordering};

    unsafe extern "C" fn count_wake_cb(ctx: *mut c_void) {
        // SAFETY: Test passes `&AtomicUsize` cast to `*mut c_void`.
        let counter = unsafe { &*(ctx as *const AtomicUsize) };
        counter.fetch_add(1, Ordering::Relaxed);
    }

    unsafe extern "C" fn verify_page_cb(page_ptr: *const u8, page_len: u32, ctx: *mut c_void) {
        assert_eq!((page_ptr as usize) % 8, 0);
        // SAFETY: Valid during synchronous callback.
        let slice = unsafe { std::slice::from_raw_parts(page_ptr, page_len as usize) };
        let hdr = read_page_header_le(slice).expect("valid C page header");
        // SAFETY: Test passes `&AtomicUsize` cast to `*mut c_void`.
        let seen = unsafe { &*(ctx as *const AtomicUsize) };
        seen.fetch_add(hdr.record_count as usize, Ordering::Relaxed);
    }

    #[test]
    fn c_abi_lifecycle_uninit_buffers_max_pages_zero_and_ovdl_compilers_are_sound() {
        let wakes = AtomicUsize::new(0);
        let records_seen = AtomicUsize::new(0);

        // SAFETY: `wakes` and `records_seen` outlive `handle` in this stack frame.
        unsafe {
            let handle =
                orbit_channel_create(Some(count_wake_cb), (&raw const wakes) as *mut c_void);
            assert!(!handle.is_null());

            let target = (*handle).channel.push_named_timeline_event(
                "host_apple_local",
                "ag_stage_1",
                OrbitStreamKind::MainTimeline,
                &TimelineEvent {
                    seq: 1,
                    epoch: 1,
                    agent_id: "ag_stage_1".into(),
                    turn_id: Some("turn_alpha_1".into()),
                    timestamp: Utc::now(),
                    payload: TimelinePayload::UserPrompt {
                        message_id: "m1".into(),
                        text: "Test C ABI".into(),
                        badges: Vec::new(),
                    },
                },
            );
            assert!(wakes.load(Ordering::Relaxed) >= 1);

            let mut host_buf = [0u8; 64];
            let host_len = orbit_channel_resolve_host(
                handle,
                target.host_slot,
                target.host_gen,
                host_buf.as_mut_ptr(),
                host_buf.len() as u32,
            );
            assert_eq!(
                std::str::from_utf8(&host_buf[..host_len as usize]).ok(),
                Some("host_apple_local")
            );
            // Wrong generation MUST return 0 (ABA safety)
            assert_eq!(
                orbit_channel_resolve_host(
                    handle,
                    target.host_slot,
                    target.host_gen.wrapping_add(1),
                    host_buf.as_mut_ptr(),
                    host_buf.len() as u32,
                ),
                0
            );

            let mut agent_buf = [0u8; 64];
            let agent_len = orbit_channel_resolve_agent(
                handle,
                target.agent_handle,
                agent_buf.as_mut_ptr(),
                agent_buf.len() as u32,
            );
            assert_eq!(
                std::str::from_utf8(&agent_buf[..agent_len as usize]).ok(),
                Some("ag_stage_1")
            );

            let mut turn_buf = [0u8; 64];
            let turn_len = orbit_channel_resolve_turn(
                handle,
                target.turn_slot,
                turn_buf.as_mut_ptr(),
                turn_buf.len() as u32,
            );
            assert_eq!(
                std::str::from_utf8(&turn_buf[..turn_len as usize]).ok(),
                Some("turn_alpha_1")
            );

            // `max_pages == 0` MUST drain 0 pages!
            let zero_pages = orbit_channel_drain_pages(
                handle,
                0,
                Some(verify_page_cb),
                (&raw const records_seen) as *mut c_void,
            );
            assert_eq!(zero_pages, 0);
            assert_eq!(records_seen.load(Ordering::Relaxed), 0);

            let pages = orbit_channel_drain_pages(
                handle,
                8,
                Some(verify_page_cb),
                (&raw const records_seen) as *mut c_void,
            );
            assert_eq!(pages, 1);
            assert_eq!(records_seen.load(Ordering::Relaxed), 1);

            // Verify raw C-ABI record push (`orbit_channel_push_raw_record`) without JSON/serde!
            let host_c = b"host_apple_local";
            let agent_c = b"ag_stage_1";
            let turn_c = b"turn_beta_2";
            let prim_c = b"Streamed raw C-ABI binary record";
            let pushed = orbit_channel_push_raw_record(
                handle,
                host_c.as_ptr(),
                host_c.len() as u32,
                agent_c.as_ptr(),
                agent_c.len() as u32,
                OrbitStreamKind::Control as u8,
                2,
                1_700_000_000_000,
                1,
                turn_c.as_ptr(),
                turn_c.len() as u32,
                OrbitRecordKind::Notice as u16,
                OrbitAuxCodec::Empty as u16,
                0,
                0,
                prim_c.as_ptr(),
                prim_c.len() as u32,
                ptr::null(),
                0,
            );
            assert_eq!(pushed, 1);
            let pages2 = orbit_channel_drain_pages(
                handle,
                8,
                Some(verify_page_cb),
                (&raw const records_seen) as *mut c_void,
            );
            assert_eq!(pages2, 1);
            assert_eq!(records_seen.load(Ordering::Relaxed), 2);

            // Test genuinely uninitialized `MaybeUninit` output buffers (Miri-sound)
            let md = b"# Title\n`code`";
            let mut md_uninit: [MaybeUninit<OrbitMarkdownSpanC>; 8] = [MaybeUninit::uninit(); 8];
            let md_total = orbit_syntax_scan_markdown_utf8(
                md.as_ptr(),
                md.len() as u32,
                0,
                md_uninit.as_mut_ptr().cast(),
                md_uninit.len() as u32,
            );
            assert!(md_total >= 2);

            let rust_src = b"pub fn add(a: u32) -> u32 { a + 1 }";
            let mut tok_uninit: [MaybeUninit<OrbitSyntaxTokenC>; 32] = [MaybeUninit::uninit(); 32];
            let mut end_st = 0u32;
            let tok_total = orbit_syntax_highlight_utf8(
                OrbitSyntaxLang::Rust as u16,
                rust_src.as_ptr(),
                rust_src.len() as u32,
                0,
                tok_uninit.as_mut_ptr().cast(),
                tok_uninit.len() as u32,
                &raw mut end_st,
            );
            assert!(tok_total >= 8);
            assert_eq!(end_st, 0);

            // Test C-ABI SVG & Math OVDL compilers + free
            let svg = br##"<svg viewBox="0 0 100 50"><rect x="2" y="4" width="40" height="20" fill="#38bdf8"/></svg>"##;
            let mut ovdl_len = 0u32;
            let ovdl_ptr =
                orbit_syntax_compile_svg_ovdl(svg.as_ptr(), svg.len() as u32, 1, &raw mut ovdl_len);
            assert!(!ovdl_ptr.is_null() && ovdl_len >= 32);
            let ovdl_bytes = std::slice::from_raw_parts(ovdl_ptr, ovdl_len as usize);
            let decoded = OrbitVectorDisplayList::decode_binary(ovdl_bytes).expect("valid ovdl");
            assert_eq!(decoded.width_pt, 100.0);
            orbit_syntax_free_ovdl(ovdl_ptr, ovdl_len);

            let math = br"\frac{x^2 + 1}{\sqrt{y}}";
            let mut math_len = 0u32;
            let math_ptr = orbit_syntax_compile_math_ovdl(
                math.as_ptr(),
                math.len() as u32,
                1,
                15.0,
                0xFFFF_FFFF,
                &raw mut math_len,
            );
            assert!(!math_ptr.is_null() && math_len >= 32);
            orbit_syntax_free_ovdl(math_ptr, math_len);

            orbit_channel_destroy(handle);
        }
    }
}
