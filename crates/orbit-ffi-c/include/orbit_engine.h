// Auto-generated from `crates/orbit-ffi-c/src/abi.rs` — DO NOT EDIT MANUALLY.
// Verified by `cargo test -p orbit-ffi-c` (`c_header_stays_in_sync_and_passes_c11_static_asserts`).
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define ORBIT_PAGE_MAGIC 0x3342524Fu /* "ORB3" little-endian */
#define ORBIT_ABI_MAJOR 3u
#define ORBIT_ABI_MINOR 0u
#define ORBIT_RECORD_STRIDE 64u

#define ORBIT_PAGE_FLAG_JUMBO 0x01u
#define ORBIT_PAGE_FLAG_RESYNC_SNAPSHOT 0x02u

typedef struct {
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
} OrbitPageHeaderC;

typedef struct {
    uint32_t offset;         /* [0..4) byte offset from page base */
    uint32_t len;            /* [4..8) byte length */
} OrbitSpanC;

typedef struct {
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
} OrbitRecordHeaderC;

typedef struct {
    uint64_t blob_id;
    uint32_t primary_len;
    uint32_t aux_len;
} OrbitExternalBlobRefC;

typedef struct {
    uint32_t utf8_start;
    uint32_t utf8_end;
    uint32_t utf16_start;
    uint32_t utf16_end;
    uint16_t token_kind;
    uint16_t flags;
} OrbitSyntaxTokenC;

typedef struct {
    uint32_t utf8_start;
    uint32_t utf8_end;
    uint32_t utf16_start;
    uint32_t utf16_end;
    uint16_t kind;
    uint16_t level_or_flags;
    uint32_t aux_utf8_start;
    uint32_t aux_utf8_end;
} OrbitMarkdownSpanC;

typedef struct {
    uint32_t magic;
    uint32_t version;
    float    width_pt;
    float    height_pt;
    float    baseline_pt;
    uint32_t cmd_count;
    uint32_t seg_count;
    uint32_t utf8_byte_len;
} OrbitVectorHeaderC;

typedef struct {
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
} OrbitVectorCmdC;

typedef struct {
    uint32_t seg_op;
    float    p[6];
} OrbitPathSegC;

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(OrbitPageHeaderC) == 32, "OrbitPageHeaderC must be exactly 32 bytes");
_Static_assert(sizeof(OrbitSpanC) == 8, "OrbitSpanC must be exactly 8 bytes");
_Static_assert(sizeof(OrbitRecordHeaderC) == 64, "OrbitRecordHeaderC must be exactly 64 bytes");
_Static_assert(offsetof(OrbitRecordHeaderC, primary_span) == 48, "primary_span offset must be 48");
_Static_assert(offsetof(OrbitRecordHeaderC, aux_span) == 56, "aux_span offset must be 56");
_Static_assert(sizeof(OrbitExternalBlobRefC) == 16, "OrbitExternalBlobRefC must be exactly 16 bytes");
_Static_assert(sizeof(OrbitSyntaxTokenC) == 20, "OrbitSyntaxTokenC must be exactly 20 bytes");
_Static_assert(sizeof(OrbitMarkdownSpanC) == 28, "OrbitMarkdownSpanC must be exactly 28 bytes");
_Static_assert(sizeof(OrbitVectorHeaderC) == 32, "OrbitVectorHeaderC must be exactly 32 bytes");
_Static_assert(sizeof(OrbitVectorCmdC) == 36, "OrbitVectorCmdC must be exactly 36 bytes");
_Static_assert(sizeof(OrbitPathSegC) == 28, "OrbitPathSegC must be exactly 28 bytes");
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
}
#endif
