//! Canonical `#[repr(C)]` ABI layout definitions for Orbit Native v3 (`#[forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

use std::mem::{align_of, offset_of, size_of};

pub const ORBIT_PAGE_MAGIC: u32 = 0x3342_524F; // "ORB3" in little-endian
pub const ORBIT_ABI_MAJOR: u16 = 3;
pub const ORBIT_ABI_MINOR: u16 = 0;
pub const ORBIT_RECORD_STRIDE: u16 = 64;

pub const ORBIT_PAGE_FLAG_JUMBO: u8 = 0x01;
pub const ORBIT_PAGE_FLAG_RESYNC_SNAPSHOT: u8 = 0x02;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum OrbitStreamKind {
    MainTimeline = 0,
    ProviderSubagent = 1,
    SideQuestion = 2,
    Control = 3,
}

impl OrbitStreamKind {
    pub const fn from_u8(raw: u8) -> Option<Self> {
        match raw {
            0 => Some(Self::MainTimeline),
            1 => Some(Self::ProviderSubagent),
            2 => Some(Self::SideQuestion),
            3 => Some(Self::Control),
            _ => None,
        }
    }
}

/// 32-byte versioned batch page header (`sizeof == 32`, `align == 4`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[repr(C)]
pub struct OrbitPageHeaderC {
    pub magic: u32,
    pub abi_major: u16,
    pub abi_minor: u16,
    pub record_stride: u16,
    pub stream_kind: u8,
    pub page_flags: u8,
    pub page_byte_len: u32,
    pub record_count: u32,
    pub records_offset: u32,
    pub payload_offset: u32,
    pub page_gen: u32,
}

/// 8-byte page-relative byte span (`sizeof == 8`, `align == 4`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[repr(C)]
pub struct OrbitSpanC {
    pub offset: u32,
    pub len: u32,
}

/// Strictly 64-byte timeline/control record header (`sizeof == 64`, `align == 8`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[repr(C)]
pub struct OrbitRecordHeaderC {
    pub seq: u64,
    pub timestamp_ms: i64,
    pub epoch: u32,
    pub content_rev: u32,
    pub host_slot: u16,
    pub host_gen: u16,
    pub agent_handle: u32,
    pub turn_slot: u32,
    pub record_kind: u16,
    pub aux_codec: u16,
    pub flags: u32,
    pub metric_a: u32,
    pub primary_span: OrbitSpanC,
    pub aux_span: OrbitSpanC,
}

/// 16-byte external blob reference stored in `aux_span` when inline payload exceeds `4 MiB`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[repr(C)]
pub struct OrbitExternalBlobRefC {
    pub blob_id: u64,
    pub primary_len: u32,
    pub aux_len: u32,
}

impl OrbitRecordHeaderC {
    #[inline]
    pub const fn pack_agent_handle(agent_gen: u8, agent_slot: u32) -> u32 {
        ((agent_gen as u32) << 24) | (agent_slot & 0x00FF_FFFF)
    }

    #[inline]
    pub const fn unpack_agent_handle(handle: u32) -> (u8, u32) {
        ((handle >> 24) as u8, handle & 0x00FF_FFFF)
    }
}

// Compile-time layout proofs locking every size, alignment, and byte offset across all targets.
const _: () = {
    assert!(size_of::<OrbitPageHeaderC>() == 32);
    assert!(align_of::<OrbitPageHeaderC>() == 4);
    assert!(offset_of!(OrbitPageHeaderC, magic) == 0);
    assert!(offset_of!(OrbitPageHeaderC, abi_major) == 4);
    assert!(offset_of!(OrbitPageHeaderC, abi_minor) == 6);
    assert!(offset_of!(OrbitPageHeaderC, record_stride) == 8);
    assert!(offset_of!(OrbitPageHeaderC, stream_kind) == 10);
    assert!(offset_of!(OrbitPageHeaderC, page_flags) == 11);
    assert!(offset_of!(OrbitPageHeaderC, page_byte_len) == 12);
    assert!(offset_of!(OrbitPageHeaderC, record_count) == 16);
    assert!(offset_of!(OrbitPageHeaderC, records_offset) == 20);
    assert!(offset_of!(OrbitPageHeaderC, payload_offset) == 24);
    assert!(offset_of!(OrbitPageHeaderC, page_gen) == 28);

    assert!(size_of::<OrbitSpanC>() == 8);
    assert!(align_of::<OrbitSpanC>() == 4);

    assert!(size_of::<OrbitRecordHeaderC>() == 64);
    assert!(align_of::<OrbitRecordHeaderC>() == 8);
    assert!(offset_of!(OrbitRecordHeaderC, seq) == 0);
    assert!(offset_of!(OrbitRecordHeaderC, timestamp_ms) == 8);
    assert!(offset_of!(OrbitRecordHeaderC, epoch) == 16);
    assert!(offset_of!(OrbitRecordHeaderC, content_rev) == 20);
    assert!(offset_of!(OrbitRecordHeaderC, host_slot) == 24);
    assert!(offset_of!(OrbitRecordHeaderC, host_gen) == 26);
    assert!(offset_of!(OrbitRecordHeaderC, agent_handle) == 28);
    assert!(offset_of!(OrbitRecordHeaderC, turn_slot) == 32);
    assert!(offset_of!(OrbitRecordHeaderC, record_kind) == 36);
    assert!(offset_of!(OrbitRecordHeaderC, aux_codec) == 38);
    assert!(offset_of!(OrbitRecordHeaderC, flags) == 40);
    assert!(offset_of!(OrbitRecordHeaderC, metric_a) == 44);
    assert!(offset_of!(OrbitRecordHeaderC, primary_span) == 48);
    assert!(offset_of!(OrbitRecordHeaderC, aux_span) == 56);

    assert!(size_of::<OrbitExternalBlobRefC>() == 16);
    assert!(align_of::<OrbitExternalBlobRefC>() == 8);
    assert!(size_of::<orbit_syntax::OrbitSyntaxTokenC>() == 20);
    assert!(size_of::<orbit_syntax::OrbitMarkdownSpanC>() == 28);
    assert!(size_of::<orbit_syntax::OrbitVectorHeaderC>() == 32);
    assert!(size_of::<orbit_syntax::OrbitVectorCmdC>() == 36);
    assert!(size_of::<orbit_syntax::OrbitPathSegC>() == 28);
};

/// Programmatically format the authoritative C11 header from live Rust `size_of` / `offset_of` /
/// protocol constants so `c_header_stays_in_sync_and_passes_c11_static_asserts` fails immediately
/// on any Rust-side struct or constant drift.
pub fn generate_c_header() -> String {
    format!(
        r#"// Auto-generated from `crates/orbit-ffi-c/src/abi.rs` — DO NOT EDIT MANUALLY.
// Verified by `cargo test -p orbit-ffi-c` (`c_header_stays_in_sync_and_passes_c11_static_asserts`).
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {{
#endif

#define ORBIT_PAGE_MAGIC 0x{magic:08X}u /* "ORB3" little-endian */
#define ORBIT_ABI_MAJOR {major}u
#define ORBIT_ABI_MINOR {minor}u
#define ORBIT_RECORD_STRIDE {stride}u

#define ORBIT_PAGE_FLAG_JUMBO 0x{f_jumbo:02X}u
#define ORBIT_PAGE_FLAG_RESYNC_SNAPSHOT 0x{f_resync:02X}u

typedef struct {{
    uint32_t magic;          /* [0..4)   0x3342524F ("ORB3") */
    uint16_t abi_major;      /* [4..6)   breaking ABI version (3) */
    uint16_t abi_minor;      /* [6..8)   backward-compatible minor version (0) */
    uint16_t record_stride;  /* [8..10)  readers MUST step by record_stride (64) */
    uint8_t  stream_kind;    /* [10..11) 0=MainTimeline, 1=ProviderSubagent, 2=SideQuestion, 3=Control */
    uint8_t  page_flags;     /* [11..12) bit0=is_jumbo_page, bit1=resync_snapshot */
    uint32_t page_byte_len;  /* [12..16) total valid byte length of this page */
    uint32_t record_count;   /* [16..20) number of records starting at records_offset */
    uint32_t records_offset; /* [20..24) byte offset to record[0] (32) */
    uint32_t payload_offset; /* [24..28) byte offset to variable UTF-8 / TLV payload arena */
    uint32_t page_gen;       /* [28..32) monotonic slab reuse generation counter */
}} OrbitPageHeaderC;

typedef struct {{
    uint32_t offset;         /* [0..4) byte offset from page base */
    uint32_t len;            /* [4..8) byte length */
}} OrbitSpanC;

typedef struct {{
    uint64_t   seq;          /* [0..8)   monotonic timeline sequence number */
    int64_t    timestamp_ms; /* [8..16)  UTC Unix timestamp in milliseconds */
    uint32_t   epoch;        /* [16..20) timeline_epoch (rewind/coalesce generation) */
    uint32_t   content_rev;  /* [20..24) per-record monotonic mutation revision */
    uint16_t   host_slot;    /* [24..26) interned Host slot */
    uint16_t   host_gen;     /* [26..28) Host slot generation (prevents ABA collisions) */
    uint32_t   agent_handle; /* [28..32) (agent_gen << 24) | (agent_slot & 0x00FFFFFF) */
    uint32_t   turn_slot;    /* [32..36) interned turn_id slot */
    uint16_t   record_kind;  /* [36..38) OrbitRecordKind discriminant */
    uint16_t   aux_codec;    /* [38..40) 0=Empty, 1=RawUtf8, 2=TlvStructured, 3=ExternalBlobRef */
    uint32_t   flags;        /* [40..44) status / streaming bitmask */
    uint32_t   metric_a;     /* [44..48) exit_code / badge_count / append_utf8_offset */
    OrbitSpanC primary_span; /* [48..56) primary UTF-8 text or append delta slice */
    OrbitSpanC aux_span;     /* [56..64) secondary UTF-8 or lossless binary TLV slice */
}} OrbitRecordHeaderC;

typedef struct {{
    uint64_t blob_id;
    uint32_t primary_len;
    uint32_t aux_len;
}} OrbitExternalBlobRefC;

typedef struct {{
    uint32_t utf8_start;
    uint32_t utf8_end;
    uint32_t utf16_start;
    uint32_t utf16_end;
    uint16_t token_kind;
    uint16_t flags;
}} OrbitSyntaxTokenC;

typedef struct {{
    uint32_t utf8_start;
    uint32_t utf8_end;
    uint32_t utf16_start;
    uint32_t utf16_end;
    uint16_t kind;
    uint16_t level_or_flags;
    uint32_t aux_utf8_start;
    uint32_t aux_utf8_end;
}} OrbitMarkdownSpanC;

typedef struct {{
    uint32_t magic;
    uint32_t version;
    float    width_pt;
    float    height_pt;
    float    baseline_pt;
    uint32_t cmd_count;
    uint32_t seg_count;
    uint32_t utf8_byte_len;
}} OrbitVectorHeaderC;

typedef struct {{
    uint16_t op;
    uint16_t flags;
    uint32_t rgba;
    float    x;
    float    y;
    float    w;
    float    h;
    float    param_a;
    uint32_t aux_offset;
    uint32_t aux_count;
}} OrbitVectorCmdC;

typedef struct {{
    uint32_t seg_op;
    float    p[6];
}} OrbitPathSegC;

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(OrbitPageHeaderC) == {sz_page}, "OrbitPageHeaderC must be exactly 32 bytes");
_Static_assert(sizeof(OrbitSpanC) == {sz_span}, "OrbitSpanC must be exactly 8 bytes");
_Static_assert(sizeof(OrbitRecordHeaderC) == {sz_rec}, "OrbitRecordHeaderC must be exactly 64 bytes");
_Static_assert(offsetof(OrbitRecordHeaderC, primary_span) == {off_prim}, "primary_span offset must be 48");
_Static_assert(offsetof(OrbitRecordHeaderC, aux_span) == {off_aux}, "aux_span offset must be 56");
_Static_assert(sizeof(OrbitExternalBlobRefC) == {sz_blob}, "OrbitExternalBlobRefC must be exactly 16 bytes");
_Static_assert(sizeof(OrbitSyntaxTokenC) == {sz_tok}, "OrbitSyntaxTokenC must be exactly 20 bytes");
_Static_assert(sizeof(OrbitMarkdownSpanC) == {sz_md}, "OrbitMarkdownSpanC must be exactly 28 bytes");
_Static_assert(sizeof(OrbitVectorHeaderC) == {sz_vh}, "OrbitVectorHeaderC must be exactly 32 bytes");
_Static_assert(sizeof(OrbitVectorCmdC) == {sz_vc}, "OrbitVectorCmdC must be exactly 36 bytes");
_Static_assert(sizeof(OrbitPathSegC) == {sz_vp}, "OrbitPathSegC must be exactly 28 bytes");
#endif

typedef struct OrbitChannelHandle OrbitChannelHandle;
typedef void (*OrbitWakeCallbackC)(void* user_ctx);
typedef void (*OrbitBatchPageCallbackC)(const uint8_t* page_ptr, uint32_t page_len, void* user_ctx);

uint32_t orbit_abi_version(void);
OrbitChannelHandle* orbit_channel_create(OrbitWakeCallbackC wake_cb, void* wake_ctx);
void orbit_channel_destroy(OrbitChannelHandle* handle);
uint32_t orbit_channel_drain_pages(
    OrbitChannelHandle* handle,
    uint32_t max_pages,
    OrbitBatchPageCallbackC page_cb,
    void* cb_ctx
);
uint32_t orbit_channel_read_blob(
    OrbitChannelHandle* handle,
    uint64_t blob_id,
    uint8_t is_aux,
    uint8_t* out_ptr,
    uint32_t out_cap
);
uint32_t orbit_channel_resolve_host(
    OrbitChannelHandle* handle,
    uint16_t host_slot,
    uint16_t host_gen,
    uint8_t* out_ptr,
    uint32_t out_cap
);
uint32_t orbit_channel_resolve_agent(
    OrbitChannelHandle* handle,
    uint32_t agent_handle,
    uint8_t* out_ptr,
    uint32_t out_cap
);
uint32_t orbit_channel_resolve_turn(
    OrbitChannelHandle* handle,
    uint32_t turn_slot,
    uint8_t* out_ptr,
    uint32_t out_cap
);
uint32_t orbit_channel_push_raw_record(
    OrbitChannelHandle* handle,
    const uint8_t* host_utf8_ptr,
    uint32_t host_utf8_len,
    const uint8_t* agent_utf8_ptr,
    uint32_t agent_utf8_len,
    uint8_t stream_kind,
    uint64_t seq,
    int64_t timestamp_ms,
    uint32_t epoch,
    const uint8_t* turn_utf8_ptr,
    uint32_t turn_utf8_len,
    uint16_t record_kind,
    uint16_t aux_codec,
    uint32_t flags,
    uint32_t metric_a,
    const uint8_t* primary_ptr,
    uint32_t primary_len,
    const uint8_t* aux_ptr,
    uint32_t aux_len
);

uint32_t orbit_syntax_scan_markdown_utf8(
    const uint8_t* utf8_ptr,
    uint32_t utf8_len,
    uint8_t is_streaming,
    OrbitMarkdownSpanC* out_ptr,
    uint32_t out_cap
);

uint32_t orbit_syntax_highlight_utf8(
    uint16_t lang_id,
    const uint8_t* utf8_ptr,
    uint32_t utf8_len,
    uint32_t initial_line_state,
    OrbitSyntaxTokenC* out_ptr,
    uint32_t out_cap,
    uint32_t* out_end_state
);

uint8_t* orbit_syntax_compile_svg_ovdl(
    const uint8_t* svg_utf8_ptr,
    uint32_t svg_utf8_len,
    uint8_t dark_mode,
    uint32_t* out_byte_len
);

uint8_t* orbit_syntax_compile_math_ovdl(
    const uint8_t* latex_utf8_ptr,
    uint32_t latex_utf8_len,
    uint8_t display_mode,
    float base_font_size,
    uint32_t rgba,
    uint32_t* out_byte_len
);

void orbit_syntax_free_ovdl(uint8_t* ptr, uint32_t byte_len);

#ifdef __cplusplus
}}
#endif
"#,
        magic = ORBIT_PAGE_MAGIC,
        major = ORBIT_ABI_MAJOR,
        minor = ORBIT_ABI_MINOR,
        stride = ORBIT_RECORD_STRIDE,
        f_jumbo = ORBIT_PAGE_FLAG_JUMBO,
        f_resync = ORBIT_PAGE_FLAG_RESYNC_SNAPSHOT,
        sz_page = size_of::<OrbitPageHeaderC>(),
        sz_span = size_of::<OrbitSpanC>(),
        sz_rec = size_of::<OrbitRecordHeaderC>(),
        off_prim = offset_of!(OrbitRecordHeaderC, primary_span),
        off_aux = offset_of!(OrbitRecordHeaderC, aux_span),
        sz_blob = size_of::<OrbitExternalBlobRefC>(),
        sz_tok = size_of::<orbit_syntax::OrbitSyntaxTokenC>(),
        sz_md = size_of::<orbit_syntax::OrbitMarkdownSpanC>(),
        sz_vh = size_of::<orbit_syntax::OrbitVectorHeaderC>(),
        sz_vc = size_of::<orbit_syntax::OrbitVectorCmdC>(),
        sz_vp = size_of::<orbit_syntax::OrbitPathSegC>(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::process::Command;

    #[test]
    fn c_header_stays_in_sync_and_passes_c11_static_asserts() {
        let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        let header_path = manifest_dir.join("include").join("orbit_engine.h");
        let expected = generate_c_header();
        let on_disk = std::fs::read_to_string(&header_path).expect("read orbit_engine.h");
        assert_eq!(on_disk, expected);

        let apple_header_path = manifest_dir
            .join("../../apps/apple/Packages/OrbitAppleKit/Sources/OrbitEngineCFFI/include/orbit_engine.h");
        if apple_header_path.exists() {
            let apple_on_disk = std::fs::read_to_string(&apple_header_path)
                .expect("read Apple OrbitEngineCFFI orbit_engine.h");
            assert_eq!(
                apple_on_disk, expected,
                "Apple OrbitEngineCFFI/include/orbit_engine.h drifted from crates/orbit-ffi-c/include/orbit_engine.h"
            );
        }

        // Verify with system C11 compiler (`gcc` / `cc`) when present on host
        let cc_bin = std::env::var("CC").unwrap_or_else(|_| "gcc".to_string());
        if Command::new(&cc_bin).arg("--version").output().is_err() {
            return;
        }
        let tmp = tempfile::tempdir().expect("tempdir");
        let c_src = tmp.path().join("abi_verify.c");
        let obj_out = tmp.path().join("abi_verify.o");
        let include_dir = header_path.parent().expect("include dir");
        std::fs::write(
            &c_src,
            r#"
            #include "orbit_engine.h"
            _Static_assert(sizeof(OrbitPageHeaderC) == 32, "page hdr 32");
            _Static_assert(sizeof(OrbitSpanC) == 8, "span 8");
            _Static_assert(sizeof(OrbitRecordHeaderC) == 64, "record hdr 64");
            _Static_assert(offsetof(OrbitRecordHeaderC, seq) == 0, "seq 0");
            _Static_assert(offsetof(OrbitRecordHeaderC, timestamp_ms) == 8, "ts 8");
            _Static_assert(offsetof(OrbitRecordHeaderC, epoch) == 16, "epoch 16");
            _Static_assert(offsetof(OrbitRecordHeaderC, host_slot) == 24, "host_slot 24");
            _Static_assert(offsetof(OrbitRecordHeaderC, agent_handle) == 28, "agent 28");
            _Static_assert(offsetof(OrbitRecordHeaderC, record_kind) == 36, "kind 36");
            _Static_assert(offsetof(OrbitRecordHeaderC, primary_span) == 48, "primary 48");
            _Static_assert(offsetof(OrbitRecordHeaderC, aux_span) == 56, "aux 56");
            int orbit_c11_abi_smoke(void) { return (int)sizeof(OrbitRecordHeaderC); }
            "#,
        )
        .expect("write c_src");

        let status = Command::new(&cc_bin)
            .args(["-std=c11", "-Wall", "-Wextra", "-Werror", "-pedantic", "-I"])
            .arg(include_dir)
            .arg("-c")
            .arg(&c_src)
            .arg("-o")
            .arg(&obj_out)
            .status()
            .expect("invoke gcc");
        assert!(status.success(), "C11 _Static_assert check failed");
    }
}
