use super::*;
use crate::codex::requests::build_codex_turn_start_params;
use crate::driver::PromptOrigin;
use orbit_protocol::{ActiveTurnBehavior, ProviderKind};
use serde_json::json;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::AtomicU64;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::Mutex as AsyncMutex;

fn sample_cfg(fast_mode: bool) -> SessionLaunchConfig {
    SessionLaunchConfig {
        sandbox: None,
        egress_proxy_url: None,
        agent_id: "ag_codex_test".into(),
        provider: ProviderKind::Codex,
        executable: PathBuf::from("/usr/bin/codex"),
        orbit_exe: PathBuf::from("/usr/bin/orbit"),
        shim_socket: PathBuf::from("/tmp/codex.sock"),
        runtime_dir: std::env::temp_dir(),
        cwd: PathBuf::from("/repo"),
        extra_dirs: Vec::new(),
        attachments_dir: None,
        model: Some("gpt-5.4".into()),
        effort: Some(ReasoningEffort::Medium),
        fast_mode,
        mode: SessionMode::AcceptEdits,
        resume_session_id: None,
        fork_from_session_id: None,
        native_fork_only: false,
        mcp_spec: None,
        system_prompt_append: None,
        extra_env: HashMap::new(),
        reattach_existing_shim: false,
        shim_after_seq: None,
        shim_seq_tracker: Arc::new(AtomicU64::new(0)),
        persisted_active_turn_id: None,
        persisted_turn_step_seq: 0,
        persisted_open_assistant_segments: vec![],
        persisted_deferred_prompts: vec![],
        persisted_settled_turn_ids: Default::default(),
        persisted_reattach_state: Default::default(),
        fallback_handoff_context: None,
        persisted_running_bg_tasks: Vec::new(),
        persisted_bg_wait: false,
        persisted_initializing: false,
        acp_agent_id: None,
        acp_spec: None,
    }
}

mod launch;
mod lifecycle;
mod permissions;
mod startup;
mod subagents;

async fn send_mock_codex_stdout(wh: &mut orbit_shim::ShimWriteHalf, seq: &mut u64, v: Value) {
    let frame = ShimFrame::StdoutLine {
        seq: Some(*seq),
        line: v.to_string(),
    };
    *seq += 1;
    let mut enc = serde_json::to_string(&frame).expect("enc");
    enc.push('\n');
    let _ = wh.write_all(enc.as_bytes()).await;
    let _ = wh.flush().await;
}

async fn send_mock_codex_attach_ack(wh: &mut orbit_shim::ShimWriteHalf) {
    let mut ack = serde_json::to_string(&ShimFrame::AttachAck {
        latest_seq: 0,
        earliest_buffered_seq: 0,
        dispatched_prompts: Vec::new(),
        prompt_tracking: false,
        tracking_truncated: false,
        evicted_through_seq: None,
        write_stdin_ack_supported: false,
        write_idempotency_supported: false,
        shim_instance_id: None,
        exit_ledger_path: None,
        dispatched_control_ids: Vec::new(),
        control_tracking: false,
    })
    .expect("ack");
    ack.push('\n');
    let _ = wh.write_all(ack.as_bytes()).await;
    let _ = wh.flush().await;
}
