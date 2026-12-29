//! Orbit Native v3 Android `@FastNative` JNI Hot-Path Bridge (`liborbit_ffi_jni.so`, `minSdk 29`).
//!
//! Architecture invariants (`docs/architecture/native-v3-convergence-rfc.md` §2.4 & §4.4):
//! 1. **Exclusively `@FastNative` via `JNI_OnLoad` + `RegisterNatives`**: Never uses `@CriticalNative`
//!    (which corrupts ARM64 argument registers on Android 10–11 / API 29–30 when returning or passing
//!    reference types).
//! 2. **Stationary Thread-Bound Exchange Buffer (Zero-UAF)**: Never calls `NewDirectByteBuffer` over
//!    recycled `OrbitBatchPage*` slab memory. Instead, Kotlin owns a stationary thread-bound
//!    `ByteBuffer.allocateDirect(...)` slot and passes it to `nativeDrainNextPageInto`, copying the
//!    page bytes before the Rust `OrbitBatchPage` returns to `OrbitPagePool`.
//! 3. **Zero Modified-UTF-8 Corruption & Zero Per-Call Heap Allocation**: Code/Markdown inputs pass raw
//!    UTF-8 `ByteArray` into thread-local scratch storage and write flat `#[repr(C)]` little-endian
//!    records (`20B OrbitSyntaxTokenC`, `28B OrbitMarkdownSpanC`) directly into caller `DirectByteBuffer`.
//! 4. **Zero-WebView Native Vector Graphics (`OVDL` v1)**: Compiles SVG/Mermaid/Graphviz and 2D LaTeX
//!    Math directly into compact `OVDL` v1 binary buffers for Android `android.graphics.Canvas`.

mod jni_sys;

use std::cell::RefCell;
use std::ffi::{CStr, c_void};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;

use orbit_ffi_c::{MAX_INLINE_JUMBO_BYTES, OrbitDualPriorityChannel, orbit_abi_version};
use orbit_syntax::{
    OrbitLineLexState, OrbitMarkdownSpanC, OrbitSyntaxLang, OrbitSyntaxTokenC,
    compile_latex_math_to_display_list, compile_svg_to_display_list, highlight_code_into,
    scan_markdown_spans,
};
use std::sync::{Arc, Mutex};

use crate::jni_sys::{
    GetEnvFn, JBoolean, JByteArray, JClass, JFloat, JInt, JLong, JNI_ERR, JNI_FALSE, JNI_OK,
    JNI_VERSION_1_6, JNIEnv, JNINativeMethod, JObject, JavaVM, JniEnvRef, SLOT_GET_ENV,
};

const MAX_INPUT_UTF8_BYTES: usize = 4 * 1024 * 1024;
/// Maximum serialized inline Jumbo page size (`4 MiB` inline payload + up to `64 KiB` header/record table).
const MAX_EXCHANGE_PAGE_BYTES: usize = MAX_INLINE_JUMBO_BYTES + 64 * 1024;
const SYNTAX_TOKEN_STRIDE: usize = 20;
const MARKDOWN_SPAN_STRIDE: usize = 28;

thread_local! {
    static TLS_UTF8_SCRATCH: RefCell<Vec<u8>> = RefCell::new(Vec::with_capacity(16 * 1024));
    static TLS_SYNTAX_SCRATCH: RefCell<Vec<OrbitSyntaxTokenC>> =
        RefCell::new(Vec::with_capacity(1024));
    static TLS_MD_SCRATCH: RefCell<Vec<OrbitMarkdownSpanC>> =
        RefCell::new(Vec::with_capacity(512));
}

const BRIDGE_CLASS_NAME: &CStr = c"dev/orbit/android/ffi/OrbitFastJniBridge";

static FAST_JNI_METHODS: [JNINativeMethod; 9] = [
    JNINativeMethod {
        name: c"nativeAbiVersion".as_ptr(),
        signature: c"()I".as_ptr(),
        fn_ptr: native_abi_version as *mut c_void,
    },
    JNINativeMethod {
        name: c"nativeCreateChannel".as_ptr(),
        signature: c"()J".as_ptr(),
        fn_ptr: native_create_channel as *mut c_void,
    },
    JNINativeMethod {
        name: c"nativeDestroyChannel".as_ptr(),
        signature: c"(J)V".as_ptr(),
        fn_ptr: native_destroy_channel as *mut c_void,
    },
    JNINativeMethod {
        name: c"nativeDrainNextPageInto".as_ptr(),
        signature: c"(JLjava/nio/ByteBuffer;)I".as_ptr(),
        fn_ptr: native_drain_next_page_into as *mut c_void,
    },
    JNINativeMethod {
        name: c"nativeReadExternalBlob".as_ptr(),
        signature: c"(JJZ)[B".as_ptr(),
        fn_ptr: native_read_external_blob as *mut c_void,
    },
    JNINativeMethod {
        name: c"nativeHighlightUtf8Into".as_ptr(),
        signature: c"(II[BLjava/nio/ByteBuffer;)J".as_ptr(),
        fn_ptr: native_highlight_utf8_into as *mut c_void,
    },
    JNINativeMethod {
        name: c"nativeScanMarkdownUtf8Into".as_ptr(),
        signature: c"([BZLjava/nio/ByteBuffer;)I".as_ptr(),
        fn_ptr: native_scan_markdown_utf8_into as *mut c_void,
    },
    JNINativeMethod {
        name: c"nativeCompileSvgOvdl".as_ptr(),
        signature: c"([BZ)[B".as_ptr(),
        fn_ptr: native_compile_svg_ovdl as *mut c_void,
    },
    JNINativeMethod {
        name: c"nativeCompileMathOvdl".as_ptr(),
        signature: c"([BZFI)[B".as_ptr(),
        fn_ptr: native_compile_math_ovdl as *mut c_void,
    },
];

/// Register all `@FastNative` methods onto `dev/orbit/android/ffi/OrbitFastJniBridge`.
///
/// # Safety
/// `vm` must be a valid `*mut JavaVM` pointer passed by Android ART during library initialization.
#[unsafe(no_mangle)]
pub unsafe extern "system" fn JNI_OnLoad(vm: *mut JavaVM, _reserved: *mut c_void) -> JInt {
    catch_unwind(AssertUnwindSafe(|| {
        if vm.is_null() {
            return JNI_ERR;
        }
        // SAFETY: `vm` is supplied by Android ART during `System.loadLibrary("orbit_ffi_jni")`.
        let vm_table = unsafe { *vm };
        if vm_table.is_null() {
            return JNI_ERR;
        }
        // SAFETY: `vm_table` is non-null.
        let get_env_ptr = unsafe { (*vm_table).slots[SLOT_GET_ENV] };
        if get_env_ptr.is_null() {
            return JNI_ERR;
        }
        // SAFETY: Slot 6 of `JNIInvokeInterface` is `GetEnv`.
        let get_env: GetEnvFn = unsafe { std::mem::transmute(get_env_ptr) };
        let mut raw_env: *mut c_void = ptr::null_mut();
        // SAFETY: `raw_env` is valid stack storage for `*mut JNIEnv`.
        let rc = unsafe { get_env(vm, &raw mut raw_env, JNI_VERSION_1_6) };
        if rc != JNI_OK || raw_env.is_null() {
            return JNI_ERR;
        }
        // SAFETY: `GetEnv` succeeded with `JNI_VERSION_1_6`.
        let Some(env) = (unsafe { JniEnvRef::from_raw(raw_env.cast::<JNIEnv>()) }) else {
            return JNI_ERR;
        };
        let Some(cls) = env.find_class(BRIDGE_CLASS_NAME) else {
            return JNI_ERR;
        };
        if env.register_natives(cls, &FAST_JNI_METHODS) != JNI_OK {
            return JNI_ERR;
        }
        JNI_VERSION_1_6
    }))
    .unwrap_or(JNI_ERR)
}

extern "system" fn native_abi_version(_env: *mut JNIEnv, _cls: JClass) -> JInt {
    orbit_abi_version() as JInt
}

struct JniChannelHandle {
    channel: Arc<OrbitDualPriorityChannel>,
    /// Holds a single oversized Jumbo page across a `-needed_capacity` stationary buffer resize so
    /// growing Kotlin's thread-bound `DirectByteBuffer` never drops a Jumbo page.
    pending_oversize: Mutex<Option<Vec<u8>>>,
}

extern "system" fn native_create_channel(_env: *mut JNIEnv, _cls: JClass) -> JLong {
    let boxed = Box::new(JniChannelHandle {
        channel: Arc::new(OrbitDualPriorityChannel::default()),
        pending_oversize: Mutex::new(None),
    });
    Box::into_raw(boxed) as usize as JLong
}

extern "system" fn native_destroy_channel(_env: *mut JNIEnv, _cls: JClass, handle: JLong) {
    if handle == 0 {
        return;
    }
    let ptr = handle as usize as *mut JniChannelHandle;
    // SAFETY: Kotlin `OrbitFastJniChannel.close()` serializes teardown with an atomic single-owner
    // swap to `0` so `Box::from_raw` runs at most once after all drains finish.
    unsafe {
        drop(Box::from_raw(ptr));
    }
}

/// Drain at most 1 ready `OrbitBatchPage` into Kotlin's stationary `DirectByteBuffer`:
/// - Returns `> 0`: byte length written into `exchange_buf[0..len]`.
/// - Returns `0`: queue is empty (or invalid arguments).
/// - Returns `< 0`: `-required_capacity` when a Jumbo page exceeds `exchange_buf.capacity()`,
///   preserving the page in `pending_oversize` so the immediate retry with a grown buffer succeeds
///   with zero data loss.
extern "system" fn native_drain_next_page_into(
    raw_env: *mut JNIEnv,
    _cls: JClass,
    handle: JLong,
    exchange_buf: JObject,
) -> JInt {
    catch_unwind(AssertUnwindSafe(|| {
        if handle == 0 {
            return 0;
        }
        // SAFETY: `raw_env` is valid for this active `@FastNative` JNI frame.
        let Some(env) = (unsafe { JniEnvRef::from_raw(raw_env) }) else {
            return 0;
        };
        let Some((dst_ptr, dst_cap)) = env.direct_buffer_mut(exchange_buf) else {
            return 0;
        };
        let h_ptr = handle as usize as *const JniChannelHandle;
        // SAFETY: Caller holds a live `JniChannelHandle` created by `nativeCreateChannel`.
        let h = unsafe { &*h_ptr };
        drain_one_page_into_buffer(h, dst_ptr, dst_cap)
    }))
    .unwrap_or(0)
}

fn drain_one_page_into_buffer(h: &JniChannelHandle, dst_ptr: *mut u8, dst_cap: usize) -> JInt {
    if dst_ptr.is_null() || dst_cap == 0 {
        return 0;
    }
    // Hold `pending_oversize` across both the stash check and `drain_scoped` so concurrent drains
    // preserve strict FIFO order and can never overwrite an unconsumed oversized Jumbo page.
    let Ok(mut pending_guard) = h.pending_oversize.lock() else {
        return 0;
    };
    if let Some(stashed) = pending_guard.as_ref() {
        let len = stashed.len();
        if len > MAX_EXCHANGE_PAGE_BYTES {
            *pending_guard = None;
            return 0;
        }
        if len <= dst_cap {
            // SAFETY: `stashed` has `len` bytes and `dst_ptr` has `dst_cap >= len` writable bytes.
            unsafe {
                ptr::copy_nonoverlapping(stashed.as_ptr(), dst_ptr, len);
            }
            *pending_guard = None;
            return JInt::try_from(len).unwrap_or(0);
        }
        return JInt::try_from(len).map(|n| -n).unwrap_or(0);
    }

    let mut result: JInt = 0;
    h.channel.drain_scoped(1, |page| {
        let src = page.as_bytes();
        let len = src.len();
        if len <= dst_cap {
            // SAFETY: `src` is valid for `len` bytes inside `drain_scoped`, `dst_ptr` points to a
            // disjoint caller-owned `DirectByteBuffer` with `dst_cap >= len` writable bytes.
            unsafe {
                ptr::copy_nonoverlapping(src.as_ptr(), dst_ptr, len);
            }
            result = JInt::try_from(len).unwrap_or(0);
        } else if len <= MAX_EXCHANGE_PAGE_BYTES
            && let Ok(needed) = JInt::try_from(len)
        {
            *pending_guard = Some(src.to_vec());
            result = -needed;
        }
    });
    result
}

extern "system" fn native_read_external_blob(
    raw_env: *mut JNIEnv,
    _cls: JClass,
    handle: JLong,
    blob_id: JLong,
    is_aux: JBoolean,
) -> JByteArray {
    catch_unwind(AssertUnwindSafe(|| {
        if handle == 0 || blob_id <= 0 {
            return ptr::null_mut();
        }
        // SAFETY: `raw_env` is valid on the active JNI frame.
        let Some(env) = (unsafe { JniEnvRef::from_raw(raw_env) }) else {
            return ptr::null_mut();
        };
        let h_ptr = handle as usize as *const JniChannelHandle;
        // SAFETY: Caller holds a live `JniChannelHandle` created by `nativeCreateChannel`.
        let h = unsafe { &*h_ptr };
        let is_aux_bool = is_aux != JNI_FALSE;
        let total = h
            .channel
            .pool()
            .read_external_blob(blob_id as u64, is_aux_bool, &mut []);
        if total == 0 || total > 32 * 1024 * 1024 {
            return ptr::null_mut();
        }
        let mut bytes = vec![0u8; total];
        let copied = h
            .channel
            .pool()
            .read_external_blob(blob_id as u64, is_aux_bool, &mut bytes);
        if copied == 0 {
            return ptr::null_mut();
        }
        bytes.truncate(copied);
        env.new_byte_array(&bytes)
    }))
    .unwrap_or(ptr::null_mut())
}

/// Incremental UTF-8/UTF-16 syntax highlighting writing flat 20-byte little-endian
/// `OrbitSyntaxTokenC` records into `out_buf`.
///
/// Returns `((end_lex_state as i64) << 32) | (written_tokens as i64)`, or `-needed_tokens` (sign-extended
/// in the lower 32 bits as a negative `JLong`) if `out_buf` needs more capacity.
extern "system" fn native_highlight_utf8_into(
    raw_env: *mut JNIEnv,
    _cls: JClass,
    lang_code: JInt,
    initial_state: JInt,
    utf8_arr: JByteArray,
    out_buf: JObject,
) -> JLong {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `raw_env` is valid on the active JNI frame.
        let Some(env) = (unsafe { JniEnvRef::from_raw(raw_env) }) else {
            return 0;
        };
        let Some((dst_ptr, dst_cap)) = env.direct_buffer_mut(out_buf) else {
            return 0;
        };
        let max_tokens = dst_cap / SYNTAX_TOKEN_STRIDE;
        if max_tokens == 0 {
            return 0;
        }
        TLS_UTF8_SCRATCH.with(|utf8_cell| {
            let mut utf8 = utf8_cell.borrow_mut();
            if env
                .copy_byte_array_into(utf8_arr, MAX_INPUT_UTF8_BYTES, &mut utf8)
                .is_none()
            {
                return 0;
            }
            let Ok(code_str) = std::str::from_utf8(&utf8) else {
                return 0;
            };
            let lang = OrbitSyntaxLang::from_u16(u16::try_from(lang_code).unwrap_or(0));
            let state = OrbitLineLexState(initial_state as u32);
            TLS_SYNTAX_SCRATCH.with(|tok_cell| {
                let mut toks = tok_cell.borrow_mut();
                if toks.len() < max_tokens {
                    toks.resize(max_tokens, OrbitSyntaxTokenC::default());
                }
                let stats =
                    highlight_code_into(lang, code_str, state, 0, 0, &mut toks[..max_tokens]);
                if stats.total_tokens > max_tokens {
                    return -(stats.total_tokens as JLong);
                }
                write_syntax_tokens_le(&toks[..stats.written_tokens], dst_ptr);
                ((i64::from(stats.end_state.0)) << 32) | (stats.written_tokens as i64)
            })
        })
    }))
    .unwrap_or(0)
}

/// Write `tokens` in explicit little-endian byte order (`20` bytes/token) into `dst_ptr`,
/// avoiding any alignment requirement on `DirectByteBuffer` base address.
#[inline]
fn write_syntax_tokens_le(tokens: &[OrbitSyntaxTokenC], dst_ptr: *mut u8) {
    for (idx, tok) in tokens.iter().enumerate() {
        let base = idx * SYNTAX_TOKEN_STRIDE;
        let mut rec = [0u8; SYNTAX_TOKEN_STRIDE];
        rec[0..4].copy_from_slice(&tok.utf8_start.to_le_bytes());
        rec[4..8].copy_from_slice(&tok.utf8_end.to_le_bytes());
        rec[8..12].copy_from_slice(&tok.utf16_start.to_le_bytes());
        rec[12..16].copy_from_slice(&tok.utf16_end.to_le_bytes());
        rec[16..18].copy_from_slice(&tok.token_kind.to_le_bytes());
        rec[18..20].copy_from_slice(&tok.flags.to_le_bytes());
        // SAFETY: Caller verified `dst_ptr` has at least `tokens.len() * 20` writable bytes.
        unsafe {
            ptr::copy_nonoverlapping(rec.as_ptr(), dst_ptr.add(base), SYNTAX_TOKEN_STRIDE);
        }
    }
}

/// Streaming self-healing Markdown scanner writing flat 28-byte little-endian `OrbitMarkdownSpanC`
/// records into `out_buf`. Returns `written_spans` (`>= 0`), or `-total_spans` if `out_buf` is too small.
extern "system" fn native_scan_markdown_utf8_into(
    raw_env: *mut JNIEnv,
    _cls: JClass,
    utf8_arr: JByteArray,
    is_streaming_tail: JBoolean,
    out_buf: JObject,
) -> JInt {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `raw_env` is valid on the active JNI frame.
        let Some(env) = (unsafe { JniEnvRef::from_raw(raw_env) }) else {
            return 0;
        };
        let Some((dst_ptr, dst_cap)) = env.direct_buffer_mut(out_buf) else {
            return 0;
        };
        let max_spans = dst_cap / MARKDOWN_SPAN_STRIDE;
        if max_spans == 0 {
            return 0;
        }
        TLS_UTF8_SCRATCH.with(|utf8_cell| {
            let mut utf8 = utf8_cell.borrow_mut();
            if env
                .copy_byte_array_into(utf8_arr, MAX_INPUT_UTF8_BYTES, &mut utf8)
                .is_none()
            {
                return 0;
            }
            let Ok(md_str) = std::str::from_utf8(&utf8) else {
                return 0;
            };
            TLS_MD_SCRATCH.with(|md_cell| {
                let mut spans = md_cell.borrow_mut();
                if spans.len() < max_spans {
                    spans.resize(max_spans, OrbitMarkdownSpanC::default());
                }
                let stats = scan_markdown_spans(
                    md_str,
                    is_streaming_tail != JNI_FALSE,
                    &mut spans[..max_spans],
                );
                if stats.total_spans > max_spans {
                    return -JInt::try_from(stats.total_spans).unwrap_or(JInt::MAX);
                }
                write_markdown_spans_le(&spans[..stats.written_spans], dst_ptr);
                JInt::try_from(stats.written_spans).unwrap_or(0)
            })
        })
    }))
    .unwrap_or(0)
}

#[inline]
fn write_markdown_spans_le(spans: &[OrbitMarkdownSpanC], dst_ptr: *mut u8) {
    for (idx, sp) in spans.iter().enumerate() {
        let base = idx * MARKDOWN_SPAN_STRIDE;
        let mut rec = [0u8; MARKDOWN_SPAN_STRIDE];
        rec[0..4].copy_from_slice(&sp.utf8_start.to_le_bytes());
        rec[4..8].copy_from_slice(&sp.utf8_end.to_le_bytes());
        rec[8..12].copy_from_slice(&sp.utf16_start.to_le_bytes());
        rec[12..16].copy_from_slice(&sp.utf16_end.to_le_bytes());
        rec[16..18].copy_from_slice(&sp.kind.to_le_bytes());
        rec[18..20].copy_from_slice(&sp.level_or_flags.to_le_bytes());
        rec[20..24].copy_from_slice(&sp.aux_utf8_start.to_le_bytes());
        rec[24..28].copy_from_slice(&sp.aux_utf8_end.to_le_bytes());
        // SAFETY: Caller verified `dst_ptr` has at least `spans.len() * 28` writable bytes.
        unsafe {
            ptr::copy_nonoverlapping(rec.as_ptr(), dst_ptr.add(base), MARKDOWN_SPAN_STRIDE);
        }
    }
}

extern "system" fn native_compile_svg_ovdl(
    raw_env: *mut JNIEnv,
    _cls: JClass,
    svg_utf8: JByteArray,
    dark_mode: JBoolean,
) -> JByteArray {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `raw_env` is valid on the active JNI frame.
        let Some(env) = (unsafe { JniEnvRef::from_raw(raw_env) }) else {
            return ptr::null_mut();
        };
        TLS_UTF8_SCRATCH.with(|utf8_cell| {
            let mut utf8 = utf8_cell.borrow_mut();
            if env
                .copy_byte_array_into(svg_utf8, MAX_INPUT_UTF8_BYTES, &mut utf8)
                .is_none()
            {
                return ptr::null_mut();
            }
            let Ok(svg_str) = std::str::from_utf8(&utf8) else {
                return ptr::null_mut();
            };
            let Ok(dl) = compile_svg_to_display_list(svg_str, dark_mode != JNI_FALSE) else {
                return ptr::null_mut();
            };
            let bytes = dl.encode_binary();
            env.new_byte_array(&bytes)
        })
    }))
    .unwrap_or(ptr::null_mut())
}

extern "system" fn native_compile_math_ovdl(
    raw_env: *mut JNIEnv,
    _cls: JClass,
    latex_utf8: JByteArray,
    display_mode: JBoolean,
    base_font_pt: JFloat,
    rgba: JInt,
) -> JByteArray {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `raw_env` is valid on the active JNI frame.
        let Some(env) = (unsafe { JniEnvRef::from_raw(raw_env) }) else {
            return ptr::null_mut();
        };
        TLS_UTF8_SCRATCH.with(|utf8_cell| {
            let mut utf8 = utf8_cell.borrow_mut();
            if env
                .copy_byte_array_into(latex_utf8, MAX_INPUT_UTF8_BYTES, &mut utf8)
                .is_none()
            {
                return ptr::null_mut();
            }
            let Ok(tex_str) = std::str::from_utf8(&utf8) else {
                return ptr::null_mut();
            };
            let safe_font = if base_font_pt.is_finite() {
                base_font_pt.clamp(8.0, 96.0)
            } else {
                16.0
            };
            let Ok(dl) = compile_latex_math_to_display_list(
                tex_str,
                display_mode != JNI_FALSE,
                safe_font,
                rgba as u32,
            ) else {
                return ptr::null_mut();
            };
            let bytes = dl.encode_binary();
            env.new_byte_array(&bytes)
        })
    }))
    .unwrap_or(ptr::null_mut())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::jni_sys::{
        JNI_INVOKE_INTERFACE_MIN_SLOTS, JNI_NATIVE_INTERFACE_MIN_SLOTS, JNIInvokeInterface,
        JNINativeInterface, JSize, SLOT_EXCEPTION_CHECK, SLOT_EXCEPTION_CLEAR, SLOT_FIND_CLASS,
        SLOT_GET_ARRAY_LENGTH, SLOT_GET_BYTE_ARRAY_REGION, SLOT_GET_DIRECT_BUFFER_ADDRESS,
        SLOT_GET_DIRECT_BUFFER_CAPACITY, SLOT_NEW_BYTE_ARRAY, SLOT_REGISTER_NATIVES,
        SLOT_SET_BYTE_ARRAY_REGION,
    };
    use orbit_ffi_c::{OrbitStreamKind, read_page_header_le};
    use orbit_protocol::{OrbitAuxCodec, OrbitRecordKind};
    use orbit_syntax::OrbitVectorDisplayList;

    struct FakeDirectBuf {
        bytes: Vec<u8>,
    }

    struct FakeByteArray {
        bytes: Vec<u8>,
    }

    struct FakeJniHarness {
        _native_table: Box<JNINativeInterface>,
        env_ptr: JNIEnv,
        _invoke_table: Box<JNIInvokeInterface>,
        vm_ptr: JavaVM,
        registered_count: usize,
        #[allow(clippy::vec_box)]
        allocated_arrays: Vec<Box<FakeByteArray>>,
    }

    thread_local! {
        static ACTIVE_HARNESS: RefCell<*mut FakeJniHarness> = const { RefCell::new(ptr::null_mut()) };
    }

    unsafe extern "system" fn mock_get_env(
        _vm: *mut JavaVM,
        out_env: *mut *mut c_void,
        ver: JInt,
    ) -> JInt {
        if ver != JNI_VERSION_1_6 {
            return JNI_ERR;
        }
        ACTIVE_HARNESS.with(|cell| {
            let h = unsafe { &mut **cell.borrow() };
            unsafe { *out_env = (&raw mut h.env_ptr).cast::<c_void>() };
        });
        JNI_OK
    }

    unsafe extern "system" fn mock_find_class(
        _env: *mut JNIEnv,
        name: *const std::ffi::c_char,
    ) -> JClass {
        let s = unsafe { CStr::from_ptr(name) };
        if s == BRIDGE_CLASS_NAME {
            0x1usize as JClass
        } else {
            ptr::null_mut()
        }
    }

    unsafe extern "system" fn mock_exception_check(_env: *mut JNIEnv) -> JBoolean {
        JNI_FALSE
    }

    unsafe extern "system" fn mock_exception_clear(_env: *mut JNIEnv) {}

    unsafe extern "system" fn mock_register_natives(
        _env: *mut JNIEnv,
        _cls: JClass,
        _methods: *const JNINativeMethod,
        count: JInt,
    ) -> JInt {
        ACTIVE_HARNESS.with(|cell| {
            let h = unsafe { &mut **cell.borrow() };
            h.registered_count = count as usize;
        });
        JNI_OK
    }

    unsafe extern "system" fn mock_direct_addr(_env: *mut JNIEnv, obj: JObject) -> *mut u8 {
        let b = unsafe { &mut *obj.cast::<FakeDirectBuf>() };
        b.bytes.as_mut_ptr()
    }

    unsafe extern "system" fn mock_direct_cap(_env: *mut JNIEnv, obj: JObject) -> JLong {
        let b = unsafe { &*obj.cast::<FakeDirectBuf>() };
        b.bytes.len() as JLong
    }

    unsafe extern "system" fn mock_arr_len(_env: *mut JNIEnv, obj: JObject) -> JSize {
        let a = unsafe { &*obj.cast::<FakeByteArray>() };
        a.bytes.len() as JSize
    }

    unsafe extern "system" fn mock_get_region(
        _env: *mut JNIEnv,
        obj: JByteArray,
        start: JSize,
        len: JSize,
        dst: *mut i8,
    ) {
        let a = unsafe { &*obj.cast::<FakeByteArray>() };
        let s = start as usize;
        let l = len as usize;
        unsafe {
            ptr::copy_nonoverlapping(a.bytes[s..s + l].as_ptr(), dst.cast::<u8>(), l);
        }
    }

    unsafe extern "system" fn mock_new_arr(_env: *mut JNIEnv, len: JSize) -> JByteArray {
        ACTIVE_HARNESS.with(|cell| {
            let h = unsafe { &mut **cell.borrow() };
            let mut boxed = Box::new(FakeByteArray {
                bytes: vec![0u8; len as usize],
            });
            let raw = (&raw mut *boxed).cast::<c_void>();
            h.allocated_arrays.push(boxed);
            raw
        })
    }

    unsafe extern "system" fn mock_set_region(
        _env: *mut JNIEnv,
        obj: JByteArray,
        start: JSize,
        len: JSize,
        src: *const i8,
    ) {
        let a = unsafe { &mut *obj.cast::<FakeByteArray>() };
        let s = start as usize;
        let l = len as usize;
        unsafe {
            ptr::copy_nonoverlapping(src.cast::<u8>(), a.bytes[s..s + l].as_mut_ptr(), l);
        }
    }

    impl FakeJniHarness {
        fn new() -> Box<Self> {
            let mut native_slots = [ptr::null(); JNI_NATIVE_INTERFACE_MIN_SLOTS];
            native_slots[SLOT_FIND_CLASS] = mock_find_class as *const c_void;
            native_slots[SLOT_EXCEPTION_CHECK] = mock_exception_check as *const c_void;
            native_slots[SLOT_EXCEPTION_CLEAR] = mock_exception_clear as *const c_void;
            native_slots[SLOT_REGISTER_NATIVES] = mock_register_natives as *const c_void;
            native_slots[SLOT_GET_DIRECT_BUFFER_ADDRESS] = mock_direct_addr as *const c_void;
            native_slots[SLOT_GET_DIRECT_BUFFER_CAPACITY] = mock_direct_cap as *const c_void;
            native_slots[SLOT_GET_ARRAY_LENGTH] = mock_arr_len as *const c_void;
            native_slots[SLOT_GET_BYTE_ARRAY_REGION] = mock_get_region as *const c_void;
            native_slots[SLOT_NEW_BYTE_ARRAY] = mock_new_arr as *const c_void;
            native_slots[SLOT_SET_BYTE_ARRAY_REGION] = mock_set_region as *const c_void;

            let native_table = Box::new(JNINativeInterface {
                slots: native_slots,
            });
            let env_ptr: JNIEnv = &raw const *native_table;

            let mut invoke_slots = [ptr::null(); JNI_INVOKE_INTERFACE_MIN_SLOTS];
            invoke_slots[SLOT_GET_ENV] = mock_get_env as *const c_void;
            let invoke_table = Box::new(JNIInvokeInterface {
                slots: invoke_slots,
            });
            let vm_ptr: JavaVM = &raw const *invoke_table;

            Box::new(Self {
                _native_table: native_table,
                env_ptr,
                _invoke_table: invoke_table,
                vm_ptr,
                registered_count: 0,
                allocated_arrays: Vec::new(),
            })
        }
    }

    #[test]
    fn fast_jni_onload_stationary_page_drain_utf16_syntax_and_ovdl_end_to_end() {
        let mut harness = FakeJniHarness::new();
        ACTIVE_HARNESS.with(|c| *c.borrow_mut() = &raw mut *harness);

        // 1. JNI_OnLoad registers all 9 @FastNative methods cleanly.
        let ver = unsafe { JNI_OnLoad(&raw mut harness.vm_ptr, ptr::null_mut()) };
        assert_eq!(ver, JNI_VERSION_1_6);
        assert_eq!(harness.registered_count, 9);
        assert_eq!(
            native_abi_version(&raw mut harness.env_ptr, ptr::null_mut()),
            (3 << 16)
        );

        // 2. Stationary DirectByteBuffer page drain copies 64B-strided page with zero dangling ref.
        let ch_handle = native_create_channel(&raw mut harness.env_ptr, ptr::null_mut());
        assert_ne!(ch_handle, 0);
        let ch_ref = unsafe { &*(ch_handle as usize as *const JniChannelHandle) };
        ch_ref.channel.push_raw_named_record(
            "host_1",
            "ag_1",
            OrbitStreamKind::Control,
            42,
            1_700_000_000_000,
            1,
            Some("turn_3"),
            OrbitRecordKind::AssistantFull,
            OrbitAuxCodec::Empty,
            0,
            0,
            b"hello FastNative!",
            b"",
        );

        let mut small_buf = FakeDirectBuf {
            bytes: vec![0u8; 16],
        };
        let too_small = native_drain_next_page_into(
            &raw mut harness.env_ptr,
            ptr::null_mut(),
            ch_handle,
            (&raw mut small_buf).cast::<c_void>(),
        );
        assert!(
            too_small < 0,
            "oversized page must return -needed_capacity: {too_small}"
        );

        // Retry WITHOUT re-pushing: the stashed page must be delivered losslessly once grown!
        let mut exchange = FakeDirectBuf {
            bytes: vec![0u8; 64 * 1024],
        };
        let n = native_drain_next_page_into(
            &raw mut harness.env_ptr,
            ptr::null_mut(),
            ch_handle,
            (&raw mut exchange).cast::<c_void>(),
        );
        assert_eq!(
            n, -too_small,
            "stashed oversized page must drain without loss"
        );
        let hdr =
            read_page_header_le(&exchange.bytes[..n as usize]).expect("valid OrbitPageHeaderC");
        assert_eq!(hdr.record_count, 1);

        // Verify maximum 4 MiB inline Jumbo payload (`4,194,304 + 96 = 4,194,400` bytes) never deadlocks.
        let max_jumbo_payload = vec![b'x'; MAX_INLINE_JUMBO_BYTES];
        ch_ref.channel.push_raw_named_record(
            "host_1",
            "ag_1",
            OrbitStreamKind::Control,
            43,
            1_700_000_000_001,
            1,
            Some("turn_3"),
            OrbitRecordKind::AssistantFull,
            OrbitAuxCodec::Empty,
            0,
            0,
            &max_jumbo_payload,
            b"",
        );
        let needed_jumbo = native_drain_next_page_into(
            &raw mut harness.env_ptr,
            ptr::null_mut(),
            ch_handle,
            (&raw mut exchange).cast::<c_void>(),
        );
        assert_eq!(needed_jumbo, -((MAX_INLINE_JUMBO_BYTES + 96) as JInt));
        let mut jumbo_exchange = FakeDirectBuf {
            bytes: vec![0u8; MAX_EXCHANGE_PAGE_BYTES],
        };
        let drained_jumbo = native_drain_next_page_into(
            &raw mut harness.env_ptr,
            ptr::null_mut(),
            ch_handle,
            (&raw mut jumbo_exchange).cast::<c_void>(),
        );
        assert_eq!(drained_jumbo, (MAX_INLINE_JUMBO_BYTES + 96) as JInt);

        // 3. UTF-8/UTF-16 emoji syntax highlighting & self-healing Markdown spans.
        let mut code_in = FakeByteArray {
            bytes: "val x = \"🚀你好\"".as_bytes().to_vec(),
        };
        let mut tok_out = FakeDirectBuf {
            bytes: vec![0u8; 4096],
        };
        let packed = native_highlight_utf8_into(
            &raw mut harness.env_ptr,
            ptr::null_mut(),
            OrbitSyntaxLang::Kotlin as JInt,
            0,
            (&raw mut code_in).cast::<c_void>(),
            (&raw mut tok_out).cast::<c_void>(),
        );
        let tok_count = (packed & 0xFFFF_FFFF) as usize;
        assert!(tok_count >= 3);

        let mut md_in = FakeByteArray {
            bytes: b"```kotlin\nfun main() {".to_vec(),
        };
        let span_count = native_scan_markdown_utf8_into(
            &raw mut harness.env_ptr,
            ptr::null_mut(),
            (&raw mut md_in).cast::<c_void>(),
            1,
            (&raw mut tok_out).cast::<c_void>(),
        );
        assert!(span_count >= 1);

        // 4. SVG & 2D LaTeX Math OVDL v1 compilation.
        let mut svg_in = FakeByteArray {
            bytes: br##"<svg viewBox="0 0 120 60"><rect x="4" y="4" width="112" height="52" rx="8" fill="#1e293b"/><text x="60" y="34" text-anchor="middle" fill="#f8fafc">OVDL</text></svg>"##.to_vec(),
        };
        let svg_ovdl_arr = native_compile_svg_ovdl(
            &raw mut harness.env_ptr,
            ptr::null_mut(),
            (&raw mut svg_in).cast::<c_void>(),
            1,
        );
        assert!(!svg_ovdl_arr.is_null());
        let svg_bytes = unsafe { &(*svg_ovdl_arr.cast::<FakeByteArray>()).bytes };
        let svg_dl = OrbitVectorDisplayList::decode_binary(svg_bytes).expect("decode SVG OVDL");
        assert!(svg_dl.commands.len() >= 2);

        let mut math_in = FakeByteArray {
            bytes: br"\frac{\sqrt{x^2 + 1}}{2\pi}".to_vec(),
        };
        let math_ovdl_arr = native_compile_math_ovdl(
            &raw mut harness.env_ptr,
            ptr::null_mut(),
            (&raw mut math_in).cast::<c_void>(),
            1,
            16.0,
            0xE2E8_F0FFu32 as JInt,
        );
        assert!(!math_ovdl_arr.is_null());
        let math_bytes = unsafe { &(*math_ovdl_arr.cast::<FakeByteArray>()).bytes };
        let math_dl = OrbitVectorDisplayList::decode_binary(math_bytes).expect("decode Math OVDL");
        assert!(math_dl.commands.len() >= 3);

        native_destroy_channel(&raw mut harness.env_ptr, ptr::null_mut(), ch_handle);
        ACTIVE_HARNESS.with(|c| *c.borrow_mut() = ptr::null_mut());
    }
}
