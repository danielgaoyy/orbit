//! Lossless Zero-JSON Binary TLV Codec (`ORB3TLV1`) for Orbit Native v3.
//!
//! Shared across:
//! 1. `orbit-os-ipc` (`IpcFrame::TimelineBinary`, tag `0x04`) for zero-`serde_json`, zero-`zstd`,
//!    zero-WebSocket-masking localhost timeline streaming & pagination.
//! 2. `orbit-ffi-c` (`OrbitRecordHeaderC.aux_span` with `aux_codec = 2`) for zero-JSON structured
//!    FFI projection of all 12 [`TimelinePayload`] variants plus streaming [`AssistantAppendDelta`].

#![forbid(unsafe_code)]

use chrono::{DateTime, TimeZone, Utc};
use uuid::Uuid;

use crate::{
    AgentMessageDeliveryStatus, AgentMessageKind, AgentStatus, AgentWaitingSummary,
    BackgroundTaskInfo, GuardianAssessment, GuardianDecision, GuardianRiskLevel,
    PermissionCheckpointRef, PlanApprovalPayload, PromptBadge, ProviderKind, ProviderSubagentEvent,
    ProviderSubagentPageCursor, QuestionItem, TimelineEvent, TimelineOutlinePrompt,
    TimelinePayload, ToolCallDetail, ToolCallStatus,
};

/// 4-byte magic prefix (`"OTLV"`) + 1-byte version (`1`).
pub const TIMELINE_TLV_MAGIC: [u8; 4] = *b"OTLV";
pub const TIMELINE_TLV_VERSION: u8 = 1;

/// Hard upper bound on any single binary TLV frame (`64 MiB`, matching `MAX_WS_FRAME_BYTES`).
pub const MAX_TLV_FRAME_BYTES: usize = 64 * 1024 * 1024;
/// Hard upper bound on collection item counts inside one TLV record to reject malformed allocations.
const MAX_COLLECTION_LEN: usize = 65_536;

/// Canonical `OrbitRecordHeaderC.record_kind` discriminants shared across Rust, C, Swift, WinRust,
/// Kotlin, and HarmonyOS C-UI.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u16)]
pub enum OrbitRecordKind {
    UserPrompt = 1,
    AssistantThinking = 2,
    AssistantFull = 3,
    AssistantAppendDelta = 4,
    ToolCall = 5,
    PermissionRequest = 6,
    PermissionResolved = 7,
    QuestionRequest = 8,
    QuestionResolved = 9,
    Notice = 10,
    AgentMessage = 11,
    AgentMessageDeliveryUpdated = 12,
    StatusChanged = 13,
    StepGroupBoundary = 14,
}

impl OrbitRecordKind {
    pub const fn from_u16(raw: u16) -> Option<Self> {
        match raw {
            1 => Some(Self::UserPrompt),
            2 => Some(Self::AssistantThinking),
            3 => Some(Self::AssistantFull),
            4 => Some(Self::AssistantAppendDelta),
            5 => Some(Self::ToolCall),
            6 => Some(Self::PermissionRequest),
            7 => Some(Self::PermissionResolved),
            8 => Some(Self::QuestionRequest),
            9 => Some(Self::QuestionResolved),
            10 => Some(Self::Notice),
            11 => Some(Self::AgentMessage),
            12 => Some(Self::AgentMessageDeliveryUpdated),
            13 => Some(Self::StatusChanged),
            14 => Some(Self::StepGroupBoundary),
            _ => None,
        }
    }
}

/// Canonical `OrbitRecordHeaderC.aux_codec` discriminants.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u16)]
pub enum OrbitAuxCodec {
    Empty = 0,
    RawUtf8 = 1,
    TlvStructured = 2,
    ExternalBlobRef = 3,
}

impl OrbitAuxCodec {
    pub const fn from_u16(raw: u16) -> Option<Self> {
        match raw {
            0 => Some(Self::Empty),
            1 => Some(Self::RawUtf8),
            2 => Some(Self::TlvStructured),
            3 => Some(Self::ExternalBlobRef),
            _ => None,
        }
    }
}

/// Streaming append delta carrying only newly appended UTF-8 tail bytes for an active
/// `AssistantMessage` (`streaming == true`) or `AssistantThinking`, eliminating `O(N^2)` full-body
/// copies across IPC and FFI.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AssistantAppendDelta {
    pub seq: u64,
    pub epoch: u32,
    pub agent_id: String,
    pub turn_id: Option<String>,
    pub timestamp_ms: i64,
    pub item_id: String,
    pub is_thinking: bool,
    pub streaming: bool,
    pub append_utf8_offset: u32,
    pub delta_utf8: String,
}

/// Top-level binary timeline frames transported over `orbit-os-ipc` (`tag = 0x04`) with zero
/// `serde_json` and zero `zstd`.
#[derive(Debug, Clone)]
pub enum TimelineBinaryFrame {
    TimelineLive(TimelineEvent),
    TimelineAppendDelta(AssistantAppendDelta),
    TimelineCatchup {
        request_id: Uuid,
        agent_id: String,
        events: Vec<TimelineEvent>,
        has_more: bool,
        has_older_history: bool,
        outline_prompts: Vec<TimelineOutlinePrompt>,
    },
    TimelineHistoryPage {
        request_id: Uuid,
        agent_id: String,
        events: Vec<TimelineEvent>,
        has_more_older: bool,
    },
    ProviderSubagentTimelineLive(ProviderSubagentEvent),
    ProviderSubagentTimelineCatchup {
        request_id: Uuid,
        parent_agent_id: String,
        subagent_id: String,
        events: Vec<ProviderSubagentEvent>,
        has_more: bool,
        page: Option<ProviderSubagentPageCursor>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum BinaryTlvError {
    #[error("unexpected EOF while decoding binary TLV")]
    UnexpectedEof,
    #[error("invalid binary TLV magic or unsupported version")]
    InvalidHeader,
    #[error("binary TLV payload exceeds maximum frame limit ({0} bytes)")]
    FrameTooLarge(usize),
    #[error("invalid UTF-8 string in binary TLV")]
    InvalidUtf8,
    #[error("unknown discriminant {discriminant} for {context}")]
    UnknownDiscriminant {
        context: &'static str,
        discriminant: u16,
    },
    #[error("collection count {0} exceeds safety limit")]
    CollectionTooLarge(usize),
    #[error("invalid timestamp ({secs}s, {nanos}ns)")]
    InvalidTimestamp { secs: i64, nanos: u32 },
    #[error("trailing unconsumed bytes in TLV buffer")]
    TrailingBytes,
}

// ---------------------------------------------------------------------------
// Primitive Little-Endian Cursor & Writer
// ---------------------------------------------------------------------------

pub struct TlvWriter {
    buf: Vec<u8>,
}

impl TlvWriter {
    pub fn with_capacity(cap: usize) -> Self {
        Self {
            buf: Vec::with_capacity(cap),
        }
    }

    pub fn into_vec(self) -> Vec<u8> {
        self.buf
    }

    pub fn as_slice(&self) -> &[u8] {
        &self.buf
    }

    #[inline]
    pub fn put_u8(&mut self, v: u8) {
        self.buf.push(v);
    }

    #[inline]
    pub fn put_bool(&mut self, v: bool) {
        self.buf.push(u8::from(v));
    }

    #[inline]
    pub fn put_u16(&mut self, v: u16) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    #[inline]
    pub fn put_u32(&mut self, v: u32) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    #[inline]
    pub fn put_i32(&mut self, v: i32) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    #[inline]
    pub fn put_u64(&mut self, v: u64) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    #[inline]
    pub fn put_i64(&mut self, v: i64) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    #[inline]
    pub fn put_f32(&mut self, v: f32) {
        self.buf.extend_from_slice(&v.to_bits().to_le_bytes());
    }

    #[inline]
    pub fn put_uuid(&mut self, id: Uuid) {
        self.buf.extend_from_slice(id.as_bytes());
    }

    #[inline]
    pub fn put_bytes(&mut self, bytes: &[u8]) {
        self.put_u32(bytes.len() as u32);
        self.buf.extend_from_slice(bytes);
    }

    #[inline]
    pub fn put_str(&mut self, s: &str) {
        self.put_bytes(s.as_bytes());
    }

    #[inline]
    pub fn put_opt_str(&mut self, opt: Option<&str>) {
        match opt {
            Some(s) => {
                self.put_u8(1);
                self.put_str(s);
            }
            None => self.put_u8(0),
        }
    }

    #[inline]
    pub fn put_opt_u32(&mut self, opt: Option<u32>) {
        match opt {
            Some(v) => {
                self.put_u8(1);
                self.put_u32(v);
            }
            None => self.put_u8(0),
        }
    }

    #[inline]
    pub fn put_opt_i32(&mut self, opt: Option<i32>) {
        match opt {
            Some(v) => {
                self.put_u8(1);
                self.put_i32(v);
            }
            None => self.put_u8(0),
        }
    }

    #[inline]
    pub fn put_opt_i64(&mut self, opt: Option<i64>) {
        match opt {
            Some(v) => {
                self.put_u8(1);
                self.put_i64(v);
            }
            None => self.put_u8(0),
        }
    }

    #[inline]
    pub fn put_datetime(&mut self, dt: DateTime<Utc>) {
        self.put_i64(dt.timestamp());
        self.put_u32(dt.timestamp_subsec_nanos());
    }

    pub fn put_str_slice(&mut self, items: &[String]) {
        self.put_u32(items.len() as u32);
        for item in items {
            self.put_str(item);
        }
    }
}

pub struct TlvReader<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> TlvReader<'a> {
    pub const fn new(buf: &'a [u8]) -> Self {
        Self { buf, pos: 0 }
    }

    pub const fn remaining(&self) -> usize {
        self.buf.len().saturating_sub(self.pos)
    }

    pub const fn is_empty(&self) -> bool {
        self.pos >= self.buf.len()
    }

    #[inline]
    pub fn take(&mut self, n: usize) -> Result<&'a [u8], BinaryTlvError> {
        let end = self
            .pos
            .checked_add(n)
            .ok_or(BinaryTlvError::UnexpectedEof)?;
        if end > self.buf.len() {
            return Err(BinaryTlvError::UnexpectedEof);
        }
        let slice = &self.buf[self.pos..end];
        self.pos = end;
        Ok(slice)
    }

    #[inline]
    pub fn get_u8(&mut self) -> Result<u8, BinaryTlvError> {
        Ok(self.take(1)?[0])
    }

    #[inline]
    pub fn get_bool(&mut self) -> Result<bool, BinaryTlvError> {
        match self.get_u8()? {
            0 => Ok(false),
            1 => Ok(true),
            other => Err(BinaryTlvError::UnknownDiscriminant {
                context: "bool",
                discriminant: u16::from(other),
            }),
        }
    }

    #[inline]
    pub fn get_u16(&mut self) -> Result<u16, BinaryTlvError> {
        let b = self.take(2)?;
        Ok(u16::from_le_bytes([b[0], b[1]]))
    }

    #[inline]
    pub fn get_u32(&mut self) -> Result<u32, BinaryTlvError> {
        let b = self.take(4)?;
        Ok(u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }

    #[inline]
    pub fn get_i32(&mut self) -> Result<i32, BinaryTlvError> {
        let b = self.take(4)?;
        Ok(i32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }

    #[inline]
    pub fn get_u64(&mut self) -> Result<u64, BinaryTlvError> {
        let b = self.take(8)?;
        Ok(u64::from_le_bytes([
            b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
        ]))
    }

    #[inline]
    pub fn get_i64(&mut self) -> Result<i64, BinaryTlvError> {
        let b = self.take(8)?;
        Ok(i64::from_le_bytes([
            b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
        ]))
    }

    #[inline]
    pub fn get_f32(&mut self) -> Result<f32, BinaryTlvError> {
        Ok(f32::from_bits(self.get_u32()?))
    }

    #[inline]
    pub fn get_uuid(&mut self) -> Result<Uuid, BinaryTlvError> {
        let b = self.take(16)?;
        let mut arr = [0u8; 16];
        arr.copy_from_slice(b);
        Ok(Uuid::from_bytes(arr))
    }

    #[inline]
    pub fn get_bytes(&mut self) -> Result<&'a [u8], BinaryTlvError> {
        let len = self.get_u32()? as usize;
        if len > MAX_TLV_FRAME_BYTES {
            return Err(BinaryTlvError::FrameTooLarge(len));
        }
        self.take(len)
    }

    #[inline]
    pub fn get_str_ref(&mut self) -> Result<&'a str, BinaryTlvError> {
        let bytes = self.get_bytes()?;
        std::str::from_utf8(bytes).map_err(|_| BinaryTlvError::InvalidUtf8)
    }

    #[inline]
    pub fn get_string(&mut self) -> Result<String, BinaryTlvError> {
        Ok(self.get_str_ref()?.to_owned())
    }

    #[inline]
    pub fn get_opt_string(&mut self) -> Result<Option<String>, BinaryTlvError> {
        if self.get_bool()? {
            Ok(Some(self.get_string()?))
        } else {
            Ok(None)
        }
    }

    #[inline]
    pub fn get_opt_u32(&mut self) -> Result<Option<u32>, BinaryTlvError> {
        if self.get_bool()? {
            Ok(Some(self.get_u32()?))
        } else {
            Ok(None)
        }
    }

    #[inline]
    pub fn get_opt_i32(&mut self) -> Result<Option<i32>, BinaryTlvError> {
        if self.get_bool()? {
            Ok(Some(self.get_i32()?))
        } else {
            Ok(None)
        }
    }

    #[inline]
    pub fn get_opt_i64(&mut self) -> Result<Option<i64>, BinaryTlvError> {
        if self.get_bool()? {
            Ok(Some(self.get_i64()?))
        } else {
            Ok(None)
        }
    }

    #[inline]
    pub fn get_datetime(&mut self) -> Result<DateTime<Utc>, BinaryTlvError> {
        let secs = self.get_i64()?;
        let nanos = self.get_u32()?;
        Utc.timestamp_opt(secs, nanos)
            .single()
            .ok_or(BinaryTlvError::InvalidTimestamp { secs, nanos })
    }

    pub fn get_checked_count(&mut self) -> Result<usize, BinaryTlvError> {
        let count = self.get_u32()? as usize;
        if count > MAX_COLLECTION_LEN || count > self.remaining() {
            return Err(BinaryTlvError::CollectionTooLarge(count));
        }
        Ok(count)
    }

    pub fn get_string_vec(&mut self) -> Result<Vec<String>, BinaryTlvError> {
        let count = self.get_checked_count()?;
        let mut out = Vec::with_capacity(count.min(64));
        for _ in 0..count {
            out.push(self.get_string()?);
        }
        Ok(out)
    }
}

// ---------------------------------------------------------------------------
// Sub-Type Binary Encoders & Decoders (Lossless, Zero-JSON)
// ---------------------------------------------------------------------------

fn write_provider_kind(w: &mut TlvWriter, p: ProviderKind) {
    let code: u8 = match p {
        ProviderKind::Antigravity => 1,
        ProviderKind::Codex => 2,
        ProviderKind::ClaudeCode => 3,
        ProviderKind::OpenCode => 4,
        ProviderKind::GeminiCli => 5,
        ProviderKind::CursorAgent => 6,
        ProviderKind::Copilot => 7,
        ProviderKind::Goose => 8,
        ProviderKind::Pi => 9,
        ProviderKind::Kimi => 10,
        ProviderKind::Cline => 11,
        ProviderKind::MistralVibe => 12,
        ProviderKind::Augment => 13,
        ProviderKind::Dsh => 14,
        ProviderKind::Acp => 15,
    };
    w.put_u8(code);
}

fn read_provider_kind(r: &mut TlvReader<'_>) -> Result<ProviderKind, BinaryTlvError> {
    match r.get_u8()? {
        1 => Ok(ProviderKind::Antigravity),
        2 => Ok(ProviderKind::Codex),
        3 => Ok(ProviderKind::ClaudeCode),
        4 => Ok(ProviderKind::OpenCode),
        5 => Ok(ProviderKind::GeminiCli),
        6 => Ok(ProviderKind::CursorAgent),
        7 => Ok(ProviderKind::Copilot),
        8 => Ok(ProviderKind::Goose),
        9 => Ok(ProviderKind::Pi),
        10 => Ok(ProviderKind::Kimi),
        11 => Ok(ProviderKind::Cline),
        12 => Ok(ProviderKind::MistralVibe),
        13 => Ok(ProviderKind::Augment),
        14 => Ok(ProviderKind::Dsh),
        15 => Ok(ProviderKind::Acp),
        other => Err(BinaryTlvError::UnknownDiscriminant {
            context: "ProviderKind",
            discriminant: u16::from(other),
        }),
    }
}

fn write_tool_call_status(w: &mut TlvWriter, status: ToolCallStatus) {
    let code: u8 = match status {
        ToolCallStatus::Running => 0,
        ToolCallStatus::Completed => 1,
        ToolCallStatus::Failed => 2,
        ToolCallStatus::Denied => 3,
    };
    w.put_u8(code);
}

fn read_tool_call_status(r: &mut TlvReader<'_>) -> Result<ToolCallStatus, BinaryTlvError> {
    match r.get_u8()? {
        0 => Ok(ToolCallStatus::Running),
        1 => Ok(ToolCallStatus::Completed),
        2 => Ok(ToolCallStatus::Failed),
        3 => Ok(ToolCallStatus::Denied),
        other => Err(BinaryTlvError::UnknownDiscriminant {
            context: "ToolCallStatus",
            discriminant: u16::from(other),
        }),
    }
}

pub fn write_tool_call_detail(w: &mut TlvWriter, detail: &ToolCallDetail) {
    match detail {
        ToolCallDetail::Shell {
            command,
            cwd,
            exit_code,
            output_preview,
        } => {
            w.put_u8(1);
            w.put_str(command);
            w.put_opt_str(cwd.as_deref());
            w.put_opt_i32(*exit_code);
            w.put_opt_str(output_preview.as_deref());
        }
        ToolCallDetail::FileRead {
            path,
            start_line,
            end_line,
        } => {
            w.put_u8(2);
            w.put_str(path);
            w.put_opt_u32(*start_line);
            w.put_opt_u32(*end_line);
        }
        ToolCallDetail::FileEdit { path, unified_diff } => {
            w.put_u8(3);
            w.put_str(path);
            w.put_opt_str(unified_diff.as_deref());
        }
        ToolCallDetail::Search { query, scope } => {
            w.put_u8(4);
            w.put_str(query);
            w.put_opt_str(scope.as_deref());
        }
        ToolCallDetail::Subagent {
            child_agent_id,
            role,
            prompt_preview,
            provider,
            model,
            error_preview,
        } => {
            w.put_u8(5);
            w.put_opt_str(child_agent_id.as_deref());
            w.put_str(role);
            w.put_str(prompt_preview);
            match provider {
                Some(p) => {
                    w.put_u8(1);
                    write_provider_kind(w, *p);
                }
                None => w.put_u8(0),
            }
            w.put_opt_str(model.as_deref());
            w.put_opt_str(error_preview.as_deref());
        }
        ToolCallDetail::Generic {
            tool_name,
            arguments_json,
        } => {
            w.put_u8(6);
            w.put_str(tool_name);
            w.put_str(arguments_json);
        }
    }
}

pub fn read_tool_call_detail(r: &mut TlvReader<'_>) -> Result<ToolCallDetail, BinaryTlvError> {
    match r.get_u8()? {
        1 => Ok(ToolCallDetail::Shell {
            command: r.get_string()?,
            cwd: r.get_opt_string()?,
            exit_code: r.get_opt_i32()?,
            output_preview: r.get_opt_string()?,
        }),
        2 => Ok(ToolCallDetail::FileRead {
            path: r.get_string()?,
            start_line: r.get_opt_u32()?,
            end_line: r.get_opt_u32()?,
        }),
        3 => Ok(ToolCallDetail::FileEdit {
            path: r.get_string()?,
            unified_diff: r.get_opt_string()?,
        }),
        4 => Ok(ToolCallDetail::Search {
            query: r.get_string()?,
            scope: r.get_opt_string()?,
        }),
        5 => {
            let child_agent_id = r.get_opt_string()?;
            let role = r.get_string()?;
            let prompt_preview = r.get_string()?;
            let provider = if r.get_bool()? {
                Some(read_provider_kind(r)?)
            } else {
                None
            };
            let model = r.get_opt_string()?;
            let error_preview = r.get_opt_string()?;
            Ok(ToolCallDetail::Subagent {
                child_agent_id,
                role,
                prompt_preview,
                provider,
                model,
                error_preview,
            })
        }
        6 => Ok(ToolCallDetail::Generic {
            tool_name: r.get_string()?,
            arguments_json: r.get_string()?,
        }),
        other => Err(BinaryTlvError::UnknownDiscriminant {
            context: "ToolCallDetail",
            discriminant: u16::from(other),
        }),
    }
}

fn write_background_task(w: &mut TlvWriter, bg: Option<&BackgroundTaskInfo>) {
    match bg {
        Some(info) => {
            w.put_u8(1);
            w.put_opt_str(info.task_id.as_deref());
            w.put_opt_str(info.label.as_deref());
            w.put_opt_str(info.log_path.as_deref());
        }
        None => w.put_u8(0),
    }
}

fn read_background_task(
    r: &mut TlvReader<'_>,
) -> Result<Option<BackgroundTaskInfo>, BinaryTlvError> {
    if !r.get_bool()? {
        return Ok(None);
    }
    Ok(Some(BackgroundTaskInfo {
        task_id: r.get_opt_string()?,
        label: r.get_opt_string()?,
        log_path: r.get_opt_string()?,
    }))
}

fn write_guardian_assessment(w: &mut TlvWriter, ga: Option<&GuardianAssessment>) {
    match ga {
        Some(a) => {
            w.put_u8(1);
            let risk = match a.risk_level {
                GuardianRiskLevel::Low => 0,
                GuardianRiskLevel::Medium => 1,
                GuardianRiskLevel::High => 2,
                GuardianRiskLevel::Critical => 3,
            };
            let dec = match a.decision {
                GuardianDecision::AutoAllow => 0,
                GuardianDecision::RequireHuman => 1,
                GuardianDecision::AutoDeny => 2,
            };
            w.put_u8(risk);
            w.put_u8(dec);
            w.put_f32(a.confidence);
            w.put_str(&a.classifier_tier);
            w.put_str(&a.reason);
            w.put_str_slice(&a.signals);
            w.put_u64(a.latency_ms);
        }
        None => w.put_u8(0),
    }
}

fn read_guardian_assessment(
    r: &mut TlvReader<'_>,
) -> Result<Option<GuardianAssessment>, BinaryTlvError> {
    if !r.get_bool()? {
        return Ok(None);
    }
    let risk_level = match r.get_u8()? {
        0 => GuardianRiskLevel::Low,
        1 => GuardianRiskLevel::Medium,
        2 => GuardianRiskLevel::High,
        3 => GuardianRiskLevel::Critical,
        other => {
            return Err(BinaryTlvError::UnknownDiscriminant {
                context: "GuardianRiskLevel",
                discriminant: u16::from(other),
            });
        }
    };
    let decision = match r.get_u8()? {
        0 => GuardianDecision::AutoAllow,
        1 => GuardianDecision::RequireHuman,
        2 => GuardianDecision::AutoDeny,
        other => {
            return Err(BinaryTlvError::UnknownDiscriminant {
                context: "GuardianDecision",
                discriminant: u16::from(other),
            });
        }
    };
    Ok(Some(GuardianAssessment {
        risk_level,
        decision,
        confidence: r.get_f32()?,
        classifier_tier: r.get_string()?,
        reason: r.get_string()?,
        signals: r.get_string_vec()?,
        latency_ms: r.get_u64()?,
    }))
}

fn write_plan_approval(w: &mut TlvWriter, pa: Option<&PlanApprovalPayload>) {
    match pa {
        Some(p) => {
            w.put_u8(1);
            w.put_str(&p.plan_markdown);
            w.put_opt_str(p.plan_title.as_deref());
            w.put_opt_str(p.plan_file_path.as_deref());
            w.put_opt_str(p.summary.as_deref());
            w.put_bool(p.plan_file_backed);
            w.put_str_slice(&p.allowed_prompts);
            w.put_opt_str(p.source.as_deref());
        }
        None => w.put_u8(0),
    }
}

fn read_plan_approval(
    r: &mut TlvReader<'_>,
) -> Result<Option<PlanApprovalPayload>, BinaryTlvError> {
    if !r.get_bool()? {
        return Ok(None);
    }
    Ok(Some(PlanApprovalPayload {
        plan_markdown: r.get_string()?,
        plan_title: r.get_opt_string()?,
        plan_file_path: r.get_opt_string()?,
        summary: r.get_opt_string()?,
        plan_file_backed: r.get_bool()?,
        allowed_prompts: r.get_string_vec()?,
        source: r.get_opt_string()?,
    }))
}

fn write_delivery_status(w: &mut TlvWriter, status: AgentMessageDeliveryStatus) {
    let code = match status {
        AgentMessageDeliveryStatus::Queued => 0,
        AgentMessageDeliveryStatus::Dispatched => 1,
        AgentMessageDeliveryStatus::Settled => 2,
        AgentMessageDeliveryStatus::Dropped => 3,
    };
    w.put_u8(code);
}

fn read_delivery_status(
    r: &mut TlvReader<'_>,
) -> Result<AgentMessageDeliveryStatus, BinaryTlvError> {
    match r.get_u8()? {
        0 => Ok(AgentMessageDeliveryStatus::Queued),
        1 => Ok(AgentMessageDeliveryStatus::Dispatched),
        2 => Ok(AgentMessageDeliveryStatus::Settled),
        3 => Ok(AgentMessageDeliveryStatus::Dropped),
        other => Err(BinaryTlvError::UnknownDiscriminant {
            context: "AgentMessageDeliveryStatus",
            discriminant: u16::from(other),
        }),
    }
}

pub fn write_agent_status(w: &mut TlvWriter, status: &AgentStatus) {
    match status {
        AgentStatus::Initializing => w.put_u8(0),
        AgentStatus::Idle => w.put_u8(1),
        AgentStatus::Running { turn_id } => {
            w.put_u8(2);
            w.put_str(turn_id);
        }
        AgentStatus::AutonomousWakeup { turn_id, source } => {
            w.put_u8(3);
            w.put_str(turn_id);
            w.put_str(source);
        }
        AgentStatus::Waiting {
            turn_id,
            waiting_on,
        } => {
            w.put_u8(4);
            w.put_opt_str(turn_id.as_deref());
            w.put_u32(waiting_on.timers);
            w.put_u32(waiting_on.subagents);
            w.put_u32(waiting_on.background_tasks);
            w.put_u32(waiting_on.goals);
        }
        AgentStatus::AwaitingPermission {
            turn_id,
            request_id,
        } => {
            w.put_u8(5);
            w.put_str(turn_id);
            w.put_str(request_id);
        }
        AgentStatus::Error {
            message,
            recoverable,
        } => {
            w.put_u8(6);
            w.put_str(message);
            w.put_bool(*recoverable);
        }
        AgentStatus::Closed => w.put_u8(7),
    }
}

pub fn read_agent_status(r: &mut TlvReader<'_>) -> Result<AgentStatus, BinaryTlvError> {
    match r.get_u8()? {
        0 => Ok(AgentStatus::Initializing),
        1 => Ok(AgentStatus::Idle),
        2 => Ok(AgentStatus::Running {
            turn_id: r.get_string()?,
        }),
        3 => Ok(AgentStatus::AutonomousWakeup {
            turn_id: r.get_string()?,
            source: r.get_string()?,
        }),
        4 => Ok(AgentStatus::Waiting {
            turn_id: r.get_opt_string()?,
            waiting_on: AgentWaitingSummary {
                timers: r.get_u32()?,
                subagents: r.get_u32()?,
                background_tasks: r.get_u32()?,
                goals: r.get_u32()?,
            },
        }),
        5 => Ok(AgentStatus::AwaitingPermission {
            turn_id: r.get_string()?,
            request_id: r.get_string()?,
        }),
        6 => Ok(AgentStatus::Error {
            message: r.get_string()?,
            recoverable: r.get_bool()?,
        }),
        7 => Ok(AgentStatus::Closed),
        other => Err(BinaryTlvError::UnknownDiscriminant {
            context: "AgentStatus",
            discriminant: u16::from(other),
        }),
    }
}

// ---------------------------------------------------------------------------
// `TimelinePayload` <-> `(OrbitRecordKind, flags, metric_a, primary_utf8, aux_tlv)`
// ---------------------------------------------------------------------------

/// Decompose a [`TimelinePayload`] into its flat `OrbitRecordHeaderC` slots (`record_kind`,
/// `aux_codec`, `flags`, `metric_a`, `primary_utf8`, `aux_bytes`) with 100% lossless round-trip
/// fidelity and zero JSON serialization.
pub struct SplitRecordPayload<'a> {
    pub record_kind: OrbitRecordKind,
    pub aux_codec: OrbitAuxCodec,
    pub flags: u32,
    pub metric_a: u32,
    pub primary_utf8: &'a str,
    pub aux_bytes: Vec<u8>,
}

/// Flag bit 0 on `AssistantFull` / `AssistantAppendDelta`: `streaming == true`.
pub const RECORD_FLAG_STREAMING: u32 = 1 << 0;
/// Flag bit 1 on `AssistantAppendDelta`: `is_thinking == true`.
pub const RECORD_FLAG_IS_THINKING: u32 = 1 << 1;
/// Flag bit 2 on `ToolCall`: `metric_a` holds a valid signed `i32` exit code.
pub const RECORD_FLAG_HAS_EXIT_CODE: u32 = 1 << 2;

pub fn split_payload_for_record<'a>(payload: &'a TimelinePayload) -> SplitRecordPayload<'a> {
    match payload {
        TimelinePayload::UserPrompt {
            message_id,
            text,
            badges,
        } => {
            if badges.is_empty() {
                SplitRecordPayload {
                    record_kind: OrbitRecordKind::UserPrompt,
                    aux_codec: OrbitAuxCodec::RawUtf8,
                    flags: 0,
                    metric_a: 0,
                    primary_utf8: text,
                    aux_bytes: message_id.as_bytes().to_vec(),
                }
            } else {
                let mut w = TlvWriter::with_capacity(64 + badges.len() * 32);
                w.put_str(message_id);
                w.put_u32(badges.len() as u32);
                for b in badges {
                    w.put_str(&b.kind);
                    w.put_str(&b.label);
                    w.put_opt_str(b.path.as_deref());
                }
                SplitRecordPayload {
                    record_kind: OrbitRecordKind::UserPrompt,
                    aux_codec: OrbitAuxCodec::TlvStructured,
                    flags: 0,
                    metric_a: badges.len() as u32,
                    primary_utf8: text,
                    aux_bytes: w.into_vec(),
                }
            }
        }
        TimelinePayload::AssistantThinking { item_id, text } => SplitRecordPayload {
            record_kind: OrbitRecordKind::AssistantThinking,
            aux_codec: OrbitAuxCodec::RawUtf8,
            flags: 0,
            metric_a: 0,
            primary_utf8: text,
            aux_bytes: item_id.as_bytes().to_vec(),
        },
        TimelinePayload::AssistantMessage {
            item_id,
            text,
            streaming,
        } => SplitRecordPayload {
            record_kind: OrbitRecordKind::AssistantFull,
            aux_codec: OrbitAuxCodec::RawUtf8,
            flags: if *streaming { RECORD_FLAG_STREAMING } else { 0 },
            metric_a: 0,
            primary_utf8: text,
            aux_bytes: item_id.as_bytes().to_vec(),
        },
        TimelinePayload::ToolCall {
            call_id,
            status,
            detail,
            background_task,
        } => {
            let status_bits: u32 = match status {
                ToolCallStatus::Running => 0,
                ToolCallStatus::Completed => 1,
                ToolCallStatus::Failed => 2,
                ToolCallStatus::Denied => 3,
            };
            let mut flags = status_bits << 8;
            let mut metric_a = 0u32;
            if let ToolCallDetail::Shell {
                exit_code: Some(code),
                ..
            } = detail
            {
                flags |= RECORD_FLAG_HAS_EXIT_CODE;
                metric_a = *code as u32;
            }
            let primary = match detail {
                ToolCallDetail::Shell { command, .. } => command.as_str(),
                ToolCallDetail::FileRead { path, .. } | ToolCallDetail::FileEdit { path, .. } => {
                    path.as_str()
                }
                ToolCallDetail::Search { query, .. } => query.as_str(),
                ToolCallDetail::Subagent { role, .. } => role.as_str(),
                ToolCallDetail::Generic { tool_name, .. } => tool_name.as_str(),
            };
            let mut w = TlvWriter::with_capacity(128);
            w.put_str(call_id);
            write_tool_call_status(&mut w, *status);
            write_tool_call_detail(&mut w, detail);
            write_background_task(&mut w, background_task.as_ref());
            SplitRecordPayload {
                record_kind: OrbitRecordKind::ToolCall,
                aux_codec: OrbitAuxCodec::TlvStructured,
                flags,
                metric_a,
                primary_utf8: primary,
                aux_bytes: w.into_vec(),
            }
        }
        TimelinePayload::PermissionRequest {
            request_id,
            title,
            detail,
            allowed_decisions,
            guardian_assessment,
            plan_approval,
        } => {
            let mut w = TlvWriter::with_capacity(192);
            w.put_str(request_id);
            write_tool_call_detail(&mut w, detail);
            w.put_str_slice(allowed_decisions);
            write_guardian_assessment(&mut w, guardian_assessment.as_ref());
            write_plan_approval(&mut w, plan_approval.as_ref());
            SplitRecordPayload {
                record_kind: OrbitRecordKind::PermissionRequest,
                aux_codec: OrbitAuxCodec::TlvStructured,
                flags: 0,
                metric_a: allowed_decisions.len() as u32,
                primary_utf8: title,
                aux_bytes: w.into_vec(),
            }
        }
        TimelinePayload::PermissionResolved {
            request_id,
            decision,
        } => SplitRecordPayload {
            record_kind: OrbitRecordKind::PermissionResolved,
            aux_codec: OrbitAuxCodec::RawUtf8,
            flags: 0,
            metric_a: 0,
            primary_utf8: decision,
            aux_bytes: request_id.as_bytes().to_vec(),
        },
        TimelinePayload::QuestionRequest {
            request_id,
            questions,
        } => {
            let mut w = TlvWriter::with_capacity(128);
            w.put_u32(questions.len() as u32);
            for q in questions {
                w.put_str(&q.id);
                w.put_opt_str(q.header.as_deref());
                w.put_str(&q.question);
                w.put_str_slice(&q.options);
                w.put_bool(q.is_multi_select);
            }
            SplitRecordPayload {
                record_kind: OrbitRecordKind::QuestionRequest,
                aux_codec: OrbitAuxCodec::TlvStructured,
                flags: 0,
                metric_a: questions.len() as u32,
                primary_utf8: request_id,
                aux_bytes: w.into_vec(),
            }
        }
        TimelinePayload::QuestionResolved {
            request_id,
            answers,
        } => {
            let mut w = TlvWriter::with_capacity(64);
            w.put_u32(answers.len() as u32);
            for group in answers {
                w.put_str_slice(group);
            }
            SplitRecordPayload {
                record_kind: OrbitRecordKind::QuestionResolved,
                aux_codec: OrbitAuxCodec::TlvStructured,
                flags: 0,
                metric_a: answers.len() as u32,
                primary_utf8: request_id,
                aux_bytes: w.into_vec(),
            }
        }
        TimelinePayload::Notice { level, message } => SplitRecordPayload {
            record_kind: OrbitRecordKind::Notice,
            aux_codec: OrbitAuxCodec::RawUtf8,
            flags: 0,
            metric_a: 0,
            primary_utf8: message,
            aux_bytes: level.as_bytes().to_vec(),
        },
        TimelinePayload::AgentMessage {
            message_id,
            kind,
            source_agent_id,
            source_host_id,
            source_title,
            event,
            text,
            permission_context,
            delivery_status,
            delivery_turn_id,
            blocking_turn_id,
            queued_at_ms,
            dispatched_at_ms,
            settled_at_ms,
        } => {
            let mut w = TlvWriter::with_capacity(160);
            w.put_str(message_id);
            let kind_code = match kind {
                AgentMessageKind::DirectMessage => 0,
                AgentMessageKind::FinishNotification => 1,
                AgentMessageKind::Heartbeat => 2,
            };
            w.put_u8(kind_code);
            w.put_opt_str(source_agent_id.as_deref());
            w.put_opt_str(source_host_id.as_deref());
            w.put_opt_str(source_title.as_deref());
            w.put_opt_str(event.as_deref());
            match permission_context {
                Some(pc) => {
                    w.put_u8(1);
                    w.put_str(&pc.agent_id);
                    w.put_opt_str(pc.host_id.as_deref());
                    w.put_str(&pc.request_id);
                    w.put_str(&pc.title);
                    write_tool_call_detail(&mut w, &pc.detail);
                    w.put_str_slice(&pc.allowed_decisions);
                }
                None => w.put_u8(0),
            }
            match delivery_status {
                Some(ds) => {
                    w.put_u8(1);
                    write_delivery_status(&mut w, *ds);
                }
                None => w.put_u8(0),
            }
            w.put_opt_str(delivery_turn_id.as_deref());
            w.put_opt_str(blocking_turn_id.as_deref());
            w.put_opt_i64(*queued_at_ms);
            w.put_opt_i64(*dispatched_at_ms);
            w.put_opt_i64(*settled_at_ms);
            SplitRecordPayload {
                record_kind: OrbitRecordKind::AgentMessage,
                aux_codec: OrbitAuxCodec::TlvStructured,
                flags: u32::from(kind_code),
                metric_a: 0,
                primary_utf8: text,
                aux_bytes: w.into_vec(),
            }
        }
        TimelinePayload::AgentMessageDeliveryUpdated {
            message_id,
            status,
            delivery_turn_id,
            blocking_turn_id,
            timestamp_ms,
        } => {
            let mut w = TlvWriter::with_capacity(64);
            write_delivery_status(&mut w, *status);
            w.put_opt_str(delivery_turn_id.as_deref());
            w.put_opt_str(blocking_turn_id.as_deref());
            w.put_i64(*timestamp_ms);
            SplitRecordPayload {
                record_kind: OrbitRecordKind::AgentMessageDeliveryUpdated,
                aux_codec: OrbitAuxCodec::TlvStructured,
                flags: 0,
                metric_a: 0,
                primary_utf8: message_id,
                aux_bytes: w.into_vec(),
            }
        }
        TimelinePayload::StatusChanged { status } => {
            let mut w = TlvWriter::with_capacity(32);
            write_agent_status(&mut w, status);
            SplitRecordPayload {
                record_kind: OrbitRecordKind::StatusChanged,
                aux_codec: OrbitAuxCodec::TlvStructured,
                flags: 0,
                metric_a: 0,
                primary_utf8: "",
                aux_bytes: w.into_vec(),
            }
        }
    }
}

/// Reconstruct a full [`TimelinePayload`] losslessly from its flat `OrbitRecordHeaderC` slots.
pub fn reconstruct_payload_from_record(
    record_kind: OrbitRecordKind,
    aux_codec: OrbitAuxCodec,
    flags: u32,
    primary_utf8: &str,
    aux_bytes: &[u8],
) -> Result<TimelinePayload, BinaryTlvError> {
    let raw_aux_str = || {
        if aux_codec != OrbitAuxCodec::RawUtf8 {
            return Err(BinaryTlvError::UnknownDiscriminant {
                context: "OrbitAuxCodec(expected RawUtf8)",
                discriminant: aux_codec as u16,
            });
        }
        std::str::from_utf8(aux_bytes).map_err(|_| BinaryTlvError::InvalidUtf8)
    };
    let require_tlv = || {
        if aux_codec != OrbitAuxCodec::TlvStructured {
            return Err(BinaryTlvError::UnknownDiscriminant {
                context: "OrbitAuxCodec(expected TlvStructured)",
                discriminant: aux_codec as u16,
            });
        }
        Ok(TlvReader::new(aux_bytes))
    };
    let ensure_eof = |r: &TlvReader<'_>| {
        if !r.is_empty() {
            Err(BinaryTlvError::TrailingBytes)
        } else {
            Ok(())
        }
    };
    match record_kind {
        OrbitRecordKind::UserPrompt => {
            if aux_codec == OrbitAuxCodec::RawUtf8 {
                Ok(TimelinePayload::UserPrompt {
                    message_id: raw_aux_str()?.to_owned(),
                    text: primary_utf8.to_owned(),
                    badges: Vec::new(),
                })
            } else {
                let mut r = require_tlv()?;
                let message_id = r.get_string()?;
                let count = r.get_checked_count()?;
                let mut badges = Vec::with_capacity(count.min(32));
                for _ in 0..count {
                    badges.push(PromptBadge {
                        kind: r.get_string()?,
                        label: r.get_string()?,
                        path: r.get_opt_string()?,
                    });
                }
                ensure_eof(&r)?;
                Ok(TimelinePayload::UserPrompt {
                    message_id,
                    text: primary_utf8.to_owned(),
                    badges,
                })
            }
        }
        OrbitRecordKind::AssistantThinking => Ok(TimelinePayload::AssistantThinking {
            item_id: raw_aux_str()?.to_owned(),
            text: primary_utf8.to_owned(),
        }),
        OrbitRecordKind::AssistantFull => Ok(TimelinePayload::AssistantMessage {
            item_id: raw_aux_str()?.to_owned(),
            text: primary_utf8.to_owned(),
            streaming: (flags & RECORD_FLAG_STREAMING) != 0,
        }),
        OrbitRecordKind::ToolCall => {
            let mut r = require_tlv()?;
            let out = TimelinePayload::ToolCall {
                call_id: r.get_string()?,
                status: read_tool_call_status(&mut r)?,
                detail: read_tool_call_detail(&mut r)?,
                background_task: read_background_task(&mut r)?,
            };
            ensure_eof(&r)?;
            Ok(out)
        }
        OrbitRecordKind::PermissionRequest => {
            let mut r = require_tlv()?;
            let out = TimelinePayload::PermissionRequest {
                request_id: r.get_string()?,
                title: primary_utf8.to_owned(),
                detail: read_tool_call_detail(&mut r)?,
                allowed_decisions: r.get_string_vec()?,
                guardian_assessment: read_guardian_assessment(&mut r)?,
                plan_approval: read_plan_approval(&mut r)?,
            };
            ensure_eof(&r)?;
            Ok(out)
        }
        OrbitRecordKind::PermissionResolved => Ok(TimelinePayload::PermissionResolved {
            request_id: raw_aux_str()?.to_owned(),
            decision: primary_utf8.to_owned(),
        }),
        OrbitRecordKind::QuestionRequest => {
            let mut r = require_tlv()?;
            let count = r.get_checked_count()?;
            let mut questions = Vec::with_capacity(count.min(16));
            for _ in 0..count {
                questions.push(QuestionItem {
                    id: r.get_string()?,
                    header: r.get_opt_string()?,
                    question: r.get_string()?,
                    options: r.get_string_vec()?,
                    is_multi_select: r.get_bool()?,
                });
            }
            ensure_eof(&r)?;
            Ok(TimelinePayload::QuestionRequest {
                request_id: primary_utf8.to_owned(),
                questions,
            })
        }
        OrbitRecordKind::QuestionResolved => {
            let mut r = require_tlv()?;
            let count = r.get_checked_count()?;
            let mut answers = Vec::with_capacity(count.min(16));
            for _ in 0..count {
                answers.push(r.get_string_vec()?);
            }
            ensure_eof(&r)?;
            Ok(TimelinePayload::QuestionResolved {
                request_id: primary_utf8.to_owned(),
                answers,
            })
        }
        OrbitRecordKind::Notice => Ok(TimelinePayload::Notice {
            level: raw_aux_str()?.to_owned(),
            message: primary_utf8.to_owned(),
        }),
        OrbitRecordKind::AgentMessage => {
            let mut r = require_tlv()?;
            let message_id = r.get_string()?;
            let kind = match r.get_u8()? {
                0 => AgentMessageKind::DirectMessage,
                1 => AgentMessageKind::FinishNotification,
                2 => AgentMessageKind::Heartbeat,
                other => {
                    return Err(BinaryTlvError::UnknownDiscriminant {
                        context: "AgentMessageKind",
                        discriminant: u16::from(other),
                    });
                }
            };
            let source_agent_id = r.get_opt_string()?;
            let source_host_id = r.get_opt_string()?;
            let source_title = r.get_opt_string()?;
            let event = r.get_opt_string()?;
            let permission_context = if r.get_bool()? {
                Some(PermissionCheckpointRef {
                    agent_id: r.get_string()?,
                    host_id: r.get_opt_string()?,
                    request_id: r.get_string()?,
                    title: r.get_string()?,
                    detail: read_tool_call_detail(&mut r)?,
                    allowed_decisions: r.get_string_vec()?,
                })
            } else {
                None
            };
            let delivery_status = if r.get_bool()? {
                Some(read_delivery_status(&mut r)?)
            } else {
                None
            };
            let out = TimelinePayload::AgentMessage {
                message_id,
                kind,
                source_agent_id,
                source_host_id,
                source_title,
                event,
                text: primary_utf8.to_owned(),
                permission_context,
                delivery_status,
                delivery_turn_id: r.get_opt_string()?,
                blocking_turn_id: r.get_opt_string()?,
                queued_at_ms: r.get_opt_i64()?,
                dispatched_at_ms: r.get_opt_i64()?,
                settled_at_ms: r.get_opt_i64()?,
            };
            ensure_eof(&r)?;
            Ok(out)
        }
        OrbitRecordKind::AgentMessageDeliveryUpdated => {
            let mut r = require_tlv()?;
            let out = TimelinePayload::AgentMessageDeliveryUpdated {
                message_id: primary_utf8.to_owned(),
                status: read_delivery_status(&mut r)?,
                delivery_turn_id: r.get_opt_string()?,
                blocking_turn_id: r.get_opt_string()?,
                timestamp_ms: r.get_i64()?,
            };
            ensure_eof(&r)?;
            Ok(out)
        }
        OrbitRecordKind::StatusChanged => {
            let mut r = require_tlv()?;
            let out = TimelinePayload::StatusChanged {
                status: read_agent_status(&mut r)?,
            };
            ensure_eof(&r)?;
            Ok(out)
        }
        OrbitRecordKind::AssistantAppendDelta | OrbitRecordKind::StepGroupBoundary => {
            Err(BinaryTlvError::UnknownDiscriminant {
                context: "TimelinePayload(non-standalone record kind)",
                discriminant: record_kind as u16,
            })
        }
    }
}

// ---------------------------------------------------------------------------
// Full `TimelineEvent` & `TimelineBinaryFrame` Wire Codec (`orbit-os-ipc`)
// ---------------------------------------------------------------------------

pub fn write_timeline_payload(w: &mut TlvWriter, payload: &TimelinePayload) {
    let split = split_payload_for_record(payload);
    w.put_u16(split.record_kind as u16);
    w.put_u16(split.aux_codec as u16);
    w.put_u32(split.flags);
    w.put_str(split.primary_utf8);
    w.put_bytes(&split.aux_bytes);
}

pub fn read_timeline_payload(r: &mut TlvReader<'_>) -> Result<TimelinePayload, BinaryTlvError> {
    let kind_raw = r.get_u16()?;
    let codec_raw = r.get_u16()?;
    let flags = r.get_u32()?;
    let primary = r.get_str_ref()?;
    let aux = r.get_bytes()?;
    let kind = OrbitRecordKind::from_u16(kind_raw).ok_or(BinaryTlvError::UnknownDiscriminant {
        context: "OrbitRecordKind",
        discriminant: kind_raw,
    })?;
    let codec = OrbitAuxCodec::from_u16(codec_raw).ok_or(BinaryTlvError::UnknownDiscriminant {
        context: "OrbitAuxCodec",
        discriminant: codec_raw,
    })?;
    reconstruct_payload_from_record(kind, codec, flags, primary, aux)
}

pub fn write_timeline_event(w: &mut TlvWriter, ev: &TimelineEvent) {
    w.put_u64(ev.seq);
    w.put_u32(ev.epoch);
    w.put_str(&ev.agent_id);
    w.put_opt_str(ev.turn_id.as_deref());
    w.put_datetime(ev.timestamp);
    write_timeline_payload(w, &ev.payload);
}

pub fn read_timeline_event(r: &mut TlvReader<'_>) -> Result<TimelineEvent, BinaryTlvError> {
    Ok(TimelineEvent {
        seq: r.get_u64()?,
        epoch: r.get_u32()?,
        agent_id: r.get_string()?,
        turn_id: r.get_opt_string()?,
        timestamp: r.get_datetime()?,
        payload: read_timeline_payload(r)?,
    })
}

fn write_subagent_event(w: &mut TlvWriter, ev: &ProviderSubagentEvent) {
    w.put_u64(ev.seq);
    w.put_str(&ev.parent_agent_id);
    w.put_str(&ev.subagent_id);
    w.put_datetime(ev.timestamp);
    write_timeline_payload(w, &ev.payload);
}

fn read_subagent_event(r: &mut TlvReader<'_>) -> Result<ProviderSubagentEvent, BinaryTlvError> {
    Ok(ProviderSubagentEvent {
        seq: r.get_u64()?,
        parent_agent_id: r.get_string()?,
        subagent_id: r.get_string()?,
        timestamp: r.get_datetime()?,
        payload: read_timeline_payload(r)?,
    })
}

impl TimelineBinaryFrame {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = TlvWriter::with_capacity(256);
        w.buf.extend_from_slice(&TIMELINE_TLV_MAGIC);
        w.put_u8(TIMELINE_TLV_VERSION);
        match self {
            Self::TimelineLive(ev) => {
                w.put_u8(1);
                write_timeline_event(&mut w, ev);
            }
            Self::TimelineAppendDelta(delta) => {
                w.put_u8(2);
                w.put_u64(delta.seq);
                w.put_u32(delta.epoch);
                w.put_str(&delta.agent_id);
                w.put_opt_str(delta.turn_id.as_deref());
                w.put_i64(delta.timestamp_ms);
                w.put_str(&delta.item_id);
                w.put_bool(delta.is_thinking);
                w.put_bool(delta.streaming);
                w.put_u32(delta.append_utf8_offset);
                w.put_str(&delta.delta_utf8);
            }
            Self::TimelineCatchup {
                request_id,
                agent_id,
                events,
                has_more,
                has_older_history,
                outline_prompts,
            } => {
                w.put_u8(3);
                w.put_uuid(*request_id);
                w.put_str(agent_id);
                w.put_u32(events.len() as u32);
                for ev in events {
                    write_timeline_event(&mut w, ev);
                }
                w.put_bool(*has_more);
                w.put_bool(*has_older_history);
                w.put_u32(outline_prompts.len() as u32);
                for op in outline_prompts {
                    w.put_u64(op.seq);
                    w.put_str(&op.preview);
                }
            }
            Self::TimelineHistoryPage {
                request_id,
                agent_id,
                events,
                has_more_older,
            } => {
                w.put_u8(4);
                w.put_uuid(*request_id);
                w.put_str(agent_id);
                w.put_u32(events.len() as u32);
                for ev in events {
                    write_timeline_event(&mut w, ev);
                }
                w.put_bool(*has_more_older);
            }
            Self::ProviderSubagentTimelineLive(ev) => {
                w.put_u8(5);
                write_subagent_event(&mut w, ev);
            }
            Self::ProviderSubagentTimelineCatchup {
                request_id,
                parent_agent_id,
                subagent_id,
                events,
                has_more,
                page,
            } => {
                w.put_u8(6);
                w.put_uuid(*request_id);
                w.put_str(parent_agent_id);
                w.put_str(subagent_id);
                w.put_u32(events.len() as u32);
                for ev in events {
                    write_subagent_event(&mut w, ev);
                }
                w.put_bool(*has_more);
                match page {
                    Some(cursor) => {
                        w.put_u8(1);
                        w.put_u64(cursor.since_seq);
                        w.put_u64(cursor.after_seq);
                    }
                    None => w.put_u8(0),
                }
            }
        }
        w.into_vec()
    }

    /// Zero-clone borrowed encoder for `TimelineLive`.
    pub fn encode_timeline_live_ref(ev: &TimelineEvent) -> Vec<u8> {
        let mut w = TlvWriter::with_capacity(256);
        w.buf.extend_from_slice(&TIMELINE_TLV_MAGIC);
        w.put_u8(TIMELINE_TLV_VERSION);
        w.put_u8(1);
        write_timeline_event(&mut w, ev);
        w.into_vec()
    }

    /// Zero-clone borrowed encoder for `TimelineCatchup`.
    pub fn encode_timeline_catchup_ref(
        request_id: Uuid,
        agent_id: &str,
        events: &[TimelineEvent],
        has_more: bool,
        has_older_history: bool,
        outline_prompts: &[TimelineOutlinePrompt],
    ) -> Vec<u8> {
        let mut w = TlvWriter::with_capacity(256 + events.len().saturating_mul(128));
        w.buf.extend_from_slice(&TIMELINE_TLV_MAGIC);
        w.put_u8(TIMELINE_TLV_VERSION);
        w.put_u8(3);
        w.put_uuid(request_id);
        w.put_str(agent_id);
        w.put_u32(events.len() as u32);
        for ev in events {
            write_timeline_event(&mut w, ev);
        }
        w.put_bool(has_more);
        w.put_bool(has_older_history);
        w.put_u32(outline_prompts.len() as u32);
        for op in outline_prompts {
            w.put_u64(op.seq);
            w.put_str(&op.preview);
        }
        w.into_vec()
    }

    /// Zero-clone borrowed encoder for `TimelineHistoryPage`.
    pub fn encode_timeline_history_page_ref(
        request_id: Uuid,
        agent_id: &str,
        events: &[TimelineEvent],
        has_more_older: bool,
    ) -> Vec<u8> {
        let mut w = TlvWriter::with_capacity(256 + events.len().saturating_mul(128));
        w.buf.extend_from_slice(&TIMELINE_TLV_MAGIC);
        w.put_u8(TIMELINE_TLV_VERSION);
        w.put_u8(4);
        w.put_uuid(request_id);
        w.put_str(agent_id);
        w.put_u32(events.len() as u32);
        for ev in events {
            write_timeline_event(&mut w, ev);
        }
        w.put_bool(has_more_older);
        w.into_vec()
    }

    /// Zero-clone borrowed encoder for `ProviderSubagentTimelineLive`.
    pub fn encode_subagent_live_ref(ev: &ProviderSubagentEvent) -> Vec<u8> {
        let mut w = TlvWriter::with_capacity(256);
        w.buf.extend_from_slice(&TIMELINE_TLV_MAGIC);
        w.put_u8(TIMELINE_TLV_VERSION);
        w.put_u8(5);
        write_subagent_event(&mut w, ev);
        w.into_vec()
    }

    /// Zero-clone borrowed encoder for `ProviderSubagentTimelineCatchup`.
    pub fn encode_subagent_catchup_ref(
        request_id: Uuid,
        parent_agent_id: &str,
        subagent_id: &str,
        events: &[ProviderSubagentEvent],
        has_more: bool,
        page: Option<ProviderSubagentPageCursor>,
    ) -> Vec<u8> {
        let mut w = TlvWriter::with_capacity(256 + events.len().saturating_mul(128));
        w.buf.extend_from_slice(&TIMELINE_TLV_MAGIC);
        w.put_u8(TIMELINE_TLV_VERSION);
        w.put_u8(6);
        w.put_uuid(request_id);
        w.put_str(parent_agent_id);
        w.put_str(subagent_id);
        w.put_u32(events.len() as u32);
        for ev in events {
            write_subagent_event(&mut w, ev);
        }
        w.put_bool(has_more);
        match page {
            Some(cursor) => {
                w.put_u8(1);
                w.put_u64(cursor.since_seq);
                w.put_u64(cursor.after_seq);
            }
            None => w.put_u8(0),
        }
        w.into_vec()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, BinaryTlvError> {
        if bytes.len() > MAX_TLV_FRAME_BYTES {
            return Err(BinaryTlvError::FrameTooLarge(bytes.len()));
        }
        let mut r = TlvReader::new(bytes);
        let magic = r.take(4)?;
        let version = r.get_u8()?;
        if magic != TIMELINE_TLV_MAGIC || version != TIMELINE_TLV_VERSION {
            return Err(BinaryTlvError::InvalidHeader);
        }
        let frame = match r.get_u8()? {
            1 => Self::TimelineLive(read_timeline_event(&mut r)?),
            2 => Self::TimelineAppendDelta(AssistantAppendDelta {
                seq: r.get_u64()?,
                epoch: r.get_u32()?,
                agent_id: r.get_string()?,
                turn_id: r.get_opt_string()?,
                timestamp_ms: r.get_i64()?,
                item_id: r.get_string()?,
                is_thinking: r.get_bool()?,
                streaming: r.get_bool()?,
                append_utf8_offset: r.get_u32()?,
                delta_utf8: r.get_string()?,
            }),
            3 => {
                let request_id = r.get_uuid()?;
                let agent_id = r.get_string()?;
                let ev_count = r.get_checked_count()?;
                let mut events = Vec::with_capacity(ev_count.min(256));
                for _ in 0..ev_count {
                    events.push(read_timeline_event(&mut r)?);
                }
                let has_more = r.get_bool()?;
                let has_older_history = r.get_bool()?;
                let op_count = r.get_checked_count()?;
                let mut outline_prompts = Vec::with_capacity(op_count.min(128));
                for _ in 0..op_count {
                    outline_prompts.push(TimelineOutlinePrompt {
                        seq: r.get_u64()?,
                        preview: r.get_string()?,
                    });
                }
                Self::TimelineCatchup {
                    request_id,
                    agent_id,
                    events,
                    has_more,
                    has_older_history,
                    outline_prompts,
                }
            }
            4 => {
                let request_id = r.get_uuid()?;
                let agent_id = r.get_string()?;
                let ev_count = r.get_checked_count()?;
                let mut events = Vec::with_capacity(ev_count.min(256));
                for _ in 0..ev_count {
                    events.push(read_timeline_event(&mut r)?);
                }
                let has_more_older = r.get_bool()?;
                Self::TimelineHistoryPage {
                    request_id,
                    agent_id,
                    events,
                    has_more_older,
                }
            }
            5 => Self::ProviderSubagentTimelineLive(read_subagent_event(&mut r)?),
            6 => {
                let request_id = r.get_uuid()?;
                let parent_agent_id = r.get_string()?;
                let subagent_id = r.get_string()?;
                let ev_count = r.get_checked_count()?;
                let mut events = Vec::with_capacity(ev_count.min(256));
                for _ in 0..ev_count {
                    events.push(read_subagent_event(&mut r)?);
                }
                let has_more = r.get_bool()?;
                let page = if r.get_bool()? {
                    Some(ProviderSubagentPageCursor {
                        since_seq: r.get_u64()?,
                        after_seq: r.get_u64()?,
                    })
                } else {
                    None
                };
                Self::ProviderSubagentTimelineCatchup {
                    request_id,
                    parent_agent_id,
                    subagent_id,
                    events,
                    has_more,
                    page,
                }
            }
            other => {
                return Err(BinaryTlvError::UnknownDiscriminant {
                    context: "TimelineBinaryFrame",
                    discriminant: u16::from(other),
                });
            }
        };
        if !r.is_empty() {
            return Err(BinaryTlvError::TrailingBytes);
        }
        Ok(frame)
    }

    /// Convert a decoded [`TimelineBinaryFrame`] back into its canonical [`crate::WireMessage`]
    /// for seamless delivery into existing `OrbitAppCore` / `OrbitEngine` inbound state machines.
    pub fn into_wire_message(self) -> Option<crate::WireMessage> {
        match self {
            Self::TimelineLive(ev) => Some(crate::WireMessage::TimelineLive {
                event: Box::new(ev),
            }),
            Self::TimelineAppendDelta(_) => None,
            Self::TimelineCatchup {
                request_id,
                agent_id,
                events,
                has_more,
                has_older_history,
                outline_prompts,
            } => Some(crate::WireMessage::TimelineCatchup {
                request_id,
                agent_id,
                events,
                has_more,
                has_older_history,
                outline_prompts,
            }),
            Self::TimelineHistoryPage {
                request_id,
                agent_id,
                events,
                has_more_older,
            } => Some(crate::WireMessage::TimelineHistoryPage {
                request_id,
                agent_id,
                events,
                has_more_older,
            }),
            Self::ProviderSubagentTimelineLive(ev) => {
                Some(crate::WireMessage::ProviderSubagentTimelineLive {
                    event: Box::new(ev),
                })
            }
            Self::ProviderSubagentTimelineCatchup {
                request_id,
                parent_agent_id,
                subagent_id,
                events,
                has_more,
                page,
            } => Some(crate::WireMessage::ProviderSubagentTimelineCatchup {
                request_id,
                parent_agent_id,
                subagent_id,
                events,
                has_more,
                page,
            }),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_all_12_timeline_events() -> Vec<TimelineEvent> {
        let ts = Utc
            .timestamp_opt(1_770_000_123, 456_789_012)
            .single()
            .expect("valid timestamp");
        let payloads = vec![
            TimelinePayload::UserPrompt {
                message_id: "msg_u1".into(),
                text: "Hello Native v3 🚀 你好".into(),
                badges: vec![PromptBadge {
                    kind: "file".into(),
                    label: "abi.rs".into(),
                    path: Some("crates/orbit-ffi-c/src/abi.rs".into()),
                }],
            },
            TimelinePayload::AssistantThinking {
                item_id: "th_1".into(),
                text: "Checking cache-line alignment and UTF-16 surrogate offsets...".into(),
            },
            TimelinePayload::AssistantMessage {
                item_id: "am_1".into(),
                text: "Here is the verified 64-byte `OrbitRecordHeaderC`.".into(),
                streaming: true,
            },
            TimelinePayload::ToolCall {
                call_id: "call_sh".into(),
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::Shell {
                    command: "cargo test --workspace".into(),
                    cwd: Some("/home/ec2-user/Code/orbit".into()),
                    exit_code: Some(0),
                    output_preview: Some("test result: ok.".into()),
                },
                background_task: Some(BackgroundTaskInfo {
                    task_id: Some("bg_9".into()),
                    label: Some("Workspace test".into()),
                    log_path: Some("/tmp/bg_9.log".into()),
                }),
            },
            TimelinePayload::PermissionRequest {
                request_id: "perm_1".into(),
                title: "Approve implementation plan".into(),
                detail: ToolCallDetail::Subagent {
                    child_agent_id: Some("ag_child".into()),
                    role: "Reviewer".into(),
                    prompt_preview: "Audit ABI".into(),
                    provider: Some(ProviderKind::ClaudeCode),
                    model: Some("claude-opus-5-5".into()),
                    error_preview: None,
                },
                allowed_decisions: vec!["allow_once".into(), "deny".into()],
                guardian_assessment: Some(GuardianAssessment {
                    risk_level: GuardianRiskLevel::Medium,
                    decision: GuardianDecision::RequireHuman,
                    confidence: 0.92,
                    classifier_tier: "llm_tier2".into(),
                    reason: "Spawns child reviewer".into(),
                    signals: vec!["subagent_spawn".into()],
                    latency_ms: 42,
                }),
                plan_approval: Some(PlanApprovalPayload {
                    plan_markdown: "# Plan\n- Step 1".into(),
                    plan_title: Some("Plan".into()),
                    plan_file_path: Some("/tmp/plan.md".into()),
                    summary: Some("Ready".into()),
                    plan_file_backed: true,
                    allowed_prompts: vec!["cargo test".into()],
                    source: Some("antigravity_plan".into()),
                }),
            },
            TimelinePayload::PermissionResolved {
                request_id: "perm_1".into(),
                decision: "allow_once".into(),
            },
            TimelinePayload::QuestionRequest {
                request_id: "q_1".into(),
                questions: vec![QuestionItem {
                    id: "target".into(),
                    header: Some("Platform".into()),
                    question: "Select target".into(),
                    options: vec!["macOS".into(), "Windows".into()],
                    is_multi_select: true,
                }],
            },
            TimelinePayload::QuestionResolved {
                request_id: "q_1".into(),
                answers: vec![vec!["macOS".into(), "Windows".into()]],
            },
            TimelinePayload::Notice {
                level: "info".into(),
                message: "Local binary IPC connected".into(),
            },
            TimelinePayload::AgentMessage {
                message_id: "am_peer_1".into(),
                kind: AgentMessageKind::FinishNotification,
                source_agent_id: Some("ag_worker".into()),
                source_host_id: Some("host_mac".into()),
                source_title: Some("Mac Verifier".into()),
                event: Some("finished".into()),
                text: "All 52 Swift tests green.".into(),
                permission_context: Some(PermissionCheckpointRef {
                    agent_id: "ag_worker".into(),
                    host_id: Some("host_mac".into()),
                    request_id: "perm_sub".into(),
                    title: "Run xcodebuild".into(),
                    detail: ToolCallDetail::FileEdit {
                        path: "Package.swift".into(),
                        unified_diff: Some("@@ -1 +1 @@".into()),
                    },
                    allowed_decisions: vec!["allow".into()],
                }),
                delivery_status: Some(AgentMessageDeliveryStatus::Settled),
                delivery_turn_id: Some("turn_7".into()),
                blocking_turn_id: Some("turn_6".into()),
                queued_at_ms: Some(100),
                dispatched_at_ms: Some(120),
                settled_at_ms: Some(250),
            },
            TimelinePayload::AgentMessageDeliveryUpdated {
                message_id: "msg_u1".into(),
                status: AgentMessageDeliveryStatus::Dispatched,
                delivery_turn_id: Some("turn_7".into()),
                blocking_turn_id: None,
                timestamp_ms: 1_770_000_200_000,
            },
            TimelinePayload::StatusChanged {
                status: AgentStatus::Waiting {
                    turn_id: Some("turn_7".into()),
                    waiting_on: AgentWaitingSummary {
                        timers: 1,
                        subagents: 2,
                        background_tasks: 0,
                        goals: 1,
                    },
                },
            },
        ];

        payloads
            .into_iter()
            .enumerate()
            .map(|(i, payload)| TimelineEvent {
                seq: (i as u64) + 1,
                epoch: 3,
                agent_id: "ag_test".into(),
                turn_id: Some(format!("turn_{}", i / 3)),
                timestamp: ts,
                payload,
            })
            .collect()
    }

    #[test]
    fn all_12_timeline_payload_variants_roundtrip_losslessly_with_zero_json() {
        let events = sample_all_12_timeline_events();
        assert_eq!(events.len(), 12);

        // 1. Verify per-record split (`OrbitRecordHeaderC` slots) roundtrip
        for ev in &events {
            let split = split_payload_for_record(&ev.payload);
            let restored = reconstruct_payload_from_record(
                split.record_kind,
                split.aux_codec,
                split.flags,
                split.primary_utf8,
                &split.aux_bytes,
            )
            .expect("reconstruct payload");
            assert_eq!(
                serde_json::to_value(&ev.payload).expect("orig json"),
                serde_json::to_value(&restored).expect("restored json"),
                "lossless mismatch for seq {}",
                ev.seq
            );
        }

        // 2. Verify full `TimelineBinaryFrame::TimelineCatchup` roundtrip
        let req_id = Uuid::new_v4();
        let frame = TimelineBinaryFrame::TimelineCatchup {
            request_id: req_id,
            agent_id: "ag_test".into(),
            events: events.clone(),
            has_more: false,
            has_older_history: true,
            outline_prompts: vec![TimelineOutlinePrompt {
                seq: 1,
                preview: "Hello Native v3".into(),
            }],
        };
        let encoded = frame.encode();
        let decoded = TimelineBinaryFrame::decode(&encoded).expect("decode catchup");
        let Some(crate::WireMessage::TimelineCatchup {
            request_id,
            agent_id,
            events: dec_events,
            has_more,
            has_older_history,
            outline_prompts,
        }) = decoded.into_wire_message()
        else {
            panic!("expected TimelineCatchup");
        };
        assert_eq!(request_id, req_id);
        assert_eq!(agent_id, "ag_test");
        assert!(!has_more);
        assert!(has_older_history);
        assert_eq!(outline_prompts.len(), 1);
        assert_eq!(
            serde_json::to_value(&events).expect("orig events"),
            serde_json::to_value(&dec_events).expect("decoded events")
        );
    }

    #[test]
    fn append_delta_and_malformed_tlv_inputs_fail_closed() {
        let delta = TimelineBinaryFrame::TimelineAppendDelta(AssistantAppendDelta {
            seq: 99,
            epoch: 1,
            agent_id: "ag_stream".into(),
            turn_id: Some("t1".into()),
            timestamp_ms: 1_770_000_000_000,
            item_id: "am_99".into(),
            is_thinking: false,
            streaming: true,
            append_utf8_offset: 1024,
            delta_utf8: "more tokens".into(),
        });
        let bytes = delta.encode();
        let TimelineBinaryFrame::TimelineAppendDelta(restored) =
            TimelineBinaryFrame::decode(&bytes).expect("decode delta")
        else {
            panic!("expected append delta");
        };
        assert_eq!(restored.append_utf8_offset, 1024);
        assert_eq!(restored.delta_utf8, "more tokens");

        // Truncated input must return UnexpectedEof without panicking
        for cut in 0..bytes.len() {
            assert!(TimelineBinaryFrame::decode(&bytes[..cut]).is_err());
        }

        // Trailing garbage must fail closed
        let mut with_trailing = bytes;
        with_trailing.push(0xAA);
        assert_eq!(
            TimelineBinaryFrame::decode(&with_trailing).expect_err("trailing garbage must fail"),
            BinaryTlvError::TrailingBytes
        );
    }
}
