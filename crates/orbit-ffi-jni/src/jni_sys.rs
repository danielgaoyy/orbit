//! Minimal, zero-dependency JNI 1.6 C-ABI definitions verified 1:1 against Android NDK 27 `<jni.h>`.
//!
//! Confines raw JNI function-table slots (`FindClass`, `ExceptionCheck`, `ExceptionClear`,
//! `RegisterNatives`, `GetArrayLength`, `NewByteArray`, `GetByteArrayRegion`, `SetByteArrayRegion`,
//! `GetDirectBufferAddress`, `GetDirectBufferCapacity`) to one module with verified slot indices.

use std::ffi::{c_char, c_int, c_longlong, c_uchar, c_void};

pub type JInt = c_int;
pub type JLong = c_longlong;
pub type JByte = i8;
pub type JBoolean = c_uchar;
pub type JFloat = f32;
pub type JSize = JInt;

pub type JObject = *mut c_void;
pub type JClass = JObject;
pub type JByteArray = JObject;

pub const JNI_FALSE: JBoolean = 0;
pub const JNI_OK: JInt = 0;
pub const JNI_ERR: JInt = -1;
pub const JNI_VERSION_1_6: JInt = 0x0001_0006;

/// `JNINativeInterface_` slot offsets verified against Android NDK 27 `sysroot/usr/include/jni.h`.
pub const SLOT_FIND_CLASS: usize = 6;
pub const SLOT_EXCEPTION_CLEAR: usize = 17;
pub const SLOT_GET_ARRAY_LENGTH: usize = 171;
pub const SLOT_NEW_BYTE_ARRAY: usize = 176;
pub const SLOT_GET_BYTE_ARRAY_REGION: usize = 200;
pub const SLOT_SET_BYTE_ARRAY_REGION: usize = 208;
pub const SLOT_REGISTER_NATIVES: usize = 215;
pub const SLOT_EXCEPTION_CHECK: usize = 228;
pub const SLOT_GET_DIRECT_BUFFER_ADDRESS: usize = 230;
pub const SLOT_GET_DIRECT_BUFFER_CAPACITY: usize = 231;
pub const JNI_NATIVE_INTERFACE_MIN_SLOTS: usize = 232;

pub const SLOT_GET_ENV: usize = 6;
pub const JNI_INVOKE_INTERFACE_MIN_SLOTS: usize = 8;

#[repr(C)]
pub struct JNINativeMethod {
    pub name: *const c_char,
    pub signature: *const c_char,
    pub fn_ptr: *mut c_void,
}

// SAFETY: `JNINativeMethod` holds static NUL-terminated C string literals and `extern "system"` fn pointers.
unsafe impl Sync for JNINativeMethod {}

#[repr(C)]
pub struct JNINativeInterface {
    pub slots: [*const c_void; JNI_NATIVE_INTERFACE_MIN_SLOTS],
}

pub type JNIEnv = *const JNINativeInterface;

#[repr(C)]
pub struct JNIInvokeInterface {
    pub slots: [*const c_void; JNI_INVOKE_INTERFACE_MIN_SLOTS],
}

pub type JavaVM = *const JNIInvokeInterface;

pub type GetEnvFn = unsafe extern "system" fn(*mut JavaVM, *mut *mut c_void, JInt) -> JInt;
pub type FindClassFn = unsafe extern "system" fn(*mut JNIEnv, *const c_char) -> JClass;
pub type ExceptionClearFn = unsafe extern "system" fn(*mut JNIEnv);
pub type ExceptionCheckFn = unsafe extern "system" fn(*mut JNIEnv) -> JBoolean;
pub type RegisterNativesFn =
    unsafe extern "system" fn(*mut JNIEnv, JClass, *const JNINativeMethod, JInt) -> JInt;
pub type GetArrayLengthFn = unsafe extern "system" fn(*mut JNIEnv, JObject) -> JSize;
pub type NewByteArrayFn = unsafe extern "system" fn(*mut JNIEnv, JSize) -> JByteArray;
pub type GetByteArrayRegionFn =
    unsafe extern "system" fn(*mut JNIEnv, JByteArray, JSize, JSize, *mut JByte);
pub type SetByteArrayRegionFn =
    unsafe extern "system" fn(*mut JNIEnv, JByteArray, JSize, JSize, *const JByte);
pub type GetDirectBufferAddressFn = unsafe extern "system" fn(*mut JNIEnv, JObject) -> *mut u8;
pub type GetDirectBufferCapacityFn = unsafe extern "system" fn(*mut JNIEnv, JObject) -> JLong;

/// Helper wrapper over `*mut JNIEnv` providing bounds-checked, exception-aware access to JNI slots.
#[derive(Clone, Copy)]
pub struct JniEnvRef(*mut JNIEnv);

impl JniEnvRef {
    /// # Safety
    /// `raw` must be a valid non-null `*mut JNIEnv` supplied by the Android ART runtime on the
    /// current thread (or a test `JNINativeInterface` harness).
    #[inline]
    pub unsafe fn from_raw(raw: *mut JNIEnv) -> Option<Self> {
        if raw.is_null() {
            return None;
        }
        // SAFETY: Caller guarantees `raw` is dereferenceable.
        let table = unsafe { *raw };
        if table.is_null() {
            return None;
        }
        Some(Self(raw))
    }

    #[inline]
    fn slot_ptr(self, index: usize) -> Option<*const c_void> {
        // SAFETY: `from_raw` verified `self.0` and `*self.0` are non-null.
        let table = unsafe { &**self.0 };
        let ptr = *table.slots.get(index)?;
        (!ptr.is_null()).then_some(ptr)
    }

    #[inline]
    pub fn check_and_clear_exception(self) -> bool {
        let Some(check_ptr) = self.slot_ptr(SLOT_EXCEPTION_CHECK) else {
            return false;
        };
        // SAFETY: `SLOT_EXCEPTION_CHECK` in `JNINativeInterface_` has signature `ExceptionCheckFn`.
        let check_fn: ExceptionCheckFn = unsafe { std::mem::transmute(check_ptr) };
        // SAFETY: `self.0` is valid on the active JNI thread.
        let pending = unsafe { check_fn(self.0) != JNI_FALSE };
        if pending && let Some(clear_ptr) = self.slot_ptr(SLOT_EXCEPTION_CLEAR) {
            // SAFETY: `SLOT_EXCEPTION_CLEAR` has signature `ExceptionClearFn`.
            let clear_fn: ExceptionClearFn = unsafe { std::mem::transmute(clear_ptr) };
            // SAFETY: Clearing a pending JNI exception is always valid on `self.0`.
            unsafe { clear_fn(self.0) };
        }
        pending
    }

    pub fn find_class(self, class_name_cstr: &'static std::ffi::CStr) -> Option<JClass> {
        let ptr = self.slot_ptr(SLOT_FIND_CLASS)?;
        // SAFETY: `SLOT_FIND_CLASS` in `JNINativeInterface_` has signature `FindClassFn`.
        let f: FindClassFn = unsafe { std::mem::transmute(ptr) };
        // SAFETY: `class_name_cstr` is a valid NUL-terminated static string.
        let cls = unsafe { f(self.0, class_name_cstr.as_ptr()) };
        if self.check_and_clear_exception() || cls.is_null() {
            return None;
        }
        Some(cls)
    }

    pub fn register_natives(self, cls: JClass, methods: &[JNINativeMethod]) -> JInt {
        let Some(ptr) = self.slot_ptr(SLOT_REGISTER_NATIVES) else {
            return JNI_ERR;
        };
        // SAFETY: `SLOT_REGISTER_NATIVES` has signature `RegisterNativesFn`.
        let f: RegisterNativesFn = unsafe { std::mem::transmute(ptr) };
        // SAFETY: `cls` is a valid `jclass`, and `methods` points to `methods.len()` valid descriptors.
        let rc = unsafe { f(self.0, cls, methods.as_ptr(), methods.len() as JInt) };
        if self.check_and_clear_exception() {
            JNI_ERR
        } else {
            rc
        }
    }

    /// Inspect a caller-owned `java.nio.ByteBuffer.allocateDirect(...)` stationary exchange slot.
    pub fn direct_buffer_mut(self, buf: JObject) -> Option<(*mut u8, usize)> {
        if buf.is_null() {
            return None;
        }
        let addr_slot = self.slot_ptr(SLOT_GET_DIRECT_BUFFER_ADDRESS)?;
        let cap_slot = self.slot_ptr(SLOT_GET_DIRECT_BUFFER_CAPACITY)?;
        // SAFETY: Verified NDK 27 slot indices 230 and 231.
        let addr_fn: GetDirectBufferAddressFn = unsafe { std::mem::transmute(addr_slot) };
        // SAFETY: Verified NDK 27 slot index 231.
        let cap_fn: GetDirectBufferCapacityFn = unsafe { std::mem::transmute(cap_slot) };
        // SAFETY: `buf` is non-null on the active JNI frame.
        let ptr = unsafe { addr_fn(self.0, buf) };
        // SAFETY: `buf` is non-null on the active JNI frame.
        let cap = unsafe { cap_fn(self.0, buf) };
        if self.check_and_clear_exception() || ptr.is_null() || cap <= 0 {
            return None;
        }
        let cap_usize = usize::try_from(cap).ok()?;
        Some((ptr, cap_usize))
    }

    /// Copy a `jbyteArray` into `scratch` without pinning Java GC heap (`GetByteArrayRegion`),
    /// avoiding Modified-UTF-8 surrogate corruption on supplementary emoji / CJK text.
    pub fn copy_byte_array_into(
        self,
        arr: JByteArray,
        max_bytes: usize,
        scratch: &mut Vec<u8>,
    ) -> Option<()> {
        scratch.clear();
        if arr.is_null() {
            return None;
        }
        let len_slot = self.slot_ptr(SLOT_GET_ARRAY_LENGTH)?;
        let region_slot = self.slot_ptr(SLOT_GET_BYTE_ARRAY_REGION)?;
        // SAFETY: Verified NDK 27 slot indices 171 and 200.
        let len_fn: GetArrayLengthFn = unsafe { std::mem::transmute(len_slot) };
        // SAFETY: Verified NDK 27 slot index 200.
        let region_fn: GetByteArrayRegionFn = unsafe { std::mem::transmute(region_slot) };
        // SAFETY: `arr` is non-null.
        let len = unsafe { len_fn(self.0, arr) };
        if self.check_and_clear_exception() || len < 0 {
            return None;
        }
        let len_usize = usize::try_from(len).ok()?;
        if len_usize > max_bytes {
            return None;
        }
        if len_usize == 0 {
            return Some(());
        }
        scratch.resize(len_usize, 0);
        // SAFETY: `scratch` has `len_usize` writable bytes and `JByte` (`i8`) is layout-compatible with `u8`.
        unsafe {
            region_fn(self.0, arr, 0, len, scratch.as_mut_ptr().cast::<JByte>());
        }
        if self.check_and_clear_exception() {
            scratch.clear();
            return None;
        }
        Some(())
    }

    /// Allocate a fresh `jbyteArray` and copy `bytes` into it (`NewByteArray` + `SetByteArrayRegion`).
    pub fn new_byte_array(self, bytes: &[u8]) -> JByteArray {
        let Ok(len) = JSize::try_from(bytes.len()) else {
            return std::ptr::null_mut();
        };
        let Some(new_slot) = self.slot_ptr(SLOT_NEW_BYTE_ARRAY) else {
            return std::ptr::null_mut();
        };
        let Some(set_slot) = self.slot_ptr(SLOT_SET_BYTE_ARRAY_REGION) else {
            return std::ptr::null_mut();
        };
        // SAFETY: Verified NDK 27 slot indices 176 and 208.
        let new_fn: NewByteArrayFn = unsafe { std::mem::transmute(new_slot) };
        // SAFETY: Verified NDK 27 slot index 208.
        let set_fn: SetByteArrayRegionFn = unsafe { std::mem::transmute(set_slot) };
        // SAFETY: `len >= 0` on active JNI thread.
        let arr = unsafe { new_fn(self.0, len) };
        if self.check_and_clear_exception() || arr.is_null() {
            return std::ptr::null_mut();
        }
        if len > 0 {
            // SAFETY: `bytes` has `len` readable bytes and `arr` was allocated with `len` capacity.
            unsafe {
                set_fn(self.0, arr, 0, len, bytes.as_ptr().cast::<JByte>());
            }
            if self.check_and_clear_exception() {
                return std::ptr::null_mut();
            }
        }
        arr
    }
}
