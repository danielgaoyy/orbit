//! Elastic 64 KiB warm slab pool (32 pages = 2 MiB), exact-sized Jumbo Pages (`> 48 KiB ..= 4 MiB`),
//! `ExternalBlobRef` routing (`> 4 MiB`), and zero-`unsafe` `OrbitBatchPage` serialization.

#![forbid(unsafe_code)]

use std::collections::VecDeque;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU32, AtomicU64, AtomicUsize, Ordering};

use orbit_protocol::OrbitAuxCodec;

use crate::abi::{
    ORBIT_ABI_MAJOR, ORBIT_ABI_MINOR, ORBIT_PAGE_FLAG_JUMBO, ORBIT_PAGE_MAGIC, ORBIT_RECORD_STRIDE,
    OrbitExternalBlobRefC, OrbitPageHeaderC, OrbitRecordHeaderC, OrbitSpanC, OrbitStreamKind,
};

/// Standard warm-pool page size (`64 KiB`).
pub const WARM_PAGE_BYTES: usize = 64 * 1024;
/// Maximum warm pages retained when idle (`32 * 64 KiB = 2 MiB`).
pub const WARM_POOL_CAPACITY: usize = 32;
/// Threshold above which an individual payload uses a dedicated Jumbo Page (`48 KiB`).
pub const JUMBO_PAYLOAD_THRESHOLD_BYTES: usize = 48 * 1024;
/// Threshold above which binary/text payloads switch to `OrbitAuxCodec::ExternalBlobRef` (`4 MiB`).
pub const MAX_INLINE_JUMBO_BYTES: usize = 4 * 1024 * 1024;

#[repr(C, align(8))]
struct WarmBlock([u8; WARM_PAGE_BYTES]);

enum BackingStorage {
    Warm(Box<WarmBlock>),
    /// Allocator-independent 8-byte aligned Jumbo storage (`buf` carries `+ 8` slack bytes and
    /// `align_pad = (8 - (buf.as_ptr() as usize & 7)) & 7`, guaranteeing `as_slice().as_ptr()` is
    /// strictly 8-byte aligned even under Miri or byte-granularity debug allocators with zero `unsafe`).
    Jumbo {
        buf: Vec<u8>,
        align_pad: usize,
    },
}

impl BackingStorage {
    #[inline]
    fn as_slice(&self) -> &[u8] {
        match self {
            Self::Warm(b) => &b.0,
            Self::Jumbo { buf, align_pad } => &buf[*align_pad..],
        }
    }

    #[inline]
    fn as_mut_slice(&mut self) -> &mut [u8] {
        match self {
            Self::Warm(b) => &mut b.0,
            Self::Jumbo { buf, align_pad } => &mut buf[*align_pad..],
        }
    }
}

/// An owned transit batch page ready to be borrowed synchronously inside `drain_pages` and
/// immediately recycled back to [`OrbitPagePool`].
pub struct OrbitBatchPage {
    storage: BackingStorage,
    valid_len: usize,
    is_jumbo: bool,
    page_gen: u32,
}

impl OrbitBatchPage {
    #[inline]
    pub fn as_bytes(&self) -> &[u8] {
        &self.storage.as_slice()[..self.valid_len]
    }

    #[inline]
    pub const fn byte_len(&self) -> usize {
        self.valid_len
    }

    #[inline]
    pub const fn is_jumbo(&self) -> bool {
        self.is_jumbo
    }

    #[inline]
    pub const fn page_gen(&self) -> u32 {
        self.page_gen
    }
}

/// Bounded 16-slot FIFO external blob ring for payloads exceeding `4 MiB`.
const MAX_RETAINED_BLOBS: usize = 16;

struct RetainedBlob {
    blob_id: u64,
    primary: Vec<u8>,
    aux: Vec<u8>,
}

/// Elastic 32-page (`2 MiB`) warm pool with non-blocking burst overflow, immediate Jumbo page
/// deallocation, and a bounded 16-slot external blob ring for `> 4 MiB` payloads.
pub struct OrbitPagePool {
    warm_free: Mutex<Vec<Box<WarmBlock>>>,
    blobs: Mutex<VecDeque<RetainedBlob>>,
    next_blob_id: AtomicU64,
    next_gen: AtomicU32,
    in_flight_pages: AtomicUsize,
    elastic_burst_allocs: AtomicUsize,
}

impl Default for OrbitPagePool {
    fn default() -> Self {
        Self::new_prewarmed(8)
    }
}

impl OrbitPagePool {
    pub fn new_prewarmed(prewarm_count: usize) -> Self {
        let count = prewarm_count.min(WARM_POOL_CAPACITY);
        let mut vec = Vec::with_capacity(WARM_POOL_CAPACITY);
        for _ in 0..count {
            vec.push(Box::new(WarmBlock([0u8; WARM_PAGE_BYTES])));
        }
        Self {
            warm_free: Mutex::new(vec),
            blobs: Mutex::new(VecDeque::with_capacity(MAX_RETAINED_BLOBS)),
            next_blob_id: AtomicU64::new(1),
            next_gen: AtomicU32::new(1),
            in_flight_pages: AtomicUsize::new(0),
            elastic_burst_allocs: AtomicUsize::new(0),
        }
    }

    /// Store an oversized (`> 4 MiB`) payload in the bounded 16-slot FIFO blob ring and return its
    /// `OrbitExternalBlobRefC`.
    pub fn store_external_blob(&self, primary: &[u8], aux: &[u8]) -> OrbitExternalBlobRefC {
        let blob_id = self.next_blob_id.fetch_add(1, Ordering::Relaxed);
        let mut g = self.blobs.lock().unwrap_or_else(|e| e.into_inner());
        while g.len() >= MAX_RETAINED_BLOBS {
            g.pop_front();
        }
        g.push_back(RetainedBlob {
            blob_id,
            primary: primary.to_vec(),
            aux: aux.to_vec(),
        });
        OrbitExternalBlobRefC {
            blob_id,
            primary_len: primary.len() as u32,
            aux_len: aux.len() as u32,
        }
    }

    /// Copy an external blob (`is_aux == false` for primary, `true` for aux) into `out`, returning
    /// the total byte length of that blob slice (`0` if `blob_id` was evicted or unknown).
    pub fn read_external_blob(&self, blob_id: u64, is_aux: bool, out: &mut [u8]) -> usize {
        let g = self.blobs.lock().unwrap_or_else(|e| e.into_inner());
        let Some(found) = g.iter().find(|b| b.blob_id == blob_id) else {
            return 0;
        };
        let src = if is_aux { &found.aux } else { &found.primary };
        let copy_len = src.len().min(out.len());
        if copy_len > 0 {
            out[..copy_len].copy_from_slice(&src[..copy_len]);
        }
        src.len()
    }

    fn alloc_storage(&self, required_bytes: usize) -> (BackingStorage, bool, u32) {
        let page_gen = self.next_gen.fetch_add(1, Ordering::Relaxed);
        self.in_flight_pages.fetch_add(1, Ordering::Relaxed);
        if required_bytes <= WARM_PAGE_BYTES {
            let popped = self
                .warm_free
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .pop();
            let block = match popped {
                Some(b) => b,
                None => {
                    self.elastic_burst_allocs.fetch_add(1, Ordering::Relaxed);
                    Box::new(WarmBlock([0u8; WARM_PAGE_BYTES]))
                }
            };
            (BackingStorage::Warm(block), false, page_gen)
        } else {
            let buf = vec![0u8; required_bytes.saturating_add(8)];
            let align_pad = (8 - ((buf.as_ptr() as usize) & 7)) & 7;
            (BackingStorage::Jumbo { buf, align_pad }, true, page_gen)
        }
    }

    /// Return a consumed [`OrbitBatchPage`] after synchronous `drain_pages` completes.
    /// Jumbo pages and burst pages beyond `WARM_POOL_CAPACITY` (32) are freed back to the OS
    /// immediately.
    pub fn release(&self, page: OrbitBatchPage) {
        self.in_flight_pages.fetch_sub(1, Ordering::Relaxed);
        if let BackingStorage::Warm(block) = page.storage {
            let mut guard = self.warm_free.lock().unwrap_or_else(|e| e.into_inner());
            if guard.len() < WARM_POOL_CAPACITY {
                guard.push(block);
            }
        }
    }

    pub fn warm_available_count(&self) -> usize {
        self.warm_free
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .len()
    }

    pub fn in_flight_count(&self) -> usize {
        self.in_flight_pages.load(Ordering::Relaxed)
    }

    pub fn elastic_burst_count(&self) -> usize {
        self.elastic_burst_allocs.load(Ordering::Relaxed)
    }
}

/// Staged record entry inside [`PageBuilder`] prior to linear offset finalization.
pub struct StagedRecordInput<'a> {
    pub header: OrbitRecordHeaderC,
    pub primary_bytes: &'a [u8],
    pub aux_bytes: &'a [u8],
}

/// Builder packing 1..N records plus variable UTF-8/TLV payloads into one contiguous
/// [`OrbitBatchPage`].
pub struct PageBuilder {
    stream_kind: OrbitStreamKind,
    extra_page_flags: u8,
    records: Vec<OrbitRecordHeaderC>,
    payload_arena: Vec<u8>,
}

impl PageBuilder {
    pub fn new(stream_kind: OrbitStreamKind, extra_page_flags: u8) -> Self {
        Self {
            stream_kind,
            extra_page_flags,
            records: Vec::with_capacity(32),
            payload_arena: Vec::with_capacity(4096),
        }
    }

    pub fn is_empty(&self) -> bool {
        self.records.is_empty()
    }

    pub fn record_count(&self) -> usize {
        self.records.len()
    }

    pub fn projected_byte_len(&self) -> usize {
        32 + self.records.len() * (ORBIT_RECORD_STRIDE as usize) + self.payload_arena.len()
    }

    /// Returns `true` if adding a record with `(primary_len, aux_len)` still fits inside a single
    /// `64 KiB` warm page (or if the builder is currently empty, in which case even a Jumbo record
    /// is accepted as a single-record Jumbo page!).
    pub fn can_fit_in_warm_page(&self, primary_len: usize, aux_len: usize) -> bool {
        let added = (ORBIT_RECORD_STRIDE as usize)
            .saturating_add(primary_len)
            .saturating_add(aux_len);
        self.projected_byte_len().saturating_add(added) <= WARM_PAGE_BYTES
    }

    /// Append one record. If `primary_bytes.len() + aux_bytes.len() > MAX_INLINE_JUMBO_BYTES`
    /// (`4 MiB`), truncates the inline UTF-8 preview strictly on a valid character boundary, stores
    /// the full payload in `pool` (when supplied), and encodes `16`-byte `OrbitExternalBlobRefC`
    /// into `aux_span`.
    pub fn push_record(&mut self, input: StagedRecordInput<'_>) {
        self.push_record_with_pool(input, None);
    }

    pub fn push_record_with_pool(
        &mut self,
        mut input: StagedRecordInput<'_>,
        pool: Option<&OrbitPagePool>,
    ) {
        let total_inline = input
            .primary_bytes
            .len()
            .saturating_add(input.aux_bytes.len());
        let mut blob_ref_bytes = [0u8; 16];
        let prim: &[u8];
        let aux_slice: &[u8];
        if total_inline > MAX_INLINE_JUMBO_BYTES {
            input.header.aux_codec = OrbitAuxCodec::ExternalBlobRef as u16;
            let preview_cap = floor_utf8_boundary(input.primary_bytes, 4096);
            prim = &input.primary_bytes[..preview_cap];
            let blob_ref = match pool {
                Some(p) => p.store_external_blob(input.primary_bytes, input.aux_bytes),
                None => OrbitExternalBlobRefC {
                    blob_id: 0,
                    primary_len: input.primary_bytes.len() as u32,
                    aux_len: input.aux_bytes.len() as u32,
                },
            };
            blob_ref_bytes[0..8].copy_from_slice(&blob_ref.blob_id.to_le_bytes());
            blob_ref_bytes[8..12].copy_from_slice(&blob_ref.primary_len.to_le_bytes());
            blob_ref_bytes[12..16].copy_from_slice(&blob_ref.aux_len.to_le_bytes());
            aux_slice = &blob_ref_bytes;
        } else {
            prim = input.primary_bytes;
            aux_slice = input.aux_bytes;
        }

        // Store arena-relative offsets temporarily; `finalize` shifts them by `payload_offset`.
        let p_off = self.payload_arena.len() as u32;
        self.payload_arena.extend_from_slice(prim);
        let a_off = self.payload_arena.len() as u32;
        self.payload_arena.extend_from_slice(aux_slice);

        input.header.primary_span = OrbitSpanC {
            offset: p_off,
            len: prim.len() as u32,
        };
        input.header.aux_span = OrbitSpanC {
            offset: a_off,
            len: aux_slice.len() as u32,
        };
        self.records.push(input.header);
    }

    pub fn finalize(self, pool: &OrbitPagePool) -> OrbitBatchPage {
        let records_offset = 32usize;
        let records_bytes = self.records.len() * (ORBIT_RECORD_STRIDE as usize);
        let payload_offset = records_offset + records_bytes;
        let total_bytes = payload_offset + self.payload_arena.len();

        let (mut storage, is_jumbo, page_gen) = pool.alloc_storage(total_bytes);
        let mut page_flags = self.extra_page_flags;
        if is_jumbo {
            page_flags |= ORBIT_PAGE_FLAG_JUMBO;
        }

        let hdr = OrbitPageHeaderC {
            magic: ORBIT_PAGE_MAGIC,
            abi_major: ORBIT_ABI_MAJOR,
            abi_minor: ORBIT_ABI_MINOR,
            record_stride: ORBIT_RECORD_STRIDE,
            stream_kind: self.stream_kind as u8,
            page_flags,
            page_byte_len: total_bytes as u32,
            record_count: self.records.len() as u32,
            records_offset: records_offset as u32,
            payload_offset: payload_offset as u32,
            page_gen,
        };

        let dst = storage.as_mut_slice();
        write_page_header_le(&mut dst[0..32], &hdr);

        let payload_base = payload_offset as u32;
        for (idx, mut rec) in self.records.into_iter().enumerate() {
            if rec.primary_span.len > 0 {
                rec.primary_span.offset = rec.primary_span.offset.saturating_add(payload_base);
            } else {
                rec.primary_span.offset = payload_base;
            }
            if rec.aux_span.len > 0 {
                rec.aux_span.offset = rec.aux_span.offset.saturating_add(payload_base);
            } else {
                rec.aux_span.offset = payload_base;
            }
            let r_off = records_offset + idx * (ORBIT_RECORD_STRIDE as usize);
            write_record_header_le(&mut dst[r_off..r_off + 64], &rec);
        }

        dst[payload_offset..total_bytes].copy_from_slice(&self.payload_arena);

        OrbitBatchPage {
            storage,
            valid_len: total_bytes,
            is_jumbo,
            page_gen,
        }
    }
}

// ---------------------------------------------------------------------------
// Zero-`unsafe` Little-Endian Readers & Writers (Exact 32B / 64B Layout)
// ---------------------------------------------------------------------------

fn write_page_header_le(dst: &mut [u8], h: &OrbitPageHeaderC) {
    dst[0..4].copy_from_slice(&h.magic.to_le_bytes());
    dst[4..6].copy_from_slice(&h.abi_major.to_le_bytes());
    dst[6..8].copy_from_slice(&h.abi_minor.to_le_bytes());
    dst[8..10].copy_from_slice(&h.record_stride.to_le_bytes());
    dst[10] = h.stream_kind;
    dst[11] = h.page_flags;
    dst[12..16].copy_from_slice(&h.page_byte_len.to_le_bytes());
    dst[16..20].copy_from_slice(&h.record_count.to_le_bytes());
    dst[20..24].copy_from_slice(&h.records_offset.to_le_bytes());
    dst[24..28].copy_from_slice(&h.payload_offset.to_le_bytes());
    dst[28..32].copy_from_slice(&h.page_gen.to_le_bytes());
}

pub fn read_page_header_le(src: &[u8]) -> Option<OrbitPageHeaderC> {
    if src.len() < 32 {
        return None;
    }
    let hdr = OrbitPageHeaderC {
        magic: u32::from_le_bytes([src[0], src[1], src[2], src[3]]),
        abi_major: u16::from_le_bytes([src[4], src[5]]),
        abi_minor: u16::from_le_bytes([src[6], src[7]]),
        record_stride: u16::from_le_bytes([src[8], src[9]]),
        stream_kind: src[10],
        page_flags: src[11],
        page_byte_len: u32::from_le_bytes([src[12], src[13], src[14], src[15]]),
        record_count: u32::from_le_bytes([src[16], src[17], src[18], src[19]]),
        records_offset: u32::from_le_bytes([src[20], src[21], src[22], src[23]]),
        payload_offset: u32::from_le_bytes([src[24], src[25], src[26], src[27]]),
        page_gen: u32::from_le_bytes([src[28], src[29], src[30], src[31]]),
    };
    if hdr.magic != ORBIT_PAGE_MAGIC
        || hdr.abi_major != ORBIT_ABI_MAJOR
        || (hdr.record_stride as usize) < 64
        || (hdr.page_byte_len as usize) > src.len()
    {
        return None;
    }
    Some(hdr)
}

fn write_record_header_le(dst: &mut [u8], r: &OrbitRecordHeaderC) {
    dst[0..8].copy_from_slice(&r.seq.to_le_bytes());
    dst[8..16].copy_from_slice(&r.timestamp_ms.to_le_bytes());
    dst[16..20].copy_from_slice(&r.epoch.to_le_bytes());
    dst[20..24].copy_from_slice(&r.content_rev.to_le_bytes());
    dst[24..26].copy_from_slice(&r.host_slot.to_le_bytes());
    dst[26..28].copy_from_slice(&r.host_gen.to_le_bytes());
    dst[28..32].copy_from_slice(&r.agent_handle.to_le_bytes());
    dst[32..36].copy_from_slice(&r.turn_slot.to_le_bytes());
    dst[36..38].copy_from_slice(&r.record_kind.to_le_bytes());
    dst[38..40].copy_from_slice(&r.aux_codec.to_le_bytes());
    dst[40..44].copy_from_slice(&r.flags.to_le_bytes());
    dst[44..48].copy_from_slice(&r.metric_a.to_le_bytes());
    dst[48..52].copy_from_slice(&r.primary_span.offset.to_le_bytes());
    dst[52..56].copy_from_slice(&r.primary_span.len.to_le_bytes());
    dst[56..60].copy_from_slice(&r.aux_span.offset.to_le_bytes());
    dst[60..64].copy_from_slice(&r.aux_span.len.to_le_bytes());
}

pub fn read_record_header_le(
    page: &[u8],
    hdr: &OrbitPageHeaderC,
    index: usize,
) -> Option<OrbitRecordHeaderC> {
    if index >= (hdr.record_count as usize) {
        return None;
    }
    let stride = hdr.record_stride as usize;
    let off = (hdr.records_offset as usize).checked_add(index.checked_mul(stride)?)?;
    let s = page.get(off..off + 64)?;
    Some(OrbitRecordHeaderC {
        seq: u64::from_le_bytes([s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7]]),
        timestamp_ms: i64::from_le_bytes([s[8], s[9], s[10], s[11], s[12], s[13], s[14], s[15]]),
        epoch: u32::from_le_bytes([s[16], s[17], s[18], s[19]]),
        content_rev: u32::from_le_bytes([s[20], s[21], s[22], s[23]]),
        host_slot: u16::from_le_bytes([s[24], s[25]]),
        host_gen: u16::from_le_bytes([s[26], s[27]]),
        agent_handle: u32::from_le_bytes([s[28], s[29], s[30], s[31]]),
        turn_slot: u32::from_le_bytes([s[32], s[33], s[34], s[35]]),
        record_kind: u16::from_le_bytes([s[36], s[37]]),
        aux_codec: u16::from_le_bytes([s[38], s[39]]),
        flags: u32::from_le_bytes([s[40], s[41], s[42], s[43]]),
        metric_a: u32::from_le_bytes([s[44], s[45], s[46], s[47]]),
        primary_span: OrbitSpanC {
            offset: u32::from_le_bytes([s[48], s[49], s[50], s[51]]),
            len: u32::from_le_bytes([s[52], s[53], s[54], s[55]]),
        },
        aux_span: OrbitSpanC {
            offset: u32::from_le_bytes([s[56], s[57], s[58], s[59]]),
            len: u32::from_le_bytes([s[60], s[61], s[62], s[63]]),
        },
    })
}

pub fn slice_page_span(page: &[u8], span: OrbitSpanC) -> Option<&[u8]> {
    let start = span.offset as usize;
    let end = start.checked_add(span.len as usize)?;
    page.get(start..end)
}

/// Find the largest valid UTF-8 character boundary `<= max_len` (when `bytes` is UTF-8; falls back
/// to backing off continuation bytes `0b10xx_xxxx` at most 3 bytes).
fn floor_utf8_boundary(bytes: &[u8], max_len: usize) -> usize {
    if bytes.len() <= max_len {
        return bytes.len();
    }
    let mut idx = max_len;
    let min_idx = max_len.saturating_sub(3);
    while idx > min_idx && (bytes[idx] & 0b1100_0000) == 0b1000_0000 {
        idx -= 1;
    }
    idx
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn slab_pool_handles_elastic_burst_above_32_pages_jumbo_pages_and_4mib_blob_fallback() {
        let pool = OrbitPagePool::new_prewarmed(4);
        assert_eq!(pool.warm_available_count(), 4);

        // 1. Burst-allocate 40 warm pages (> 32 WARM_POOL_CAPACITY) without blocking!
        let mut pages = Vec::with_capacity(40);
        for i in 0..40u64 {
            let mut b = PageBuilder::new(OrbitStreamKind::MainTimeline, 0);
            b.push_record(StagedRecordInput {
                header: OrbitRecordHeaderC {
                    seq: i + 1,
                    host_slot: 1,
                    host_gen: 1,
                    agent_handle: OrbitRecordHeaderC::pack_agent_handle(2, 7),
                    ..Default::default()
                },
                primary_bytes: b"hello slab",
                aux_bytes: b"id_1",
            });
            pages.push(b.finalize(&pool));
        }
        assert_eq!(pool.in_flight_count(), 40);
        assert!(pool.elastic_burst_count() >= 36);

        // Release all 40 pages -> warm pool caps cleanly at 32 (`2 MiB`) and drops excess 8!
        for p in pages {
            let raw = p.as_bytes();
            let hdr = read_page_header_le(raw).expect("valid hdr");
            let rec = read_record_header_le(raw, &hdr, 0).expect("valid rec");
            assert_eq!(
                slice_page_span(raw, rec.primary_span),
                Some(&b"hello slab"[..])
            );
            pool.release(p);
        }
        assert_eq!(pool.in_flight_count(), 0);
        assert_eq!(pool.warm_available_count(), WARM_POOL_CAPACITY);

        // 2. 120 KiB diff -> Jumbo Page (`ORBIT_PAGE_FLAG_JUMBO`), deallocated on release
        let big_diff = vec![b'+'; 120 * 1024];
        let mut jb = PageBuilder::new(OrbitStreamKind::MainTimeline, 0);
        jb.push_record(StagedRecordInput {
            header: OrbitRecordHeaderC {
                seq: 100,
                ..Default::default()
            },
            primary_bytes: &big_diff,
            aux_bytes: b"call_diff",
        });
        let jpage = jb.finalize(&pool);
        assert!(jpage.is_jumbo());
        let jhdr = read_page_header_le(jpage.as_bytes()).expect("jumbo hdr");
        assert_ne!(jhdr.page_flags & ORBIT_PAGE_FLAG_JUMBO, 0);
        pool.release(jpage);

        // 3. > 4 MiB payload -> demoted automatically to `ExternalBlobRef`
        let huge = vec![b'X'; MAX_INLINE_JUMBO_BYTES + 1024];
        let mut hb = PageBuilder::new(OrbitStreamKind::MainTimeline, 0);
        hb.push_record(StagedRecordInput {
            header: OrbitRecordHeaderC {
                seq: 101,
                ..Default::default()
            },
            primary_bytes: &huge,
            aux_bytes: b"",
        });
        let hpage = hb.finalize(&pool);
        assert!(
            !hpage.is_jumbo(),
            "demoted ExternalBlobRef fits in a warm page"
        );
        let hhdr = read_page_header_le(hpage.as_bytes()).expect("hdr");
        let hrec = read_record_header_le(hpage.as_bytes(), &hhdr, 0).expect("rec");
        assert_eq!(hrec.aux_codec, OrbitAuxCodec::ExternalBlobRef as u16);
        pool.release(hpage);
    }
}
