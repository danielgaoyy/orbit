//! Fast, deterministic E2E pitfall regression test suite covering past production regressions:
//! 1. Claude multi-turn interrupt + queue flush-now: zero off-by-one turn misalignment
//! 2. Codex multi-turn steer + interrupt: zero off-by-one turn misalignment
//! 3. Tail-first stage pagination (`SubscribeTimeline.tail_limit`, `FetchTimelineBefore`, lazy `get_tool_call_diff`)
//! 4. Off-LAN mobile relay propagation (`apply_relay_to_fleet` -> `ConfigureHostRelay`, `OnlineRelay`, Welcome adoption)
//! 5. Mission Workspace parallel-first worktree isolation & historical handle alias resolution
//! 6. Cross-turn late assistant finalization dedup over live WebSocket & fresh catchup
//! 7. Archiving an agent kills ONLY that agent's shim/PGID without broadcast-signaling siblings (`--` before `-<pgid>`)
//! 8. Multi-agent non-interrupting subagent/peer delivery, thinking-stall progress telemetry, queue-preserving interrupt, and human preemption ordering
//! 9. Antigravity interrupt/steer rollback handoff, empty-queue InterruptAndDrainQueue, multi-command shell isolation, native subagent live foreground polling + cancel + restart seq preservation, stderr notices, session_info_update title, and preempted-turn usage ledger
//! 10. Non-blocking pruned workspace watcher + async CreateAgent + optimistic/Initializing cancel settlement
//! 11. Antigravity open-RPC background timer/task wait settles reply into `Waiting for 1 timer` and wakes cleanly on timer completion without false stall
//! 12. Antigravity event-driven brain watcher, late post-turn wakeup reply recovery past 3s idle settle, and post-wakeup ACP replay deduplication
//! 13. Antigravity brain watcher deadlock freedom under concurrent FS/watch churn, Initializing reattach recovery, and confirmed workspace archive ACK
//! 14. Cross-provider alignment: Claude bgwait_* Stage persistence + Codex synthetic plan gate Queue-Strip flush (zero deadlock) + Option A Steer during pending permission
//! 15. Stale cursor reopen tail-jump & backward pagination (`SubscribeTimeline.tail_limit` + `FetchTimelineBefore`)
//! 16. Daemon hot-upgrade restart clears wedged `AwaitingPermission` shim & stale timeline gate while keeping sibling `Idle` shim alive at original PID
//! 19. Caller-initiated archive/kill suppresses "was closed" echo, queued mid-turn AgentMessage does not split ToolCall coalescing, and timer-waiting parent settles unbound ghost subagents

use std::collections::{HashMap, HashSet};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use chrono::Utc;
use orbit_client_core::app_core::{OrbitAppCore, TimelineItemView};
use orbit_client_core::contract::AgentStageDeltaRequest;
use orbit_client_core::sidebar::{SidebarProjectSort, SidebarThreadFilter};
use orbit_client_core::stage::TurnLiveSegmentView;
use orbit_client_core::{HostConnectionState, connect_via_relay};
use orbit_daemon::manager::DaemonBroadcast;
use orbit_daemon::{DaemonRuntime, spawn_embedded_daemon};
use orbit_protocol::{
    AgentMessageDeliveryStatus, AgentStatus, AgentSummary, AttentionState, ProviderKind,
    ProviderSubagentStatus, SessionMode, TimelinePayload, ToolCallDetail, ToolCallStatus,
    WorkspaceIsolation, WorkspaceSetupStatus, WorkspaceSummary,
};
use orbit_relay::{RelayConfig, run_relay};
use orbit_store::OrbitStore;
use uuid::Uuid;

#[cfg(unix)]
static ORBIT_EXE_INIT: std::sync::Once = std::sync::Once::new();
#[cfg(unix)]
static MOCK_CLAUDE_PATH: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();
#[cfg(unix)]
static MOCK_CODEX_PATH: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();
#[cfg(unix)]
static MOCK_ANTIGRAVITY_PATH: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();

#[cfg(unix)]
fn init_orbit_exe_override() {
    ORBIT_EXE_INIT.call_once(|| {
        orbit_daemon::manager::set_orbit_exe_override(PathBuf::from(env!("CARGO_BIN_EXE_orbit")));
        orbit_shim::set_test_parent_pid_watchdog(Some(std::process::id()));
    });
}

#[cfg(unix)]
const MOCK_CLAUDE_SCRIPT: &str = r#"#!/usr/bin/env python3
import collections
import json
import os
import select
import sys
import time
import urllib.request

if "--version" in sys.argv[1:]:
    sys.stdout.write("2.1.0 (mock-claude-reg)\n")
    sys.stdout.flush()
    sys.exit(0)

def parse_args():
    args = sys.argv[1:]
    mcp_cfg = None
    session_id = None
    resume_id = None
    i = 0
    while i < len(args):
        if args[i] == "--mcp-config" and i + 1 < len(args):
            raw_mcp = args[i + 1]
            if not os.path.isfile(raw_mcp):
                sys.stderr.write(f"expected --mcp-config to be a readable file path, got: {raw_mcp}\n")
                sys.exit(2)
            with open(raw_mcp, "r", encoding="utf-8") as fh:
                mcp_cfg = json.load(fh)
            i += 2
        elif args[i].startswith("--session-id="):
            session_id = args[i].split("=", 1)[1]
            i += 1
        elif args[i] == "--session-id" and i + 1 < len(args):
            session_id = args[i + 1]
            i += 2
        elif args[i].startswith("--resume="):
            resume_id = args[i].split("=", 1)[1]
            i += 1
        elif args[i] == "--resume" and i + 1 < len(args):
            resume_id = args[i + 1]
            i += 2
        else:
            i += 1
    return mcp_cfg, resume_id or session_id or "mock-claude-reg-1"

MCP_CFG, SESSION_ID = parse_args()
STDIN_FD = sys.stdin.fileno()
READ_BUF = bytearray()
PENDING_LINES = collections.deque()

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def mcp_call(tool_name, arguments):
    srv = (MCP_CFG or {}).get("mcpServers", {}).get("orbit", {})
    url = srv.get("url") or os.environ.get("ORBIT_MCP_URL")
    headers = dict(srv.get("headers") or {})
    if "Authorization" not in headers and os.environ.get("ORBIT_MCP_TOKEN"):
        headers["Authorization"] = "Bearer " + os.environ["ORBIT_MCP_TOKEN"]
    headers["Content-Type"] = "application/json"
    body = json.dumps({
        "jsonrpc": "2.0",
        "id": int(time.time() * 1000) % 1000000,
        "method": "tools/call",
        "params": {"name": tool_name, "arguments": arguments}
    }).encode("utf-8")
    req = urllib.request.Request(url, data=body, headers=headers, method="POST")
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read().decode("utf-8"))

def read_line(timeout_sec):
    if PENDING_LINES:
        return PENDING_LINES.popleft()
    deadline = None if timeout_sec is None else (time.monotonic() + timeout_sec)
    while True:
        nl = READ_BUF.find(b"\n")
        if nl != -1:
            line = bytes(READ_BUF[:nl + 1]).decode("utf-8", errors="replace")
            del READ_BUF[:nl + 1]
            return line
        wait = None if deadline is None else max(0.0, deadline - time.monotonic())
        if wait is not None and wait <= 0.0:
            return None
        rlist, _, _ = select.select([STDIN_FD], [], [], wait)
        if not rlist:
            return None
        chunk = os.read(STDIN_FD, 4096)
        if not chunk:
            if READ_BUF:
                line = bytes(READ_BUF).decode("utf-8", errors="replace")
                READ_BUF.clear()
                return line
            return ""
        READ_BUF.extend(chunk)

def strip_mock_envelopes(raw):
    import re
    s = re.sub(r"<orbit-workspace(?:\s[^>]*)?>[\s\S]*?</orbit-workspace>", "", raw)
    s = re.sub(r"<orbit-workspace-delta(?:\s[^>]*)?>[\s\S]*?</orbit-workspace-delta>", "", s)
    s = re.sub(r"<WORKSPACE_RULES>[\s\S]*?</WORKSPACE_RULES>", "", s)
    s = re.sub(r"</?orbit-system[^>]*>", "", s)
    return s.strip()

def extract_text(frame):
    content = frame.get("message", {}).get("content", "")
    if isinstance(content, str):
        raw = content
    elif isinstance(content, list):
        raw = "\n".join(
            b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text"
        )
    else:
        raw = ""
    return strip_mock_envelopes(raw)

def parse_kv_tokens(text):
    out = {}
    for tok in text.split():
        if "=" in tok:
            k, v = tok.split("=", 1)
            out[k.strip()] = v.strip()
    return out

def handle_control_request(frame):
    req_id = frame.get("request_id", "ctrl_1")
    sub = frame.get("request", {}).get("subtype", "")
    emit({
        "type": "control_response",
        "response": {"subtype": "success", "request_id": req_id, "response": {"ok": True}}
    })
    if sub == "initialize":
        emit({"type": "system", "subtype": "init", "session_id": SESSION_ID, "model": "mock-claude-reg"})
    return sub

turn_counter = 0
deferred_frames = collections.deque()
bg_watch_file = None

while True:
    if bg_watch_file and os.path.exists(bg_watch_file):
        bg_watch_file = None
        emit({
            "type": "system",
            "subtype": "task_notification",
            "task_id": "bg_reg_1",
            "status": "completed",
            "summary": "bg_reg_1 completed"
        })
    if deferred_frames:
        line = deferred_frames.popleft()
    else:
        line = read_line(0.05 if bg_watch_file else None)
        if line is None:
            continue
        if line == "":
            break
    try:
        frame = json.loads(line)
    except Exception:
        continue

    ftype = frame.get("type")
    if ftype == "control_request":
        handle_control_request(frame)
        continue
    if ftype != "user":
        continue

    turn_counter += 1
    text = extract_text(frame)
    kv = parse_kv_tokens(text)
    echo_tok = kv.get("ECHO", "")
    reply_parts = []

    sleep_ms_str = kv.get("SLEEP_MS")
    if sleep_ms_str:
        msg_id = f"stream_{turn_counter}"
        emit({
            "type": "stream_event",
            "event": {"type": "message_start", "message": {"id": msg_id}}
        })
        emit({
            "type": "stream_event",
            "event": {"type": "content_block_start", "index": 0, "content_block": {"type": "text"}}
        })
        emit({
            "type": "stream_event",
            "event": {
                "type": "content_block_delta",
                "index": 0,
                "delta": {"type": "text_delta", "text": f"STREAMING={echo_tok}"}
            }
        })
        deadline = time.monotonic() + (float(sleep_ms_str) / 1000.0)
        interrupted = False
        while time.monotonic() < deadline:
            remaining = max(0.0, deadline - time.monotonic())
            nxt = read_line(min(0.02, remaining))
            if nxt is None:
                continue
            if nxt == "":
                sys.exit(0)
            try:
                nf = json.loads(nxt)
            except Exception:
                continue
            if nf.get("type") == "control_request":
                sub = handle_control_request(nf)
                if sub == "interrupt":
                    emit({
                        "type": "result",
                        "subtype": "error_during_execution",
                        "is_error": True,
                        "result": "interrupted",
                        "session_id": SESSION_ID
                    })
                    interrupted = True
                    break
            elif nf.get("type") == "user":
                deferred_frames.append(nxt)
        if interrupted:
            continue

    if "[MOCK:FORK_WORKTREE]" in text:
        res = mcp_call("spawn_workspace_peer", {
            "handle": "beta",
            "title": "Worker Session",
            "worktree": True,
            "initial_prompt": "ECHO=BETA_INIT",
            "notify_on_finish": False
        })
        sc = res.get("result", {}).get("structuredContent", {})
        reply_parts.append(f"FORK_OK={sc.get('agent_id', '')}")

    if "[MOCK:CHECK_PEERS]" in text:
        res = mcp_call("workspace_peers", {})
        sc = res.get("result", {}).get("structuredContent", {})
        shared = sc.get("shared_checkout_peers", [])
        peers = sc.get("peers", [])
        beta_isolated = any(
            p.get("handle") == "beta" and bool(p.get("is_worktree_isolated"))
            for p in peers
        )
        reply_parts.append(f"SHARED_COUNT={len(shared)} BETA_ISOLATED={beta_isolated}")

    if "[MOCK:MSG_PEER]" in text:
        target = kv.get("TARGET", "beta")
        msg_text = kv.get("TEXT", "PING")
        res = mcp_call("message_peer", {
            "handle": target,
            "message": msg_text,
            "notify_on_finish": False
        })
        sc = res.get("result", {}).get("structuredContent", {})
        delivered = sc.get("delivered", [])
        resolved_via_alias = any(bool(d.get("resolved_via_alias")) for d in delivered)
        reply_parts.append(f"MSG_OK={bool(sc.get('ok'))} RESOLVED_VIA_ALIAS={resolved_via_alias}")

    if "[MOCK:SEND_AGENT_PROMPT]" in text:
        target_id = kv.get("TARGET_ID", "")
        msg_text = kv.get("MSG", "PING")
        res = mcp_call("send_agent_prompt", {
            "agent_id": target_id,
            "prompt": msg_text,
        })
        result_obj = res.get("result", {})
        ok = "error" not in res and not bool(result_obj.get("isError", False))
        reply_parts.append(f"SEND_OK={ok}")

    bg_wait_path = kv.get("BG_WAIT_FILE")
    if bg_wait_path:
        bg_watch_file = bg_wait_path
        emit({
            "type": "system",
            "subtype": "task_started",
            "task_id": "bg_reg_1",
            "tool_use_id": "tu_bg_reg_1",
            "task_type": "local_bash",
            "description": "npm run dev"
        })
        reply_parts.append("LAUNCHED_CLAUDE_BG")

    if echo_tok and not reply_parts:
        reply_parts.append(f"REPLY={echo_tok}")
    elif not reply_parts:
        reply_parts.append(f"ACK_TURN={turn_counter}")

    final_text = " | ".join(reply_parts)
    emit({
        "type": "assistant",
        "message": {
            "id": f"msg_{turn_counter}",
            "content": [{"type": "text", "text": final_text}]
        }
    })
    emit({
        "type": "result",
        "subtype": "success",
        "is_error": False,
        "result": final_text,
        "session_id": SESSION_ID
    })
"#;

#[cfg(unix)]
const MOCK_CODEX_SCRIPT: &str = r#"#!/usr/bin/env python3
import collections
import json
import os
import select
import sys
import time

if "--version" in sys.argv[1:]:
    sys.stdout.write("0.1.0 (mock-codex-reg)\n")
    sys.stdout.flush()
    sys.exit(0)

STDIN_FD = sys.stdin.fileno()
READ_BUF = bytearray()

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def read_line(timeout_sec):
    deadline = None if timeout_sec is None else (time.monotonic() + timeout_sec)
    while True:
        nl = READ_BUF.find(b"\n")
        if nl != -1:
            line = bytes(READ_BUF[:nl + 1]).decode("utf-8", errors="replace")
            del READ_BUF[:nl + 1]
            return line
        wait = None if deadline is None else max(0.0, deadline - time.monotonic())
        if wait is not None and wait <= 0.0:
            return None
        rlist, _, _ = select.select([STDIN_FD], [], [], wait)
        if not rlist:
            return None
        chunk = os.read(STDIN_FD, 4096)
        if not chunk:
            if READ_BUF:
                line = bytes(READ_BUF).decode("utf-8", errors="replace")
                READ_BUF.clear()
                return line
            return ""
        READ_BUF.extend(chunk)

def extract_input_text(params):
    items = params.get("input", [])
    parts = []
    for item in items:
        if isinstance(item, dict) and item.get("type") == "text":
            parts.append(item.get("text", ""))
    return "\n".join(parts)

def parse_kv_tokens(text):
    out = {}
    for tok in text.split():
        if "=" in tok:
            k, v = tok.split("=", 1)
            out[k.strip()] = v.strip()
    return out

turn_seq = 0

while True:
    line = read_line(None)
    if line == "":
        break
    try:
        msg = json.loads(line)
    except Exception:
        continue

    rpc_id = msg.get("id")
    method = msg.get("method")
    params = msg.get("params", {})

    if method == "initialize":
        emit({"id": rpc_id, "result": {}})
    elif method == "initialized":
        continue
    elif method == "thread/start":
        emit({
            "id": rpc_id,
            "result": {
                "thread": {"id": "thr_mock_codex_reg"},
                "model": "mock-codex-reg"
            }
        })
    elif method == "turn/start":
        turn_seq += 1
        nt = f"nt_{turn_seq}"
        item_id = f"msg_{turn_seq}"
        text = extract_input_text(params)
        kv = parse_kv_tokens(text)
        echo_tok = kv.get("ECHO", f"TURN_{turn_seq}")
        sleep_ms_str = kv.get("SLEEP_MS")

        emit({"id": rpc_id, "result": {"turn": {"id": nt}}})
        emit({"method": "turn/started", "params": {"turn": {"id": nt}}})
        emit({
            "method": "item/agentMessage/delta",
            "params": {"itemId": item_id, "delta": f"STREAMING={echo_tok}"}
        })

        interrupted = False
        reply_tokens = [echo_tok]
        if sleep_ms_str:
            deadline = time.monotonic() + (float(sleep_ms_str) / 1000.0)
            while time.monotonic() < deadline:
                remaining = max(0.0, deadline - time.monotonic())
                nxt = read_line(min(0.02, remaining))
                if nxt is None:
                    continue
                if nxt == "":
                    sys.exit(0)
                try:
                    nmsg = json.loads(nxt)
                except Exception:
                    continue
                nmethod = nmsg.get("method")
                nrid = nmsg.get("id")
                nparams = nmsg.get("params", {})
                if nmethod == "turn/interrupt":
                    if nrid is not None:
                        emit({"id": nrid, "result": {}})
                    emit({
                        "method": "turn/completed",
                        "params": {"turn": {"id": nt, "status": "interrupted"}}
                    })
                    interrupted = True
                    break
                elif nmethod == "turn/steer":
                    if nrid is not None:
                        emit({"id": nrid, "result": {"turnId": nt}})
                    skv = parse_kv_tokens(extract_input_text(nparams))
                    stok = skv.get("ECHO", "")
                    if stok:
                        reply_tokens.append(stok)

        if interrupted:
            continue

        if kv.get("PROPOSE_PLAN") == "1":
            emit({
                "method": "item/completed",
                "params": {
                    "item": {
                        "id": f"plan_{turn_seq}",
                        "type": "proposedPlan",
                        "text": '# Reg Plan\n\n- Step 1'
                    }
                }
            })

        joined = "+".join(reply_tokens)
        emit({
            "method": "item/completed",
            "params": {
                "item": {
                    "id": item_id,
                    "type": "agentMessage",
                    "text": f"REPLY={joined}"
                }
            }
        })
        emit({
            "method": "turn/completed",
            "params": {"turn": {"id": nt, "status": "completed"}}
        })
"#;

#[cfg(unix)]
const MOCK_ANTIGRAVITY_SCRIPT: &str = r#"#!/usr/bin/env python3
import collections
import json
import os
import re
import select
import sys
import threading
import time
import urllib.request

if "--version" in sys.argv[1:]:
    sys.stdout.write("1.0.0 (mock-agy)\n")
    sys.stdout.flush()
    sys.exit(0)

STDIN_FD = sys.stdin.fileno()
READ_BUF = bytearray()
PENDING_LINES = collections.deque()
SESSION_ID = f"mock-agy-sess-{os.getpid()}"
DATA_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "agy_data")
STEP_SEQ = 0
CWD = os.getcwd()
TRACE_PATH = os.path.join(CWD, ".mock_acp_trace.jsonl")
MCP_URL = os.environ.get("ORBIT_MCP_URL")
MCP_HEADERS = {}
if os.environ.get("ORBIT_MCP_TOKEN"):
    MCP_HEADERS["Authorization"] = "Bearer " + os.environ["ORBIT_MCP_TOKEN"]

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def append_transcript(session_id, steps):
    logs_dir = os.path.join(DATA_DIR, "brain", session_id, ".system_generated", "logs")
    os.makedirs(logs_dir, exist_ok=True)
    path = os.path.join(logs_dir, "transcript_full.jsonl")
    with open(path, "a", encoding="utf-8") as fh:
        for st in steps:
            fh.write(json.dumps(st) + "\n")
        fh.flush()

def log_trace(entry):
    with open(TRACE_PATH, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(entry) + "\n")
        fh.flush()

def read_line(timeout_sec):
    if PENDING_LINES:
        return PENDING_LINES.popleft()
    deadline = None if timeout_sec is None else (time.monotonic() + timeout_sec)
    while True:
        nl = READ_BUF.find(b"\n")
        if nl != -1:
            line = bytes(READ_BUF[:nl + 1]).decode("utf-8", errors="replace")
            del READ_BUF[:nl + 1]
            return line
        wait = None if deadline is None else max(0.0, deadline - time.monotonic())
        if wait is not None and wait <= 0.0:
            return None
        rlist, _, _ = select.select([STDIN_FD], [], [], wait)
        if not rlist:
            return None
        chunk = os.read(STDIN_FD, 4096)
        if not chunk:
            if READ_BUF:
                line = bytes(READ_BUF).decode("utf-8", errors="replace")
                READ_BUF.clear()
                return line
            return ""
        READ_BUF.extend(chunk)

def configure_mcp(mcp_servers):
    global MCP_URL, MCP_HEADERS
    if not isinstance(mcp_servers, list):
        return
    for srv in mcp_servers:
        if isinstance(srv, dict) and srv.get("type") == "http" and srv.get("url"):
            MCP_URL = srv.get("url")
            hdrs = {}
            raw_hdrs = srv.get("headers")
            if isinstance(raw_hdrs, list):
                for h in raw_hdrs:
                    if isinstance(h, dict) and h.get("name"):
                        hdrs[h["name"]] = h.get("value", "")
            elif isinstance(raw_hdrs, dict):
                hdrs.update(raw_hdrs)
            if hdrs:
                MCP_HEADERS = hdrs
            return

def mcp_call(tool_name, arguments):
    headers = dict(MCP_HEADERS)
    if "Authorization" not in headers and os.environ.get("ORBIT_MCP_TOKEN"):
        headers["Authorization"] = "Bearer " + os.environ["ORBIT_MCP_TOKEN"]
    url = MCP_URL or os.environ.get("ORBIT_MCP_URL")
    headers["Content-Type"] = "application/json"
    body = json.dumps({
        "jsonrpc": "2.0",
        "id": int(time.time() * 1000) % 1000000,
        "method": "tools/call",
        "params": {"name": tool_name, "arguments": arguments},
    }).encode("utf-8")
    req = urllib.request.Request(url, data=body, headers=headers, method="POST")
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read().decode("utf-8"))

def extract_prompt_text(params):
    parts = []
    for block in params.get("prompt", []) or []:
        if isinstance(block, dict) and block.get("type") == "text":
            parts.append(block.get("text", ""))
    return "\n".join(parts)

def strip_envelopes(raw):
    s = re.sub(r"<orbit-workspace(?:\s[^>]*)?>[\s\S]*?</orbit-workspace>", "", raw)
    s = re.sub(r"<orbit-workspace-delta(?:\s[^>]*)?>[\s\S]*?</orbit-workspace-delta>", "", s)
    s = re.sub(r"<WORKSPACE_RULES>[\s\S]*?</WORKSPACE_RULES>", "", s)
    return s

def parse_kv(text):
    out = {}
    for tok in text.split():
        if "=" in tok:
            k, v = tok.split("=", 1)
            out[k.strip()] = v.strip()
    return out

while True:
    line = read_line(None)
    if line == "":
        break
    try:
        msg = json.loads(line)
    except Exception:
        continue

    rid = msg.get("id")
    method = msg.get("method")
    params = msg.get("params", {}) or {}

    if method == "initialize":
        emit({
            "jsonrpc": "2.0",
            "id": rid,
            "result": {"protocolVersion": 1, "agentCapabilities": {}},
        })
        continue

    if method in ("session/new", "session/load", "session/fork"):
        if params.get("cwd"):
            CWD = params["cwd"]
            TRACE_PATH = os.path.join(CWD, ".mock_acp_trace.jsonl")
        if method == "session/load" and params.get("sessionId"):
            SESSION_ID = params["sessionId"]
        configure_mcp(params.get("mcpServers"))
        emit({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": SESSION_ID}})
        continue

    if method == "session/cancel":
        log_trace({"method": "session/cancel"})
        if rid is not None:
            emit({"jsonrpc": "2.0", "id": rid, "result": {}})
        continue

    if method != "session/prompt":
        if rid is not None and method is not None:
            emit({"jsonrpc": "2.0", "id": rid, "result": {}})
        continue

    raw_text = extract_prompt_text(params)
    text = strip_envelopes(raw_text)
    kv = parse_kv(text)
    log_trace({"method": "session/prompt", "text": text})

    if kv.get("TITLE"):
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "session_info_update",
                    "title": kv["TITLE"].replace("_", " "),
                },
            },
        })

    if kv.get("STDERR_MSG"):
        sys.stderr.write(kv["STDERR_MSG"].replace("_", " ") + "\n")
        sys.stderr.flush()

    if kv.get("HOLD_PERM"):
        perm_rpc_id = 9000 + STEP_SEQ
        STEP_SEQ += 1
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": f"call_hold_perm_{perm_rpc_id}",
                    "title": kv["HOLD_PERM"].replace("_", " "),
                    "kind": "execute",
                    "status": "in_progress",
                    "rawInput": {"CommandLine": kv["HOLD_PERM"].replace("_", " ")},
                },
            },
        })
        emit({
            "jsonrpc": "2.0",
            "id": perm_rpc_id,
            "method": "session/request_permission",
            "params": {
                "sessionId": SESSION_ID,
                "toolCall": {
                    "toolCallId": f"call_hold_perm_{perm_rpc_id}",
                    "title": kv["HOLD_PERM"].replace("_", " "),
                    "kind": "execute",
                    "rawInput": {"CommandLine": kv["HOLD_PERM"].replace("_", " ")},
                },
                "options": [
                    {"optionId": "allow_once", "name": "Allow once", "kind": "allow_once"},
                    {"optionId": "reject_once", "name": "Deny", "kind": "reject_once"},
                ],
            },
        })
        # Block waiting for JSON-RPC response on stdin (exact real `agy acp` behavior while awaiting approval).
        while True:
            resp_line = sys.stdin.readline()
            if not resp_line:
                sys.exit(0)
            try:
                resp_msg = json.loads(resp_line.strip())
            except Exception:
                continue
            if resp_msg.get("id") == perm_rpc_id:
                break
        emit({
            "jsonrpc": "2.0",
            "id": rid,
            "result": {"stopReason": "end_turn"},
        })
        continue

    if kv.get("WAKEUP_LATE_REPLY_MARKER"):
        marker_path = kv["WAKEUP_LATE_REPLY_MARKER"]
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "call_upgrade_1",
                    "kind": "execute",
                    "status": "in_progress",
                    "rawInput": {"CommandLine": "pipx upgrade hermes-agent"},
                },
            },
        })
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": "call_upgrade_1",
                    "kind": "execute",
                    "status": "completed",
                    "rawInput": {"CommandLine": "pipx upgrade hermes-agent"},
                    "rawOutput": (
                        f"Tool is running as a background task with task id: {SESSION_ID}/task-upgrade\n"
                        "Task Description: Upgrade Hermes Agent\n"
                        "Task logs are available at: file:///tmp/upgrade.log\n"
                    ),
                },
            },
        })
        append_transcript(SESSION_ID, [
            {
                "step_index": 0,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "",
                "tool_calls": [
                    {"id": "wake_init_0", "name": "run_command", "args": {"CommandLine": "pipx upgrade hermes-agent"}}
                ],
            },
            {
                "step_index": 1,
                "type": "GENERIC",
                "status": "RUNNING",
                "content": (
                    f"Tool is running as a background task with task id: {SESSION_ID}/task-upgrade\n"
                    "Task Description: Upgrade Hermes Agent\n"
                    "Task logs are available at: file:///tmp/upgrade.log\n"
                ),
            },
        ])
        STEP_SEQ = max(STEP_SEQ, 10)

        def _late_wakeup_worker(sess_id, mpath):
            time.sleep(0.35)
            append_transcript(sess_id, [
                {
                    "step_index": 2,
                    "type": "SYSTEM_MESSAGE",
                    "status": "DONE",
                    "content": f"[Message] timestamp=2026-11-25T06:02:57Z sender={sess_id}/task-upgrade status=completed",
                },
                {
                    "step_index": 3,
                    "type": "PLANNER_RESPONSE",
                    "status": "DONE",
                    "content": "",
                    "tool_calls": [
                        {"name": "run_command", "args": {"CommandLine": "hermes --version"}},
                        {"name": "run_command", "args": {"CommandLine": "hermes auth add --device"}},
                    ],
                },
                {
                    "step_index": 4,
                    "type": "GENERIC",
                    "status": "DONE",
                    "content": "v0.23.4\n",
                },
                {
                    "step_index": 5,
                    "type": "GENERIC",
                    "status": "RUNNING",
                    "content": (
                        f"Tool is running as a background task with task id: {sess_id}/task-oauth\n"
                        "Task Description: OpenAI OAuth login\n"
                        "Task logs are available at: file:///tmp/oauth.log\n"
                    ),
                },
            ])
            # Sleep past WAKEUP_IDLE_SETTLE_GRACE (3s) so UI settles into `bgwait_*`
            # BEFORE the delayed PLANNER_RESPONSE(DONE) lands on disk.
            time.sleep(3.5)
            append_transcript(sess_id, [
                {
                    "step_index": 6,
                    "type": "PLANNER_RESPONSE",
                    "status": "DONE",
                    "thinking": "Finished upgrade and started OAuth.",
                    "content": "WAKEUP_OAUTH_CODE=1NGP-5WS34 — open https://auth.openai.com/codex/device",
                    "tool_calls": [],
                },
            ])
            with open(mpath, "w", encoding="utf-8") as mfh:
                mfh.write("done\n")

        threading.Thread(
            target=_late_wakeup_worker,
            args=(SESSION_ID, marker_path),
            daemon=True,
        ).start()

    if kv.get("REPLAY_WAKEUP_ON_PROMPT") == "1":
        # Replay prior post-turn wakeup thinking, tools (settled + running bg), and split message
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "agent_thought_chunk",
                    "content": {"type": "text", "text": "Finished upgrade and started OAuth."},
                },
            },
        })
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "call_replay_ver",
                    "kind": "execute",
                    "status": "in_progress",
                    "rawInput": {"CommandLine": "hermes --version"},
                },
            },
        })
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": "call_replay_ver",
                    "kind": "execute",
                    "status": "completed",
                    "rawInput": {"CommandLine": "hermes --version"},
                },
            },
        })
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "call_replay_oauth",
                    "kind": "execute",
                    "status": "in_progress",
                    "rawInput": {"CommandLine": "hermes auth add --device"},
                    "rawOutput": (
                        f"Tool is running as a background task with task id: {SESSION_ID}/task-oauth\n"
                        "Task Description: OpenAI OAuth login\n"
                        "Task logs are available at: file:///tmp/oauth.log\n"
                    ),
                },
            },
        })
        for part in [
            "WAKEUP_OAUTH_CODE=1NGP-5WS34 — ",
            "open https://auth.openai.com/codex/device",
        ]:
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": SESSION_ID,
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": part},
                    },
                },
            })
        # Genuine Turn 2 thinking + new tool before final Turn 2 reply (`ECHO=TURN2_OK`).
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "agent_thought_chunk",
                    "content": {"type": "text", "text": "Checking OAuth process now."},
                },
            },
        })
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "call_turn2_ps",
                    "kind": "execute",
                    "status": "in_progress",
                    "rawInput": {"CommandLine": "ps aux | grep hermes"},
                },
            },
        })
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": "call_turn2_ps",
                    "kind": "execute",
                    "status": "completed",
                    "rawInput": {"CommandLine": "ps aux | grep hermes"},
                    "rawOutput": {"exitCode": 0, "stdout": "pid 943613\n"},
                },
            },
        })

    if kv.get("BG_SHELL_GATE"):
        call_suffix = kv.get("BG_TAG", "1")
        bg_cmd = f'python3 -c "import time; time.sleep(60) # {call_suffix}"'
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": f"call_done_py_{call_suffix}",
                    "kind": "execute",
                    "status": "completed",
                    "rawInput": {"CommandLine": 'python3 -c "print(1)"'},
                    "rawOutput": {"exitCode": 0, "stdout": "1\n"},
                },
            },
        })
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": f"call_bg_py_{call_suffix}",
                    "kind": "execute",
                    "status": "in_progress",
                    "rawInput": {"CommandLine": bg_cmd},
                },
            },
        })
        s0, s1, s2 = STEP_SEQ, STEP_SEQ + 1, STEP_SEQ + 2
        STEP_SEQ += 3
        append_transcript(SESSION_ID, [
            {
                "step_index": s0,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "",
                "tool_calls": [
                    {"id": f"tp_done_{s0}", "name": "run_command", "args": {"CommandLine": 'python3 -c "print(1)"'}},
                    {"id": f"tp_bg_{s0}", "name": "run_command", "args": {"CommandLine": bg_cmd}},
                ],
            },
            {"step_index": s1, "type": "GENERIC", "status": "DONE", "content": "1\n"},
            {
                "step_index": s2,
                "type": "GENERIC",
                "status": "RUNNING",
                "content": f"Tool is running as a background task with task id: {SESSION_ID}/task-{s2}\nTask Description: python3 -c",
            },
        ])
        if kv.get("EMIT_UNCOMMITTED_PROSE") == "1":
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": SESSION_ID,
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "PARTIAL_P9_ROLLBACK"},
                    },
                },
            })

    if kv.get("SUBAGENT_CANCEL_ID"):
        sub_c = kv["SUBAGENT_CANCEL_ID"]
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "call_sub_cancel",
                    "title": "Invoke subagent",
                    "status": "completed",
                    "rawInput": {"Role": "P9 Live Worker", "Prompt": "Analyze runtime"},
                    "content": [{
                        "type": "content",
                        "content": {
                            "type": "text",
                            "text": f"Created subagent: conversationId={sub_c}",
                        },
                    }],
                },
            },
        })
        append_transcript(sub_c, [
            {
                "step_index": 0,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "thinking": "P9 live subagent inspecting",
                "content": "",
                "tool_calls": [{"id": "p9_sub_tool", "name": "run_command", "args": {"CommandLine": "sleep 30"}}],
            },
            {
                "step_index": 1,
                "type": "GENERIC",
                "status": "RUNNING",
                "content": f"Tool is running as a background task with task id: {sub_c}/task-1\nTask Description: sleep 30",
            },
        ])

    if kv.get("SUBAGENT_DONE_ID"):
        sub_d = kv["SUBAGENT_DONE_ID"]
        s0, s1 = STEP_SEQ, STEP_SEQ + 1
        STEP_SEQ += 2
        append_transcript(SESSION_ID, [
            {
                "step_index": s0,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "",
                "tool_calls": [{"id": f"call_sub_done_{s0}", "name": "invoke_subagent", "args": {"Role": "P9 Done Worker", "Prompt": "Summarize module"}}],
            },
            {
                "step_index": s1,
                "type": "GENERIC",
                "status": "DONE",
                "content": f'Created the following subagent: {{"conversationId": "{sub_d}"}}',
            },
        ])
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": f"call_sub_done_{s0}",
                    "title": "Invoke subagent",
                    "status": "completed",
                    "rawInput": {"Role": "P9 Done Worker", "Prompt": "Summarize module"},
                    "content": [{
                        "type": "content",
                        "content": {
                            "type": "text",
                            "text": f'Created the following subagent: {{"conversationId": "{sub_d}"}}',
                        },
                    }],
                },
            },
        })
        append_transcript(sub_d, [
            {
                "step_index": 0,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "thinking": "P9 done thinking",
                "content": "",
                "tool_calls": [{"id": "p9_done_tool", "name": "read_file", "args": {"Path": "/repo/Cargo.toml"}}],
            },
            {
                "step_index": 1,
                "type": "GENERIC",
                "status": "DONE",
                "content": "read Cargo.toml ok",
            },
            {
                "step_index": 2,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "P9 done summary",
            },
        ])

    if kv.get("SPAWN_CODEX_PROMPT"):
        mcp_call("create_agent", {
            "provider": "codex",
            "cwd": CWD,
            "initial_prompt": kv["SPAWN_CODEX_PROMPT"],
            "notify_on_finish": True,
            "mode": "accept_edits",
        })

    wait_file = kv.get("WAIT_FILE")
    open_rpc_wake_file = kv.get("OPEN_RPC_WAKE_FILE")
    think_loop = kv.get("THINK_LOOP") == "1"
    cancelled = False
    if open_rpc_wake_file:
        open_rpc_done_file = kv.get("OPEN_RPC_DONE_FILE")
        s0, s1, s2 = STEP_SEQ, STEP_SEQ + 1, STEP_SEQ + 2
        STEP_SEQ += 3
        timer_tid = f"{SESSION_ID}/task-{s1}"
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": f"call_sched_{s0}",
                    "title": "Schedule",
                    "status": "completed",
                    "rawInput": {"DurationSeconds": 1800, "Prompt": "check status"},
                },
            },
        })
        append_transcript(SESSION_ID, [
            {
                "step_index": s0,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "",
                "tool_calls": [{
                    "id": f"tp_sched_{s0}",
                    "name": "schedule",
                    "args": {"DurationSeconds": 1800, "Prompt": "check status"},
                }],
            },
            {
                "step_index": s1,
                "type": "GENERIC",
                "status": "RUNNING",
                "content": f"Tool is running as a background task with task id: {timer_tid}\nTask Description: One-shot timer (30m)",
            },
        ])
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": "INITIAL_TIMER_ARMED"},
                },
            },
        })
        append_transcript(SESSION_ID, [
            {
                "step_index": s2,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "INITIAL_TIMER_ARMED",
            },
        ])
        while not os.path.exists(open_rpc_wake_file):
            nxt = read_line(0.025)
            if nxt == "":
                sys.exit(0)
            if nxt is None:
                continue
            try:
                nmsg = json.loads(nxt)
            except Exception:
                continue
            nmethod = nmsg.get("method")
            nrid = nmsg.get("id")
            if nmethod == "session/cancel":
                log_trace({"method": "session/cancel"})
                if nrid is not None:
                    emit({"jsonrpc": "2.0", "id": nrid, "result": {}})
                emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "cancelled"}})
                cancelled = True
                break
            elif nrid is not None and nmethod is not None:
                emit({"jsonrpc": "2.0", "id": nrid, "result": {}})
        if cancelled:
            continue
        s3, s4 = STEP_SEQ, STEP_SEQ + 1
        STEP_SEQ += 2
        append_transcript(SESSION_ID, [
            {
                "step_index": s3,
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "content": f"[Message] Task id \"{timer_tid}\" finished.\nsender={timer_tid}\nTimer fired.",
            },
        ])
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": "WAKEUP_TIMER_DONE"},
                },
            },
        })
        append_transcript(SESSION_ID, [
            {
                "step_index": s4,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "WAKEUP_TIMER_DONE",
            },
        ])
        if open_rpc_done_file:
            while not os.path.exists(open_rpc_done_file):
                nxt = read_line(0.025)
                if nxt == "":
                    sys.exit(0)
                if nxt is None:
                    continue
                try:
                    nmsg = json.loads(nxt)
                except Exception:
                    continue
                nmethod = nmsg.get("method")
                nrid = nmsg.get("id")
                if nmethod == "session/cancel":
                    log_trace({"method": "session/cancel"})
                    if nrid is not None:
                        emit({"jsonrpc": "2.0", "id": nrid, "result": {}})
                    emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "cancelled"}})
                    cancelled = True
                    break
                elif nrid is not None and nmethod is not None:
                    emit({"jsonrpc": "2.0", "id": nrid, "result": {}})
            if cancelled:
                continue
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
        continue
    open_rpc_bg_still_running_file = kv.get("OPEN_RPC_BG_STILL_RUNNING_FILE")
    if open_rpc_bg_still_running_file:
        open_rpc_bg_finish_file = kv.get("OPEN_RPC_BG_FINISH_FILE")
        s0, s1, s2 = STEP_SEQ, STEP_SEQ + 1, STEP_SEQ + 2
        STEP_SEQ += 3
        bg_tid = f"{SESSION_ID}/task-{s1}"
        bg_call_id = f"call_bg_cmd_{s0}"
        bg_log_path = f"/tmp/{SESSION_ID}-task-{s1}.log"
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": bg_call_id,
                    "kind": "execute",
                    "status": "completed",
                    "rawInput": {
                        "CommandLine": "./bench.py",
                        "NotificationTimeoutSeconds": 180,
                        "WaitMsBeforeAsync": 5000,
                    },
                    "rawOutput": (
                        f"Tool is running as a background task with task id: {bg_tid}\n"
                        f"Task Description: ./bench.py\n"
                        f"Task logs are available at: file://{bg_log_path}\n"
                    ),
                },
            },
        })
        append_transcript(SESSION_ID, [
            {
                "step_index": s0,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "",
                "tool_calls": [{
                    "id": f"tp_cmd_{s0}",
                    "name": "run_command",
                    "args": {
                        "CommandLine": "./bench.py",
                        "NotificationTimeoutSeconds": 180,
                        "WaitMsBeforeAsync": 5000,
                    },
                }],
            },
            {
                "step_index": s1,
                "type": "GENERIC",
                "status": "RUNNING",
                "content": (
                    f"Tool is running as a background task with task id: {bg_tid}\n"
                    f"Task Description: ./bench.py\n"
                    f"Task logs are available at: file://{bg_log_path}\n"
                ),
            },
        ])
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": "BG_CMD_STARTED"},
                },
            },
        })
        append_transcript(SESSION_ID, [
            {
                "step_index": s2,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "BG_CMD_STARTED",
            },
        ])
        while not os.path.exists(open_rpc_bg_still_running_file):
            nxt = read_line(0.025)
            if nxt == "":
                sys.exit(0)
            if nxt is None:
                continue
            try:
                nmsg = json.loads(nxt)
            except Exception:
                continue
            nmethod = nmsg.get("method")
            nrid = nmsg.get("id")
            if nmethod == "session/cancel":
                log_trace({"method": "session/cancel"})
                if nrid is not None:
                    emit({"jsonrpc": "2.0", "id": nrid, "result": {}})
                emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "cancelled"}})
                cancelled = True
                break
            elif nrid is not None and nmethod is not None:
                emit({"jsonrpc": "2.0", "id": nrid, "result": {}})
        if cancelled:
            continue
        s3, s4, s5, s6 = STEP_SEQ, STEP_SEQ + 1, STEP_SEQ + 2, STEP_SEQ + 3
        STEP_SEQ += 4
        append_transcript(SESSION_ID, [
            {
                "step_index": s3,
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "content": (
                    f"<SYSTEM_MESSAGE>\n"
                    f"[Message] timestamp=2026-12-03T14:00:00Z sender={bg_tid} "
                    f"priority=MESSAGE_PRIORITY_HIGH content=Background command is still running after 180s: ./bench.py\n"
                    f"</SYSTEM_MESSAGE>"
                ),
            },
        ])
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": f"call_mt_{s4}",
                    "title": "Run manage_task",
                    "status": "completed",
                    "rawInput": {"Action": "status", "TaskId": bg_tid},
                    "rawOutput": f"Task: {bg_tid}\nStatus: RUNNING\n",
                },
            },
        })
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": "STILL_RUNNING_CHECKED"},
                },
            },
        })
        append_transcript(SESSION_ID, [
            {
                "step_index": s4,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "",
                "tool_calls": [{
                    "id": f"tp_mt_{s4}",
                    "name": "manage_task",
                    "args": {"Action": "status", "TaskId": bg_tid},
                }],
            },
            {
                "step_index": s5,
                "type": "GENERIC",
                "status": "DONE",
                "content": f"Task: {bg_tid}\nStatus: RUNNING\n",
            },
            {
                "step_index": s6,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "STILL_RUNNING_CHECKED",
            },
        ])
        if open_rpc_bg_finish_file:
            while not os.path.exists(open_rpc_bg_finish_file):
                nxt = read_line(0.025)
                if nxt == "":
                    sys.exit(0)
                if nxt is None:
                    continue
                try:
                    nmsg = json.loads(nxt)
                except Exception:
                    continue
                nmethod = nmsg.get("method")
                nrid = nmsg.get("id")
                if nmethod == "session/cancel":
                    log_trace({"method": "session/cancel"})
                    if nrid is not None:
                        emit({"jsonrpc": "2.0", "id": nrid, "result": {}})
                    emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "cancelled"}})
                    cancelled = True
                    break
                elif nrid is not None and nmethod is not None:
                    emit({"jsonrpc": "2.0", "id": nrid, "result": {}})
            if cancelled:
                continue
        s7, s8 = STEP_SEQ, STEP_SEQ + 1
        STEP_SEQ += 2
        append_transcript(SESSION_ID, [
            {
                "step_index": s7,
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "content": (
                    f"<SYSTEM_MESSAGE>\n"
                    f"[Message] timestamp=2026-12-03T14:05:00Z sender={bg_tid} "
                    f"priority=MESSAGE_PRIORITY_HIGH content=Task id \"{bg_tid}\" finished with result:\n"
                    f"Command exited with code 0.\n"
                    f"</SYSTEM_MESSAGE>"
                ),
            },
        ])
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": SESSION_ID,
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": "BG_CMD_FINISHED"},
                },
            },
        })
        append_transcript(SESSION_ID, [
            {
                "step_index": s8,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "content": "BG_CMD_FINISHED",
            },
        ])
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
        continue
    if wait_file:
        next_think_at = time.monotonic() + 0.15
        think_step = 0
        while not os.path.exists(wait_file):
            now_m = time.monotonic()
            if think_loop and now_m >= next_think_at:
                think_step += 1
                emit({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": SESSION_ID,
                        "update": {
                            "sessionUpdate": "agent_thought_chunk",
                            "content": {"type": "text", "text": f"thinking step {think_step}\n"},
                        },
                    },
                })
                next_think_at = now_m + 0.15
            slice_sec = 0.025
            if think_loop:
                slice_sec = min(slice_sec, max(0.005, next_think_at - time.monotonic()))
            nxt = read_line(slice_sec)
            if nxt == "":
                sys.exit(0)
            if nxt is None:
                continue
            try:
                nmsg = json.loads(nxt)
            except Exception:
                continue
            nmethod = nmsg.get("method")
            nrid = nmsg.get("id")
            if nmethod == "session/cancel":
                log_trace({"method": "session/cancel"})
                if nrid is not None:
                    emit({"jsonrpc": "2.0", "id": nrid, "result": {}})
                emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "cancelled"}})
                cancelled = True
                break
            elif nmethod == "session/prompt":
                # Real `agy acp` completes the prior `session/prompt` RPC immediately with
                # `stopReason: "end_turn"` and seamlessly injects the concurrent steer prompt
                # without force cancellation.
                emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
                PENDING_LINES.appendleft(nxt)
                cancelled = True
                break
            elif nrid is not None and nmethod is not None:
                emit({"jsonrpc": "2.0", "id": nrid, "result": {}})

    if cancelled:
        continue

    tag_match = re.search(r"NOTIFY_TAG=([A-Za-z0-9_]+)", text)
    if tag_match:
        reply = f"REPLY={tag_match.group(1)}"
    elif "CODEX_NOTIFY" in text:
        reply = "REPLY=CODEX_NOTIFY"
    elif kv.get("ECHO"):
        reply = f"REPLY={kv['ECHO']}"
    else:
        reply = "REPLY=ACK_TURN"

    emit({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": SESSION_ID,
            "update": {
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": reply},
            },
        },
    })
    emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
"#;

#[cfg(unix)]
fn install_mock_script(
    slot: &std::sync::OnceLock<PathBuf>,
    kind: ProviderKind,
    filename: &str,
    contents: &str,
) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;
    init_orbit_exe_override();
    slot.get_or_init(|| {
        let dir = base_tmp_dir().join(format!("orb_reg_mocks_{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("create mock dir");
        let script = dir.join(filename);
        std::fs::write(&script, contents).expect("write mock script");
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755))
            .expect("chmod mock script");
        orbit_providers::set_provider_executable_override(kind, script.clone());
        script
    })
    .clone()
}

fn base_tmp_dir() -> PathBuf {
    if Path::new("/tmp").is_dir() {
        PathBuf::from("/tmp")
    } else {
        std::env::temp_dir()
    }
}

struct TempTestDir(PathBuf);

impl std::ops::Deref for TempTestDir {
    type Target = Path;
    fn deref(&self) -> &Self::Target {
        &self.0
    }
}

impl Drop for TempTestDir {
    fn drop(&mut self) {
        orbit_shim::kill_all_shims_in_dir_sync(&self.0.join("shims"));
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn new_temp_dir(tag: &str) -> TempTestDir {
    let uid = &Uuid::new_v4().simple().to_string()[..8];
    let dir = base_tmp_dir().join(format!("orb_reg_{tag}_{uid}"));
    std::fs::create_dir_all(&dir).expect("mkdir temp");
    TempTestDir(dir)
}

async fn wait_until<F, Fut>(timeout: Duration, mut pred: F) -> bool
where
    F: FnMut() -> Fut,
    Fut: std::future::Future<Output = bool>,
{
    let deadline = tokio::time::Instant::now() + timeout;
    while tokio::time::Instant::now() < deadline {
        if pred().await {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(60)).await;
    }
    false
}

async fn open_core(db_path: PathBuf) -> Arc<OrbitAppCore> {
    tokio::task::spawn_blocking(move || OrbitAppCore::open(&db_path, false).expect("open core"))
        .await
        .expect("spawn_blocking open")
}

async fn open_and_connect_core(db_path: PathBuf, uri: String) -> (Arc<OrbitAppCore>, String) {
    let core = open_core(db_path).await;
    let card = core.pair_host(&uri).expect("pair host");
    let host_id = card.host_id.clone();
    core.connect_host_async(host_id.clone());
    let online = wait_until(Duration::from_secs(12), || {
        let c = Arc::clone(&core);
        let hid = host_id.clone();
        async move {
            c.host_detail(&hid)
                .map(|d| d.host.connection_state == HostConnectionState::OnlineDirect)
                .unwrap_or(false)
        }
    })
    .await;
    assert!(online, "OrbitAppCore must connect directly to daemon");
    (core, host_id)
}

async fn drop_core(core: Arc<OrbitAppCore>) {
    let _ = tokio::task::spawn_blocking(move || drop(core)).await;
}

#[cfg(unix)]
fn init_git_repo(dir: &Path) {
    std::fs::create_dir_all(dir).expect("mkdir repo");
    let run = |args: &[&str]| {
        let out = std::process::Command::new("git")
            .args(args)
            .current_dir(dir)
            .output()
            .expect("run git");
        assert!(
            out.status.success(),
            "git {:?} failed: {}",
            args,
            String::from_utf8_lossy(&out.stderr)
        );
    };
    run(&["init", "-b", "main"]);
    run(&["config", "user.email", "test@orbit.local"]);
    run(&["config", "user.name", "Orbit Test"]);
    std::fs::write(dir.join("README.md"), "# Pitfall Regression Repo\n").expect("write readme");
    run(&["add", "."]);
    run(&["commit", "-m", "initial commit"]);
}

fn turn_user_prompt_text(turn: &orbit_client_core::stage::StageTurnView) -> String {
    match &turn.user_prompt {
        Some(orbit_client_core::app_core::TimelineItemView::UserPrompt { text, .. }) => {
            text.clone()
        }
        _ => String::new(),
    }
}

fn turn_reply_texts(turn: &orbit_client_core::stage::StageTurnView) -> Vec<String> {
    let mut texts = Vec::new();
    for seg in &turn.live_segments {
        if let orbit_client_core::stage::TurnLiveSegmentView::AssistantMessage { item, .. } = seg
            && let orbit_client_core::app_core::TimelineItemView::AssistantMessage { text, .. } =
                item
        {
            texts.push(text.clone());
        }
    }
    if let Some(orbit_client_core::app_core::TimelineItemView::AssistantMessage { text, .. }) =
        &turn.terminal_reply
        && !texts.iter().any(|t| t == text)
    {
        texts.push(text.clone());
    }
    texts
}

fn stage_has_text(core: &OrbitAppCore, host_id: &str, agent_id: &str, needle: &str) -> bool {
    let stage = core.agent_stage(host_id, agent_id);
    stage
        .turns
        .iter()
        .any(|t| turn_reply_texts(t).iter().any(|txt| txt.contains(needle)))
}

fn stage_settled_with_text(
    core: &OrbitAppCore,
    host_id: &str,
    agent_id: &str,
    needle: &str,
) -> bool {
    let settled = core
        .host_detail(host_id)
        .and_then(|d| d.agents.into_iter().find(|a| a.agent_id == agent_id))
        .is_some_and(|a| !a.is_running && !a.is_awaiting_permission);
    settled && stage_has_text(core, host_id, agent_id, needle)
}

fn make_seed_workspace(ws_id: &str, cwd: &str, title: &str) -> WorkspaceSummary {
    let now = Utc::now();
    WorkspaceSummary {
        workspace_id: ws_id.into(),
        title: title.into(),
        cwd: cwd.into(),
        git_branch: None,
        is_worktree: false,
        updated_at: now,
        source_cwd: None,
        base_ref: None,
        parent_workspace_id: None,
        archived_at: None,
        background: false,
        setup_status: WorkspaceSetupStatus::Idle,
        mission_goal: None,
        project_root: None,
        board_revision: 0,
        title_locked: false,
        auto_clustered: false,
        is_curated: false,
    }
}

fn make_seed_agent(agent_id: &str, ws_id: &str, cwd: &str, title: &str) -> AgentSummary {
    let now = Utc::now();
    AgentSummary {
        agent_id: agent_id.into(),
        workspace_id: ws_id.into(),
        cwd: cwd.into(),
        title: title.into(),
        provider: ProviderKind::ClaudeCode,
        model: None,
        effort: None,
        fast_mode: false,
        mode: SessionMode::AcceptEdits,
        status: orbit_protocol::AgentStatus::Idle,
        parent_agent_id: None,
        parent_host_id: None,
        latest_seq: 0,
        timeline_epoch: 0,
        created_at: now,
        updated_at: now,
        archived_at: None,
        background: false,
        auto_archive: false,
        profile_id: None,
        labels: HashMap::new(),
        attention: AttentionState::None,
        last_activity_at: Some(now),
        last_human_prompt_at: None,
        queued_prompts: Vec::new(),
        read_seq: 0,
        is_pinned: false,
        pinned_order: 0,
        handle: None,
        cluster_suggestion: None,
        task_summary: None,
        forked_from_agent_id: None,
        forked_at_seq: None,
        acp_agent_id: None,
        has_pending_async_work: false,
        waiting_on: None,
        foreground_started_at_ms: None,
    }
}

// ============================================================================
// PITFALL 1: Claude Multi-Turn Interrupt + Queue Flush (No Off-By-One)
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_01_claude_no_off_by_one_on_multi_turn_interrupt_and_queue_flush() {
    install_mock_script(
        &MOCK_CLAUDE_PATH,
        ProviderKind::ClaudeCode,
        "mock_claude_reg.py",
        MOCK_CLAUDE_SCRIPT,
    );
    let home = new_temp_dir("p1_h");
    let work = new_temp_dir("p1_w");

    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let uri = rt
        .build_pairing_offer(vec![format!("ws://{addr}/ws")], None)
        .expect("offer")
        .to_qr_uri()
        .expect("uri");
    let (core, host_id) = open_and_connect_core(home.join("c1.db"), uri).await;

    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "ECHO=ALPHA",
        None,
    );

    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            async move {
                c.host_detail(&hid).is_some_and(|d| {
                    d.agents.iter().any(|a| {
                        !a.agent_id.starts_with("opt_") && !a.is_running && a.latest_seq > 0
                    })
                })
            }
        })
        .await,
        "Turn 1 (ALPHA) must finish idle"
    );
    let agent_id = core
        .host_detail(&host_id)
        .expect("detail")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_"))
        .expect("real agent")
        .agent_id;
    core.open_agent_timeline(&host_id, &agent_id);
    assert!(
        wait_until(Duration::from_secs(8), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move { stage_settled_with_text(&c, &hid, &aid, "REPLY=ALPHA") }
        })
        .await,
        "Turn 1 reply must contain REPLY=ALPHA"
    );

    // Turn 2: normal sequential turn
    core.send_prompt(&host_id, &agent_id, "ECHO=BETA");
    assert!(
        wait_until(Duration::from_secs(10), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move { stage_settled_with_text(&c, &hid, &aid, "REPLY=BETA") }
        })
        .await,
        "Turn 2 must finish with REPLY=BETA"
    );

    // Turn 3: slow active turn -> wait until streaming chunk arrives -> explicit interrupt replacement
    core.send_prompt(&host_id, &agent_id, "ECHO=SLOW_CANCEL SLEEP_MS=4000");
    assert!(
        wait_until(Duration::from_secs(10), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move { stage_has_text(&c, &hid, &aid, "STREAMING=SLOW_CANCEL") }
        })
        .await,
        "Slow turn must begin streaming before interrupt-flush"
    );

    core.send_prompt_with_behavior(
        &host_id,
        &agent_id,
        "ECHO=FLUSH_WINNER",
        None,
        Vec::new(),
        orbit_protocol::ActiveTurnBehavior::Interrupt,
    );

    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move { stage_settled_with_text(&c, &hid, &aid, "REPLY=FLUSH_WINNER") }
        })
        .await,
        "Flushed prompt must complete cleanly with REPLY=FLUSH_WINNER"
    );

    let after_flush = core.agent_stage(&host_id, &agent_id);
    assert!(
        !after_flush.turns.iter().any(|t| turn_reply_texts(t)
            .iter()
            .any(|s| s.contains("REPLY=SLOW_CANCEL"))),
        "Interrupted SLOW_CANCEL turn must not emit REPLY=SLOW_CANCEL"
    );

    // Turn 4: subsequent turn after interrupt-flush must align 1:1 (zero off-by-one shift!)
    core.send_prompt(&host_id, &agent_id, "ECHO=POST_FLUSH_FINAL");
    assert!(
        wait_until(Duration::from_secs(10), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move { stage_settled_with_text(&c, &hid, &aid, "REPLY=POST_FLUSH_FINAL") }
        })
        .await,
        "Final turn must complete with REPLY=POST_FLUSH_FINAL"
    );

    let final_stage = core.agent_stage(&host_id, &agent_id);
    let last_turn = final_stage.turns.last().expect("final turn");
    assert!(
        turn_user_prompt_text(last_turn).contains("ECHO=POST_FLUSH_FINAL"),
        "Final turn user prompt must be ECHO=POST_FLUSH_FINAL, got {:?}",
        turn_user_prompt_text(last_turn)
    );
    let last_replies = turn_reply_texts(last_turn);
    assert!(
        last_replies
            .iter()
            .any(|s| s.contains("REPLY=POST_FLUSH_FINAL")),
        "Final turn reply must contain REPLY=POST_FLUSH_FINAL without 1-turn lag, got {:?}",
        last_replies
    );

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 2: Codex Multi-Turn Steer & Interrupt (No Off-By-One)
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_02_codex_no_off_by_one_on_multi_turn_steer_and_interrupt() {
    install_mock_script(
        &MOCK_CODEX_PATH,
        ProviderKind::Codex,
        "mock_codex_reg.py",
        MOCK_CODEX_SCRIPT,
    );
    let home = new_temp_dir("p2_h");
    let work = new_temp_dir("p2_w");

    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let uri = rt
        .build_pairing_offer(vec![format!("ws://{addr}/ws")], None)
        .expect("offer")
        .to_qr_uri()
        .expect("uri");
    let (core, host_id) = open_and_connect_core(home.join("c2.db"), uri).await;

    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::Codex,
        SessionMode::AcceptEdits,
        "ECHO=CODEX_1",
        None,
    );

    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            async move {
                c.host_detail(&hid).is_some_and(|d| {
                    d.agents.iter().any(|a| {
                        !a.agent_id.starts_with("opt_") && !a.is_running && a.latest_seq > 0
                    })
                })
            }
        })
        .await,
        "Codex Turn 1 must finish idle"
    );
    let agent_id = core
        .host_detail(&host_id)
        .expect("detail")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_"))
        .expect("codex agent")
        .agent_id;
    core.open_agent_timeline(&host_id, &agent_id);

    assert!(
        wait_until(Duration::from_secs(8), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move { stage_settled_with_text(&c, &hid, &aid, "REPLY=CODEX_1") }
        })
        .await,
        "Codex Turn 1 must reply with REPLY=CODEX_1"
    );

    // Slow turn -> steer active turn mid-flight
    core.send_prompt(&host_id, &agent_id, "ECHO=CODEX_STEER_BASE SLEEP_MS=2000");
    assert!(
        wait_until(Duration::from_secs(10), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move { stage_has_text(&c, &hid, &aid, "STREAMING=CODEX_STEER_BASE") }
        })
        .await,
        "Codex slow steer base turn must start streaming"
    );
    core.send_prompt_with_behavior(
        &host_id,
        &agent_id,
        "ECHO=CODEX_STEERED",
        None,
        Vec::new(),
        orbit_protocol::ActiveTurnBehavior::Steer,
    );
    assert!(
        wait_until(Duration::from_secs(10), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move {
                stage_settled_with_text(&c, &hid, &aid, "REPLY=CODEX_STEER_BASE+CODEX_STEERED")
            }
        })
        .await,
        "Steered Codex turn must incorporate CODEX_STEERED and settle idle"
    );

    // Slow turn -> interrupt replacement
    core.send_prompt(&host_id, &agent_id, "ECHO=CODEX_SLOW SLEEP_MS=4000");
    assert!(
        wait_until(Duration::from_secs(10), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move { stage_has_text(&c, &hid, &aid, "STREAMING=CODEX_SLOW") }
        })
        .await,
        "Codex slow turn must start streaming before interrupt"
    );
    core.send_prompt_with_behavior(
        &host_id,
        &agent_id,
        "ECHO=CODEX_REPLACE",
        None,
        Vec::new(),
        orbit_protocol::ActiveTurnBehavior::Interrupt,
    );
    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move { stage_settled_with_text(&c, &hid, &aid, "REPLY=CODEX_REPLACE") }
        })
        .await,
        "Interrupt replacement turn must finish with REPLY=CODEX_REPLACE"
    );
    assert!(
        !stage_has_text(&core, &host_id, &agent_id, "REPLY=CODEX_SLOW"),
        "Interrupted Codex slow turn must not finish with REPLY=CODEX_SLOW"
    );

    // Final turn after steer + interrupt must align 1:1
    core.send_prompt(&host_id, &agent_id, "ECHO=CODEX_AFTER");
    assert!(
        wait_until(Duration::from_secs(10), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move { stage_settled_with_text(&c, &hid, &aid, "REPLY=CODEX_AFTER") }
        })
        .await,
        "Post-interrupt Codex turn must finish with REPLY=CODEX_AFTER"
    );

    let final_stage = core.agent_stage(&host_id, &agent_id);
    let last_turn = final_stage.turns.last().expect("final codex turn");
    assert!(
        turn_user_prompt_text(last_turn).contains("ECHO=CODEX_AFTER"),
        "Final turn prompt must be ECHO=CODEX_AFTER"
    );
    let last_replies = turn_reply_texts(last_turn);
    assert!(
        last_replies.iter().any(|s| s.contains("REPLY=CODEX_AFTER")),
        "Final turn reply must match ECHO=CODEX_AFTER without lag, got {:?}",
        last_replies
    );

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 3: Tail-First Stage Pagination + FetchTimelineBefore + Lazy Diff
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_03_tail_first_pagination_fetch_before_and_lazy_tool_diff() {
    let home = new_temp_dir("p3_h");
    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");

    let ws_id = "ws_pag_1";
    let agent_id = "ag_pag_1";
    let cwd = home.to_string_lossy().to_string();
    rt.store
        .upsert_workspace(&make_seed_workspace(ws_id, &cwd, "Pagination Repo"))
        .expect("upsert ws");
    rt.store
        .upsert_agent(&make_seed_agent(agent_id, ws_id, &cwd, "Big Session"), None)
        .expect("upsert agent");

    // Construct a 500-line unified diff on Turn 209
    let mut big_diff = String::from(
        "diff --git a/src/big.rs b/src/big.rs\n--- a/src/big.rs\n+++ b/src/big.rs\n@@ -1,0 +1,500 @@\n",
    );
    for line_no in 1..=500 {
        big_diff.push_str(&format!(
            "+pub fn big_fn_{line_no}() -> usize {{ {line_no} }}\n"
        ));
    }

    let mut diff_seq = 0_u64;
    for turn_no in 1..=210_u32 {
        rt.store
            .append_timeline_event(
                agent_id,
                1,
                Some(&format!("t_{turn_no}")),
                TimelinePayload::UserPrompt {
                    message_id: format!("u_{turn_no}"),
                    text: format!("PROMPT_{turn_no}"),
                    badges: Vec::new(),
                },
            )
            .expect("append prompt");
        if turn_no == 209 {
            let ev = rt
                .store
                .append_timeline_event(
                    agent_id,
                    1,
                    Some("t_209"),
                    TimelinePayload::ToolCall {
                        call_id: "tc_diff_209".into(),
                        status: ToolCallStatus::Completed,
                        detail: ToolCallDetail::FileEdit {
                            path: "src/big.rs".into(),
                            unified_diff: Some(big_diff.clone()),
                        },
                        background_task: None,
                    },
                )
                .expect("append tool diff");
            diff_seq = ev.seq;
        }
        rt.store
            .append_timeline_event(
                agent_id,
                1,
                Some(&format!("t_{turn_no}")),
                TimelinePayload::AssistantMessage {
                    item_id: format!("a_{turn_no}"),
                    text: format!("ANSWER_{turn_no}"),
                    streaming: false,
                },
            )
            .expect("append answer");
    }
    assert!(diff_seq > 0, "diff_seq must be recorded");

    let uri = rt
        .build_pairing_offer(vec![format!("ws://{addr}/ws")], None)
        .expect("offer")
        .to_qr_uri()
        .expect("uri");
    let (core, host_id) = open_and_connect_core(home.join("c3.db"), uri).await;

    core.open_agent_timeline(&host_id, agent_id);
    assert!(
        wait_until(Duration::from_secs(10), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            async move {
                let d = c.agent_stage_delta_by_request(&AgentStageDeltaRequest {
                    host_id: hid,
                    agent_id: agent_id.into(),
                    since_revision: 0,
                    since_aux_revision: None,
                    turn_limit: Some(40),
                    since_window_start_turn_index: None,
                });
                d.latest_seq >= 421 && !d.changed_turns.is_empty()
            }
        })
        .await,
        "Initial tail catchup must load tail turns with latest_seq >= 421"
    );

    let initial_delta = core.agent_stage_delta_by_request(&AgentStageDeltaRequest {
        host_id: host_id.clone(),
        agent_id: agent_id.into(),
        since_revision: 0,
        since_aux_revision: None,
        turn_limit: Some(40),
        since_window_start_turn_index: None,
    });
    assert!(
        initial_delta.changed_turns.len() <= 40,
        "Initial windowed delta must return at most 40 turns, got {}",
        initial_delta.changed_turns.len()
    );
    assert!(
        initial_delta.has_older_turns,
        "has_older_turns must be true"
    );
    assert!(
        initial_delta.has_older_history,
        "has_older_history must be true"
    );
    assert!(
        initial_delta.oldest_loaded_seq > 1,
        "Tail catchup must start after seq 1, got {}",
        initial_delta.oldest_loaded_seq
    );
    let last_turn = initial_delta.changed_turns.last().expect("tail turn");
    assert!(turn_user_prompt_text(last_turn).contains("PROMPT_210"));
    assert!(
        turn_reply_texts(last_turn)
            .iter()
            .any(|s| s.contains("ANSWER_210"))
    );

    let opts_delta = core.agent_stage_delta_with_options(&host_id, agent_id, 0, None, Some(40));
    assert!(
        opts_delta.has_older_history,
        "agent_stage_delta_with_options must propagate has_older_history"
    );

    // Lazy on-demand tool diff must recover the full 500-line FileEdit diff
    let diffs = core.get_tool_call_diff(&host_id, agent_id, diff_seq);
    assert!(
        !diffs.is_empty(),
        "get_tool_call_diff must return parsed FileEdit diff"
    );
    assert!(
        diffs[0].additions >= 500 || diffs.iter().map(|d| d.lines.len()).sum::<usize>() >= 400,
        "Lazy diff must preserve full additions/rendered lines, got {:?}",
        (diffs[0].additions, diffs[0].lines.len())
    );

    // Paginate backward over FetchTimelineBefore until all 210 turns reach seq 1
    let mut prev_oldest = initial_delta.oldest_loaded_seq;
    for _ in 0..10 {
        if prev_oldest <= 1 {
            break;
        }
        let dispatched = core.load_older_agent_timeline(&host_id, agent_id, 150);
        if !dispatched {
            break;
        }
        let decreased = wait_until(Duration::from_secs(8), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            async move {
                let d = c.agent_stage_delta_with_options(&hid, agent_id, 0, None, Some(40));
                d.oldest_loaded_seq > 0 && d.oldest_loaded_seq < prev_oldest
            }
        })
        .await;
        assert!(
            decreased,
            "FetchTimelineBefore must lower oldest_loaded_seq below {prev_oldest}"
        );
        prev_oldest = core
            .agent_stage_delta_with_options(&host_id, agent_id, 0, None, Some(40))
            .oldest_loaded_seq;
    }

    let full_delta = core.agent_stage_delta_with_options(&host_id, agent_id, 0, None, None);
    assert_eq!(full_delta.oldest_loaded_seq, 1);
    assert!(!full_delta.has_older_history);

    let full_stage = core.agent_stage(&host_id, agent_id);
    assert_eq!(
        full_stage.turns.len(),
        210,
        "All 210 turns must be reconstructed after paging"
    );
    for (idx, turn) in full_stage.turns.iter().enumerate() {
        let expected = format!("PROMPT_{}", idx + 1);
        assert_eq!(
            turn_user_prompt_text(turn),
            expected,
            "Missing or out-of-order turn {}",
            idx + 1
        );
        if idx > 0 {
            assert!(
                turn.anchor_seq > full_stage.turns[idx - 1].anchor_seq,
                "anchor_seq must strictly increase across paginated history"
            );
        }
    }

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 4: Off-LAN Relay Propagation & Fleet ConfigureHostRelay
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_04_off_lan_relay_propagation_and_fleet_configure_host_relay() {
    let tmp_root = new_temp_dir("p4_r");
    let home_a = tmp_root.join("ha");
    let home_b = tmp_root.join("hb");
    std::fs::create_dir_all(&home_a).expect("mkdir ha");
    std::fs::create_dir_all(&home_b).expect("mkdir hb");

    let pubkey_a = DaemonRuntime::bootstrap(&home_a)
        .await
        .expect("boot a")
        .keypair
        .public_key_b64
        .clone();
    let pubkey_b = DaemonRuntime::bootstrap(&home_b)
        .await
        .expect("boot b")
        .keypair
        .public_key_b64
        .clone();

    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .expect("bind relay");
    let relay_addr = relay_listener.local_addr().expect("relay addr");
    drop(relay_listener);
    let relay_url = format!("ws://{relay_addr}");

    let mut allowed = HashSet::new();
    allowed.insert(pubkey_a);
    allowed.insert(pubkey_b);
    let relay_handle = tokio::spawn(async move {
        let _ = run_relay(RelayConfig {
            listen_addr: relay_addr,
            allowed_pubkeys: Arc::new(allowed),
            fleet_token: None,
        })
        .await;
    });
    tokio::time::sleep(Duration::from_millis(80)).await;

    let (addr_a, rt_a) = spawn_embedded_daemon(home_a.clone(), None)
        .await
        .expect("spawn daemon a");
    let (addr_b, rt_b) = spawn_embedded_daemon(home_b.clone(), None)
        .await
        .expect("spawn daemon b");

    assert!(rt_a.effective_host_info().await.relay_url.is_none());
    assert!(rt_b.effective_host_info().await.relay_url.is_none());

    // Desktop core #1 pairs with both daemons directly (without relay initially)
    let core1 = open_core(tmp_root.join("c1.db")).await;
    let uri_a = rt_a
        .build_pairing_offer(vec![format!("ws://{addr_a}/ws")], None)
        .expect("offer a")
        .to_qr_uri()
        .expect("uri a");
    let uri_b = rt_b
        .build_pairing_offer(vec![format!("ws://{addr_b}/ws")], None)
        .expect("offer b")
        .to_qr_uri()
        .expect("uri b");
    let hid_a = core1.pair_host(&uri_a).expect("pair a").host_id;
    let hid_b = core1.pair_host(&uri_b).expect("pair b").host_id;
    core1.connect_all_hosts();

    assert!(
        wait_until(Duration::from_secs(10), || {
            let c = Arc::clone(&core1);
            let ha = hid_a.clone();
            let hb = hid_b.clone();
            async move {
                let a_ok = c
                    .host_detail(&ha)
                    .is_some_and(|d| d.host.connection_state == HostConnectionState::OnlineDirect);
                let b_ok = c
                    .host_detail(&hb)
                    .is_some_and(|d| d.host.connection_state == HostConnectionState::OnlineDirect);
                a_ok && b_ok
            }
        })
        .await,
        "Desktop core1 must connect directly to both daemons"
    );

    let updated = core1
        .apply_relay_to_fleet(&relay_url)
        .expect("apply_relay_to_fleet");
    assert_eq!(updated, 2);

    assert!(
        wait_until(Duration::from_secs(10), || {
            let ra = Arc::clone(&rt_a);
            let rb = Arc::clone(&rt_b);
            let rurl = relay_url.clone();
            async move {
                ra.effective_host_info().await.relay_url.as_deref() == Some(rurl.as_str())
                    && rb.effective_host_info().await.relay_url.as_deref() == Some(rurl.as_str())
            }
        })
        .await,
        "Both daemons must receive ConfigureHostRelay and expose effective_host_info().relay_url"
    );

    // Wait briefly until both daemons finish outbound relay registration
    let secret_a = rt_a.pairing_secret.clone();
    let secret_b = rt_b.pairing_secret.clone();
    let pk_a = rt_a.keypair.public_key_b64.clone();
    let pk_b = rt_b.keypair.public_key_b64.clone();
    assert!(
        wait_until(Duration::from_secs(8), || {
            let rurl = relay_url.clone();
            let pka = pk_a.clone();
            let sa = secret_a.clone();
            let pkb = pk_b.clone();
            let sb = secret_b.clone();
            async move {
                let ok_a = connect_via_relay(&rurl, &pka, &sa, None).await.is_ok();
                let ok_b = connect_via_relay(&rurl, &pkb, &sb, None).await.is_ok();
                ok_a && ok_b
            }
        })
        .await,
        "Both daemons must finish outbound registration on relay"
    );

    // Off-LAN Mobile core #2 has unreachable direct LAN endpoints and must connect to BOTH via OnlineRelay
    let core2 = open_core(tmp_root.join("c2.db")).await;
    let mob_uri_a = rt_a
        .build_pairing_offer(vec!["ws://127.0.0.1:1/ws".into()], Some(relay_url.clone()))
        .expect("mob offer a")
        .to_qr_uri()
        .expect("mob uri a");
    let mob_uri_b = rt_b
        .build_pairing_offer(vec!["ws://127.0.0.1:1/ws".into()], Some(relay_url.clone()))
        .expect("mob offer b")
        .to_qr_uri()
        .expect("mob uri b");
    let mob_ha = core2.pair_host(&mob_uri_a).expect("mob pair a").host_id;
    let mob_hb = core2.pair_host(&mob_uri_b).expect("mob pair b").host_id;
    core2.connect_all_hosts();

    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core2);
            let ha = mob_ha.clone();
            let hb = mob_hb.clone();
            async move {
                let a_ok = c
                    .host_detail(&ha)
                    .is_some_and(|d| d.host.connection_state == HostConnectionState::OnlineRelay);
                let b_ok = c
                    .host_detail(&hb)
                    .is_some_and(|d| d.host.connection_state == HostConnectionState::OnlineRelay);
                a_ok && b_ok
            }
        })
        .await,
        "Off-LAN client must reach both fleet hosts over OnlineRelay"
    );

    // Fresh core #3 connecting directly without relay_url must auto-adopt Daemon A's relay_url from Welcome
    let core3 = open_core(tmp_root.join("c3.db")).await;
    let welcome_uri_a = rt_a
        .build_pairing_offer(vec![format!("ws://{addr_a}/ws")], None)
        .expect("welcome offer a")
        .to_qr_uri()
        .expect("welcome uri a");
    let w_ha = core3.pair_host(&welcome_uri_a).expect("pair c3").host_id;
    core3.connect_host_async(w_ha.clone());
    assert!(
        wait_until(Duration::from_secs(10), || {
            let c = Arc::clone(&core3);
            let ha = w_ha.clone();
            let rurl = relay_url.clone();
            async move {
                c.host_detail(&ha).is_some_and(|d| {
                    d.host.connection_state == HostConnectionState::OnlineDirect
                        && d.host.relay_url.as_deref() == Some(rurl.as_str())
                })
            }
        })
        .await,
        "Client pairing directly without relay_url must auto-adopt host's relay_url from Welcome"
    );

    drop_core(core1).await;
    drop_core(core2).await;
    drop_core(core3).await;
    drop(rt_a);
    drop(rt_b);
    relay_handle.abort();
}

// ============================================================================
// PITFALL 5: Mission Workspace Worktree Isolation & Historical Handle Alias
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_05_mission_workspace_parallel_worktree_isolation_and_handle_alias() {
    install_mock_script(
        &MOCK_CLAUDE_PATH,
        ProviderKind::ClaudeCode,
        "mock_claude_reg.py",
        MOCK_CLAUDE_SCRIPT,
    );
    let home = new_temp_dir("p5_h");
    let repo = new_temp_dir("p5_repo");
    init_git_repo(&repo);

    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let uri = rt
        .build_pairing_offer(vec![format!("ws://{addr}/ws")], None)
        .expect("offer")
        .to_qr_uri()
        .expect("uri");
    let (core, host_id) = open_and_connect_core(home.join("c5.db"), uri).await;

    core.create_agent_with_profile(
        orbit_client_core::app_core::CreateAgentRequest {
            host_id: &host_id,
            cwd: &repo.to_string_lossy(),
            extra_dirs: Vec::new(),
            provider: ProviderKind::ClaudeCode,
            acp_agent_id: None,
            model: None,
            effort: None,
            fast_mode: None,
            mode: SessionMode::AcceptEdits,
            initial_prompt: "[MOCK:FORK_WORKTREE]",
            initial_display_prompt: None,
            initial_badges: Vec::new(),
            worktree_branch: None,
            workspace_id: None,
            handle: Some("alpha".into()),
            auto_cluster: Some(false),
        },
        None,
    );

    assert!(
        wait_until(Duration::from_secs(20), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            async move {
                let Some(d) = c.host_detail(&hid) else {
                    return false;
                };
                let alpha = d.agents.iter().find(|a| {
                    !a.agent_id.starts_with("opt_") && a.handle.as_deref() == Some("alpha")
                });
                let beta = d.agents.iter().find(|a| {
                    !a.agent_id.starts_with("opt_") && a.handle.as_deref() == Some("beta")
                });
                match (alpha, beta) {
                    (Some(a), Some(b)) => {
                        !a.is_running
                            && !b.is_running
                            && a.latest_seq > 0
                            && b.latest_seq > 0
                            && a.workspace_id == b.workspace_id
                    }
                    _ => false,
                }
            }
        })
        .await,
        "@alpha and worktree-isolated @beta must both finish in the same Mission Workspace"
    );

    let detail = core.host_detail(&host_id).expect("detail");
    let alpha = detail
        .agents
        .iter()
        .find(|a| a.handle.as_deref() == Some("alpha"))
        .expect("alpha");
    let beta = detail
        .agents
        .iter()
        .find(|a| a.handle.as_deref() == Some("beta"))
        .expect("beta");
    assert_eq!(alpha.workspace_id, beta.workspace_id);
    assert_ne!(
        alpha.cwd, beta.cwd,
        "@beta spawned with worktree=true must run in an isolated checkout directory"
    );
    let alpha_id = alpha.agent_id.clone();
    let beta_id = beta.agent_id.clone();

    core.open_agent_timeline(&host_id, &alpha_id);
    core.open_agent_timeline(&host_id, &beta_id);

    // Check workspace_peers reports 0 shared checkout peers and beta isolated
    core.send_prompt(&host_id, &alpha_id, "[MOCK:CHECK_PEERS]");
    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = alpha_id.clone();
            async move {
                stage_settled_with_text(&c, &hid, &aid, "SHARED_COUNT=0 BETA_ISOLATED=True")
            }
        })
        .await,
        "workspace_peers must report zero shared_checkout_peers and BETA_ISOLATED=True"
    );

    // Rename @beta -> @beta-renamed and ensure @alpha messaging legacy `TARGET=beta` still resolves
    core.update_agent_with_handle(
        &host_id,
        &beta_id,
        None,
        None,
        None,
        None,
        None,
        Some("beta-renamed".into()),
    );
    assert!(
        wait_until(Duration::from_secs(10), || {
            let store = Arc::clone(&rt.store);
            let bid = beta_id.clone();
            async move {
                store.get_agent(&bid).ok().flatten().is_some_and(|a| {
                    a.handle.as_deref() == Some("beta-renamed")
                        && a.labels
                            .get(orbit_store::LABEL_HANDLE_ALIASES)
                            .is_some_and(|raw| raw.split(',').any(|x| x.trim() == "beta"))
                })
            }
        })
        .await,
        "Updating handle via UpdateAgent must persist `beta-renamed` and preserve old handle `beta` in orbit.handle_aliases"
    );

    core.send_prompt(
        &host_id,
        &alpha_id,
        "[MOCK:MSG_PEER] TARGET=beta TEXT=ECHO=ALIAS_PING",
    );
    let alpha_ok = wait_until(Duration::from_secs(15), || {
        let c = Arc::clone(&core);
        let hid = host_id.clone();
        let aid = alpha_id.clone();
        async move {
            stage_settled_with_text(&c, &hid, &aid, "MSG_OK=True RESOLVED_VIA_ALIAS=True")
        }
    })
    .await;
    assert!(
        alpha_ok,
        "message_peer with legacy handle `@beta` must succeed and report resolved_via_alias=true"
    );
    assert!(
        wait_until(Duration::from_secs(20), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let bid = beta_id.clone();
            async move { stage_settled_with_text(&c, &hid, &bid, "REPLY=ALIAS_PING") }
        })
        .await,
        "@beta-renamed must receive the peer message via historical handle alias and reply with REPLY=ALIAS_PING"
    );

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 6: Cross-Turn Late Assistant Finalization Dedup Over WS
// ============================================================================
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_06_late_assistant_finalization_cross_turn_dedup_over_ws() {
    let home = new_temp_dir("p6_h");
    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");

    let ws_id = "ws_dedup_1";
    let agent_id = "ag_dedup_1";
    let cwd = home.to_string_lossy().to_string();
    rt.store
        .upsert_workspace(&make_seed_workspace(ws_id, &cwd, "Dedup Repo"))
        .expect("upsert ws");
    rt.store
        .upsert_agent(
            &make_seed_agent(agent_id, ws_id, &cwd, "Dedup Session"),
            None,
        )
        .expect("upsert agent");

    let uri = rt
        .build_pairing_offer(vec![format!("ws://{addr}/ws")], None)
        .expect("offer")
        .to_qr_uri()
        .expect("uri");
    let (core1, host_id) = open_and_connect_core(home.join("c6_1.db"), uri.clone()).await;
    core1.open_agent_timeline(&host_id, agent_id);

    // Turn 1 user prompt + streaming partial reply
    let ev_u1 = rt
        .store
        .append_timeline_event(
            agent_id,
            1,
            Some("t1"),
            TimelinePayload::UserPrompt {
                message_id: "u1".into(),
                text: "Question 1".into(),
                badges: Vec::new(),
            },
        )
        .expect("append u1");
    let _ = rt
        .orchestrator
        .broadcast_tx
        .send(DaemonBroadcast::TimelineLive(ev_u1));

    let ev_m1_partial = rt
        .store
        .append_timeline_event(
            agent_id,
            1,
            Some("t1"),
            TimelinePayload::AssistantMessage {
                item_id: "m1".into(),
                text: "Answer 1 partial".into(),
                streaming: true,
            },
        )
        .expect("append m1 partial");
    let m1_seq = ev_m1_partial.seq;
    let _ = rt
        .orchestrator
        .broadcast_tx
        .send(DaemonBroadcast::TimelineLive(ev_m1_partial));

    assert!(
        wait_until(Duration::from_secs(8), || {
            let c = Arc::clone(&core1);
            let hid = host_id.clone();
            async move { stage_has_text(&c, &hid, agent_id, "Answer 1 partial") }
        })
        .await,
        "core1 must observe live Turn 1 partial streaming message"
    );

    // Turn 2 user prompt arrives BEFORE Turn 1 assistant finalization
    let ev_u2 = rt
        .store
        .append_timeline_event(
            agent_id,
            1,
            Some("t2"),
            TimelinePayload::UserPrompt {
                message_id: "u2".into(),
                text: "Question 2".into(),
                badges: Vec::new(),
            },
        )
        .expect("append u2");
    let _ = rt
        .orchestrator
        .broadcast_tx
        .send(DaemonBroadcast::TimelineLive(ev_u2));

    // Late Turn 1 finalization for item_id="m1" must update pre-boundary seq IN PLACE
    let (ev_m1_final, mutated) = rt
        .store
        .append_timeline_event_deduped(
            agent_id,
            1,
            Some("t1"),
            TimelinePayload::AssistantMessage {
                item_id: "m1".into(),
                text: "Answer 1 final".into(),
                streaming: false,
            },
        )
        .expect("late finalization m1");
    assert!(mutated, "Late finalization must update persisted row");
    assert_eq!(
        ev_m1_final.seq, m1_seq,
        "Late finalization must update pre-boundary seq {} in place instead of jumping after Question 2",
        m1_seq
    );
    let _ = rt
        .orchestrator
        .broadcast_tx
        .send(DaemonBroadcast::TimelineLive(ev_m1_final));

    // Turn 2 assistant finalization
    let ev_m2_final = rt
        .store
        .append_timeline_event(
            agent_id,
            1,
            Some("t2"),
            TimelinePayload::AssistantMessage {
                item_id: "m2".into(),
                text: "Answer 2 final".into(),
                streaming: false,
            },
        )
        .expect("append m2 final");
    let _ = rt
        .orchestrator
        .broadcast_tx
        .send(DaemonBroadcast::TimelineLive(ev_m2_final));

    assert!(
        wait_until(Duration::from_secs(8), || {
            let c = Arc::clone(&core1);
            let hid = host_id.clone();
            async move {
                let st = c.agent_stage(&hid, agent_id);
                st.turns.len() == 2
                    && turn_reply_texts(&st.turns[0])
                        .iter()
                        .any(|s| s == "Answer 1 final")
                    && turn_reply_texts(&st.turns[1])
                        .iter()
                        .any(|s| s == "Answer 2 final")
            }
        })
        .await,
        "Live core1 must keep Answer 1 final inside Turn 1 and Answer 2 final inside Turn 2"
    );

    // Fresh core2 connecting over WS must receive identical non-duplicated 2-turn stage
    let (core2, host_id2) = open_and_connect_core(home.join("c6_2.db"), uri).await;
    core2.open_agent_timeline(&host_id2, agent_id);
    assert!(
        wait_until(Duration::from_secs(8), || {
            let c = Arc::clone(&core2);
            let hid = host_id2.clone();
            async move { stage_has_text(&c, &hid, agent_id, "Answer 2 final") }
        })
        .await,
        "Fresh core2 catchup must load both turns"
    );

    for (label, st) in [
        ("core1", core1.agent_stage(&host_id, agent_id)),
        ("core2", core2.agent_stage(&host_id2, agent_id)),
    ] {
        assert_eq!(st.turns.len(), 2, "{label} must have exactly 2 turns");
        assert_eq!(turn_user_prompt_text(&st.turns[0]), "Question 1");
        assert_eq!(turn_user_prompt_text(&st.turns[1]), "Question 2");
        let t1_replies = turn_reply_texts(&st.turns[0]);
        let t2_replies = turn_reply_texts(&st.turns[1]);
        assert!(
            t1_replies.iter().any(|s| s == "Answer 1 final"),
            "{label} Turn 1 must contain Answer 1 final, got {:?}",
            t1_replies
        );
        assert!(
            t2_replies.iter().any(|s| s == "Answer 2 final")
                && !t2_replies.iter().any(|s| s.contains("Answer 1")),
            "{label} Turn 2 must contain only Answer 2 final without leaking Answer 1, got {:?}",
            t2_replies
        );
        assert_eq!(
            st.turns[0].turn_diffs.len() + st.turns[1].turn_diffs.len(),
            0
        );
    }

    drop_core(core1).await;
    drop_core(core2).await;
    drop(rt);
}

#[cfg(unix)]
fn is_non_zombie_pid_alive(pid: u32) -> bool {
    if pid <= 1 {
        return false;
    }
    #[cfg(target_os = "linux")]
    {
        let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) else {
            return false;
        };
        let Some(rparen) = stat.rfind(')') else {
            return false;
        };
        let state = stat[rparen + 1..].trim_start().chars().next();
        !matches!(state, None | Some('Z') | Some('X'))
    }
    #[cfg(all(unix, not(target_os = "linux")))]
    {
        let Ok(out) = std::process::Command::new("ps")
            .args(["-p", &pid.to_string(), "-o", "state="])
            .output()
        else {
            return false;
        };
        if !out.status.success() {
            return false;
        }
        let state = String::from_utf8_lossy(&out.stdout);
        let trimmed = state.trim();
        !trimmed.is_empty() && !trimmed.starts_with('Z') && !trimmed.starts_with('X')
    }
}

#[cfg(unix)]
fn list_shim_pid_files(shims_dir: &Path) -> Vec<PathBuf> {
    let Ok(entries) = std::fs::read_dir(shims_dir) else {
        return Vec::new();
    };
    let mut files: Vec<PathBuf> = entries
        .filter_map(Result::ok)
        .map(|entry| entry.path())
        .filter(|path| path.extension().and_then(|ext| ext.to_str()) == Some("pid"))
        .collect();
    files.sort();
    files
}

#[cfg(unix)]
fn parse_shim_pid_record(pid_path: &Path) -> Option<(u32, Option<u32>)> {
    let raw = std::fs::read_to_string(pid_path).ok()?;
    let val: serde_json::Value = serde_json::from_str(&raw).ok()?;
    let shim_pid = u32::try_from(val.get("shim_pid")?.as_u64()?).ok()?;
    let child_pid = val
        .get("child_pid")
        .and_then(|v| v.as_u64())
        .and_then(|n| u32::try_from(n).ok());
    Some((shim_pid, child_pid))
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_07_archive_agent_terminates_only_target_shim_pgid_without_signaling_siblings() {
    install_mock_script(
        &MOCK_CLAUDE_PATH,
        ProviderKind::ClaudeCode,
        "mock_claude_reg.py",
        MOCK_CLAUDE_SCRIPT,
    );

    let home = new_temp_dir("p7_h");
    let work = home.join("work");
    std::fs::create_dir_all(&work).expect("create work dir");
    let shims_dir = home.join("shims");

    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let uri = rt
        .build_pairing_offer(vec![format!("ws://{addr}/ws")], None)
        .expect("offer")
        .to_qr_uri()
        .expect("uri");
    let (core, host_id) = open_and_connect_core(home.join("c7.db"), uri).await;

    // 1. Spawn Agent A and wait until its shim .pid file and initial turn settle.
    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "ECHO=AGENT_A",
        None,
    );
    assert!(
        wait_until(Duration::from_secs(20), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let sd = shims_dir.clone();
            async move {
                let agents_ready = c.host_detail(&hid).is_some_and(|d| {
                    let real: Vec<_> = d
                        .agents
                        .iter()
                        .filter(|a| !a.agent_id.starts_with("opt_"))
                        .collect();
                    real.len() == 1 && real[0].latest_seq > 0 && !real[0].is_running
                });
                agents_ready && list_shim_pid_files(&sd).len() == 1
            }
        })
        .await,
        "Agent A should spawn, write its shim .pid, and finish initial turn"
    );

    let agent_a_id = core
        .host_detail(&host_id)
        .expect("host detail after A")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_"))
        .expect("agent A summary")
        .agent_id;
    let a_pid_path = list_shim_pid_files(&shims_dir)
        .into_iter()
        .next()
        .expect("agent A .pid path");
    let a_sock_path = a_pid_path.with_extension("sock");
    let (a_shim_pid, a_child_pid) =
        parse_shim_pid_record(&a_pid_path).expect("parse agent A shim pid record");
    assert!(a_shim_pid > 1);

    // 2. Spawn Agent B and wait until its distinct shim .pid file and initial turn settle.
    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "ECHO=AGENT_B",
        None,
    );
    assert!(
        wait_until(Duration::from_secs(20), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let sd = shims_dir.clone();
            async move {
                let agents_ready = c.host_detail(&hid).is_some_and(|d| {
                    let real: Vec<_> = d
                        .agents
                        .iter()
                        .filter(|a| !a.agent_id.starts_with("opt_"))
                        .collect();
                    real.len() == 2 && real.iter().all(|a| a.latest_seq > 0 && !a.is_running)
                });
                agents_ready && list_shim_pid_files(&sd).len() == 2
            }
        })
        .await,
        "Agent B should spawn, write its distinct shim .pid, and finish initial turn"
    );

    let agent_b_id = core
        .host_detail(&host_id)
        .expect("host detail after B")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_") && a.agent_id != agent_a_id)
        .expect("agent B summary")
        .agent_id;
    let b_pid_path = list_shim_pid_files(&shims_dir)
        .into_iter()
        .find(|p| p != &a_pid_path)
        .expect("agent B .pid path");
    let b_sock_path = b_pid_path.with_extension("sock");
    let (b_shim_pid, b_child_pid) =
        parse_shim_pid_record(&b_pid_path).expect("parse agent B shim pid record");
    assert!(b_shim_pid > 1);
    assert_ne!(a_shim_pid, b_shim_pid);

    // 3. Spawn an independent sibling canary in its own PGID to guard against kill(-1, SIGTERM).
    let mut canary = tokio::process::Command::new("sleep")
        .arg("30")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .process_group(0)
        .spawn()
        .expect("spawn external sibling canary");

    // 4. Archive Agent A and verify ONLY Agent A's shim/PGID terminates.
    core.archive_agent(&host_id, &agent_a_id);

    let store_ref = rt.store.clone();
    let aid_check = agent_a_id.clone();
    let a_pid_check = a_pid_path.clone();
    let a_sock_check = a_sock_path.clone();
    let a_archived_and_dead = wait_until(Duration::from_secs(15), || {
        let store = store_ref.clone();
        let aid = aid_check.clone();
        let pid_p = a_pid_check.clone();
        let sock_p = a_sock_check.clone();
        async move {
            let archived = store
                .get_agent(&aid)
                .ok()
                .flatten()
                .is_some_and(|a| a.archived_at.is_some());
            if !archived || pid_p.exists() {
                return false;
            }
            if orbit_shim::probe_existing_shim(&sock_p).await {
                return false;
            }
            if is_non_zombie_pid_alive(a_shim_pid) {
                return false;
            }
            a_child_pid.is_none_or(|p| p <= 1 || !is_non_zombie_pid_alive(p))
        }
    })
    .await;

    let canary_status = canary.try_wait();

    // Clean up canary unconditionally before any assertions so no sleep process leaks on failure.
    let _ = canary.kill().await;
    let _ = canary.wait().await;

    assert!(
        a_archived_and_dead,
        "Agent A ({agent_a_id}) should be archived with dead shim {a_shim_pid} and removed .pid/.sock"
    );
    assert!(
        matches!(canary_status, Ok(None)),
        "external sibling canary must remain running when Agent A is archived, got {canary_status:?}"
    );

    // 5. Verify Agent B's shim + provider remain intact and functional.
    assert!(b_pid_path.exists(), "Agent B .pid must remain intact");
    assert!(
        orbit_shim::probe_existing_shim(&b_sock_path).await,
        "Agent B shim socket must remain reachable"
    );
    assert!(
        is_non_zombie_pid_alive(b_shim_pid),
        "Agent B shim PID {b_shim_pid} must stay alive"
    );
    if let Some(cpid) = b_child_pid {
        assert!(
            is_non_zombie_pid_alive(cpid),
            "Agent B child PID {cpid} must stay alive"
        );
    }

    core.open_agent_timeline(&host_id, &agent_b_id);
    core.send_prompt(&host_id, &agent_b_id, "ECHO=STILL_ALIVE");
    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_b_id.clone();
            async move { stage_settled_with_text(&c, &hid, &aid, "REPLY=STILL_ALIVE") }
        })
        .await,
        "Agent B should still process prompts cleanly after Agent A is archived"
    );

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 8: Multi-Agent Non-Interrupting Delivery, Stall Telemetry & Preemption
// ============================================================================
#[cfg(unix)]
fn collect_stage_agent_messages(
    stage: &orbit_client_core::stage::AgentStageView,
) -> Vec<&TimelineItemView> {
    let mut out = Vec::new();
    for turn in &stage.turns {
        if let Some(item @ TimelineItemView::AgentMessage { .. }) = turn.agent_message.as_ref() {
            out.push(item);
        }
        for seg in &turn.live_segments {
            if let TurnLiveSegmentView::AgentMessage { item, .. } = seg {
                out.push(item);
            }
        }
        for item in &turn.folded_steps {
            if matches!(item, TimelineItemView::AgentMessage { .. }) {
                out.push(item);
            }
        }
    }
    out
}

#[cfg(unix)]
fn read_mock_acp_trace(trace_path: &Path) -> Vec<serde_json::Value> {
    let Ok(raw) = std::fs::read_to_string(trace_path) else {
        return Vec::new();
    };
    raw.lines()
        .filter(|line| !line.trim().is_empty())
        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
        .collect()
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_08_multi_agent_non_interrupting_delivery_and_stall_recovery() {
    install_mock_script(
        &MOCK_ANTIGRAVITY_PATH,
        ProviderKind::Antigravity,
        "mock_agy_reg.py",
        MOCK_ANTIGRAVITY_SCRIPT,
    );
    install_mock_script(
        &MOCK_CODEX_PATH,
        ProviderKind::Codex,
        "mock_codex_reg.py",
        MOCK_CODEX_SCRIPT,
    );
    install_mock_script(
        &MOCK_CLAUDE_PATH,
        ProviderKind::ClaudeCode,
        "mock_claude_reg.py",
        MOCK_CLAUDE_SCRIPT,
    );

    let home = new_temp_dir("p8_h");
    let work = new_temp_dir("p8_w");
    let trace_path = work.join(".mock_acp_trace.jsonl");

    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let uri = rt
        .build_pairing_offer(vec![format!("ws://{addr}/ws")], None)
        .expect("offer")
        .to_qr_uri()
        .expect("uri");
    let (core, host_id) = open_and_connect_core(home.join("c8.db"), uri).await;

    // Spawn Antigravity parent & wait until idle.
    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::Antigravity,
        SessionMode::AcceptEdits,
        "ECHO=PARENT_BOOT",
        None,
    );
    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            async move {
                c.host_detail(&hid).is_some_and(|d| {
                    d.agents.iter().any(|a| {
                        !a.agent_id.starts_with("opt_")
                            && a.provider == ProviderKind::Antigravity
                            && !a.is_running
                            && a.latest_seq > 0
                    })
                })
            }
        })
        .await,
        "Antigravity parent must boot and finish initial turn"
    );
    let parent_id = core
        .host_detail(&host_id)
        .expect("host detail")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_") && a.provider == ProviderKind::Antigravity)
        .expect("parent summary")
        .agent_id;
    core.open_agent_timeline(&host_id, &parent_id);
    assert!(
        wait_until(Duration::from_secs(8), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = parent_id.clone();
            async move { stage_settled_with_text(&c, &hid, &aid, "REPLY=PARENT_BOOT") }
        })
        .await,
        "Parent boot turn should render REPLY=PARENT_BOOT"
    );

    // Verify Scenario B baseline invariant on settled turn: latest_visible_progress_ms == latest_activity_ms.
    let boot_stage = core.agent_stage(&host_id, &parent_id);
    let boot_turn = boot_stage.turns.last().expect("boot turn present");
    assert!(boot_turn.latest_activity_ms.is_some());
    assert_eq!(
        boot_turn.latest_visible_progress_ms, boot_turn.latest_activity_ms,
        "settled reply turn must keep latest_visible_progress_ms equal to latest_activity_ms"
    );

    // Spawn Claude peer & wait until idle.
    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "ECHO=CLAUDE_BOOT",
        None,
    );
    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            async move {
                c.host_detail(&hid).is_some_and(|d| {
                    d.agents.iter().any(|a| {
                        !a.agent_id.starts_with("opt_")
                            && a.provider == ProviderKind::ClaudeCode
                            && !a.is_running
                            && a.latest_seq > 0
                    })
                })
            }
        })
        .await,
        "Claude peer must boot and finish initial turn"
    );
    let claude_id = core
        .host_detail(&host_id)
        .expect("host detail after claude")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_") && a.provider == ProviderKind::ClaudeCode)
        .expect("claude summary")
        .agent_id;

    // ------------------------------------------------------------------------
    // Scenario A: Non-interrupting multi-provider queueing & FIFO settlement
    // ------------------------------------------------------------------------
    let gate1 = work.join("gate1.flag");
    core.send_prompt(
        &host_id,
        &parent_id,
        &format!(
            "WAIT_FILE={} SPAWN_CODEX_PROMPT=ECHO=CODEX_NOTIFY ECHO=PARENT_T1",
            gate1.display()
        ),
    );

    // Wait for Codex child to finish AND its finish notification to coalesce & enter Queued state.
    assert!(
        wait_until(Duration::from_secs(20), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let pid = parent_id.clone();
            async move {
                let st = c.agent_stage(&hid, &pid);
                collect_stage_agent_messages(&st).iter().any(|it| {
                    matches!(
                        it,
                        TimelineItemView::AgentMessage {
                            delivery_status: Some(AgentMessageDeliveryStatus::Queued),
                            blocking_turn_id: Some(_),
                            ..
                        }
                    )
                })
            }
        })
        .await,
        "Codex finish notification must enqueue as Queued while parent turn is active"
    );

    // Now have Claude peer call MCP `send_agent_prompt` omitting `active_turn_behavior` (defaults to queue).
    core.send_prompt(
        &host_id,
        &claude_id,
        &format!("[MOCK:SEND_AGENT_PROMPT] TARGET_ID={parent_id} MSG=NOTIFY_TAG=CLAUDE_PEER"),
    );

    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let pid = parent_id.clone();
            async move {
                let st = c.agent_stage(&hid, &pid);
                let queued_count = collect_stage_agent_messages(&st)
                    .iter()
                    .filter(|it| {
                        matches!(
                            it,
                            TimelineItemView::AgentMessage {
                                delivery_status: Some(AgentMessageDeliveryStatus::Queued),
                                blocking_turn_id: Some(_),
                                ..
                            }
                        )
                    })
                    .count();
                queued_count >= 2
            }
        })
        .await,
        "Both Codex finish notification and Claude peer message must queue without interrupting parent"
    );

    let cancel_count_before_release = read_mock_acp_trace(&trace_path)
        .iter()
        .filter(|e| e.get("method").and_then(|v| v.as_str()) == Some("session/cancel"))
        .count();
    assert_eq!(
        cancel_count_before_release, 0,
        "agent notifications must trigger 0 session/cancel calls while parent is busy"
    );

    // Release gate1 -> parent finishes turn 1 and drains both queued items FIFO.
    std::fs::write(&gate1, "go").expect("write gate1");

    assert!(
        wait_until(Duration::from_secs(20), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let pid = parent_id.clone();
            async move {
                let parent_idle = c
                    .host_detail(&hid)
                    .and_then(|d| d.agents.into_iter().find(|a| a.agent_id == pid))
                    .is_some_and(|a| !a.is_running);
                if !parent_idle {
                    return false;
                }
                let st = c.agent_stage(&hid, &pid);
                let msgs = collect_stage_agent_messages(&st);
                msgs.len() >= 2
                    && msgs.iter().take(2).all(|it| {
                        matches!(
                            it,
                            TimelineItemView::AgentMessage {
                                delivery_status: Some(AgentMessageDeliveryStatus::Settled),
                                ..
                            }
                        )
                    })
                    && stage_has_text(&c, &hid, &pid, "REPLY=CODEX_NOTIFY")
                    && stage_has_text(&c, &hid, &pid, "REPLY=CLAUDE_PEER")
            }
        })
        .await,
        "Both queued notifications must drain FIFO and settle cleanly after gate1 release"
    );

    let st_after_a = core.agent_stage(&host_id, &parent_id);
    let msgs_a = collect_stage_agent_messages(&st_after_a);
    let mut dispatch_times_a = Vec::new();
    for msg in msgs_a.iter().take(2) {
        if let TimelineItemView::AgentMessage {
            queued_at_ms,
            dispatched_at_ms,
            settled_at_ms,
            ..
        } = msg
        {
            let q = queued_at_ms.expect("queued_at_ms");
            let d = dispatched_at_ms.expect("dispatched_at_ms");
            let s = settled_at_ms.expect("settled_at_ms");
            assert!(
                q <= d && d <= s,
                "timestamps must be monotonic: q={q} d={d} s={s}"
            );
            dispatch_times_a.push(d);
        }
    }
    assert!(
        dispatch_times_a[0] <= dispatch_times_a[1],
        "queued messages must dispatch in FIFO order: {dispatch_times_a:?}"
    );

    let trace_a = read_mock_acp_trace(&trace_path);
    assert_eq!(
        trace_a
            .iter()
            .filter(|e| e.get("method").and_then(|v| v.as_str()) == Some("session/cancel"))
            .count(),
        0,
        "Scenario A must have zero session/cancel calls"
    );
    let codex_pos = trace_a
        .iter()
        .position(|e| {
            e.get("text")
                .and_then(|v| v.as_str())
                .is_some_and(|s| s.contains("CODEX_NOTIFY") && !s.contains("WAIT_FILE="))
        })
        .expect("codex notification prompt recorded");
    let claude_pos = trace_a
        .iter()
        .position(|e| {
            e.get("text")
                .and_then(|v| v.as_str())
                .is_some_and(|s| s.contains("CLAUDE_PEER"))
        })
        .expect("claude peer prompt recorded");
    assert!(
        codex_pos < claude_pos,
        "Codex notification ({codex_pos}) must dispatch before Claude peer ({claude_pos})"
    );

    // ------------------------------------------------------------------------
    // Scenario B: Thinking-stall detection + queue-preserving InterruptAndContinue
    // ------------------------------------------------------------------------
    let gate2 = work.join("gate2.flag");
    core.send_prompt(
        &host_id,
        &parent_id,
        &format!(
            "WAIT_FILE={} THINK_LOOP=1 ECHO=THINK_STALL",
            gate2.display()
        ),
    );
    core.send_prompt(
        &host_id,
        &claude_id,
        &format!("[MOCK:SEND_AGENT_PROMPT] TARGET_ID={parent_id} MSG=NOTIFY_TAG=STALL_QUEUED"),
    );

    let reached_stall = wait_until(Duration::from_secs(15), || {
        let c = Arc::clone(&core);
        let hid = host_id.clone();
        let pid = parent_id.clone();
        async move {
            let st = c.agent_stage(&hid, &pid);
            let thinking_stalled = st.turns.last().is_some_and(|t| {
                matches!(
                    (t.latest_activity_ms, t.latest_visible_progress_ms),
                    (Some(act), Some(vis)) if act > vis
                )
            });
            let has_queued = collect_stage_agent_messages(&st).iter().any(|it| {
                matches!(
                    it,
                    TimelineItemView::AgentMessage {
                        text,
                        delivery_status: Some(AgentMessageDeliveryStatus::Queued),
                        ..
                    } if text.contains("STALL_QUEUED")
                )
            });
            thinking_stalled && has_queued
        }
    })
    .await;
    if !reached_stall {
        let st_dbg = core.agent_stage(&host_id, &parent_id);
        let last_dbg = st_dbg.turns.last().map(|t| {
            (
                t.key.clone(),
                t.started_at_ms,
                t.latest_activity_ms,
                t.latest_visible_progress_ms,
                t.folded_steps.len(),
                t.live_segments.len(),
            )
        });
        let msgs_dbg: Vec<_> = collect_stage_agent_messages(&st_dbg)
            .into_iter()
            .filter_map(|it| match it {
                TimelineItemView::AgentMessage {
                    message_id,
                    delivery_status,
                    text,
                    ..
                } => Some((message_id.clone(), *delivery_status, text.clone())),
                _ => None,
            })
            .collect();
        let claude_st_dbg = core.agent_stage(&host_id, &claude_id);
        panic!(
            "Thinking loop must advance latest_activity_ms past latest_visible_progress_ms while STALL_QUEUED stays Queued; last_turn={last_dbg:?}, parent_msgs={msgs_dbg:?}, claude_turns={:?}, trace={:?}",
            claude_st_dbg
                .turns
                .iter()
                .map(turn_reply_texts)
                .collect::<Vec<_>>(),
            read_mock_acp_trace(&trace_path)
        );
    }

    core.interrupt_agent_and_continue(&host_id, &parent_id);

    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let pid = parent_id.clone();
            async move {
                let parent_idle = c
                    .host_detail(&hid)
                    .and_then(|d| d.agents.into_iter().find(|a| a.agent_id == pid))
                    .is_some_and(|a| !a.is_running);
                if !parent_idle {
                    return false;
                }
                let st = c.agent_stage(&hid, &pid);
                let settled = collect_stage_agent_messages(&st).iter().any(|it| {
                    matches!(
                        it,
                        TimelineItemView::AgentMessage {
                            text,
                            delivery_status: Some(AgentMessageDeliveryStatus::Settled),
                            ..
                        } if text.contains("STALL_QUEUED")
                    )
                });
                settled && stage_has_text(&c, &hid, &pid, "REPLY=STALL_QUEUED")
            }
        })
        .await,
        "interrupt_agent_and_continue must cancel thinking turn and deliver queued STALL_QUEUED message"
    );

    let cancel_after_b = read_mock_acp_trace(&trace_path)
        .iter()
        .filter(|e| e.get("method").and_then(|v| v.as_str()) == Some("session/cancel"))
        .count();
    assert_eq!(
        cancel_after_b, 1,
        "Scenario B must issue exactly 1 session/cancel via interrupt_agent_and_continue"
    );

    // ------------------------------------------------------------------------
    // Scenario C: Issue #52 exact sequence (queued notification + human preemption)
    // ------------------------------------------------------------------------
    let gate3 = work.join("gate3.flag");
    core.send_prompt(
        &host_id,
        &parent_id,
        &format!("WAIT_FILE={} ECHO=PARENT_T3", gate3.display()),
    );
    core.send_prompt(
        &host_id,
        &claude_id,
        &format!("[MOCK:SEND_AGENT_PROMPT] TARGET_ID={parent_id} MSG=NOTIFY_TAG=SUB_AFTER_HUMAN"),
    );

    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let pid = parent_id.clone();
            async move {
                let st = c.agent_stage(&hid, &pid);
                collect_stage_agent_messages(&st).iter().any(|it| {
                    matches!(
                        it,
                        TimelineItemView::AgentMessage {
                            text,
                            delivery_status: Some(AgentMessageDeliveryStatus::Queued),
                            ..
                        } if text.contains("SUB_AFTER_HUMAN")
                    )
                })
            }
        })
        .await,
        "SUB_AFTER_HUMAN must enter Queued state without interrupting PARENT_T3"
    );
    assert_eq!(
        read_mock_acp_trace(&trace_path)
            .iter()
            .filter(|e| e.get("method").and_then(|v| v.as_str()) == Some("session/cancel"))
            .count(),
        1,
        "queuing SUB_AFTER_HUMAN must not add any session/cancel"
    );

    // Now human sends preemption prompt while PARENT_T3 is still blocked and SUB_AFTER_HUMAN is queued.
    core.send_prompt(&host_id, &parent_id, "ECHO=HUMAN_PREEMPT");

    assert!(
        wait_until(Duration::from_secs(20), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let pid = parent_id.clone();
            async move {
                let parent_idle = c
                    .host_detail(&hid)
                    .and_then(|d| d.agents.into_iter().find(|a| a.agent_id == pid))
                    .is_some_and(|a| !a.is_running);
                if !parent_idle {
                    return false;
                }
                let st = c.agent_stage(&hid, &pid);
                let sub_settled = collect_stage_agent_messages(&st).iter().any(|it| {
                    matches!(
                        it,
                        TimelineItemView::AgentMessage {
                            text,
                            delivery_status: Some(AgentMessageDeliveryStatus::Settled),
                            ..
                        } if text.contains("SUB_AFTER_HUMAN")
                    )
                });
                sub_settled
                    && stage_has_text(&c, &hid, &pid, "REPLY=HUMAN_PREEMPT")
                    && stage_has_text(&c, &hid, &pid, "REPLY=SUB_AFTER_HUMAN")
            }
        })
        .await,
        "Human preemption must execute immediately and still deliver queued SUB_AFTER_HUMAN afterward"
    );

    let trace_c = read_mock_acp_trace(&trace_path);
    assert_eq!(
        trace_c
            .iter()
            .filter(|e| e.get("method").and_then(|v| v.as_str()) == Some("session/cancel"))
            .count(),
        1,
        "human steer must use non-destructive concurrent session/prompt with zero additional session/cancel (total stays 1 from Scenario B)"
    );
    let human_pos = trace_c
        .iter()
        .position(|e| {
            e.get("text")
                .and_then(|v| v.as_str())
                .is_some_and(|s| s.contains("ECHO=HUMAN_PREEMPT"))
        })
        .expect("HUMAN_PREEMPT prompt dispatched");
    let sub_matches: Vec<usize> = trace_c
        .iter()
        .enumerate()
        .filter_map(|(idx, e)| {
            e.get("text")
                .and_then(|v| v.as_str())
                .is_some_and(|s| s.contains("SUB_AFTER_HUMAN"))
                .then_some(idx)
        })
        .collect();
    assert_eq!(
        sub_matches.len(),
        1,
        "SUB_AFTER_HUMAN must be dispatched exactly once, got indices {sub_matches:?}"
    );
    assert!(
        human_pos < sub_matches[0],
        "Human preemption ({human_pos}) must run BEFORE queued SUB_AFTER_HUMAN ({})",
        sub_matches[0]
    );

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 9: Antigravity Interrupt/Steer, Shell Isolation, Subagent Seq & Stderr
// ============================================================================
#[cfg(unix)]
fn collect_stage_items(stage: &orbit_client_core::stage::AgentStageView) -> Vec<&TimelineItemView> {
    let mut out = Vec::new();
    for turn in &stage.turns {
        for item in &turn.folded_steps {
            out.push(item);
        }
        for seg in &turn.live_segments {
            match seg {
                TurnLiveSegmentView::StepGroup { items, .. } => {
                    for item in items {
                        out.push(item);
                    }
                }
                TurnLiveSegmentView::AssistantMessage { item, .. }
                | TurnLiveSegmentView::AgentMessage { item, .. }
                | TurnLiveSegmentView::Notice { item, .. } => out.push(item),
                TurnLiveSegmentView::Compaction { .. } | TurnLiveSegmentView::Wakeup { .. } => {}
            }
        }
        if let Some(ref item) = turn.terminal_reply {
            out.push(item);
        }
        if let Some(ref item) = turn.agent_message {
            out.push(item);
        }
    }
    out
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_09_antigravity_interrupt_steer_bg_isolation_subagent_order_and_stderr() {
    install_mock_script(
        &MOCK_ANTIGRAVITY_PATH,
        ProviderKind::Antigravity,
        "mock_agy_reg.py",
        MOCK_ANTIGRAVITY_SCRIPT,
    );
    let agy_data_dir = base_tmp_dir()
        .join(format!("orb_reg_mocks_{}", std::process::id()))
        .join("agy_data");
    std::fs::create_dir_all(&agy_data_dir).expect("mkdir agy_data");
    orbit_providers::antigravity::set_agy_data_dir_override(Some(agy_data_dir.clone()));

    let home = new_temp_dir("p9_h");
    let work = new_temp_dir("p9_w");
    let trace_path = work.join(".mock_acp_trace.jsonl");

    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let uri = rt
        .build_pairing_offer(vec![format!("ws://{addr}/ws")], None)
        .expect("offer")
        .to_qr_uri()
        .expect("uri");
    let (core, host_id) = open_and_connect_core(home.join("c9_1.db"), uri).await;

    // ------------------------------------------------------------------------
    // Scenario 1: `session_info_update` updates title + usage ledger recorded
    // ------------------------------------------------------------------------
    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::Antigravity,
        SessionMode::FullAccess,
        "TITLE=Fix_auth_token_refresh ECHO=P9_BOOT",
        None,
    );
    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            async move {
                c.host_detail(&hid).is_some_and(|d| {
                    d.agents.iter().any(|a| {
                        !a.agent_id.starts_with("opt_")
                            && a.provider == ProviderKind::Antigravity
                            && !a.is_running
                            && a.latest_seq > 0
                    })
                })
            }
        })
        .await,
        "Antigravity agent must boot and finish initial turn"
    );
    let agent_id = core
        .host_detail(&host_id)
        .expect("host detail")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_") && a.provider == ProviderKind::Antigravity)
        .expect("agent card")
        .agent_id;
    core.open_agent_timeline(&host_id, &agent_id);

    assert!(
        wait_until(Duration::from_secs(8), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move {
                let title_ok = c.host_detail(&hid).is_some_and(|d| {
                    d.agents
                        .into_iter()
                        .find(|a| a.agent_id == aid)
                        .is_some_and(|a| a.title == "Fix auth token refresh")
                });
                title_ok && stage_settled_with_text(&c, &hid, &aid, "REPLY=P9_BOOT")
            }
        })
        .await,
        "session_info_update must update title to 'Fix auth token refresh'"
    );
    assert!(
        wait_until(Duration::from_secs(5), || {
            let store = Arc::clone(&rt.store);
            let aid = agent_id.clone();
            async move {
                store
                    .list_usage_entries_since(0)
                    .unwrap_or_default()
                    .iter()
                    .any(|u| u.agent_id == aid)
            }
        })
        .await,
        "Turn 1 fallback usage ledger entry must be recorded"
    );

    // ------------------------------------------------------------------------
    // Scenario 2: Multi-command shell isolation + Human Steer rollback handoff
    //             + in-place bg settlement + preempted-turn usage ledger
    // ------------------------------------------------------------------------
    let gate_steer = work.join("p9_gate_steer.flag");
    let usage_before_steer = rt
        .store
        .list_usage_entries_since(0)
        .unwrap_or_default()
        .into_iter()
        .filter(|u| u.agent_id == agent_id)
        .count();
    core.send_prompt(
        &host_id,
        &agent_id,
        &format!(
            "BG_SHELL_GATE=1 BG_TAG=s2 EMIT_UNCOMMITTED_PROSE=1 WAIT_FILE={} ECHO=NEVER_COMPLETE",
            gate_steer.display()
        ),
    );
    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move {
                let st = c.agent_stage(&hid, &aid);
                let items = collect_stage_items(&st);
                let done_ok = items.iter().any(|it| {
                    matches!(
                        it,
                        TimelineItemView::ToolCall {
                            call_id,
                            status: ToolCallStatus::Completed,
                            background_task: None,
                            ..
                        } if call_id == "call_done_py_s2"
                    )
                });
                let bg_running = items.iter().any(|it| {
                    matches!(
                        it,
                        TimelineItemView::ToolCall {
                            call_id,
                            status: ToolCallStatus::Running,
                            background_task: Some(_),
                            ..
                        } if call_id == "call_bg_py_s2"
                    )
                });
                let partial_ok = st.turns.iter().any(|t| {
                    turn_reply_texts(t)
                        .iter()
                        .any(|txt| txt.contains("PARTIAL_P9_ROLLBACK"))
                });
                done_ok && bg_running && partial_ok
            }
        })
        .await,
        "call_done_py_s2 must stay Completed without hijack while call_bg_py_s2 binds bg task and PARTIAL_P9_ROLLBACK streams"
    );

    // Explicit Interrupt cancels Turn 2 mid-stream (unlike non-destructive Steer).
    core.send_prompt_with_behavior(
        &host_id,
        &agent_id,
        "ECHO=AFTER_STEER_2",
        None,
        Vec::new(),
        orbit_protocol::ActiveTurnBehavior::Interrupt,
    );
    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move {
                if !stage_settled_with_text(&c, &hid, &aid, "REPLY=AFTER_STEER_2") {
                    return false;
                }
                let st = c.agent_stage(&hid, &aid);
                st.turns
                    .iter()
                    .any(|t| turn_user_prompt_text(t).contains("BG_TAG=s2"))
                    && st
                        .turns
                        .iter()
                        .any(|t| turn_user_prompt_text(t).contains("ECHO=AFTER_STEER_2"))
            }
        })
        .await,
        "Human steer must cancel Turn 2 and complete Turn 3 REPLY=AFTER_STEER_2"
    );

    let st_after_steer = core.agent_stage(&host_id, &agent_id);
    let turn_idx_done = st_after_steer
        .turns
        .iter()
        .position(|t| turn_user_prompt_text(t).contains("BG_TAG=s2"))
        .expect("Turn 2 present");
    let turn_idx_steer = st_after_steer
        .turns
        .iter()
        .position(|t| turn_user_prompt_text(t).contains("ECHO=AFTER_STEER_2"))
        .expect("Turn 3 present");
    assert!(turn_idx_done < turn_idx_steer);
    let steer_turn_user_seq = st_after_steer.turns[turn_idx_steer].anchor_seq;
    let items_after_steer = collect_stage_items(&st_after_steer);
    assert!(
        items_after_steer.iter().any(|it| {
            matches!(
                it,
                TimelineItemView::ToolCall {
                    call_id,
                    status: ToolCallStatus::Completed,
                    background_task: None,
                    ..
                } if call_id == "call_done_py_s2"
            )
        }),
        "call_done_py_s2 must remain Completed (never regressed to Running or hijacked)"
    );
    let bg_item_seq = items_after_steer
        .iter()
        .find_map(|it| match it {
            TimelineItemView::ToolCall {
                seq,
                call_id,
                status: ToolCallStatus::Failed,
                ..
            } if call_id == "call_bg_py_s2" => Some(*seq),
            _ => None,
        })
        .expect("call_bg_py_s2 must be settled Failed in place");
    assert!(
        bg_item_seq < steer_turn_user_seq,
        "cancelled call_bg_py_s2 seq ({bg_item_seq}) must remain BEFORE Turn 3 UserPrompt seq ({steer_turn_user_seq})"
    );

    let trace = read_mock_acp_trace(&trace_path);
    let steer_prompt_entry = trace
        .iter()
        .filter(|e| e.get("method").and_then(|v| v.as_str()) == Some("session/prompt"))
        .find_map(|e| {
            let t = e.get("text").and_then(|v| v.as_str())?;
            t.contains("ECHO=AFTER_STEER_2").then_some(t.to_string())
        })
        .expect("steer prompt traced");
    assert!(
        steer_prompt_entry.contains("[Interrupted Prior Turn Context]")
            && steer_prompt_entry.contains("PARTIAL_P9_ROLLBACK"),
        "Steer turn must carry rollback handoff of uncommitted Turn 2 partial prose, got: {steer_prompt_entry}"
    );
    assert!(
        wait_until(Duration::from_secs(5), || {
            let store = Arc::clone(&rt.store);
            let aid = agent_id.clone();
            async move {
                store
                    .list_usage_entries_since(0)
                    .unwrap_or_default()
                    .into_iter()
                    .filter(|u| u.agent_id == aid)
                    .count()
                    >= usage_before_steer + 2
            }
        })
        .await,
        "preempted Turn 2 AND Turn 3 must both record fallback usage_ledger entries"
    );

    // ------------------------------------------------------------------------
    // Scenario 3: Empty-queue `interrupt_agent_and_continue` settles to Idle (not bgwait)
    // ------------------------------------------------------------------------
    let gate_empty_iq = work.join("p9_gate_empty_iq.flag");
    core.send_prompt(
        &host_id,
        &agent_id,
        &format!(
            "BG_SHELL_GATE=1 BG_TAG=s3 WAIT_FILE={} ECHO=NEVER_COMPLETE",
            gate_empty_iq.display()
        ),
    );
    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move {
                let st = c.agent_stage(&hid, &aid);
                collect_stage_items(&st).iter().any(|it| {
                    matches!(
                        it,
                        TimelineItemView::ToolCall {
                            call_id,
                            status: ToolCallStatus::Running,
                            background_task: Some(_),
                            ..
                        } if call_id == "call_bg_py_s3"
                    )
                })
            }
        })
        .await,
        "call_bg_py_s3 must attach background task"
    );
    core.interrupt_agent_and_continue(&host_id, &agent_id);
    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move {
                let card_idle = c.host_detail(&hid).is_some_and(|d| {
                    d.agents
                        .into_iter()
                        .find(|a| a.agent_id == aid)
                        .is_some_and(|a| !a.is_running && !a.has_background_tasks)
                });
                let st = c.agent_stage(&hid, &aid);
                let bg_failed = collect_stage_items(&st).iter().any(|it| {
                    matches!(
                        it,
                        TimelineItemView::ToolCall {
                            call_id,
                            status: ToolCallStatus::Failed,
                            ..
                        } if call_id == "call_bg_py_s3"
                    )
                });
                card_idle && bg_failed
            }
        })
        .await,
        "empty-queue InterruptAndDrainQueue must settle open bg task Failed and reach Idle without phantom bgwait"
    );

    // ------------------------------------------------------------------------
    // Scenario 4: Subagent live foreground polling + mid-flight cancel +
    //             completed subagent seq order preserved across daemon restart replay
    // ------------------------------------------------------------------------
    let sub_done_id = Uuid::new_v4().to_string();
    core.send_prompt(
        &host_id,
        &agent_id,
        &format!("SUBAGENT_DONE_ID={sub_done_id} ECHO=SUB_DONE_PARENT"),
    );
    core.list_provider_subagents(&host_id, &agent_id);
    core.open_provider_subagent_timeline(&host_id, &agent_id, &sub_done_id);
    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            let sid = sub_done_id.clone();
            async move {
                c.list_provider_subagents(&hid, &aid);
                let evs = c.provider_subagent_timeline(&hid, &aid, &sid);
                evs.len() == 3 && stage_settled_with_text(&c, &hid, &aid, "REPLY=SUB_DONE_PARENT")
            }
        })
        .await,
        "SUBAGENT_DONE_ID must record 3 events [thinking, tool(Completed), msg]"
    );
    let pre_restart_evs = core.provider_subagent_timeline(&host_id, &agent_id, &sub_done_id);
    assert!(matches!(
        pre_restart_evs[0].payload,
        TimelinePayload::AssistantThinking { .. }
    ));
    assert!(matches!(
        pre_restart_evs[1].payload,
        TimelinePayload::ToolCall {
            status: ToolCallStatus::Completed,
            ..
        }
    ));
    assert!(matches!(
        pre_restart_evs[2].payload,
        TimelinePayload::AssistantMessage { .. }
    ));

    // Now launch live subagent + background shell that stay active until explicitly interrupted.
    let sub_cancel_id = Uuid::new_v4().to_string();
    let gate_sub = work.join("p9_gate_sub.flag");
    core.send_prompt(
        &host_id,
        &agent_id,
        &format!(
            "BG_SHELL_GATE=1 BG_TAG=s4 SUBAGENT_CANCEL_ID={sub_cancel_id} WAIT_FILE={} ECHO=NEVER_SUB",
            gate_sub.display()
        ),
    );
    core.open_provider_subagent_timeline(&host_id, &agent_id, &sub_cancel_id);
    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            let sid = sub_cancel_id.clone();
            async move {
                c.list_provider_subagents(&hid, &aid);
                let is_running_desc = c
                    .host_detail(&hid)
                    .and_then(|d| d.provider_subagents.get(&aid).cloned())
                    .is_some_and(|list| {
                        list.iter().any(|s| {
                            s.subagent_id == sid && s.status == ProviderSubagentStatus::Running
                        })
                    });
                let evs = c.provider_subagent_timeline(&hid, &aid, &sid);
                let has_th = evs
                    .iter()
                    .any(|e| matches!(e.payload, TimelinePayload::AssistantThinking { .. }));
                let has_tool = evs.iter().any(|e| {
                    matches!(
                        e.payload,
                        TimelinePayload::ToolCall {
                            ref call_id,
                            status: ToolCallStatus::Running,
                            ..
                        } if call_id == "p9_sub_tool"
                    )
                });
                let st = c.agent_stage(&hid, &aid);
                let has_bg = collect_stage_items(&st).iter().any(|it| {
                    matches!(
                        it,
                        TimelineItemView::ToolCall {
                            call_id,
                            status: ToolCallStatus::Running,
                            background_task: Some(_),
                            ..
                        } if call_id == "call_bg_py_s4"
                    )
                });
                is_running_desc && has_th && has_tool && has_bg
            }
        })
        .await,
        "native subagent and background task must stream live while parent is STILL running"
    );

    // Steering via queue-strip flush (`flush_queued_prompt_now`) while subagent + bg task run
    // MUST NOT send `session/cancel` and MUST keep both subagent and bg task Running!
    let cancels_before_steer = read_mock_acp_trace(&trace_path)
        .iter()
        .filter(|e| e.get("method").and_then(|v| v.as_str()) == Some("session/cancel"))
        .count();
    let gate_steer_keep = work.join("p9_gate_steer_keep.flag");
    let qid_keep = core.enqueue_prompt(
        &host_id,
        &agent_id,
        &format!(
            "WAIT_FILE={} ECHO=STEER_KEEP_SUB_BG",
            gate_steer_keep.display()
        ),
        None,
        Vec::new(),
        None,
    );
    core.flush_queued_prompt_now(&host_id, &agent_id, &qid_keep);
    assert!(
        wait_until(Duration::from_secs(12), || {
            let tp = trace_path.clone();
            async move {
                read_mock_acp_trace(&tp).iter().any(|e| {
                    e.get("method").and_then(|v| v.as_str()) == Some("session/prompt")
                        && e.get("text")
                            .and_then(|v| v.as_str())
                            .is_some_and(|s| s.contains("STEER_KEEP_SUB_BG"))
                })
            }
        })
        .await,
        "queue-strip steer must dispatch STEER_KEEP_SUB_BG via concurrent session/prompt"
    );
    let cancels_after_steer = read_mock_acp_trace(&trace_path)
        .iter()
        .filter(|e| e.get("method").and_then(|v| v.as_str()) == Some("session/cancel"))
        .count();
    assert_eq!(
        cancels_after_steer, cancels_before_steer,
        "queue-strip steer MUST emit zero session/cancel while subagent and bg task are running"
    );
    core.list_provider_subagents(&host_id, &agent_id);
    assert!(
        core.host_detail(&host_id)
            .and_then(|d| d.provider_subagents.get(&agent_id).cloned())
            .is_some_and(|list| {
                list.iter().any(|s| {
                    s.subagent_id == sub_cancel_id && s.status == ProviderSubagentStatus::Running
                })
            }),
        "native subagent MUST remain Running after human steer"
    );
    assert!(
        collect_stage_items(&core.agent_stage(&host_id, &agent_id))
            .iter()
            .any(|it| {
                matches!(
                    it,
                    TimelineItemView::ToolCall {
                        call_id,
                        status: ToolCallStatus::Running,
                        background_task: Some(_),
                        ..
                    } if call_id == "call_bg_py_s4"
                )
            }),
        "background task MUST remain Running after human steer"
    );

    core.interrupt_agent(&host_id, &agent_id);
    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            let sid = sub_cancel_id.clone();
            async move {
                c.list_provider_subagents(&hid, &aid);
                let canceled_desc = c
                    .host_detail(&hid)
                    .and_then(|d| d.provider_subagents.get(&aid).cloned())
                    .is_some_and(|list| {
                        list.iter().any(|s| {
                            s.subagent_id == sid && s.status == ProviderSubagentStatus::Canceled
                        })
                    });
                let evs = c.provider_subagent_timeline(&hid, &aid, &sid);
                let settled_tool = evs.iter().any(|e| {
                    matches!(
                        e.payload,
                        TimelinePayload::ToolCall {
                            ref call_id,
                            status: ToolCallStatus::Failed,
                            ..
                        } if call_id == "p9_sub_tool"
                    )
                });
                canceled_desc && settled_tool
            }
        })
        .await,
        "interrupting parent must cancel subagent and settle open subagent tool Failed"
    );

    // ------------------------------------------------------------------------
    // Scenario 5: Stderr fatal error notice surfaces as Notice { level: "error" }
    // ------------------------------------------------------------------------
    core.send_prompt(
        &host_id,
        &agent_id,
        "STDERR_MSG=FATAL:_No_space_left_on_device ECHO=ERR_SURFACED",
    );
    assert!(
        wait_until(Duration::from_secs(10), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move {
                let st = c.agent_stage(&hid, &aid);
                let has_notice = collect_stage_items(&st).iter().any(|it| {
                    matches!(
                        it,
                        TimelineItemView::Notice { level, message, .. }
                            if level == "error" && message.contains("No space left on device")
                    )
                });
                has_notice && stage_settled_with_text(&c, &hid, &aid, "REPLY=ERR_SURFACED")
            }
        })
        .await,
        "stderr disk-full line must surface as error Notice in timeline"
    );

    // Restart embedded daemon against same `home` (`orbit.db` + `agy_data` transcripts) and
    // verify `sub_done_id` replay preserves `[thinking, tool(Completed), msg]` order & zero dupes!
    drop_core(core).await;
    drop(rt);
    tokio::time::sleep(Duration::from_millis(150)).await;

    let (addr2, rt2) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("respawn daemon");
    let uri2 = rt2
        .build_pairing_offer(vec![format!("ws://{addr2}/ws")], None)
        .expect("offer 2")
        .to_qr_uri()
        .expect("uri 2");
    let (core2, host_id2) = open_and_connect_core(home.join("c9_2.db"), uri2).await;
    core2.open_agent_timeline(&host_id2, &agent_id);
    core2.list_provider_subagents(&host_id2, &agent_id);
    core2.open_provider_subagent_timeline(&host_id2, &agent_id, &sub_done_id);
    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core2);
            let hid = host_id2.clone();
            let aid = agent_id.clone();
            let sid = sub_done_id.clone();
            async move { c.provider_subagent_timeline(&hid, &aid, &sid).len() >= 3 }
        })
        .await,
        "restarted daemon + fresh client must hydrate replayed subagent timeline"
    );
    let post_restart_evs = core2.provider_subagent_timeline(&host_id2, &agent_id, &sub_done_id);
    assert_eq!(
        post_restart_evs.len(),
        3,
        "daemon restart replay must produce zero duplicates, got: {post_restart_evs:?}"
    );
    assert!(matches!(
        post_restart_evs[0].payload,
        TimelinePayload::AssistantThinking { .. }
    ));
    assert!(matches!(
        post_restart_evs[1].payload,
        TimelinePayload::ToolCall {
            status: ToolCallStatus::Completed,
            ..
        }
    ));
    assert!(matches!(
        post_restart_evs[2].payload,
        TimelinePayload::AssistantMessage { .. }
    ));

    drop_core(core2).await;
    drop(rt2);
}

// ============================================================================
// PITFALL 10: Non-blocking Pruned Workspace Watcher & Initializing Cancel
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_10_nonblocking_workspace_watcher_and_initializing_cancel() {
    install_mock_script(
        &MOCK_ANTIGRAVITY_PATH,
        ProviderKind::Antigravity,
        "mock_agy_reg.py",
        MOCK_ANTIGRAVITY_SCRIPT,
    );

    let home = new_temp_dir("p10_h");
    let work = new_temp_dir("p10_w");

    // Populate noisy directory subtrees that must be pruned by the watcher and never block
    // agent creation or WS responsiveness.
    std::fs::create_dir_all(work.join(".git/objects/aa/bb")).expect("mkdir git objects");
    std::fs::create_dir_all(work.join(".git/logs/refs/heads")).expect("mkdir git logs");
    std::fs::create_dir_all(work.join("node_modules/pkg/nested")).expect("mkdir node_modules");
    std::fs::create_dir_all(work.join(".venv/lib/python3.12/site-packages")).expect("mkdir venv");
    std::fs::create_dir_all(work.join("target/debug/deps")).expect("mkdir target");
    for i in 0..40 {
        std::fs::create_dir_all(work.join(format!("data_shard_{i}/sub"))).expect("mkdir shard");
    }

    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let uri = rt
        .build_pairing_offer(vec![format!("ws://{addr}/ws")], None)
        .expect("offer")
        .to_qr_uri()
        .expect("uri");
    let (core, host_id) = open_and_connect_core(home.join("c10.db"), uri).await;

    // 1. Create a session in the large/noisy directory and confirm it replies quickly.
    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::Antigravity,
        SessionMode::FullAccess,
        "ECHO=P10_FAST_CREATE",
        None,
    );
    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            async move {
                c.host_detail(&hid).is_some_and(|d| {
                    d.agents.iter().any(|a| {
                        !a.agent_id.starts_with("opt_")
                            && a.provider == ProviderKind::Antigravity
                            && !a.is_running
                            && a.latest_seq > 0
                    })
                })
            }
        })
        .await,
        "CreateAgent in noisy workspace must resolve and finish promptly"
    );
    let fast_ag = core
        .host_detail(&host_id)
        .expect("detail")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_"))
        .expect("fast agent");
    core.open_agent_timeline(&host_id, &fast_ag.agent_id);
    assert!(
        wait_until(Duration::from_secs(8), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = fast_ag.agent_id.clone();
            async move { stage_settled_with_text(&c, &hid, &aid, "REPLY=P10_FAST_CREATE") }
        })
        .await,
        "first agent must receive REPLY=P10_FAST_CREATE"
    );

    // 2. Create a second session that would block on WAIT_FILE and immediately cancel while it is
    //    still optimistic (`opt_*`) / `Initializing`.
    let never_gate = work.join("p10_never_gate.flag");
    let opt_id = core.create_agent_with_config(orbit_client_core::app_core::CreateAgentRequest {
        host_id: &host_id,
        cwd: &work.to_string_lossy(),
        extra_dirs: Vec::new(),
        provider: ProviderKind::Antigravity,
        model: None,
        effort: None,
        fast_mode: None,
        mode: SessionMode::FullAccess,
        initial_prompt: &format!("WAIT_FILE={} ECHO=SHOULD_CANCEL", never_gate.display()),
        initial_display_prompt: None,
        initial_badges: Vec::new(),
        worktree_branch: None,
        workspace_id: None,
        handle: None,
        auto_cluster: None,
        acp_agent_id: None,
    });
    assert!(opt_id.starts_with("opt_"));

    core.interrupt_agent(&host_id, &opt_id);
    assert!(
        core.host_detail(&host_id).is_some_and(|d| {
            let effective_id = d
                .replaced_optimistic_agents
                .get(&opt_id)
                .map(String::as_str)
                .unwrap_or(opt_id.as_str());
            d.agents
                .iter()
                .find(|a| a.agent_id == effective_id)
                .is_some_and(|a| !a.is_running)
        }),
        "cancelling opt_* session must immediately exit Working/Running state locally"
    );

    // Wait until the daemon creates the real agent and settles it cleanly to Idle.
    assert!(
        wait_until(Duration::from_secs(12), || {
            let store = Arc::clone(&rt.store);
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let first_id = fast_ag.agent_id.clone();
            async move {
                let db_agents = store
                    .list_agents_filtered(None, false, false, None)
                    .unwrap_or_default();
                let Some(second_db) = db_agents.into_iter().find(|a| a.agent_id != first_id) else {
                    return false;
                };
                let db_idle = second_db.status == orbit_protocol::AgentStatus::Idle;
                let ui_idle = c.host_detail(&hid).is_some_and(|d| {
                    d.agents
                        .iter()
                        .find(|a| a.agent_id == second_db.agent_id)
                        .is_some_and(|a| !a.is_running)
                });
                db_idle && ui_idle
            }
        })
        .await,
        "daemon and client must both settle cancelled optimistic/initializing session to Idle"
    );

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 11: Antigravity Open-RPC Background Wait Settles & Wakes Without Stall
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_11_antigravity_open_rpc_background_wait_settles_and_wakes_without_stall() {
    install_mock_script(
        &MOCK_ANTIGRAVITY_PATH,
        ProviderKind::Antigravity,
        "mock_agy_reg.py",
        MOCK_ANTIGRAVITY_SCRIPT,
    );
    let agy_data_dir = base_tmp_dir()
        .join(format!("orb_reg_mocks_{}", std::process::id()))
        .join("agy_data");
    std::fs::create_dir_all(&agy_data_dir).expect("mkdir agy_data");
    orbit_providers::antigravity::set_agy_data_dir_override(Some(agy_data_dir));

    let home = new_temp_dir("p11_h");
    let work = new_temp_dir("p11_w");
    let wake_file = work.join("p11_wake.flag");

    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let uri = rt
        .build_pairing_offer(vec![format!("ws://{addr}/ws")], None)
        .expect("offer")
        .to_qr_uri()
        .expect("uri");
    let (core, host_id) = open_and_connect_core(home.join("c11.db"), uri).await;

    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::Antigravity,
        SessionMode::FullAccess,
        &format!("OPEN_RPC_WAKE_FILE={}", wake_file.display()),
        None,
    );

    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            async move {
                c.host_detail(&hid).is_some_and(|d| {
                    d.agents.iter().any(|a| {
                        !a.agent_id.starts_with("opt_") && a.provider == ProviderKind::Antigravity
                    })
                })
            }
        })
        .await,
        "Antigravity agent must be created"
    );
    let agent_id = core
        .host_detail(&host_id)
        .expect("host detail")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_") && a.provider == ProviderKind::Antigravity)
        .expect("agent card")
        .agent_id;
    core.open_agent_timeline(&host_id, &agent_id);

    // Phase 1: While `session/prompt` stays open, Orbit must finalize the initial reply and
    // transition into `Waiting for 1 timer` (`!is_running && !has_background_tasks && has_armed_timers && has_pending_async_work`).
    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move {
                let card_waiting = c
                    .host_detail(&hid)
                    .and_then(|d| d.agents.into_iter().find(|a| a.agent_id == aid))
                    .is_some_and(|a| {
                        !a.is_running
                            && !a.has_background_tasks
                            && a.has_armed_timers
                            && a.is_background_waiting
                            && a.has_pending_async_work
                            && !a.is_unread
                            && a.status_label == "Waiting for 1 timer"
                    });
                let st = c.agent_stage(&hid, &aid);
                let reply_settled = st.turns.iter().any(|t| {
                    t.live_segments.iter().any(|seg| {
                        matches!(
                            seg,
                            TurnLiveSegmentView::AssistantMessage {
                                item: TimelineItemView::AssistantMessage {
                                    text,
                                    streaming: false,
                                    ..
                                },
                                ..
                            } if text.contains("INITIAL_TIMER_ARMED")
                        )
                    })
                });
                card_waiting && reply_settled
            }
        })
        .await,
        "open-RPC turn with settled reply + running timer must transition to Waiting for 1 timer with streaming: false"
    );

    // Phase 2: Fire the timer while the original `session/prompt` RPC is still open.
    std::fs::write(&wake_file, "wake\n").expect("write wake flag");
    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move {
                let idle_clean = c
                    .host_detail(&hid)
                    .and_then(|d| d.agents.into_iter().find(|a| a.agent_id == aid))
                    .is_some_and(|a| {
                        !a.is_running && !a.has_background_tasks && a.status_label == "Idle"
                    });
                idle_clean && stage_settled_with_text(&c, &hid, &aid, "WAKEUP_TIMER_DONE")
            }
        })
        .await,
        "timer wakeup over open RPC must stream WAKEUP_TIMER_DONE and settle cleanly to Idle"
    );

    let st_final = core.agent_stage(&host_id, &agent_id);
    let reply_ids: Vec<(String, String)> = st_final
        .turns
        .iter()
        .flat_map(|t| t.live_segments.iter())
        .filter_map(|seg| match seg {
            TurnLiveSegmentView::AssistantMessage {
                item:
                    TimelineItemView::AssistantMessage {
                        item_id,
                        text,
                        streaming,
                        ..
                    },
                ..
            } => {
                assert!(
                    !*streaming,
                    "all finalized segments must have streaming: false"
                );
                Some((item_id.clone(), text.clone()))
            }
            _ => None,
        })
        .collect();
    let initial_entry = reply_ids
        .iter()
        .find(|(_, txt)| txt.contains("INITIAL_TIMER_ARMED"))
        .expect("initial settled reply present");
    let wakeup_entry = reply_ids
        .iter()
        .find(|(_, txt)| txt.contains("WAKEUP_TIMER_DONE"))
        .expect("wakeup reply present");
    assert_ne!(
        initial_entry.0, wakeup_entry.0,
        "wakeup reply must preserve INITIAL_TIMER_ARMED as a distinct segment"
    );

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 12: Antigravity Event-Driven Wakeup, Late Reply & ACP Replay Dedup
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_12_antigravity_event_driven_wakeup_late_reply_and_acp_replay_dedup() {
    use std::collections::HashSet;
    use std::time::Instant;

    install_mock_script(
        &MOCK_ANTIGRAVITY_PATH,
        ProviderKind::Antigravity,
        "mock_agy_reg.py",
        MOCK_ANTIGRAVITY_SCRIPT,
    );
    let agy_data_dir = base_tmp_dir()
        .join(format!("orb_reg_mocks_{}", std::process::id()))
        .join("agy_data");
    std::fs::create_dir_all(&agy_data_dir).expect("mkdir agy_data");
    orbit_providers::antigravity::set_agy_data_dir_override(Some(agy_data_dir.clone()));

    let home = new_temp_dir("p12_h");
    let work = new_temp_dir("p12_w");
    let marker_path = work.join(".late_reply_written");
    let _ = std::fs::remove_file(&marker_path);

    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let uri = rt
        .build_pairing_offer(vec![format!("ws://{addr}/ws")], None)
        .expect("offer")
        .to_qr_uri()
        .expect("uri");
    let (core, host_id) = open_and_connect_core(home.join("c12.db"), uri).await;

    // 1. Turn 1 launches background upgrade task + delayed multi-step post-turn wakeup.
    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::Antigravity,
        SessionMode::FullAccess,
        &format!(
            "WAKEUP_LATE_REPLY_MARKER={} ECHO=TURN1_STARTED",
            marker_path.to_string_lossy()
        ),
        None,
    );

    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            async move {
                c.host_detail(&hid).is_some_and(|d| {
                    d.agents.iter().any(|a| {
                        !a.agent_id.starts_with("opt_") && a.provider == ProviderKind::Antigravity
                    })
                })
            }
        })
        .await,
        "Antigravity agent must register"
    );
    let agent_id = core
        .host_detail(&host_id)
        .expect("host detail")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_") && a.provider == ProviderKind::Antigravity)
        .expect("agent card")
        .agent_id;
    core.open_agent_timeline(&host_id, &agent_id);

    // 2. Wakeup runs `hermes --version` and `hermes auth add --device`, then settles into
    //    background-wait (`!is_running && has_background_tasks`) past the 3s grace BEFORE the late reply.
    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move {
                let waiting_bg = c.host_detail(&hid).is_some_and(|d| {
                    d.agents
                        .into_iter()
                        .find(|a| a.agent_id == aid)
                        .is_some_and(|a| !a.is_running && a.has_background_tasks)
                });
                let st = c.agent_stage(&hid, &aid);
                let has_oauth_tool = collect_stage_items(&st).iter().any(|it| {
                    matches!(
                        it,
                        TimelineItemView::ToolCall {
                            detail: ToolCallDetail::Shell { command, .. },
                            status: ToolCallStatus::Running,
                            ..
                        } if command.contains("hermes auth add --device")
                    )
                });
                waiting_bg && has_oauth_tool
            }
        })
        .await,
        "wakeup should execute oauth start and settle into background waiting state"
    );
    assert!(
        !marker_path.exists(),
        "late PLANNER_RESPONSE marker should not exist yet when wakeup settles to waiting:*"
    );

    // 3. Wait for delayed PLANNER_RESPONSE(DONE) to hit disk past WAKEUP_IDLE_SETTLE_GRACE, then
    //    verify OS-native AgyBrainWatcher flushes it BEFORE Turn 2 in < 1.3s (faster than 2s safety net).
    assert!(
        wait_until(Duration::from_secs(8), || {
            let mp = marker_path.clone();
            async move { mp.exists() }
        })
        .await,
        "delayed PLANNER_RESPONSE marker must be written"
    );
    let marker_seen_at = Instant::now();
    assert!(
        wait_until(Duration::from_millis(1300), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move { stage_has_text(&c, &hid, &aid, "WAKEUP_OAUTH_CODE=1NGP-5WS34") }
        })
        .await,
        "event-driven watcher must flush late post-turn wakeup reply before Turn 2 (elapsed={:?})",
        marker_seen_at.elapsed()
    );

    // 4. Send Turn 2: mock `agy` replays wakeup thought/tools/running-bg/split-message, then emits
    //    Turn 2 thinking, `ps aux | grep hermes`, and `REPLY=TURN2_OK`.
    core.send_prompt(
        &host_id,
        &agent_id,
        "REPLAY_WAKEUP_ON_PROMPT=1 ECHO=TURN2_OK",
    );
    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move {
                let st = c.agent_stage(&hid, &aid);
                let has_ps = collect_stage_items(&st).iter().any(|it| {
                    matches!(
                        it,
                        TimelineItemView::ToolCall {
                            detail: ToolCallDetail::Shell { command, .. },
                            status: ToolCallStatus::Completed,
                            ..
                        } if command.contains("ps aux | grep hermes")
                    )
                });
                has_ps && stage_has_text(&c, &hid, &aid, "REPLY=TURN2_OK")
            }
        })
        .await,
        "Turn 2 must complete new tool and new reply cleanly"
    );

    // 5. Audit entire timeline across turns to guarantee zero duplicates for replayed items.
    let final_stage = core.agent_stage(&host_id, &agent_id);
    let mut seen_msg_ids = HashSet::new();
    let mut seen_th_ids = HashSet::new();
    let mut seen_tool_ids = HashSet::new();
    let mut msg_texts = Vec::new();
    let mut th_texts = Vec::new();
    let mut tool_rows: Vec<(ToolCallStatus, String)> = Vec::new();

    for it in collect_stage_items(&final_stage) {
        match it {
            TimelineItemView::AssistantMessage { item_id, text, .. }
                if seen_msg_ids.insert(item_id.clone()) =>
            {
                msg_texts.push(text.clone());
            }
            TimelineItemView::AssistantThinking { item_id, text, .. }
                if seen_th_ids.insert(item_id.clone()) =>
            {
                th_texts.push(text.clone());
            }
            TimelineItemView::ToolCall {
                call_id,
                status,
                detail: ToolCallDetail::Shell { command, .. },
                ..
            } if seen_tool_ids.insert(call_id.clone()) => {
                tool_rows.push((*status, command.clone()));
            }
            _ => {}
        }
    }

    assert_eq!(
        msg_texts
            .iter()
            .filter(|t| t.contains("WAKEUP_OAUTH_CODE=1NGP-5WS34"))
            .count(),
        1,
        "replayed wakeup message must appear exactly once, got: {msg_texts:?}"
    );
    assert_eq!(
        msg_texts
            .iter()
            .filter(|t| t.contains("REPLY=TURN2_OK"))
            .count(),
        1,
        "Turn 2 reply must appear exactly once, got: {msg_texts:?}"
    );
    assert_eq!(
        th_texts
            .iter()
            .filter(|t| t.contains("Finished upgrade and started OAuth."))
            .count(),
        1,
        "replayed wakeup thinking must appear exactly once, got: {th_texts:?}"
    );
    assert_eq!(
        th_texts
            .iter()
            .filter(|t| t.contains("Checking OAuth process now."))
            .count(),
        1,
        "Turn 2 thinking must appear once, got: {th_texts:?}"
    );
    assert_eq!(
        tool_rows
            .iter()
            .filter(|(_, cmd)| cmd.contains("hermes --version"))
            .count(),
        1,
        "replayed completed wakeup command must appear once, got: {tool_rows:?}"
    );
    let oauth_cards: Vec<_> = tool_rows
        .iter()
        .filter(|(_, cmd)| cmd.contains("hermes auth add --device"))
        .collect();
    assert_eq!(
        oauth_cards.len(),
        1,
        "replayed running background command must not duplicate, got: {tool_rows:?}"
    );
    assert_eq!(
        oauth_cards[0].0,
        ToolCallStatus::Running,
        "active background OAuth task must remain Running"
    );
    assert_eq!(
        tool_rows
            .iter()
            .filter(|(st, cmd)| *st == ToolCallStatus::Completed
                && cmd.contains("ps aux | grep hermes"))
            .count(),
        1,
        "genuine Turn 2 command must run and complete once, got: {tool_rows:?}"
    );

    drop_core(core).await;
    drop(rt);
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_14_cross_provider_bg_wait_synthetic_plan_gate_and_permission_steer() {
    install_mock_script(
        &MOCK_CLAUDE_PATH,
        ProviderKind::ClaudeCode,
        "mock_claude_reg.py",
        MOCK_CLAUDE_SCRIPT,
    );
    install_mock_script(
        &MOCK_CODEX_PATH,
        ProviderKind::Codex,
        "mock_codex_reg.py",
        MOCK_CODEX_SCRIPT,
    );

    let home = new_temp_dir("p11_h");
    let work = new_temp_dir("p11_w");

    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let uri = rt
        .build_pairing_offer(vec![format!("ws://{addr}/ws")], None)
        .expect("offer")
        .to_qr_uri()
        .expect("uri");
    let (core, host_id) = open_and_connect_core(home.join("c11.db"), uri).await;

    // ------------------------------------------------------------------------
    // Scenario 1: Claude background bash task enters `bgwait_*` (`waiting:*`)
    //             when foreground turn ends, stays visible in `stage.insights.background_tasks`,
    //             and transitions cleanly to `Idle` once `task_notification` arrives.
    // ------------------------------------------------------------------------
    let bg_done_flag = work.join("p11_claude_bg_done.flag");
    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::ClaudeCode,
        SessionMode::FullAccess,
        &format!("BG_WAIT_FILE={}", bg_done_flag.display()),
        None,
    );
    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            async move {
                c.host_detail(&hid).is_some_and(|d| {
                    d.agents.iter().any(|a| {
                        !a.agent_id.starts_with("opt_")
                            && a.provider == ProviderKind::ClaudeCode
                            && !a.is_running
                            && a.has_background_tasks
                    })
                })
            }
        })
        .await,
        "Claude agent must enter waiting:* bgwait state (is_running=false, has_background_tasks=true) while bg bash runs"
    );
    let claude_id = core
        .host_detail(&host_id)
        .expect("host detail")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_") && a.provider == ProviderKind::ClaudeCode)
        .expect("claude agent")
        .agent_id;
    core.open_agent_timeline(&host_id, &claude_id);
    assert!(
        wait_until(Duration::from_secs(8), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = claude_id.clone();
            async move {
                let st = c.agent_stage(&hid, &aid);
                st.insights.background_tasks.len() == 1
                    && st.turns.iter().any(|t| {
                        turn_reply_texts(t)
                            .iter()
                            .any(|txt| txt.contains("LAUNCHED_CLAUDE_BG"))
                    })
            }
        })
        .await,
        "Stage insights.background_tasks must preserve running Claude bg bash task while in bgwait_*"
    );

    // Signal background bash completion -> must settle cleanly to Idle and clear background_tasks!
    std::fs::write(&bg_done_flag, "done").expect("write bg done flag");
    assert!(
        wait_until(Duration::from_secs(10), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = claude_id.clone();
            async move {
                let card_idle = c.host_detail(&hid).is_some_and(|d| {
                    d.agents
                        .into_iter()
                        .find(|a| a.agent_id == aid)
                        .is_some_and(|a| !a.is_running && !a.has_background_tasks)
                });
                let insights_empty = c
                    .agent_stage(&hid, &aid)
                    .insights
                    .background_tasks
                    .is_empty();
                card_idle && insights_empty
            }
        })
        .await,
        "Claude agent must transition to Idle and clear background_tasks once last bg bash completes"
    );

    // ------------------------------------------------------------------------
    // Scenario 2: Codex synthetic plan gate + Queue Strip `flush_queued_prompt_now`
    //             clears the synthetic plan gate and immediately dispatches the
    //             replacement turn with zero deadlock!
    // ------------------------------------------------------------------------
    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::Codex,
        SessionMode::Plan,
        "PROPOSE_PLAN=1 ECHO=P11_PLAN",
        None,
    );
    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            async move {
                c.host_detail(&hid).is_some_and(|d| {
                    d.agents.iter().any(|a| {
                        !a.agent_id.starts_with("opt_")
                            && a.provider == ProviderKind::Codex
                            && a.is_awaiting_permission
                    })
                })
            }
        })
        .await,
        "Codex Plan-mode turn must open synthetic plan gate (AwaitingPermission)"
    );
    let codex_id = core
        .host_detail(&host_id)
        .expect("host detail")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_") && a.provider == ProviderKind::Codex)
        .expect("codex agent")
        .agent_id;
    core.open_agent_timeline(&host_id, &codex_id);

    // Enqueue a follow-up prompt while synthetic plan gate is open -> stays queued (does NOT run yet).
    let qid = core.enqueue_prompt(
        &host_id,
        &codex_id,
        "ECHO=P11_UNBLOCKED_BY_FLUSH",
        Some("Unblock plan gate".into()),
        Vec::new(),
        None,
    );
    assert!(
        wait_until(Duration::from_secs(8), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = codex_id.clone();
            let q = qid.clone();
            async move {
                c.host_detail(&hid).is_some_and(|d| {
                    d.agents
                        .into_iter()
                        .find(|a| a.agent_id == aid)
                        .is_some_and(|a| {
                            a.is_awaiting_permission
                                && a.queued_prompts.iter().any(|item| item.queue_id == q)
                        })
                })
            }
        })
        .await,
        "Queued prompt must remain parked in Queue Strip while Codex synthetic plan gate is open"
    );

    // Click Send Now (`flush_queued_prompt_now`) -> cancels synthetic plan gate and immediately
    // dispatches replacement turn (`REPLY=P11_UNBLOCKED_BY_FLUSH`), settling cleanly to Idle!
    core.flush_queued_prompt_now(&host_id, &codex_id, &qid);
    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = codex_id.clone();
            async move { stage_settled_with_text(&c, &hid, &aid, "REPLY=P11_UNBLOCKED_BY_FLUSH") }
        })
        .await,
        "flush_queued_prompt_now on Codex synthetic plan gate must unblock and complete replacement turn with zero deadlock"
    );

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 13: AgyBrainWatcher Deadlock Freedom + Initializing Reattach + Archive ACK
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn pitfall_13_antigravity_watcher_no_deadlock_initializing_reattach_and_archive_ack() {
    install_mock_script(
        &MOCK_ANTIGRAVITY_PATH,
        ProviderKind::Antigravity,
        "mock_agy_reg.py",
        MOCK_ANTIGRAVITY_SCRIPT,
    );
    let agy_data_dir = base_tmp_dir()
        .join(format!("orb_reg_mocks_{}", std::process::id()))
        .join("agy_data");
    std::fs::create_dir_all(&agy_data_dir).expect("mkdir agy_data");
    orbit_providers::antigravity::set_agy_data_dir_override(Some(agy_data_dir.clone()));

    let home = new_temp_dir("p13_h");
    let work = new_temp_dir("p13_w");
    init_git_repo(&work);
    let work_str = work.to_string_lossy().to_string();

    // Part A: Boot Daemon #1 in an isolated Tokio runtime, start an Antigravity session,
    // wait until its detached shim is live (`Idle`), then tear down Daemon #1 cleanly
    // without killing the detached shim.
    let home_rt1 = home.to_path_buf();
    let work_rt1 = work_str.clone();
    let agent_id = tokio::task::spawn_blocking(move || -> String {
        let rt1_tokio = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("build rt1");
        let agent_id = rt1_tokio.block_on(async {
            let (addr, rt1) = spawn_embedded_daemon(home_rt1.clone(), None)
                .await
                .expect("spawn daemon 1");
            let uri = rt1
                .build_pairing_offer(vec![format!("ws://{addr}/ws")], None)
                .expect("offer 1")
                .to_qr_uri()
                .expect("uri 1");
            let (core1, host_id1) = open_and_connect_core(home_rt1.join("c13_1.db"), uri).await;

            core1.create_agent(
                &host_id1,
                &work_rt1,
                ProviderKind::Antigravity,
                SessionMode::FullAccess,
                "",
                None,
            );
            assert!(
                wait_until(Duration::from_secs(12), || {
                    let store = Arc::clone(&rt1.store);
                    async move {
                        store
                            .list_agents_filtered(None, false, false, None)
                            .unwrap_or_default()
                            .into_iter()
                            .any(|a| {
                                a.provider == ProviderKind::Antigravity
                                    && a.status == AgentStatus::Idle
                            })
                    }
                })
                .await,
                "initial Antigravity agent must reach Idle with live shim"
            );
            let aid = rt1
                .store
                .list_agents_filtered(None, false, false, None)
                .expect("list agents")
                .into_iter()
                .find(|a| a.provider == ProviderKind::Antigravity)
                .expect("agent present")
                .agent_id;

            drop_core(core1).await;
            drop(rt1);
            aid
        });
        rt1_tokio.shutdown_timeout(Duration::from_millis(200));
        agent_id
    })
    .await
    .expect("daemon 1 thread");
    tokio::time::sleep(Duration::from_millis(150)).await;

    // Simulate a daemon restart occurring mid-`Initializing` right after an initial `UserPrompt`
    // was persisted to SQLite before the driver received it.
    {
        let store = OrbitStore::open(home.join("orbit.db")).expect("open orbit.db");
        store
            .update_agent_status(&agent_id, &AgentStatus::Initializing)
            .expect("set Initializing");
        store
            .append_timeline_event(
                &agent_id,
                1,
                Some("turn_lost_init"),
                TimelinePayload::UserPrompt {
                    message_id: "u_lost_init".into(),
                    text: "LOST_INIT_PROMPT".into(),
                    badges: vec![],
                },
            )
            .expect("append unanswered user prompt");
    }

    // Boot Daemon #2 on the same `$ORBIT_HOME`: it must reattach the surviving shim, transition
    // out of `Initializing` to `Idle`, surface the recovery warning Notice, and accept prompts.
    let (addr2, rt2) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon 2");
    let uri2 = rt2
        .build_pairing_offer(vec![format!("ws://{addr2}/ws")], None)
        .expect("offer 2")
        .to_qr_uri()
        .expect("uri 2");
    let (core2, host_id2) = open_and_connect_core(home.join("c13_2.db"), uri2).await;
    core2.open_agent_timeline(&host_id2, &agent_id);

    assert!(
        wait_until(Duration::from_secs(12), || {
            let store = Arc::clone(&rt2.store);
            let c = Arc::clone(&core2);
            let hid = host_id2.clone();
            let aid = agent_id.clone();
            async move {
                let db_idle = store
                    .get_agent(&aid)
                    .ok()
                    .flatten()
                    .is_some_and(|a| a.status == AgentStatus::Idle);
                let stage = c.agent_stage(&hid, &aid);
                let has_warning = collect_stage_items(&stage).iter().any(|it| {
                    matches!(
                        it,
                        TimelineItemView::Notice { level, message, .. }
                            if level == "warning"
                                && message.contains("Daemon restarted while this session was still initializing")
                    )
                });
                db_idle && has_warning
            }
        })
        .await,
        "reattached Initializing session must recover to Idle and emit recovery Notice"
    );

    core2.send_prompt(&host_id2, &agent_id, "ECHO=POST_REATTACH_OK");
    assert!(
        wait_until(Duration::from_secs(10), || {
            let c = Arc::clone(&core2);
            let hid = host_id2.clone();
            let aid = agent_id.clone();
            async move { stage_settled_with_text(&c, &hid, &aid, "REPLY=POST_REATTACH_OK") }
        })
        .await,
        "reattached session must accept and reply to new prompts after recovery"
    );

    // Part B: Curated workspace creation + confirmed Archive Group ACK & error propagation.
    core2.create_mission_workspace(
        &host_id2,
        &work_str,
        "P13 Archive Target".into(),
        Some("Verify confirmed archive RPC".into()),
        WorkspaceIsolation::Local,
        None,
        None,
    );
    assert!(
        wait_until(Duration::from_secs(10), || {
            let c = Arc::clone(&core2);
            let hid = host_id2.clone();
            async move {
                let sb = c.fleet_sidebar(
                    SidebarProjectSort::Recent,
                    SidebarThreadFilter::All,
                    "",
                    Some(hid.as_str()),
                    None,
                    None,
                );
                sb.projects
                    .iter()
                    .any(|p| p.workspaces.iter().any(|w| w.title == "P13 Archive Target"))
            }
        })
        .await,
        "created curated workspace must appear in sidebar"
    );
    let ws_id = core2
        .fleet_sidebar(
            SidebarProjectSort::Recent,
            SidebarThreadFilter::All,
            "",
            Some(host_id2.as_str()),
            None,
            None,
        )
        .projects
        .into_iter()
        .flat_map(|p| p.workspaces)
        .find(|w| w.title == "P13 Archive Target")
        .expect("workspace present")
        .workspace_id;

    core2
        .archive_workspace_confirmed(&host_id2, &ws_id, false)
        .await
        .expect("archive_workspace_confirmed must succeed with Ack");

    assert!(
        wait_until(Duration::from_secs(8), || {
            let c = Arc::clone(&core2);
            let hid = host_id2.clone();
            let target_ws = ws_id.clone();
            async move {
                let sb = c.fleet_sidebar(
                    SidebarProjectSort::Recent,
                    SidebarThreadFilter::All,
                    "",
                    Some(hid.as_str()),
                    None,
                    None,
                );
                !sb.projects
                    .iter()
                    .any(|p| p.workspaces.iter().any(|w| w.workspace_id == target_ws))
            }
        })
        .await,
        "archived curated workspace must disappear from sidebar"
    );

    let err = core2
        .archive_workspace_confirmed(&host_id2, "ws_nonexistent_p13", false)
        .await
        .expect_err("archiving nonexistent workspace must surface RpcError");
    assert!(
        err.to_lowercase().contains("not found"),
        "expected not found error, got: {err}"
    );

    // Part C: Concurrent OS write flood in brain dir on 2-worker runtime must never deadlock
    // either Agy prompts or confirmed workspace archive RPCs.
    let stop_flood = Arc::new(AtomicBool::new(false));
    let flood_flag = Arc::clone(&stop_flood);
    let flood_brain = agy_data_dir.join("brain");
    let flood_handle = std::thread::spawn(move || {
        let mut seq = 0u64;
        while !flood_flag.load(Ordering::Relaxed) {
            let churn_dir =
                flood_brain.join(format!("p13_flood_{}/.system_generated/logs", seq % 4));
            let _ = std::fs::create_dir_all(&churn_dir);
            let file_path = churn_dir.join("transcript_full.jsonl");
            if let Ok(mut fh) = std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(&file_path)
            {
                let _ = writeln!(fh, "{{\"step\":{seq}}}");
            }
            if seq.is_multiple_of(20) {
                let _ = std::fs::remove_dir_all(flood_brain.join(format!("p13_flood_{}", seq % 4)));
            }
            seq = seq.saturating_add(1);
        }
    });

    let part_c_res = tokio::time::timeout(Duration::from_secs(12), async {
        core2.create_mission_workspace(
            &host_id2,
            &work_str,
            "P13 Flood Workspace".into(),
            None,
            WorkspaceIsolation::Local,
            None,
            None,
        );
        core2.send_prompt(&host_id2, &agent_id, "ECHO=UNDER_WATCH_FLOOD_OK");

        assert!(
            wait_until(Duration::from_secs(10), || {
                let c = Arc::clone(&core2);
                let hid = host_id2.clone();
                let aid = agent_id.clone();
                async move {
                    let ws_ready = c
                        .fleet_sidebar(
                            SidebarProjectSort::Recent,
                            SidebarThreadFilter::All,
                            "",
                            Some(hid.as_str()),
                            None,
                            None,
                        )
                        .projects
                        .iter()
                        .any(|p| {
                            p.workspaces
                                .iter()
                                .any(|w| w.title == "P13 Flood Workspace")
                        });
                    ws_ready
                        && stage_settled_with_text(&c, &hid, &aid, "REPLY=UNDER_WATCH_FLOOD_OK")
                }
            })
            .await,
            "prompt and workspace creation must finish promptly during brain watcher write flood"
        );

        let flood_ws_id = core2
            .fleet_sidebar(
                SidebarProjectSort::Recent,
                SidebarThreadFilter::All,
                "",
                Some(host_id2.as_str()),
                None,
                None,
            )
            .projects
            .into_iter()
            .flat_map(|p| p.workspaces)
            .find(|w| w.title == "P13 Flood Workspace")
            .expect("flood workspace")
            .workspace_id;

        core2
            .archive_workspace_confirmed(&host_id2, &flood_ws_id, false)
            .await
            .expect("archive_workspace_confirmed during brain watcher flood must succeed");
    })
    .await;

    stop_flood.store(true, Ordering::Relaxed);
    let _ = flood_handle.join();
    part_c_res.expect("Part C timed out under AgyBrainWatcher concurrent flood");

    drop_core(core2).await;
    drop(rt2);
}

#[tokio::test]
async fn pitfall_15_stale_cursor_subscribe_timeline_tail_jumps_and_pages_backward() {
    let home = new_temp_dir("p15_stale_jump");
    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");

    let ws_id = "ws_p15";
    let agent_id = "ag_p15";
    let cwd = home.to_string_lossy().to_string();
    rt.store
        .upsert_workspace(&make_seed_workspace(ws_id, &cwd, "Stale Jump Repo"))
        .expect("upsert ws");
    rt.store
        .upsert_agent(
            &make_seed_agent(agent_id, ws_id, &cwd, "Stale Catchup Session"),
            None,
        )
        .expect("upsert agent");

    // Seed initial 5 turns (10 events) and connect client to record contiguous seq = 10.
    for turn_no in 1..=5_u32 {
        rt.store
            .append_timeline_event(
                agent_id,
                1,
                Some(&format!("t_{turn_no}")),
                TimelinePayload::UserPrompt {
                    message_id: format!("u_{turn_no}"),
                    text: format!("INITIAL_PROMPT_{turn_no}"),
                    badges: Vec::new(),
                },
            )
            .expect("append initial prompt");
        rt.store
            .append_timeline_event(
                agent_id,
                1,
                Some(&format!("t_{turn_no}")),
                TimelinePayload::AssistantMessage {
                    item_id: format!("a_{turn_no}"),
                    text: format!("INITIAL_ANSWER_{turn_no}"),
                    streaming: false,
                },
            )
            .expect("append initial answer");
    }

    let uri = rt
        .build_pairing_offer(vec![format!("ws://{addr}/ws")], None)
        .expect("offer")
        .to_qr_uri()
        .expect("uri");
    let client_db = home.join("c15.db");
    let (core1, host_id1) = open_and_connect_core(client_db.clone(), uri.clone()).await;
    core1.open_agent_timeline(&host_id1, agent_id);
    assert!(
        wait_until(Duration::from_secs(8), || {
            let c = Arc::clone(&core1);
            let hid = host_id1.clone();
            async move {
                c.agent_stage_delta_by_request(&AgentStageDeltaRequest {
                    host_id: hid,
                    agent_id: agent_id.into(),
                    since_revision: 0,
                    since_aux_revision: None,
                    turn_limit: Some(20),
                    since_window_start_turn_index: None,
                })
                .latest_seq
                    >= 10
            }
        })
        .await,
        "client1 must sync initial seq 10"
    );
    drop_core(core1).await;

    // Daemon accumulates 400 more turns (800 more events -> latest_seq = 810) while client is offline.
    for turn_no in 6..=405_u32 {
        rt.store
            .append_timeline_event(
                agent_id,
                1,
                Some(&format!("t_{turn_no}")),
                TimelinePayload::UserPrompt {
                    message_id: format!("u_{turn_no}"),
                    text: format!("LATE_PROMPT_{turn_no}"),
                    badges: Vec::new(),
                },
            )
            .expect("append late prompt");
        rt.store
            .append_timeline_event(
                agent_id,
                1,
                Some(&format!("t_{turn_no}")),
                TimelinePayload::AssistantMessage {
                    item_id: format!("a_{turn_no}"),
                    text: format!("LATE_ANSWER_{turn_no}"),
                    streaming: false,
                },
            )
            .expect("append late answer");
    }

    // Reopen same client DB with stale since_seq=10: daemon tail_limit=300 must jump straight to 511..810.
    let core2 = open_core(client_db).await;
    core2.connect_host_async(host_id1.clone());
    assert!(
        wait_until(Duration::from_secs(8), || {
            let c = Arc::clone(&core2);
            let hid = host_id1.clone();
            async move {
                c.host_detail(&hid)
                    .is_some_and(|d| d.host.connection_state == HostConnectionState::OnlineDirect)
            }
        })
        .await,
        "client2 reconnects"
    );
    core2.open_agent_timeline(&host_id1, agent_id);
    assert!(
        wait_until(Duration::from_secs(8), || {
            let c = Arc::clone(&core2);
            let hid = host_id1.clone();
            async move {
                let d = c.agent_stage_delta_by_request(&AgentStageDeltaRequest {
                    host_id: hid,
                    agent_id: agent_id.into(),
                    since_revision: 0,
                    since_aux_revision: None,
                    turn_limit: Some(50),
                    since_window_start_turn_index: None,
                });
                d.latest_seq == 810 && d.has_older_history && d.oldest_loaded_seq >= 500
            }
        })
        .await,
        "stale cursor reopen must tail-jump to 511..810 with has_older_history=true"
    );

    let before_oldest = core2
        .agent_stage_delta_by_request(&AgentStageDeltaRequest {
            host_id: host_id1.clone(),
            agent_id: agent_id.into(),
            since_revision: 0,
            since_aux_revision: None,
            turn_limit: Some(200),
            since_window_start_turn_index: None,
        })
        .oldest_loaded_seq;
    assert!(
        before_oldest >= 500,
        "tail-jumped window starts at >=500, got {before_oldest}"
    );
    assert!(core2.load_older_agent_timeline(&host_id1, agent_id, 200));
    assert!(
        wait_until(Duration::from_secs(8), || {
            let c = Arc::clone(&core2);
            let hid = host_id1.clone();
            async move {
                let d = c.agent_stage_delta_by_request(&AgentStageDeltaRequest {
                    host_id: hid,
                    agent_id: agent_id.into(),
                    since_revision: 0,
                    since_aux_revision: None,
                    turn_limit: Some(400),
                    since_window_start_turn_index: None,
                });
                d.oldest_loaded_seq > 0 && d.oldest_loaded_seq < before_oldest
            }
        })
        .await,
        "load_older_agent_timeline must paginate backwards cleanly from tail-jumped cursor"
    );

    drop_core(core2).await;
    drop(rt);
}

// ============================================================================
// PITFALL 16: Daemon Restart Clears Wedged AwaitingPermission Shim (Preserving
//             Sibling Live Shims)
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn pitfall_16_daemon_restart_clears_wedged_awaiting_permission_shim_and_preserves_siblings() {
    install_mock_script(
        &MOCK_ANTIGRAVITY_PATH,
        ProviderKind::Antigravity,
        "mock_agy_reg.py",
        MOCK_ANTIGRAVITY_SCRIPT,
    );
    let agy_data_dir = base_tmp_dir()
        .join(format!("orb_reg_mocks_{}", std::process::id()))
        .join("agy_data");
    std::fs::create_dir_all(&agy_data_dir).expect("mkdir agy_data");
    orbit_providers::antigravity::set_agy_data_dir_override(Some(agy_data_dir.clone()));

    let home = new_temp_dir("p16_h");
    let work = new_temp_dir("p16_w");
    init_git_repo(&work);
    let work_str = work.to_string_lossy().to_string();

    // Daemon #1: create two Antigravity agents with live detached `orbit shim`s:
    //   1) `perm_agent_id`: paused inside its live shim waiting for human approval (`AwaitingPermission`)
    //   2) `idle_agent_id`: healthy `Idle` sibling whose shim MUST stay alive & reattach across restart
    let home_rt1 = home.to_path_buf();
    let work_rt1 = work_str.clone();
    let shims_dir = home.join("shims");
    let (perm_agent_id, idle_pid_path, idle_shim_pid_before, perm_shim_pid) =
        tokio::task::spawn_blocking(move || -> (String, PathBuf, u32, u32) {
            let rt1_tokio = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
                .expect("build rt1");
            let out = rt1_tokio.block_on(async {
                let shims_rt1 = home_rt1.join("shims");
                let (addr, rt1) = spawn_embedded_daemon(home_rt1.clone(), None)
                    .await
                    .expect("spawn daemon 1");
                let uri = rt1
                    .build_pairing_offer(vec![format!("ws://{addr}/ws")], None)
                    .expect("offer 1")
                    .to_qr_uri()
                    .expect("uri 1");
                let (core1, host_id1) = open_and_connect_core(home_rt1.join("c16_1.db"), uri).await;

                // 1) Sibling healthy Idle agent
                core1.create_agent(
                    &host_id1,
                    &work_rt1,
                    ProviderKind::Antigravity,
                    SessionMode::FullAccess,
                    "ECHO=P16_SIBLING_ALIVE",
                    None,
                );
                assert!(
                    wait_until(Duration::from_secs(15), || {
                        let store = Arc::clone(&rt1.store);
                        let sd = shims_rt1.clone();
                        async move {
                            let settled = store
                                .list_agents_filtered(None, false, false, None)
                                .unwrap_or_default()
                                .into_iter()
                                .any(|a| {
                                    a.provider == ProviderKind::Antigravity
                                        && a.status == AgentStatus::Idle
                                        && a.latest_seq >= 2
                                });
                            settled && list_shim_pid_files(&sd).len() == 1
                        }
                    })
                    .await,
                    "sibling agent must settle to Idle with live shim"
                );
                let idle_id = rt1
                    .store
                    .list_agents_filtered(None, false, false, None)
                    .expect("list agents")
                    .into_iter()
                    .find(|a| a.status == AgentStatus::Idle)
                    .expect("idle sibling")
                    .agent_id;
                let idle_pid_file = list_shim_pid_files(&shims_rt1)
                    .into_iter()
                    .next()
                    .expect("idle sibling shim pid file");
                let (idle_pid, _) =
                    parse_shim_pid_record(&idle_pid_file).expect("parse idle sibling shim pid");

                // 2) Agent paused in real `AwaitingPermission` inside a live detached shim
                core1.create_agent(
                    &host_id1,
                    &work_rt1,
                    ProviderKind::Antigravity,
                    SessionMode::Default,
                    "HOLD_PERM=ls_protected_dir",
                    None,
                );
                assert!(
                    wait_until(Duration::from_secs(15), || {
                        let store = Arc::clone(&rt1.store);
                        let orch = Arc::clone(&rt1.orchestrator);
                        let idle_ref = idle_id.clone();
                        let sd = shims_rt1.clone();
                        async move {
                            let awaiting_in_db = store
                                .list_agents_filtered(None, false, false, None)
                                .unwrap_or_default()
                                .into_iter()
                                .any(|a| {
                                    a.agent_id != idle_ref
                                        && matches!(
                                            a.status,
                                            AgentStatus::AwaitingPermission { .. }
                                        )
                                });
                            let has_live_perm =
                                !orch.list_pending_permissions(None).await.is_empty();
                            awaiting_in_db && has_live_perm && list_shim_pid_files(&sd).len() == 2
                        }
                    })
                    .await,
                    "permission agent must pause in AwaitingPermission with live pending gate"
                );
                let perm_id = rt1
                    .store
                    .list_agents_filtered(None, false, false, None)
                    .expect("list agents")
                    .into_iter()
                    .find(|a| matches!(a.status, AgentStatus::AwaitingPermission { .. }))
                    .expect("perm agent")
                    .agent_id;
                let perm_pid_file = list_shim_pid_files(&shims_rt1)
                    .into_iter()
                    .find(|p| *p != idle_pid_file)
                    .expect("perm agent shim pid file");
                let (perm_pid, _) =
                    parse_shim_pid_record(&perm_pid_file).expect("parse perm agent shim pid");

                // Tear down Daemon #1 WITHOUT killing detached shims (simulates hot-upgrade restart)
                drop_core(core1).await;
                drop(rt1);
                (perm_id, idle_pid_file, idle_pid, perm_pid)
            });
            rt1_tokio.shutdown_timeout(Duration::from_millis(200));
            out
        })
        .await
        .expect("daemon 1 thread");
    let _ = &shims_dir;
    tokio::time::sleep(Duration::from_millis(150)).await;

    // Simulate a legacy / unroutable wedged `AwaitingPermission` shim (no durable SQLite
    // `pending_permission_requests` route, e.g., upgraded from a pre-durable-route daemon).
    // Modern durable routes are reattached and remain answerable (covered by R20-03/R21-04/R22-04);
    // here we verify `#116`'s isolation & cleanup for unroutable wedged shims.
    {
        let store = OrbitStore::open(home.join("orbit.db")).expect("open orbit.db");
        store
            .clear_pending_permission_requests_for_agent(&perm_agent_id)
            .expect("clear durable permission route to simulate legacy wedged shim");
    }

    // Daemon #2 starts on the same `$ORBIT_HOME`:
    // - Must NOT reattach the wedged `AwaitingPermission` shim into a ghost-approval deadlock.
    // - Must settle its status -> `Closed`, clear `AttentionState::Permission`, resolve the open
    //   timeline `PermissionRequest` as `"cancelled"`, emit recovery warning notice, keep
    //   `needs_you == 0`, AND allow a follow-up prompt to resume cleanly.
    // - Must KEEP the sibling `Idle` shim alive with the exact same PID (zero hot-upgrade impact).
    let (addr2, rt2) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon 2");
    let uri2 = rt2
        .build_pairing_offer(vec![format!("ws://{addr2}/ws")], None)
        .expect("offer 2")
        .to_qr_uri()
        .expect("uri 2");
    let (core2, host_id2) = open_and_connect_core(home.join("c16_2.db"), uri2).await;
    core2.open_agent_timeline(&host_id2, &perm_agent_id);

    assert!(
        wait_until(Duration::from_secs(12), || {
            let store = Arc::clone(&rt2.store);
            let c = Arc::clone(&core2);
            let hid = host_id2.clone();
            let pid = perm_agent_id.clone();
            async move {
                let db_ok = store.get_agent(&pid).ok().flatten().is_some_and(|a| {
                    a.status == AgentStatus::Closed && a.attention == AttentionState::None
                });
                let open_gates_cleared = store
                    .list_unresolved_timeline_gates(&pid)
                    .ok()
                    .is_some_and(|(p, q)| p.is_empty() && q.is_empty());
                let stage = c.agent_stage(&hid, &pid);
                let has_notice = collect_stage_items(&stage).iter().any(|it| {
                    matches!(
                        it,
                        TimelineItemView::Notice { level, message, .. }
                            if level == "warning"
                                && message.contains("Daemon restarted while awaiting approval")
                    )
                });
                let briefing = c.personal_agent_briefing(None);
                db_ok
                    && open_gates_cleared
                    && has_notice
                    && stage.pending_permissions.is_empty()
                    && briefing.counts.needs_you == 0
            }
        })
        .await,
        "Daemon #2 must clear wedged AwaitingPermission shim, settle open timeline gate, and drop needs_you to 0"
    );

    // Verify wedged shim exited while healthy sibling Idle shim survived with the exact same PID
    assert!(
        wait_until(Duration::from_secs(5), || async move {
            !is_non_zombie_pid_alive(perm_shim_pid)
        })
        .await,
        "Wedged AwaitingPermission shim (pid={perm_shim_pid}) must be stopped on restart"
    );
    let (idle_pid_after, _) =
        parse_shim_pid_record(&idle_pid_path).expect("sibling shim pid file still exists");
    assert_eq!(
        idle_pid_after, idle_shim_pid_before,
        "Healthy sibling Idle shim MUST survive daemon hot-upgrade untouched"
    );
    assert!(
        is_non_zombie_pid_alive(idle_shim_pid_before),
        "Healthy sibling Idle shim process must remain alive across restart"
    );

    // Follow-up prompt on the recovered agent must seamlessly resume and reply!
    core2.send_prompt(&host_id2, &perm_agent_id, "ECHO=P16_RESUMED_OK");
    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core2);
            let hid = host_id2.clone();
            let pid = perm_agent_id.clone();
            async move { stage_settled_with_text(&c, &hid, &pid, "REPLY=P16_RESUMED_OK") }
        })
        .await,
        "recovered session must resume cleanly and complete follow-up prompt"
    );

    drop_core(core2).await;
    drop(rt2);
}

/// Pitfall 17: Shared Devbox multi-user mesh isolation & Scoped Mesh Token revocation disconnect.
/// Prevents user A on a shared server from seeing user B's colliding host labels or agents,
/// blocks host-wide RPCs on mesh-token sessions, blocks cross-mesh token revocation, and
/// closes live mesh-token connections immediately upon revocation.
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn pitfall_17_shared_devbox_mesh_isolation_and_token_revocation() {
    use orbit_client_core::{
        ClientInboundEvent, HostRouteMode, SavedHostProfile, connect_smart_with_mesh_and_progress,
    };
    use orbit_protocol::{MeshMemberSpec, MeshScope, WireMessage};

    init_orbit_exe_override();
    install_mock_script(
        &MOCK_CLAUDE_PATH,
        ProviderKind::ClaudeCode,
        "mock_claude_p17.py",
        MOCK_CLAUDE_SCRIPT,
    );

    let home_dev = new_temp_dir("p17_dev");
    let home_a = new_temp_dir("p17_a");
    let home_b = new_temp_dir("p17_b");
    let repo = new_temp_dir("p17_repo");
    init_git_repo(&repo);

    let (dev_addr, rt_dev) = spawn_embedded_daemon(home_dev.to_path_buf(), None)
        .await
        .expect("spawn dev");
    let (a_addr, rt_a) = spawn_embedded_daemon(home_a.to_path_buf(), None)
        .await
        .expect("spawn a");
    let (b_addr, rt_b) = spawn_embedded_daemon(home_b.to_path_buf(), None)
        .await
        .expect("spawn b");

    let mk_peer = |rt: &Arc<DaemonRuntime>, addr: std::net::SocketAddr| MeshMemberSpec {
        host_id: rt.host_info.host_id.clone(),
        label: "MacBook Pro".into(),
        daemon_pubkey_b64: rt.keypair.public_key_b64.clone(),
        direct_endpoints: vec![format!("ws://{addr}/ws")],
        relay_url: None,
        auth_secret: rt.active_pairing_secret().expect("sec"),
        token_id: None,
        ssh_alias: None,
        remote_daemon_port: None,
        hostname: Some(rt.host_info.hostname.clone()),
        available_providers: vec![ProviderKind::ClaudeCode],
        updated_at_ms: 1_000,
    };

    rt_dev
        .connected_hosts
        .sync_mesh_members("mesh_a", vec![mk_peer(&rt_a, a_addr)], HashMap::new())
        .await
        .expect("sync a");
    rt_dev
        .connected_hosts
        .sync_mesh_members("mesh_b", vec![mk_peer(&rt_b, b_addr)], HashMap::new())
        .await
        .expect("sync b");

    let dev_sec = rt_dev.active_pairing_secret().expect("dev sec");
    let mk_prof = |secret: &str| SavedHostProfile {
        host_id: rt_dev.host_info.host_id.clone(),
        hostname: rt_dev.host_info.hostname.clone(),
        custom_name: None,
        ssh_alias: None,
        route_mode: HostRouteMode::DirectOnly,
        remote_daemon_port: 6868,
        custom_direct_endpoint: None,
        daemon_pubkey_b64: rt_dev.keypair.public_key_b64.clone(),
        direct_endpoints: vec![format!("ws://{dev_addr}/ws")],
        relay_url: None,
        pairing_secret: secret.to_string(),
        pairing_secret_updated_at_ms: 0,
        mesh_participate: true,
        state: HostConnectionState::Disconnected,
    };

    let master_a =
        connect_smart_with_mesh_and_progress(&mk_prof(&dev_sec), &[], None, Some("mesh_a"), |_| {})
            .await
            .expect("master_a");
    let master_b =
        connect_smart_with_mesh_and_progress(&mk_prof(&dev_sec), &[], None, Some("mesh_b"), |_| {})
            .await
            .expect("master_b");

    // Issue mesh tokens for mesh_a and mesh_b
    let req_ta = Uuid::new_v4();
    let (tok_a, tok_a_sec) = match master_a
        .request(
            WireMessage::IssueMeshToken {
                request_id: req_ta,
                mesh_id: "mesh_a".into(),
                peer_host_id: rt_a.host_info.host_id.clone(),
                label: Some("A".into()),
                allowed_host_ids: Vec::new(),
                ttl_secs: Some(600),
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::MeshTokenIssued { request_id, .. } if *request_id == req_ta),
        )
        .await
        .expect("issue tok_a")
    {
        WireMessage::MeshTokenIssued { token, secret, .. } => (token, secret),
        other => panic!("unexpected: {other:?}"),
    };

    let req_tb = Uuid::new_v4();
    let (tok_b, _tok_b_sec) = match master_b
        .request(
            WireMessage::IssueMeshToken {
                request_id: req_tb,
                mesh_id: "mesh_b".into(),
                peer_host_id: rt_b.host_info.host_id.clone(),
                label: Some("B".into()),
                allowed_host_ids: Vec::new(),
                ttl_secs: Some(600),
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::MeshTokenIssued { request_id, .. } if *request_id == req_tb),
        )
        .await
        .expect("issue tok_b")
    {
        WireMessage::MeshTokenIssued { token, secret, .. } => (token, secret),
        other => panic!("unexpected: {other:?}"),
    };

    let sess_a = connect_smart_with_mesh_and_progress(
        &mk_prof(&tok_a_sec),
        &[],
        None,
        Some("mesh_a"),
        |_| {},
    )
    .await
    .expect("connect with mesh token A");
    let mut rx_a = sess_a.subscribe();

    // Host-wide RPCs blocked on tok_a
    let lreq = Uuid::new_v4();
    let lres = sess_a
        .request(
            WireMessage::ListConnectedHosts {
                request_id: lreq,
                mesh_id: None,
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::RpcError { request_id: Some(r), .. } if *r == lreq),
        )
        .await
        .expect("ListConnectedHosts on mesh token");
    assert!(matches!(
        lres,
        WireMessage::RpcError { code, .. } if code == "mesh_token_forbidden"
    ));

    // Agent inside mesh_a sees only rt_a via discover_fleet_router_hosts_for_scope
    let hosts_a = rt_dev
        .personal_router
        .discover_fleet_router_hosts_for_scope(
            MeshScope::new("mesh_a", Vec::<String>::new()).as_ref(),
        )
        .await;
    assert!(hosts_a.iter().any(|h| h.host_id == rt_a.host_info.host_id));
    assert!(!hosts_a.iter().any(|h| h.host_id == rt_b.host_info.host_id));

    // Cross-mesh revoke by master_a (mesh_id omitted) MUST NOT revoke tok_b
    let xrev = Uuid::new_v4();
    let _ = master_a
        .request(
            WireMessage::RevokeMeshToken {
                request_id: xrev,
                token_id: Some(tok_b.token_id.clone()),
                mesh_id: None,
                peer_host_id: None,
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::Ack { request_id } if *request_id == xrev),
        )
        .await
        .expect("xrev ack");
    assert!(
        rt_dev
            .store
            .list_active_mesh_tokens(chrono::Utc::now())
            .expect("active tokens")
            .iter()
            .any(|t| t.token_id == tok_b.token_id)
    );

    // Revoking tok_a disconnects sess_a immediately
    let rrev = Uuid::new_v4();
    let _ = master_a
        .request(
            WireMessage::RevokeMeshToken {
                request_id: rrev,
                token_id: Some(tok_a.token_id),
                mesh_id: Some("mesh_a".into()),
                peer_host_id: None,
            },
            Duration::from_secs(5),
            |w| matches!(w, WireMessage::Ack { request_id } if *request_id == rrev),
        )
        .await
        .expect("revoke tok_a");

    let mut closed = false;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(6);
    while tokio::time::Instant::now() < deadline {
        match tokio::time::timeout(Duration::from_millis(250), rx_a.recv()).await {
            Ok(Ok(ClientInboundEvent::Disconnected))
            | Ok(Err(tokio::sync::broadcast::error::RecvError::Closed)) => {
                closed = true;
                break;
            }
            _ => {}
        }
    }
    assert!(
        closed,
        "revoking mesh token A must immediately close session"
    );

    drop((sess_a, master_a, master_b));
}

// ============================================================================
// PITFALL 18: Antigravity Background Command `NotificationTimeoutSeconds`
//             ("still running") Must Preserve Background Wait & Settle Prose
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_18_antigravity_bg_still_running_notification_preserves_bg_wait() {
    install_mock_script(
        &MOCK_ANTIGRAVITY_PATH,
        ProviderKind::Antigravity,
        "mock_agy_reg.py",
        MOCK_ANTIGRAVITY_SCRIPT,
    );
    let agy_data_dir = base_tmp_dir()
        .join(format!("orb_reg_mocks_{}", std::process::id()))
        .join("agy_data");
    std::fs::create_dir_all(&agy_data_dir).expect("mkdir agy_data");
    orbit_providers::antigravity::set_agy_data_dir_override(Some(agy_data_dir));

    let home = new_temp_dir("p18_h");
    let work = new_temp_dir("p18_w");
    let still_running_file = work.join("p18_still_running.flag");
    let finish_file = work.join("p18_finish.flag");

    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let uri = rt
        .build_pairing_offer(vec![format!("ws://{addr}/ws")], None)
        .expect("offer")
        .to_qr_uri()
        .expect("uri");
    let (core, host_id) = open_and_connect_core(home.join("c18.db"), uri).await;

    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::Antigravity,
        SessionMode::FullAccess,
        &format!(
            "OPEN_RPC_BG_STILL_RUNNING_FILE={} OPEN_RPC_BG_FINISH_FILE={}",
            still_running_file.display(),
            finish_file.display()
        ),
        None,
    );

    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            async move {
                c.host_detail(&hid).is_some_and(|d| {
                    d.agents.iter().any(|a| {
                        !a.agent_id.starts_with("opt_") && a.provider == ProviderKind::Antigravity
                    })
                })
            }
        })
        .await,
        "Antigravity agent must be created"
    );
    let agent_id = core
        .host_detail(&host_id)
        .expect("host detail")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_") && a.provider == ProviderKind::Antigravity)
        .expect("agent card")
        .agent_id;
    core.open_agent_timeline(&host_id, &agent_id);

    // Phase 1: Background command launched; session settles reply and enters `Waiting for 1 background task`.
    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move {
                let card_waiting = c
                    .host_detail(&hid)
                    .and_then(|d| d.agents.into_iter().find(|a| a.agent_id == aid))
                    .is_some_and(|a| {
                        !a.is_running
                            && a.has_background_tasks
                            && !a.has_armed_timers
                            && a.is_background_waiting
                            && a.has_pending_async_work
                            && !a.is_unread
                            && a.status_label == "Waiting for 1 background task"
                    });
                let st = c.agent_stage(&hid, &aid);
                let items = collect_stage_items(&st);
                let bg_running = items.iter().any(|it| {
                    matches!(
                        it,
                        TimelineItemView::ToolCall {
                            call_id,
                            status: ToolCallStatus::Running,
                            background_task: Some(_),
                            ..
                        } if call_id.starts_with("call_bg_cmd_")
                    )
                });
                let reply_settled = stage_settled_with_text(&c, &hid, &aid, "BG_CMD_STARTED");
                card_waiting && bg_running && reply_settled
            }
        })
        .await,
        "Phase 1: background shell command must settle reply and enter Waiting for 1 background task"
    );

    // Phase 2: Trigger `NotificationTimeoutSeconds` ("Background command is still running...").
    // Orbit must wake, keep the background shell tool Running, finalize `STILL_RUNNING_CHECKED`
    // (`streaming: false`), and re-enter `Waiting for 1 background task` (NOT get stuck Working...).
    std::fs::write(&still_running_file, "still_running\n").expect("write still_running flag");
    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move {
                let card_waiting = c
                    .host_detail(&hid)
                    .and_then(|d| d.agents.into_iter().find(|a| a.agent_id == aid))
                    .is_some_and(|a| {
                        !a.is_running
                            && a.has_background_tasks
                            && !a.has_armed_timers
                            && a.is_background_waiting
                            && a.has_pending_async_work
                            && !a.is_unread
                            && a.status_label == "Waiting for 1 background task"
                    });
                let st = c.agent_stage(&hid, &aid);
                let items = collect_stage_items(&st);
                let bg_still_running = items.iter().any(|it| {
                    matches!(
                        it,
                        TimelineItemView::ToolCall {
                            call_id,
                            status: ToolCallStatus::Running,
                            background_task: Some(_),
                            ..
                        } if call_id.starts_with("call_bg_cmd_")
                    )
                });
                let checked_settled =
                    stage_settled_with_text(&c, &hid, &aid, "STILL_RUNNING_CHECKED");
                card_waiting && bg_still_running && checked_settled
            }
        })
        .await,
        "Phase 2: after NotificationTimeoutSeconds alert, background shell tool must remain Running, STILL_RUNNING_CHECKED must finalize, and session must re-enter Waiting for 1 background task"
    );

    // Phase 3: Genuine completion arrives -> background shell tool completes and session settles Idle.
    std::fs::write(&finish_file, "finish\n").expect("write finish flag");
    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = agent_id.clone();
            async move {
                let idle_clean = c
                    .host_detail(&hid)
                    .and_then(|d| d.agents.into_iter().find(|a| a.agent_id == aid))
                    .is_some_and(|a| {
                        !a.is_running
                            && !a.has_background_tasks
                            && !a.has_armed_timers
                            && !a.is_background_waiting
                            && !a.has_pending_async_work
                            && a.status_label == "Idle"
                    });
                let st = c.agent_stage(&hid, &aid);
                let items = collect_stage_items(&st);
                let bg_completed = items.iter().any(|it| {
                    matches!(
                        it,
                        TimelineItemView::ToolCall {
                            call_id,
                            status: ToolCallStatus::Completed,
                            background_task: Some(_),
                            ..
                        } if call_id.starts_with("call_bg_cmd_")
                    )
                });
                idle_clean
                    && bg_completed
                    && stage_settled_with_text(&c, &hid, &aid, "BG_CMD_FINISHED")
            }
        })
        .await,
        "Phase 3: genuine finish must complete background shell tool and settle cleanly to Idle"
    );

    let st_final = core.agent_stage(&host_id, &agent_id);
    let reply_ids: Vec<(String, String)> = st_final
        .turns
        .iter()
        .flat_map(|t| t.live_segments.iter())
        .filter_map(|seg| match seg {
            TurnLiveSegmentView::AssistantMessage {
                item:
                    TimelineItemView::AssistantMessage {
                        item_id,
                        text,
                        streaming,
                        ..
                    },
                ..
            } => {
                assert!(
                    !*streaming,
                    "all finalized segments must have streaming: false"
                );
                Some((item_id.clone(), text.clone()))
            }
            _ => None,
        })
        .collect();
    let started_entry = reply_ids
        .iter()
        .find(|(_, txt)| txt.contains("BG_CMD_STARTED"))
        .expect("BG_CMD_STARTED present");
    let checked_entry = reply_ids
        .iter()
        .find(|(_, txt)| txt.contains("STILL_RUNNING_CHECKED"))
        .expect("STILL_RUNNING_CHECKED present");
    let finished_entry = reply_ids
        .iter()
        .find(|(_, txt)| txt.contains("BG_CMD_FINISHED"))
        .expect("BG_CMD_FINISHED present");
    assert_ne!(started_entry.0, checked_entry.0);
    assert_ne!(checked_entry.0, finished_entry.0);
    assert_ne!(started_entry.0, finished_entry.0);

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 19: Ghost Subagent & Mid-Turn Coalesce Split Regression
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_19_archive_while_spawning_no_ghost_subagent_and_no_close_echo() {
    init_orbit_exe_override();
    install_mock_script(
        &MOCK_CLAUDE_PATH,
        ProviderKind::ClaudeCode,
        "mock_claude_p19.py",
        MOCK_CLAUDE_SCRIPT,
    );
    let home = new_temp_dir("p19_h");
    let work = new_temp_dir("p19_w");

    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let uri = rt
        .build_pairing_offer(vec![format!("ws://{addr}/ws")], None)
        .expect("offer")
        .to_qr_uri()
        .expect("uri");
    let (core, host_id) = open_and_connect_core(home.join("c19.db"), uri).await;

    core.create_agent(
        &host_id,
        &work.to_string_lossy(),
        ProviderKind::ClaudeCode,
        SessionMode::AcceptEdits,
        "ECHO=PARENT_P19_READY",
        None,
    );

    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            async move {
                c.host_detail(&hid).is_some_and(|d| {
                    d.agents.iter().any(|a| {
                        !a.agent_id.starts_with("opt_") && a.provider == ProviderKind::ClaudeCode
                    })
                })
            }
        })
        .await,
        "parent agent must be created"
    );
    let parent_id = core
        .host_detail(&host_id)
        .expect("host detail")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_") && a.provider == ProviderKind::ClaudeCode)
        .expect("parent card")
        .agent_id;
    core.open_agent_timeline(&host_id, &parent_id);
    assert!(
        wait_until(Duration::from_secs(12), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let pid = parent_id.clone();
            async move { stage_settled_with_text(&c, &hid, &pid, "REPLY=PARENT_P19_READY") }
        })
        .await,
        "parent must finish initial turn"
    );

    // Phase A: Caller spawns R1 (notify_on_finish=true), archives R1 mid-flight, and spawns R2 (wait=true).
    // Assert zero "was closed" echo lands in parent's timeline and no dangling finish subscription remains.
    let spawn_r1 = orbit_daemon::tools::execute_tool(
        &rt,
        Some(&parent_id),
        "create_agent",
        serde_json::json!({
            "provider": "claude_code",
            "cwd": work.to_string_lossy(),
            "title": "Debate R1",
            "initial_prompt": "SLEEP_MS=600 ECHO=R1_DONE",
            "notify_on_finish": true
        }),
    )
    .await;
    assert!(!spawn_r1.is_error, "spawn R1 failed: {}", spawn_r1.text);
    let r1_id = spawn_r1.structured["agent_id"]
        .as_str()
        .expect("r1 agent_id")
        .to_string();

    let arch_r1 = orbit_daemon::tools::execute_tool(
        &rt,
        Some(&parent_id),
        "orbit_agent",
        serde_json::json!({
            "action": "archive",
            "agent_id": r1_id
        }),
    )
    .await;
    assert!(!arch_r1.is_error, "archive R1 failed: {}", arch_r1.text);

    let spawn_r2 = orbit_daemon::tools::execute_tool(
        &rt,
        Some(&parent_id),
        "create_agent",
        serde_json::json!({
            "provider": "claude_code",
            "cwd": work.to_string_lossy(),
            "title": "Debate R2",
            "initial_prompt": "ECHO=R2_DONE",
            "notify_on_finish": false,
            "wait": true,
            "timeout_seconds": 20
        }),
    )
    .await;
    assert!(
        !spawn_r2.is_error,
        "spawn R2 wait failed: {}",
        spawn_r2.text
    );
    assert_eq!(spawn_r2.structured["outcome"], "completed");
    assert!(
        spawn_r2.structured["last_assistant_message"]
            .as_str()
            .is_some_and(|s| s.contains("REPLY=R2_DONE")),
        "expected R2 reply in barrier result, got: {}",
        spawn_r2.structured
    );
    let r2_id = spawn_r2.structured["agent_id"]
        .as_str()
        .expect("r2 agent_id")
        .to_string();

    // Give any would-be background finish watch plenty of time to misfire; confirm zero close echoes.
    tokio::time::sleep(Duration::from_millis(800)).await;
    let has_sub = rt
        .store
        .has_finish_subscriptions_for_caller(&parent_id)
        .expect("check subs");
    assert!(
        !has_sub,
        "caller-initiated archive of R1 + barrier wait on R2 must leave zero dangling finish subscriptions"
    );
    let (events_a, _) = rt
        .store
        .fetch_timeline_since(&parent_id, 0, 500)
        .expect("timeline A");
    let has_close_echo = events_a.iter().any(|ev| match &ev.payload {
        TimelinePayload::AgentMessage { text, event, .. } => {
            text.contains("was closed")
                || text.contains("was archived")
                || event.as_deref() == Some("was closed")
        }
        _ => false,
    });
    assert!(
        !has_close_echo,
        "archiving child R1 from parent must never inject 'was closed' echo into parent timeline"
    );

    // Phase B: Replay the exact production coalesce-split + orphan-timer scenario:
    // Active turn starts -> Subagent ToolCall(call_r2_split, child=None, Running) ->
    // Queued mid-turn AgentMessage(blocking_turn_id=Some(...)) ->
    // Subagent ToolCall(call_r2_split, child=Some(r2_id), Completed) ->
    // Parent archives R2 and arms conditional timer (waiting:1 timer).
    core.send_prompt(&host_id, &parent_id, "SLEEP_MS=800 ECHO=ACTIVE_P19_SPLIT");
    assert!(
        wait_until(Duration::from_secs(10), || {
            let r = Arc::clone(&rt);
            let pid = parent_id.clone();
            async move {
                r.store
                    .get_agent(&pid)
                    .ok()
                    .flatten()
                    .is_some_and(|a| matches!(a.status, AgentStatus::Running { .. }))
                    && r.store
                        .fetch_timeline_tail_budgeted(&pid, 4, usize::MAX)
                        .ok()
                        .is_some_and(|(evs, _)| {
                            evs.iter().any(|e| {
                                matches!(
                                    &e.payload,
                                    TimelinePayload::UserPrompt { text, .. }
                                        if text.contains("ACTIVE_P19_SPLIT")
                                )
                            })
                        })
            }
        })
        .await,
        "parent must enter running turn with ACTIVE_P19_SPLIT UserPrompt persisted"
    );

    let parent_now = rt
        .store
        .get_agent(&parent_id)
        .expect("get parent")
        .expect("parent exists");
    let epoch = parent_now.timeline_epoch as u32;
    let active_turn_id = match &parent_now.status {
        AgentStatus::Running { turn_id } => Some(turn_id.clone()),
        _ => None,
    };

    let ev_start = rt
        .store
        .append_timeline_event(
            &parent_id,
            epoch,
            active_turn_id.as_deref(),
            TimelinePayload::ToolCall {
                call_id: "call_r2_split".into(),
                status: ToolCallStatus::Running,
                detail: ToolCallDetail::Subagent {
                    child_agent_id: None,
                    role: "Debate R2 Split".into(),
                    prompt_preview: "Run R2".into(),
                },
                background_task: None,
            },
        )
        .expect("append running subagent");
    let _ = rt
        .orchestrator
        .broadcast_tx
        .send(DaemonBroadcast::TimelineLive(ev_start));

    let ev_queued = rt
        .store
        .append_timeline_event(
            &parent_id,
            epoch,
            active_turn_id.as_deref(),
            TimelinePayload::AgentMessage {
                message_id: "am_queued_split_mid".into(),
                kind: orbit_protocol::AgentMessageKind::FinishNotification,
                source_agent_id: Some(r1_id.clone()),
                source_host_id: None,
                source_title: Some("Debate R1".into()),
                event: Some("finished".into()),
                text: "queued mid turn".into(),
                permission_context: None,
                delivery_status: Some(AgentMessageDeliveryStatus::Queued),
                delivery_turn_id: None,
                blocking_turn_id: Some(active_turn_id.clone().unwrap_or_else(|| "turn_mid".into())),
                queued_at_ms: Some(1_700_000_000_000),
                dispatched_at_ms: None,
                settled_at_ms: None,
            },
        )
        .expect("append queued mid-turn agent message");
    let _ = rt
        .orchestrator
        .broadcast_tx
        .send(DaemonBroadcast::TimelineLive(ev_queued));

    let ev_finish = rt
        .store
        .append_timeline_event(
            &parent_id,
            epoch,
            active_turn_id.as_deref(),
            TimelinePayload::ToolCall {
                call_id: "call_r2_split".into(),
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::Subagent {
                    child_agent_id: Some(r2_id.clone()),
                    role: "Debate R2 Split".into(),
                    prompt_preview: "Run R2".into(),
                },
                background_task: None,
            },
        )
        .expect("append completed subagent");
    let _ = rt
        .orchestrator
        .broadcast_tx
        .send(DaemonBroadcast::TimelineLive(ev_finish));

    let _ = orbit_daemon::tools::execute_tool(
        &rt,
        Some(&parent_id),
        "orbit_agent",
        serde_json::json!({ "action": "archive", "agent_id": r2_id }),
    )
    .await;

    let settled_split = wait_until(Duration::from_secs(12), || {
        let c = Arc::clone(&core);
        let hid = host_id.clone();
        let pid = parent_id.clone();
        async move { stage_settled_with_text(&c, &hid, &pid, "STREAMING=ACTIVE_P19_SPLIT") }
    })
    .await;
    if !settled_split {
        let detail_dbg = core.host_detail(&host_id).and_then(|d| {
            d.agents
                .into_iter()
                .find(|a| a.agent_id == parent_id)
                .map(|a| {
                    (
                        a.status,
                        a.is_running,
                        a.is_foreground_running,
                        a.latest_seq,
                    )
                })
        });
        let store_evs = rt.store.fetch_timeline_since(&parent_id, 0, 500).ok();
        let stage_dbg = core.agent_stage(&host_id, &parent_id);
        panic!(
            "parent active turn must settle: detail={detail_dbg:?}, turns={}, store_tail={:?}",
            stage_dbg.turns.len(),
            store_evs.map(|(v, _)| v.into_iter().rev().take(6).collect::<Vec<_>>())
        );
    }

    // Arm conditional timer so parent enters `AutonomousWakeup { source: "waiting:1 timer" }`
    let arm_timer = orbit_daemon::tools::execute_tool(
        &rt,
        Some(&parent_id),
        "orbit_timer",
        serde_json::json!({
            "action": "create",
            "duration_seconds": 60,
            "condition": "never",
            "prompt": "check"
        }),
    )
    .await;
    assert!(!arm_timer.is_error, "arm timer failed: {}", arm_timer.text);

    assert!(
        wait_until(Duration::from_secs(10), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let pid = parent_id.clone();
            async move {
                c.host_detail(&hid)
                    .and_then(|d| d.agents.into_iter().find(|a| a.agent_id == pid))
                    .is_some_and(|a| {
                        a.has_armed_timers && !a.has_running_subagents && !a.is_foreground_running
                    })
            }
        })
        .await,
        "parent waiting on timer must report has_armed_timers=true and has_running_subagents=false"
    );

    // 1. Daemon store coalescing must have collapsed `call_r2_split` across the queued AgentMessage!
    let (events_b, _) = rt
        .store
        .fetch_timeline_since(&parent_id, 0, 500)
        .expect("timeline B");
    let matching_calls: Vec<_> = events_b
        .iter()
        .filter(|ev| {
            matches!(
                &ev.payload,
                TimelinePayload::ToolCall { call_id, .. } if call_id == "call_r2_split"
            )
        })
        .collect();
    assert_eq!(
        matching_calls.len(),
        1,
        "queued mid-turn AgentMessage must NOT split call_r2_split coalescing: {matching_calls:?}"
    );
    assert!(
        matches!(
            &matching_calls[0].payload,
            TimelinePayload::ToolCall {
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::Subagent { child_agent_id: Some(cid), .. },
                ..
            } if cid == &r2_id
        ),
        "coalesced ToolCall must hold final Completed state with child_agent_id"
    );

    // 2. OrbitAppCore stage insights + fleet lineage must show 0 running/ghost subagents!
    let final_stage = core.agent_stage(&host_id, &parent_id);
    let running_subs: Vec<_> = final_stage
        .insights
        .subagents
        .iter()
        .filter(|s| s.status == ToolCallStatus::Running)
        .collect();
    assert!(
        running_subs.is_empty(),
        "must have zero running ghost subagents when timer-waiting parent has no active children: {running_subs:?}"
    );

    drop_core(core).await;
    drop(rt);
}

// ============================================================================
// PITFALL 20: FinishSubscription Orphan Leak, Mutual Peer Cycle Deadlock &
//             False "Working" State on Idle Sibling Peers
// ============================================================================
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pitfall_20_message_peer_no_orphan_sub_no_cycle_deadlock_and_no_false_working() {
    init_orbit_exe_override();
    install_mock_script(
        &MOCK_CLAUDE_PATH,
        ProviderKind::ClaudeCode,
        "mock_claude_p20.py",
        MOCK_CLAUDE_SCRIPT,
    );
    let home = new_temp_dir("p20_h");
    let work = new_temp_dir("p20_w");

    let (addr, rt) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon");
    let uri = rt
        .build_pairing_offer(vec![format!("ws://{addr}/ws")], None)
        .expect("offer")
        .to_qr_uri()
        .expect("uri");
    let (core, host_id) = open_and_connect_core(home.join("c20.db"), uri).await;

    // 1. Create two independent top-level sibling conversations (@alpha and @beta) in the same workspace.
    core.create_agent_with_profile(
        orbit_client_core::app_core::CreateAgentRequest {
            host_id: &host_id,
            cwd: &work.to_string_lossy(),
            extra_dirs: Vec::new(),
            provider: ProviderKind::ClaudeCode,
            acp_agent_id: None,
            model: None,
            effort: None,
            fast_mode: None,
            mode: SessionMode::AcceptEdits,
            initial_prompt: "ECHO=ALPHA_P20_READY",
            initial_display_prompt: None,
            initial_badges: Vec::new(),
            worktree_branch: None,
            workspace_id: None,
            handle: Some("alpha".into()),
            auto_cluster: Some(false),
        },
        None,
    );
    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            async move {
                c.host_detail(&hid).is_some_and(|d| {
                    d.agents.iter().any(|a| {
                        !a.agent_id.starts_with("opt_")
                            && a.handle.as_deref() == Some("alpha")
                            && !a.is_running
                            && a.latest_seq > 0
                    })
                })
            }
        })
        .await,
        "@alpha must finish initial turn"
    );
    let alpha_card = core
        .host_detail(&host_id)
        .expect("detail")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_") && a.handle.as_deref() == Some("alpha"))
        .expect("alpha card");
    let alpha_id = alpha_card.agent_id.clone();
    let ws_id = alpha_card.workspace_id.clone();

    core.create_agent_with_profile(
        orbit_client_core::app_core::CreateAgentRequest {
            host_id: &host_id,
            cwd: &work.to_string_lossy(),
            extra_dirs: Vec::new(),
            provider: ProviderKind::ClaudeCode,
            acp_agent_id: None,
            model: None,
            effort: None,
            fast_mode: None,
            mode: SessionMode::AcceptEdits,
            initial_prompt: "ECHO=BETA_P20_READY",
            initial_display_prompt: None,
            initial_badges: Vec::new(),
            worktree_branch: None,
            workspace_id: Some(&ws_id),
            handle: Some("beta".into()),
            auto_cluster: Some(false),
        },
        None,
    );
    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            async move {
                c.host_detail(&hid).is_some_and(|d| {
                    d.agents.iter().any(|a| {
                        !a.agent_id.starts_with("opt_")
                            && a.handle.as_deref() == Some("beta")
                            && !a.is_running
                            && a.latest_seq > 0
                    })
                })
            }
        })
        .await,
        "@beta must finish initial turn in same workspace"
    );
    let beta_card = core
        .host_detail(&host_id)
        .expect("detail")
        .agents
        .into_iter()
        .find(|a| !a.agent_id.starts_with("opt_") && a.handle.as_deref() == Some("beta"))
        .expect("beta card");
    let beta_id = beta_card.agent_id.clone();
    assert_eq!(beta_card.workspace_id, ws_id);
    core.open_agent_timeline(&host_id, &alpha_id);
    core.open_agent_timeline(&host_id, &beta_id);

    // Phase A: `message_peer` without explicit `notify_on_finish` defaults to `false` -> 0 subs,
    // no working spinner on idle @alpha while @beta runs.
    let msg_default = orbit_daemon::tools::execute_tool(
        &rt,
        Some(&alpha_id),
        "message_peer",
        serde_json::json!({
            "workspace_id": ws_id,
            "handle": "beta",
            "message": "SLEEP_MS=600 ECHO=BETA_DEFAULT_PING"
        }),
    )
    .await;
    assert!(
        !msg_default.is_error,
        "default message_peer failed: {}",
        msg_default.text
    );
    assert_eq!(
        msg_default.structured["notify_on_finish"],
        serde_json::json!(false),
        "message_peer must default notify_on_finish to false"
    );
    assert!(
        rt.store
            .list_finish_subscriptions()
            .expect("list subs")
            .is_empty(),
        "default message_peer must not register a finish subscription"
    );
    let beta_default_settled = wait_until(Duration::from_secs(15), || {
        let c = Arc::clone(&core);
        let hid = host_id.clone();
        let bid = beta_id.clone();
        async move { stage_settled_with_text(&c, &hid, &bid, "BETA_DEFAULT_PING") }
    })
    .await;
    if !beta_default_settled {
        let evs = rt.store.fetch_timeline_since(&beta_id, 0, 200).ok();
        let detail = core.host_detail(&host_id);
        panic!("@beta must settle default message_peer turn; detail={detail:?}, beta_evs={evs:?}");
    }
    let alpha_after_default = core
        .host_detail(&host_id)
        .expect("detail")
        .agents
        .into_iter()
        .find(|a| a.agent_id == alpha_id)
        .expect("alpha");
    assert!(
        !alpha_after_default.is_running && !alpha_after_default.has_pending_async_work,
        "idle @alpha must not show working state after default message_peer"
    );

    // Phase B: Exact devbox repro — 4 repeated `message_peer(notify_on_finish=true)` calls to
    // a busy sibling peer must leave strictly 1 SQLite row (0 orphans), MUST NOT mark idle
    // @alpha as `has_pending_async_work=true` while @beta is running, and MUST still deliver
    // the async wakeup and drain to 0 rows when @beta finishes!
    let msg_slow = orbit_daemon::tools::execute_tool(
        &rt,
        Some(&alpha_id),
        "message_peer",
        serde_json::json!({
            "workspace_id": ws_id,
            "handle": "beta",
            "message": "SLEEP_MS=1000 ECHO=BETA_SLOW_1",
            "notify_on_finish": true
        }),
    )
    .await;
    assert!(
        !msg_slow.is_error,
        "slow peer msg 1 failed: {}",
        msg_slow.text
    );
    for idx in 2..=4u32 {
        let rep = orbit_daemon::tools::execute_tool(
            &rt,
            Some(&alpha_id),
            "message_peer",
            serde_json::json!({
                "workspace_id": ws_id,
                "handle": "beta",
                "message": format!("ECHO=BETA_SLOW_{idx}"),
                "notify_on_finish": true
            }),
        )
        .await;
        assert!(!rep.is_error, "slow peer msg {idx} failed: {}", rep.text);
    }

    // Confirm strictly 1 active subscription row for `(alpha, beta)` — zero orphan leak!
    let alpha_subs = rt
        .store
        .list_finish_subscriptions_for_caller(&alpha_id)
        .expect("list alpha subs");
    assert_eq!(
        alpha_subs.len(),
        1,
        "4 repeated message_peer(notify_on_finish=true) calls must replace in place with 1 row, got: {alpha_subs:?}"
    );

    // Wait until @beta is observed running, and assert idle @alpha stays non-working!
    assert!(
        wait_until(Duration::from_secs(6), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let bid = beta_id.clone();
            async move {
                c.host_detail(&hid)
                    .is_some_and(|d| d.agents.iter().any(|a| a.agent_id == bid && a.is_running))
            }
        })
        .await,
        "@beta should enter Running while processing slow peer turn"
    );
    let alpha_summary_raw = rt.store.get_agent(&alpha_id).expect("get").expect("alpha");
    let enriched_alpha = rt
        .orchestrator
        .enrich_agent_summaries_async_work(vec![alpha_summary_raw])
        .await;
    assert!(
        !enriched_alpha[0].has_pending_async_work,
        "idle sibling @alpha waiting on visible peer @beta must report has_pending_async_work=false"
    );
    let alpha_card_mid = core
        .host_detail(&host_id)
        .expect("detail")
        .agents
        .into_iter()
        .find(|a| a.agent_id == alpha_id)
        .expect("alpha card mid");
    assert!(
        !alpha_card_mid.is_running && !alpha_card_mid.has_pending_async_work,
        "OrbitAppCore sidebar card for idle sibling @alpha must not spin while @beta runs"
    );

    // Wait for @beta to finish and @alpha's finish subscription to deliver & clear to 0 rows.
    assert!(
        wait_until(Duration::from_secs(15), || {
            let rt_c = Arc::clone(&rt);
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = alpha_id.clone();
            let bid = beta_id.clone();
            async move {
                let subs_empty = rt_c
                    .store
                    .list_finish_subscriptions()
                    .map(|v| v.is_empty())
                    .unwrap_or(false);
                let both_idle = c.host_detail(&hid).is_some_and(|d| {
                    let a_ok = d
                        .agents
                        .iter()
                        .find(|a| a.agent_id == aid)
                        .is_some_and(|a| !a.is_running && !a.has_pending_async_work);
                    let b_ok = d
                        .agents
                        .iter()
                        .find(|a| a.agent_id == bid)
                        .is_some_and(|a| !a.is_running && !a.has_pending_async_work);
                    a_ok && b_ok
                });
                let saw_finish_notif = rt_c
                    .store
                    .fetch_timeline_since(&aid, 0, 500)
                    .map(|(evs, _)| {
                        evs.iter().any(|ev| {
                            matches!(
                                &ev.payload,
                                TimelinePayload::AgentMessage {
                                    kind: orbit_protocol::AgentMessageKind::FinishNotification,
                                    source_agent_id: Some(src),
                                    event: Some(evt),
                                    ..
                                } if src == &bid && evt == "finished"
                            )
                        })
                    })
                    .unwrap_or(false);
                subs_empty && both_idle && saw_finish_notif
            }
        })
        .await,
        "Phase B must deliver @beta finish notification to @alpha and clear all finish_subscriptions to 0"
    );

    // Phase C: Mutual `message_peer(notify_on_finish=true)` cycle (@alpha <-> @beta) must settle
    // cleanly with 0 rows left and without deadlocking `orbit_agent(action="wait")`.
    let (m_ab, m_ba) = tokio::join!(
        orbit_daemon::tools::execute_tool(
            &rt,
            Some(&alpha_id),
            "message_peer",
            serde_json::json!({
                "workspace_id": ws_id,
                "handle": "beta",
                "message": "SLEEP_MS=400 ECHO=MUTUAL_BETA",
                "notify_on_finish": true
            }),
        ),
        orbit_daemon::tools::execute_tool(
            &rt,
            Some(&beta_id),
            "message_peer",
            serde_json::json!({
                "workspace_id": ws_id,
                "handle": "alpha",
                "message": "SLEEP_MS=400 ECHO=MUTUAL_ALPHA",
                "notify_on_finish": true
            }),
        )
    );
    assert!(!m_ab.is_error, "mutual alpha->beta failed: {}", m_ab.text);
    assert!(!m_ba.is_error, "mutual beta->alpha failed: {}", m_ba.text);

    assert!(
        wait_until(Duration::from_secs(20), || {
            let rt_c = Arc::clone(&rt);
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = alpha_id.clone();
            let bid = beta_id.clone();
            async move {
                let subs_empty = rt_c
                    .store
                    .list_finish_subscriptions()
                    .map(|v| v.is_empty())
                    .unwrap_or(false);
                let both_settled = c.host_detail(&hid).is_some_and(|d| {
                    let a_ok = d
                        .agents
                        .iter()
                        .find(|a| a.agent_id == aid)
                        .is_some_and(|a| !a.is_running && !a.has_pending_async_work);
                    let b_ok = d
                        .agents
                        .iter()
                        .find(|a| a.agent_id == bid)
                        .is_some_and(|a| !a.is_running && !a.has_pending_async_work);
                    a_ok && b_ok
                });
                subs_empty && both_settled
            }
        })
        .await,
        "mutual @alpha <-> @beta finish subscriptions must settle cleanly with zero deadlock"
    );

    // Also verify `orbit_agent(action="wait")` from @alpha on @beta does not deadlock when
    // @beta holds a reverse FinishSubscription pointing back at @alpha.
    rt.store
        .upsert_finish_subscription(&orbit_store::StoredFinishSubscription {
            id: "fs_wait_cycle_ba".into(),
            caller_agent_id: beta_id.clone(),
            child_agent_id: alpha_id.clone(),
            target_host_id: None,
            require_parent_owner: false,
            delivered_perm_ids: Vec::new(),
            created_at: chrono::Utc::now(),
        })
        .expect("seed reverse sub");
    let wait_res = orbit_daemon::tools::execute_tool(
        &rt,
        Some(&alpha_id),
        "orbit_agent",
        serde_json::json!({
            "action": "wait",
            "agent_id": beta_id,
            "timeout_seconds": 5
        }),
    )
    .await;
    assert!(!wait_res.is_error, "wait failed: {}", wait_res.text);
    assert_eq!(
        wait_res.structured["timed_out"],
        serde_json::json!(false),
        "orbit_agent(wait) must not deadlock on a reverse peer subscription: {}",
        wait_res.structured
    );
    let _ = rt.store.delete_finish_subscription("fs_wait_cycle_ba");

    // Phase D: Owned hidden subagent parity + repeated `send_agent_prompt` zero orphans!
    let spawn_sub = orbit_daemon::tools::execute_tool(
        &rt,
        Some(&alpha_id),
        "create_agent",
        serde_json::json!({
            "provider": "claude_code",
            "cwd": work.to_string_lossy(),
            "title": "Hidden Sub P20",
            "initial_prompt": "SLEEP_MS=900 ECHO=SUB_P20_1",
            "notify_on_finish": true
        }),
    )
    .await;
    assert!(!spawn_sub.is_error, "spawn sub failed: {}", spawn_sub.text);
    let sub_id = spawn_sub.structured["agent_id"]
        .as_str()
        .expect("sub agent_id")
        .to_string();

    // Send a second follow-up prompt with notify_on_finish=true while subagent is still running.
    let send_sub2 = orbit_daemon::tools::execute_tool(
        &rt,
        Some(&alpha_id),
        "send_agent_prompt",
        serde_json::json!({
            "agent_id": sub_id,
            "prompt": "ECHO=SUB_P20_2",
            "notify_on_finish": true
        }),
    )
    .await;
    assert!(!send_sub2.is_error, "send sub2 failed: {}", send_sub2.text);
    assert_eq!(
        rt.store
            .list_finish_subscriptions_for_caller(&alpha_id)
            .expect("list alpha sub")
            .len(),
        1,
        "create_agent + send_agent_prompt on same child must keep strictly 1 subscription row"
    );

    // While owned hidden subagent runs, parent @alpha MUST report `has_pending_async_work=true`!
    assert!(
        wait_until(Duration::from_secs(6), || {
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = alpha_id.clone();
            async move {
                c.host_detail(&hid).is_some_and(|d| {
                    d.agents
                        .iter()
                        .any(|a| a.agent_id == aid && a.has_pending_async_work)
                })
            }
        })
        .await,
        "parent @alpha MUST retain has_pending_async_work=true while owned hidden subagent runs"
    );

    // Once owned subagent completes and @alpha processes the wakeup, everything clears cleanly.
    assert!(
        wait_until(Duration::from_secs(20), || {
            let rt_c = Arc::clone(&rt);
            let c = Arc::clone(&core);
            let hid = host_id.clone();
            let aid = alpha_id.clone();
            async move {
                let subs_empty = rt_c
                    .store
                    .list_finish_subscriptions()
                    .map(|v| v.is_empty())
                    .unwrap_or(false);
                let alpha_clean = c.host_detail(&hid).is_some_and(|d| {
                    d.agents
                        .iter()
                        .any(|a| a.agent_id == aid && !a.is_running && !a.has_pending_async_work)
                });
                subs_empty && alpha_clean
            }
        })
        .await,
        "parent @alpha must settle with 0 subscriptions and has_pending_async_work=false after owned subagent finishes"
    );

    drop_core(core).await;
    drop(rt);
}

/// Pitfall 21: Session State Consistency SSOT across daemon hot-restart:
/// 1. Cross-turn background tool (`schedule` started in Turn 1, completed in `bgwait_*`) settled to
///    `Idle` MUST NEVER resurrect as phantom `Running` on cold reattach;
/// 2. Pre-contaminated phantom `Running { old_turn }` left by an older daemon at the exact same
///    `(source_shim_gen, source_shim_seq)` as the preceding `Idle` MUST self-heal cleanly to `Idle`;
/// 3. A genuine silent long-thinking turn (`WAIT_FILE` with zero model output frames) MUST survive
///    daemon hot-restart as `Running` (never falsely dropped to `Idle`) and complete cleanly once
///    unblocked;
/// 4. Clicking Stop (`interrupt_agent`) on a silent turn settles cleanly to `Idle` with
///    `foreground_started_at_ms == None`.
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn pitfall_21_session_state_ssot_no_phantom_resurrection_self_heal_and_silent_thinking() {
    install_mock_script(
        &MOCK_ANTIGRAVITY_PATH,
        ProviderKind::Antigravity,
        "mock_agy_reg.py",
        MOCK_ANTIGRAVITY_SCRIPT,
    );
    let agy_data_dir = base_tmp_dir()
        .join(format!("orb_reg_mocks_{}", std::process::id()))
        .join("agy_data");
    std::fs::create_dir_all(&agy_data_dir).expect("mkdir agy_data");
    orbit_providers::antigravity::set_agy_data_dir_override(Some(agy_data_dir.clone()));

    let home = new_temp_dir("p21_h");
    let work = new_temp_dir("p21_w");
    init_git_repo(&work);
    let work_str = work.to_string_lossy().to_string();

    let wake_file = home.join("p21_bg_wake.flag");
    let silent_gate = home.join("p21_silent_gate.flag");
    let stop_gate = home.join("p21_stop_gate.flag");

    // Daemon #1: spawn 3 Antigravity sessions backed by live detached `orbit shim` processes.
    let home_rt1 = home.to_path_buf();
    let work_rt1 = work_str.clone();
    let wake_rt1 = wake_file.clone();
    let silent_gate_rt1 = silent_gate.clone();
    let (idle_bg_id, contaminated_id, silent_id) =
        tokio::task::spawn_blocking(move || -> (String, String, String) {
            let rt1_tokio = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
                .expect("build rt1");
            let out = rt1_tokio.block_on(async {
                let (addr, rt1) = spawn_embedded_daemon(home_rt1.clone(), None)
                    .await
                    .expect("spawn daemon 1");
                let uri = rt1
                    .build_pairing_offer(vec![format!("ws://{addr}/ws")], None)
                    .expect("offer 1")
                    .to_qr_uri()
                    .expect("uri 1");
                let (core1, host_id1) = open_and_connect_core(home_rt1.join("c21_1.db"), uri).await;

                // 1) Agent that runs a real cross-turn `schedule` timer (`OPEN_RPC_WAKE_FILE`)
                //    and settles to `Idle` once the timer fires.
                core1.create_agent(
                    &host_id1,
                    &work_rt1,
                    ProviderKind::Antigravity,
                    SessionMode::FullAccess,
                    &format!("OPEN_RPC_WAKE_FILE={}", wake_rt1.display()),
                    None,
                );
                assert!(
                    wait_until(Duration::from_secs(12), || {
                        let store = Arc::clone(&rt1.store);
                        async move {
                            store
                                .list_agents_filtered(None, false, false, None)
                                .unwrap_or_default()
                                .into_iter()
                                .any(|a| a.status.is_background_waiting())
                        }
                    })
                    .await,
                    "idle_bg agent must enter waiting:* after scheduling timer"
                );
                let idle_bg_id = rt1
                    .store
                    .list_agents_filtered(None, false, false, None)
                    .expect("list")
                    .into_iter()
                    .find(|a| a.status.is_background_waiting())
                    .expect("bg waiting agent")
                    .agent_id;
                std::fs::write(&wake_rt1, "go").expect("trigger timer wake");
                assert!(
                    wait_until(Duration::from_secs(15), || {
                        let store = Arc::clone(&rt1.store);
                        let id = idle_bg_id.clone();
                        async move {
                            store
                                .get_agent(&id)
                                .ok()
                                .flatten()
                                .is_some_and(|a| a.status == AgentStatus::Idle)
                        }
                    })
                    .await,
                    "idle_bg agent must settle to Idle after cross-turn schedule completion"
                );

                // 2) Agent that settles cleanly to Idle (will be pre-contaminated with a phantom
                //    `Running { old_turn }` before Daemon #2 starts).
                core1.create_agent(
                    &host_id1,
                    &work_rt1,
                    ProviderKind::Antigravity,
                    SessionMode::FullAccess,
                    "ECHO=P21_CONTAMINATED",
                    None,
                );
                assert!(
                    wait_until(Duration::from_secs(12), || {
                        let store = Arc::clone(&rt1.store);
                        let skip = idle_bg_id.clone();
                        async move {
                            store
                                .list_agents_filtered(None, false, false, None)
                                .unwrap_or_default()
                                .into_iter()
                                .any(|a| {
                                    a.agent_id != skip
                                        && a.status == AgentStatus::Idle
                                        && a.latest_seq >= 2
                                })
                        }
                    })
                    .await,
                    "contaminated agent must settle to Idle"
                );
                let contaminated_id = rt1
                    .store
                    .list_agents_filtered(None, false, false, None)
                    .expect("list")
                    .into_iter()
                    .find(|a| a.agent_id != idle_bg_id && a.status == AgentStatus::Idle)
                    .expect("contaminated agent")
                    .agent_id;

                // 3) Agent running a genuine silent long-thinking turn (zero output frames yet).
                core1.create_agent(
                    &host_id1,
                    &work_rt1,
                    ProviderKind::Antigravity,
                    SessionMode::FullAccess,
                    &format!(
                        "WAIT_FILE={} ECHO=P21_SILENT_DONE",
                        silent_gate_rt1.display()
                    ),
                    None,
                );
                assert!(
                    wait_until(Duration::from_secs(12), || {
                        let store = Arc::clone(&rt1.store);
                        let s1 = idle_bg_id.clone();
                        let s2 = contaminated_id.clone();
                        async move {
                            store
                                .list_agents_filtered(None, false, false, None)
                                .unwrap_or_default()
                                .into_iter()
                                .any(|a| {
                                    a.agent_id != s1
                                        && a.agent_id != s2
                                        && matches!(a.status, AgentStatus::Running { .. })
                                })
                        }
                    })
                    .await,
                    "silent thinking agent must enter Running while waiting on WAIT_FILE"
                );
                let silent_id = rt1
                    .store
                    .list_agents_filtered(None, false, false, None)
                    .expect("list")
                    .into_iter()
                    .find(|a| a.agent_id != idle_bg_id && a.agent_id != contaminated_id)
                    .expect("silent agent")
                    .agent_id;

                // Give shim cursor boundaries a brief beat to flush before simulated hot-restart.
                tokio::time::sleep(Duration::from_millis(250)).await;
                drop_core(core1).await;
                drop(rt1);
                (idle_bg_id, contaminated_id, silent_id)
            });
            drop(rt1_tokio);
            out
        })
        .await
        .expect("rt1 join");

    // Pre-contaminate `contaminated_id` with the exact old-daemon phantom Running pattern:
    // `Running { old_turn }` appended at the EXACT SAME `(source_shim_gen, source_shim_seq)`
    // as the preceding `Idle` row, with zero new prompt/activity!
    {
        let store = OrbitStore::open(home.join("orbit.db")).expect("open orbit.db");
        let (events, _) = store
            .fetch_timeline_since(&contaminated_id, 0, 200)
            .expect("fetch contaminated events");
        let old_turn_id = events
            .iter()
            .find_map(|e| e.turn_id.clone())
            .expect("contaminated agent must have prior turn_id");
        let (cursor_opt, sgen) = store
            .ensure_agent_shim_generation(&contaminated_id, "fallback")
            .expect("shim gen");
        let sseq = store
            .max_settled_status_shim_seq(&contaminated_id, &sgen)
            .expect("max settled")
            .max(cursor_opt.unwrap_or(0));
        assert!(
            sseq > 0,
            "contaminated agent must have persisted shim seq > 0"
        );
        store
            .append_timeline_event_deduped_with_shim_source(
                &contaminated_id,
                1,
                Some(&old_turn_id),
                TimelinePayload::StatusChanged {
                    status: AgentStatus::Running {
                        turn_id: old_turn_id.clone(),
                    },
                },
                sseq,
                &sgen,
            )
            .expect("inject phantom Running");
        assert!(matches!(
            store
                .get_agent(&contaminated_id)
                .expect("get")
                .expect("some")
                .status,
            AgentStatus::Running { .. }
        ));
    }

    // Daemon #2 hot-restarts on the exact same `$ORBIT_HOME`, reattaching all 3 live shims.
    let (addr2, rt2) = spawn_embedded_daemon(home.to_path_buf(), None)
        .await
        .expect("spawn daemon 2");
    let uri2 = rt2
        .build_pairing_offer(vec![format!("ws://{addr2}/ws")], None)
        .expect("offer 2")
        .to_qr_uri()
        .expect("uri 2");
    let (core2, host_id2) = open_and_connect_core(home.join("c21_2.db"), uri2).await;
    core2.open_agent_timeline(&host_id2, &silent_id);
    core2.open_agent_timeline(&host_id2, &contaminated_id);
    core2.open_agent_timeline(&host_id2, &idle_bg_id);

    // 1. Pre-contaminated session MUST self-heal to Idle cleanly on automatic boot cold reattach!
    assert!(
        wait_until(Duration::from_secs(10), || {
            let store = Arc::clone(&rt2.store);
            let c = Arc::clone(&core2);
            let hid = host_id2.clone();
            let cid = contaminated_id.clone();
            async move {
                let db_idle = store.get_agent(&cid).ok().flatten().is_some_and(|a| {
                    a.status == AgentStatus::Idle && a.foreground_started_at_ms.is_none()
                });
                let card_idle = c.host_detail(&hid).is_some_and(|d| {
                    d.agents
                        .iter()
                        .any(|a| a.agent_id == cid && !a.is_running && !a.is_foreground_running)
                });
                db_idle && card_idle
            }
        })
        .await,
        "pre-contaminated phantom Running session MUST self-heal to Idle on cold reattach"
    );

    // 2. Idle cross-turn background-tool session MUST remain Idle (ZERO phantom resurrection)!
    tokio::time::sleep(Duration::from_millis(500)).await;
    let idle_bg_after = rt2
        .store
        .get_agent(&idle_bg_id)
        .expect("get idle_bg")
        .expect("some");
    assert_eq!(
        idle_bg_after.status,
        AgentStatus::Idle,
        "cross-turn schedule Idle session MUST NEVER resurrect into Running across hot-restart"
    );
    assert!(idle_bg_after.foreground_started_at_ms.is_none());

    // 3. Genuine silent long-thinking session MUST remain Running across hot-restart,
    //    preserve `foreground_started_at_ms`, and settle cleanly once unblocked!
    let silent_mid = rt2
        .store
        .get_agent(&silent_id)
        .expect("get silent")
        .expect("some");
    assert!(
        matches!(silent_mid.status, AgentStatus::Running { .. }),
        "genuine silent long-thinking turn MUST NOT falsely drop to Idle on cold reattach, got {:?}",
        silent_mid.status
    );
    assert!(
        silent_mid.foreground_started_at_ms.is_some(),
        "genuine silent Running turn must preserve foreground_started_at_ms"
    );

    std::fs::write(&silent_gate, "release").expect("unblock silent thinking turn");
    assert!(
        wait_until(Duration::from_secs(15), || {
            let c = Arc::clone(&core2);
            let hid = host_id2.clone();
            let sid = silent_id.clone();
            async move { stage_settled_with_text(&c, &hid, &sid, "REPLY=P21_SILENT_DONE") }
        })
        .await,
        "genuine silent long-thinking turn must finish and settle to Idle once unblocked"
    );

    // 4. Stop (`interrupt_agent`) on a silent Running turn MUST always settle to Idle!
    core2.send_prompt(
        &host_id2,
        &idle_bg_id,
        &format!("WAIT_FILE={} ECHO=P21_SHOULD_STOP", stop_gate.display()),
    );
    assert!(
        wait_until(Duration::from_secs(10), || {
            let store = Arc::clone(&rt2.store);
            let id = idle_bg_id.clone();
            async move {
                store
                    .get_agent(&id)
                    .ok()
                    .flatten()
                    .is_some_and(|a| matches!(a.status, AgentStatus::Running { .. }))
            }
        })
        .await,
        "idle_bg agent must enter Running for Stop test"
    );
    core2.interrupt_agent(&host_id2, &idle_bg_id);
    assert!(
        wait_until(Duration::from_secs(15), || {
            let store = Arc::clone(&rt2.store);
            let c = Arc::clone(&core2);
            let hid = host_id2.clone();
            let id = idle_bg_id.clone();
            async move {
                let db_idle = store.get_agent(&id).ok().flatten().is_some_and(|a| {
                    a.status == AgentStatus::Idle && a.foreground_started_at_ms.is_none()
                });
                let card_idle = c.host_detail(&hid).is_some_and(|d| {
                    d.agents
                        .iter()
                        .any(|a| a.agent_id == id && !a.is_running && !a.is_foreground_running)
                });
                db_idle && card_idle
            }
        })
        .await,
        "clicking Stop on a silent Running turn MUST reliably settle back to Idle"
    );

    // Cleanly archive all 3 test agents so detached shims exit without leaking processes.
    for aid in [&idle_bg_id, &contaminated_id, &silent_id] {
        let _ = rt2.orchestrator.archive_agent(aid).await;
    }
    drop_core(core2).await;
    drop(rt2);
}
