//! Orbit Native v3 C-ABI (`OrbitPageHeaderC` 32B + `OrbitRecordHeaderC` 64B), Elastic Slab / Jumbo
//! Page Pool, and Dual-Priority MPSC + Eventcount Transit Channel.

pub mod abi;
pub mod ffi;
pub mod ring;
pub mod slab;

pub use abi::{
    ORBIT_ABI_MAJOR, ORBIT_ABI_MINOR, ORBIT_PAGE_FLAG_JUMBO, ORBIT_PAGE_FLAG_RESYNC_SNAPSHOT,
    ORBIT_PAGE_MAGIC, ORBIT_RECORD_STRIDE, OrbitExternalBlobRefC, OrbitPageHeaderC,
    OrbitRecordHeaderC, OrbitSpanC, OrbitStreamKind, generate_c_header,
};
pub use ffi::{
    OrbitBatchPageCallbackC, OrbitChannelHandle, OrbitWakeCallbackC, orbit_abi_version,
    orbit_channel_create, orbit_channel_destroy, orbit_channel_drain_pages,
    orbit_channel_read_blob, orbit_syntax_compile_math_ovdl, orbit_syntax_compile_svg_ovdl,
    orbit_syntax_free_ovdl, orbit_syntax_highlight_utf8, orbit_syntax_scan_markdown_utf8,
};
pub use ring::{
    DATA_COALESCE_THRESHOLD_BYTES, DATA_COALESCE_WINDOW, Eventcount, MAX_UNCONSUMED_DATA_BYTES,
    OrbitDualPriorityChannel, ResyncWatermark, ScopedStreamTarget,
};
pub use slab::{
    JUMBO_PAYLOAD_THRESHOLD_BYTES, MAX_INLINE_JUMBO_BYTES, OrbitBatchPage, OrbitPagePool,
    PageBuilder, StagedRecordInput, WARM_PAGE_BYTES, WARM_POOL_CAPACITY, read_page_header_le,
    read_record_header_le, slice_page_span,
};
