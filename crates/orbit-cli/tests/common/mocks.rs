//! Shared deterministic Python mock provider scripts & installers for Unix E2E suites.

use std::path::PathBuf;
use std::sync::OnceLock;

use orbit_protocol::ProviderKind;

use super::{base_tmp_dir, init_orbit_exe_override, write_executable_script};

static MOCK_CLAUDE_PATH: OnceLock<PathBuf> = OnceLock::new();
static MOCK_CODEX_PATH: OnceLock<PathBuf> = OnceLock::new();
static MOCK_ANTIGRAVITY_PATH: OnceLock<PathBuf> = OnceLock::new();

/// Directory holding per-test-binary deterministic mock provider scripts and `agy_data`.
pub fn mock_bin_dir() -> PathBuf {
    let dir = base_tmp_dir().join(format!("orb_e2e_mocks_{}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("create mock bin dir");
    dir
}

/// Unified deterministic Claude Code stream-json mock script supporting all E2E suites:
/// orchestration delegation, permission checkpoints, quiet-window coalescing, barrier/async
/// benchmarks, workspace collaboration/board/conflict radar, interrupt+queue flush, bg tasks,
/// scoped mesh, and cross-env stress tests.
pub const MOCK_CLAUDE_SCRIPT: &str = r#"#!/usr/bin/env python3
import collections
import json
import os
import re
import select
import sys
import time
import urllib.request

if "--version" in sys.argv[1:]:
    sys.stdout.write("2.1.0 (mock-claude)\n")
    sys.stdout.flush()
    sys.exit(0)

def parse_args():
    args = sys.argv[1:]
    mcp_cfg = None
    session_id = None
    resume_id = None
    sys_prompt_append = ""
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--mcp-config" and i + 1 < len(args):
            raw_mcp = args[i + 1]
            if not os.path.isfile(raw_mcp):
                sys.stderr.write(f"expected --mcp-config to be a readable file path, got: {raw_mcp}\n")
                sys.exit(2)
            with open(raw_mcp, "r", encoding="utf-8") as fh:
                mcp_cfg = json.load(fh)
            i += 2
        elif a == "--append-system-prompt" and i + 1 < len(args):
            sys_prompt_append = args[i + 1]
            i += 2
        elif a.startswith("--append-system-prompt="):
            sys_prompt_append = a.split("=", 1)[1]
            i += 1
        elif a.startswith("--session-id="):
            session_id = a.split("=", 1)[1]
            i += 1
        elif a == "--session-id" and i + 1 < len(args):
            session_id = args[i + 1]
            i += 2
        elif a.startswith("--resume="):
            resume_id = a.split("=", 1)[1]
            i += 1
        elif a == "--resume" and i + 1 < len(args):
            resume_id = args[i + 1]
            i += 2
        else:
            i += 1
    return mcp_cfg, resume_id or session_id or "mock-session-1", resume_id is not None, sys_prompt_append

MCP_CFG, SESSION_ID, WAS_RESUMED, SYS_PROMPT_APPEND = parse_args()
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
        "params": {"name": tool_name, "arguments": arguments},
    }).encode("utf-8")
    req = urllib.request.Request(url, data=body, headers=headers, method="POST")
    with urllib.request.urlopen(req, timeout=120) as resp:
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
    s = re.sub(r"<orbit-workspace(?:\s[^>]*)?>[\s\S]*?</orbit-workspace>", "", raw)
    s = re.sub(r"<orbit-workspace-delta(?:\s[^>]*)?>[\s\S]*?</orbit-workspace-delta>", "", s)
    s = re.sub(r"<WORKSPACE_RULES>[\s\S]*?</WORKSPACE_RULES>", "", s)
    s = re.sub(r"</?orbit-system[^>]*>", "", s)
    return s.strip()

def extract_raw_text(frame):
    content = frame.get("message", {}).get("content", "")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(
            b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text"
        )
    return ""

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
        "response": {"subtype": "success", "request_id": req_id, "response": {"ok": True}},
    })
    if sub == "initialize":
        emit({"type": "system", "subtype": "init", "session_id": SESSION_ID, "model": "mock-claude"})
    return sub

def emit_edit_tool(fpath, tool_id, msg_id, old_s="a", new_s="b", res_text="File edited successfully"):
    emit({
        "type": "assistant",
        "message": {
            "id": msg_id,
            "role": "assistant",
            "content": [{
                "type": "tool_use",
                "id": tool_id,
                "name": "Edit",
                "input": {"file_path": fpath, "old_string": old_s, "new_string": new_s},
            }],
        },
    })
    emit({
        "type": "user",
        "message": {
            "role": "user",
            "content": [{
                "type": "tool_result",
                "tool_use_id": tool_id,
                "content": res_text,
                "is_error": False,
            }],
        },
    })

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
            "summary": "bg_reg_1 completed",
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
    raw_text = extract_raw_text(frame)
    text = strip_mock_envelopes(raw_text)
    kv = parse_kv_tokens(text)
    echo_tok = kv.get("ECHO", "")
    reply_parts = []

    sleep_ms_str = kv.get("SLEEP_MS")
    if sleep_ms_str:
        msg_id = f"stream_{turn_counter}"
        emit({"type": "stream_event", "event": {"type": "message_start", "message": {"id": msg_id}}})
        emit({"type": "stream_event", "event": {"type": "content_block_start", "index": 0, "content_block": {"type": "text"}}})
        emit({
            "type": "stream_event",
            "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": f"STREAMING={echo_tok}"}},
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
                if handle_control_request(nf) == "interrupt":
                    emit({
                        "type": "result",
                        "subtype": "error_during_execution",
                        "is_error": True,
                        "result": "interrupted",
                        "session_id": SESSION_ID,
                    })
                    interrupted = True
                    break
            elif nf.get("type") == "user":
                deferred_frames.append(nxt)
        if interrupted:
            continue

    if "[MOCK:RESUMED_CHECK]" in text:
        reply_parts.append(f"RESUMED={WAS_RESUMED} TURN={turn_counter}")

    if "[MOCK:SLEEP=" in text:
        sec_s = text.split("[MOCK:SLEEP=", 1)[1].split("]", 1)[0]
        time.sleep(float(sec_s))
        reply_parts.append(f"SLEPT={sec_s}")

    if "[STRESS:SLEEP=" in text:
        time.sleep(float(text.split("[STRESS:SLEEP=", 1)[1].split("]", 1)[0]))

    if "[MOCK:WRITE_FILE]" in text:
        fname = kv.get("FILE", "child_artifact.txt")
        content = kv.get("CONTENT", "hello-from-child")
        with open(os.path.join(os.getcwd(), fname), "w") as f:
            f.write(content)
        reply_parts.append(f"WROTE={fname} CWD={os.getcwd()}")

    if "[MOCK:TASK_SUBAGENT]" in text:
        emit({"type": "system", "subtype": "task_started", "task_id": "task_sub_1", "tool_use_id": "tu_sub_1", "task_type": "local_agent", "description": "Inspect architecture"})
        emit({"type": "assistant", "parent_tool_use_id": "tu_sub_1", "message": {"id": "sub_msg_1", "content": [{"type": "text", "text": "Subagent inspected repo."}]}})
        emit({"type": "system", "subtype": "task_notification", "task_id": "task_sub_1", "status": "completed", "summary": "Done inspecting"})
        reply_parts.append("EMITTED_TASK_SUBAGENT")

    if "[MOCK:DELEGATE_WORKTREE]" in text:
        profs = mcp_call("list_profiles", {})
        ws = mcp_call("create_workspace", {"source_cwd": kv.get("REPO", os.getcwd()), "isolation": "worktree", "title": "impl-wt"})
        ws_id = ws["result"]["structuredContent"]["workspace"]["workspace_id"]
        child_prompt = "[MOCK:WRITE_FILE] FILE=wt_proof.txt CONTENT=delegated-ok"
        if "[MOCK:CHILD_NEEDS_PERM]" in text:
            child_prompt = "[MOCK:NEED_PERMISSION] " + child_prompt
        child = mcp_call("create_agent", {
            "workspace_id": ws_id,
            "profile_id": kv.get("PROFILE_ID"),
            "mode": "default" if "[MOCK:CHILD_NEEDS_PERM]" in text else "accept_edits",
            "title": "Delegated Worker",
            "prompt": child_prompt,
            "notify_on_finish": True,
        })
        child_id = child["result"]["structuredContent"]["agent_id"]
        reply_parts.append(f"DELEGATED child_id={child_id} ws_id={ws_id} profiles_ok={not profs['result']['isError']}")

    if "[MOCK:DELEGATE_REMOTE]" in text:
        target_host = kv.get("TARGET_HOST")
        hosts_res = mcp_call("list_hosts", {})
        child = mcp_call("create_agent", {
            "host_id": target_host,
            "cwd": kv.get("REMOTE_CWD", os.getcwd()),
            "provider": "claude_code",
            "title": "Remote Mesh Worker",
            "prompt": "[MOCK:ECHO] remote-mesh-success",
            "notify_on_finish": True,
        })
        child_id = child["result"]["structuredContent"]["agent_id"]
        reply_parts.append(f"DELEGATED_REMOTE child_id={child_id} host={target_host} hosts_ok={not hosts_res['result']['isError']}")

    if "[MOCK:DELEGATE_COALESCE]" in text:
        child = mcp_call("create_agent", {
            "cwd": os.getcwd(),
            "provider": "claude_code",
            "title": "Coalesce Child",
            "prompt": "[MOCK:MSG_PARENT_AND_FINISH]",
            "notify_on_finish": True,
        })
        reply_parts.append(f"SPAWNED_COALESCE child_id={child['result']['structuredContent']['agent_id']}")

    if "[MOCK:MSG_PARENT_AND_FINISH]" in text:
        parent_id = os.environ.get("ORBIT_PARENT_AGENT_ID")
        if parent_id:
            mcp_call("send_agent_prompt", {"agent_id": parent_id, "prompt": "PRE_FINISH_REPORT: progress 100%", "notify_on_finish": False})
        time.sleep(0.15)
        reply_parts.append("FINAL_CHILD_SUMMARY: all done")

    if "[MOCK:DELAY_ECHO]" in text:
        time.sleep(float(kv.get("DELAY_MS", "150")) / 1000.0)
        reply_parts.append(f"DELAYED_ECHO={kv.get('TEXT', 'done')} TURN={turn_counter}")

    if "[MOCK:FAIL_TURN]" in text:
        time.sleep(0.05)
        emit({"type": "assistant", "message": {"id": f"msg_{turn_counter}", "content": [{"type": "text", "text": "FAIL_MARKER: intentional failure"}]}})
        emit({"type": "result", "subtype": "error_during_execution", "is_error": True, "result": "intentional_chaos_failure"})
        continue

    if "[MOCK:BARRIER_COORDINATOR]" in text:
        n_workers = int(kv.get("WORKERS", "2"))
        delay_ms = kv.get("DELAY_MS", "100")
        tag = kv.get("TAG", "coord")
        leaf_ids = [
            mcp_call("create_agent", {
                "provider": "claude_code", "cwd": os.getcwd(), "mode": "accept_edits",
                "title": f"Leaf {tag}-{idx}",
                "initial_prompt": f"[MOCK:DELAY_ECHO] DELAY_MS={delay_ms} TEXT={tag}_leaf_{idx}",
                "notify_on_finish": False,
            })["result"]["structuredContent"]["agent_id"]
            for idx in range(n_workers)
        ]
        w_sc = mcp_call("orbit_agent", {"action": "wait", "agent_ids": leaf_ids, "wait_mode": "all", "timeout_seconds": 60})["result"]["structuredContent"]
        reply_parts.append(f"COORD_DONE={tag} LEAVES={len(leaf_ids)} SETTLED={w_sc.get('settled_count', 0)}")

    if "[MOCK:BARRIER_BENCH_PARENT]" in text:
        delay_ms = kv.get("DELAY_MS", "150")
        cids = [
            mcp_call("create_agent", {
                "provider": "claude_code", "cwd": os.getcwd(), "mode": "accept_edits",
                "title": f"Barrier Worker {idx}",
                "initial_prompt": f"[MOCK:DELAY_ECHO] DELAY_MS={delay_ms} TEXT=bw_{idx}",
                "notify_on_finish": False,
            })["result"]["structuredContent"]["agent_id"]
            for idx in range(4)
        ]
        w_sc = mcp_call("orbit_agent", {"action": "wait", "agent_ids": cids, "wait_mode": "all", "timeout_seconds": 60})["result"]["structuredContent"]
        fu_sc = mcp_call("send_agent_prompt", {"agent_id": cids[0], "prompt": f"[MOCK:DELAY_ECHO] DELAY_MS={delay_ms} TEXT=followup", "wait": True, "timeout_seconds": 60})["result"]["structuredContent"]
        reply_parts.append(f"BARRIER_BENCH_SYNTHESIS_DONE settled={w_sc.get('settled_count', 0)} followup={fu_sc.get('outcome', '')}")

    async_state_path = os.path.join(os.getcwd(), ".async_bench_state.json")
    if "[MOCK:ASYNC_BENCH_PARENT]" in text:
        delay_ms = kv.get("DELAY_MS", "150")
        cids = [
            mcp_call("create_agent", {
                "provider": "claude_code", "cwd": os.getcwd(), "mode": "accept_edits",
                "title": f"Legacy Worker {idx}",
                "initial_prompt": f"[MOCK:DELAY_ECHO] DELAY_MS={delay_ms} TEXT=lw_{idx}",
                "notify_on_finish": True,
            })["result"]["structuredContent"]["agent_id"]
            for idx in range(4)
        ]
        with open(async_state_path, "w", encoding="utf-8") as sfh:
            json.dump({"parent_pid": os.getpid(), "cids": cids, "delay_ms": delay_ms, "seen": [], "followup_sent": False}, sfh)
        reply_parts.append(f"ASYNC_LAUNCHED={len(cids)}")
    elif os.path.isfile(async_state_path) and ("finished." in raw_text or "<agent-response>" in raw_text):
        try:
            with open(async_state_path, "r", encoding="utf-8") as sfh:
                st = json.load(sfh)
        except Exception:
            st = {}
        if st.get("parent_pid") == os.getpid():
            seen = set(st.get("seen", []))
            for cid in st.get("cids", []):
                if cid in raw_text:
                    seen.add(cid)
            st["seen"] = sorted(seen)
            if st.get("followup_sent") and "DELAYED_ECHO=followup" in raw_text:
                with open(async_state_path, "w", encoding="utf-8") as sfh:
                    json.dump(st, sfh)
                reply_parts.append("LEGACY_BENCH_SYNTHESIS_DONE")
            elif len(seen) >= len(st.get("cids", [])) and not st.get("followup_sent"):
                st["followup_sent"] = True
                with open(async_state_path, "w", encoding="utf-8") as sfh:
                    json.dump(st, sfh)
                mcp_call("send_agent_prompt", {"agent_id": st["cids"][0], "prompt": f"[MOCK:DELAY_ECHO] DELAY_MS={st['delay_ms']} TEXT=followup", "notify_on_finish": True})
                reply_parts.append("ASYNC_FOLLOWUP_SENT")
            else:
                with open(async_state_path, "w", encoding="utf-8") as sfh:
                    json.dump(st, sfh)
                reply_parts.append(f"ASYNC_PROGRESS={len(seen)}/{len(st.get('cids', []))}")

    if "[MOCK:NEED_PERMISSION]" in text:
        emit({
            "type": "control_request",
            "request_id": "perm_ctrl_1",
            "request": {"subtype": "can_use_tool", "tool_name": "Bash", "tool_use_id": "tu_bash_perm_1", "input": {"command": "echo approved-tool"}},
        })
        decision = "deny"
        while True:
            rl = read_line(None)
            if not rl:
                sys.exit(0)
            try:
                rf = json.loads(rl)
            except Exception:
                continue
            if rf.get("type") == "control_response":
                decision = rf.get("response", {}).get("response", {}).get("behavior", "deny")
                break
        reply_parts.append(f"PERM_DECISION={decision}")

    if "[STRESS:PERM_GATE]" in text:
        perm_id = f"perm_{os.getpid()}_{turn_counter}"
        emit({
            "type": "control_request",
            "request_id": perm_id,
            "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": "echo gated-stress-op"}},
        })
        while True:
            rl = read_line(None)
            if not rl:
                sys.exit(0)
            try:
                pf = json.loads(rl)
            except Exception:
                continue
            if pf.get("type") == "control_response" and pf.get("response", {}).get("request_id") == perm_id:
                break

    if "permission-request" in raw_text and "respond_to_permission" in raw_text:
        plist = mcp_call("list_pending_permissions", {})["result"]["structuredContent"].get("permissions", [])
        for p in plist:
            mcp_call("respond_to_permission", {"agent_id": p["agent_id"], "request_id": p["request_id"], "decision": "allow"})
        reply_parts.append(f"PARENT_APPROVED_PERMS={len(plist)}")

    if "[MOCK:CHECK_WS_XML]" in raw_text:
        has_xml = "<orbit-workspace" in raw_text and "</orbit-workspace>" in raw_text
        reply_parts.append(f"HAS_WS_XML={has_xml}")

    if "[MOCK:BOARD_WRITE]" in text:
        sec = kv.get("SECTION", "Spec")
        body = kv.get("BODY", "Initial architecture decisions recorded.").replace("_", " ")
        rev = mcp_call("workspace_board_update", {"section": sec, "content": body}).get("result", {}).get("structuredContent", {}).get("board", {}).get("revision", -1)
        reply_parts.append(f"BOARD_WROTE_REV={rev}")

    if "[MOCK:PEER_COLLAB]" in text:
        peer_handles = [p.get("handle") for p in mcp_call("workspace_peers", {}).get("result", {}).get("structuredContent", {}).get("peers", [])]
        board_txt = mcp_call("workspace_board_read", {}).get("result", {}).get("structuredContent", {}).get("board", {}).get("content", "")
        target = kv.get("TARGET", "lead")
        ctx_ok = not mcp_call("read_peer_context", {"handle": target, "limit": 10}).get("result", {}).get("isError", True)
        msg_ok = not mcp_call("message_peer", {"handle": target, "message": "PEER_PING_FROM_WORKER: board verified", "notify_on_finish": False}).get("result", {}).get("isError", True)
        reply_parts.append(f"PEERS={','.join(sorted(str(h) for h in peer_handles))} BOARD_LEN={len(board_txt)} CTX_OK={ctx_ok} MSG_OK={msg_ok}")

    if "[MOCK:EDIT_FILE]" in text:
        fpath = kv.get("FILE", "src/shared.rs")
        emit_edit_tool(fpath, f"tu_edit_{turn_counter}_{os.getpid()}", f"msg_tool_{turn_counter}")
        reply_parts.append(f"EDITED={fpath}")

    if "[STRESS:EDIT=" in text:
        edit_path = text.split("[STRESS:EDIT=", 1)[1].split("]", 1)[0]
        emit_edit_tool(edit_path, f"tu_edit_{os.getpid()}_{turn_counter}", f"msg_tu_{turn_counter}", "42", "43", "File updated")

    if "[MOCK:FORK_WORKTREE]" in text:
        sc = mcp_call("spawn_workspace_peer", {
            "handle": "beta", "title": "Worker Session", "worktree": True,
            "initial_prompt": "ECHO=BETA_INIT", "notify_on_finish": False,
        }).get("result", {}).get("structuredContent", {})
        reply_parts.append(f"FORK_OK={sc.get('agent_id', '')}")

    if "[MOCK:CHECK_PEERS]" in text:
        sc = mcp_call("workspace_peers", {}).get("result", {}).get("structuredContent", {})
        shared = sc.get("shared_checkout_peers", [])
        beta_iso = any(p.get("handle") == "beta" and bool(p.get("is_worktree_isolated")) for p in sc.get("peers", []))
        reply_parts.append(f"SHARED_COUNT={len(shared)} BETA_ISOLATED={beta_iso}")

    if "[MOCK:MSG_PEER]" in text:
        sc = mcp_call("message_peer", {
            "handle": kv.get("TARGET", "beta"), "message": kv.get("TEXT", "PING"), "notify_on_finish": False,
        }).get("result", {}).get("structuredContent", {})
        resolved = any(bool(d.get("resolved_via_alias")) for d in sc.get("delivered", []))
        reply_parts.append(f"MSG_OK={bool(sc.get('ok'))} RESOLVED_VIA_ALIAS={resolved}")

    if "[MOCK:SEND_AGENT_PROMPT]" in text:
        res = mcp_call("send_agent_prompt", {"agent_id": kv.get("TARGET_ID", ""), "prompt": kv.get("MSG", "PING")})
        ok = "error" not in res and not bool(res.get("result", {}).get("isError", False))
        reply_parts.append(f"SEND_OK={ok}")

    if kv.get("BG_WAIT_FILE"):
        bg_watch_file = kv["BG_WAIT_FILE"]
        emit({"type": "system", "subtype": "task_started", "task_id": "bg_reg_1", "tool_use_id": "tu_bg_reg_1", "task_type": "local_bash", "description": "npm run dev"})
        reply_parts.append("LAUNCHED_CLAUDE_BG")

    if not reply_parts:
        has_constitution = (
            "dispatch_conversation" in SYS_PROMPT_APPEND
            and "reclaim_conversation" in SYS_PROMPT_APPEND
        )
        if os.environ.get("ORBIT_MOCK_STRESS_MODE") == "1" or "[STRESS:" in raw_text or has_constitution:
            reply_parts.append(
                f"TURN={turn_counter} RESUMED={WAS_RESUMED} "
                f"HAS_ROUTER_SYS_PROMPT={has_constitution} ACK={text[:120]}"
            )
        elif echo_tok:
            reply_parts.append(f"REPLY={echo_tok}")
        else:
            reply_parts.append(f"ACK_TURN={turn_counter} ECHO={text[:160]}")

    final_text = " | ".join(reply_parts)
    emit({"type": "assistant", "message": {"id": f"msg_{turn_counter}", "role": "assistant", "content": [{"type": "text", "text": final_text}]}})
    emit({"type": "result", "subtype": "success", "session_id": SESSION_ID, "is_error": False, "result": final_text, "num_turns": turn_counter})
"#;

/// Unified deterministic Codex app-server mock script supporting both pitfall regressions
/// (streaming, steer, interrupt, proposedPlan) and multi-account failover (CODEX_HOME rollout
/// transfer & quota exhaustion).
pub const MOCK_CODEX_SCRIPT: &str = r#"#!/usr/bin/env python3
import json
import os
import select
import sys
import time

if "--version" in sys.argv[1:]:
    sys.stdout.write("codex-cli 0.173.0\n")
    sys.stdout.flush()
    sys.exit(0)

CODEX_HOME = os.environ.get("CODEX_HOME")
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
    return "\n".join(
        item["text"] for item in (params.get("input") or []) if isinstance(item, dict) and item.get("text")
    )

def parse_kv_tokens(text):
    out = {}
    for tok in text.split():
        if "=" in tok:
            k, v = tok.split("=", 1)
            out[k.strip()] = v.strip()
    return out

def write_rollout(thread_id, user_text, assistant_text):
    base = CODEX_HOME or os.path.join(os.path.expanduser("~"), ".codex")
    sess_dir = os.path.join(base, "sessions", "2026", "12", "05")
    os.makedirs(sess_dir, exist_ok=True)
    path = os.path.join(sess_dir, f"rollout-{thread_id}.jsonl")
    records = [
        {"ordinal": 0, "type": "session_meta", "id": thread_id},
        {"ordinal": 1, "type": "response_item", "payload": {"id": "rs_secret", "type": "reasoning", "encrypted_content": "opaque"}},
        {"ordinal": 2, "type": "response_item", "payload": {"id": "u_1", "type": "message", "role": "user", "content": [{"type": "input_text", "text": user_text}]}},
        {"ordinal": 3, "type": "response_item", "payload": {"id": "a_1", "type": "message", "role": "assistant", "content": [{"type": "output_text", "text": assistant_text}]}},
    ]
    with open(path, "w", encoding="utf-8") as fh:
        for rec in records:
            fh.write(json.dumps(rec) + "\n")

turn_seq = 0
thread_counter = 0

while True:
    line = read_line(None)
    if line == "":
        break
    try:
        msg = json.loads(line)
    except Exception:
        continue

    rpc_id = msg.get("id")
    method = msg.get("method", "")
    params = msg.get("params") or {}

    if method == "initialize":
        emit({"id": rpc_id, "result": {"userAgent": "mock-codex/0.173.0"}})
    elif method == "initialized":
        continue
    elif method == "thread/start":
        thread_counter += 1
        if CODEX_HOME:
            slot_tag = os.path.basename(CODEX_HOME.rstrip("/")) or "default"
            tid = f"thr_{slot_tag}_{thread_counter}"
        else:
            tid = "thr_mock_codex_reg"
        emit({"id": rpc_id, "result": {"thread": {"id": tid}, "model": "mock-codex-reg"}})
    elif method == "thread/resume":
        tid = params.get("threadId") or params.get("thread_id") or "thr_resumed"
        emit({"id": rpc_id, "result": {"thread": {"id": tid}}})
    elif method == "thread/turns/list" and params == {"threadId": "native_review", "limit": 1, "sortDirection": "desc", "itemsView": "full"}:
        emit({"id": rpc_id, "result": {"data": [{"id": "review_turn", "status": "completed", "items": [
            {"type": "userMessage", "id": "task", "content": [{"type": "text", "text": "Review the patch"}]},
            {"type": "agentMessage", "id": "answer", "text": "REVIEW_RESULT"},
        ]}]}})
    elif method == "turn/start":
        turn_seq += 1
        tid = params.get("threadId") or "thr_1"
        nt = f"nt_{turn_seq}"
        item_id = f"msg_{turn_seq}"
        text = extract_input_text(params)
        kv = parse_kv_tokens(text)

        emit({"id": rpc_id, "result": {"turn": {"id": nt}}})
        emit({"method": "turn/started", "params": {"turn": {"id": nt}}})

        if kv.get("NATIVE_REVIEW") == "1":
            def activity(kind, model=None):
                item = {"type": "subAgentActivity", "kind": kind, "id": f"activity_{kind}",
                        "agentThreadId": "native_review", "agentPath": "/root/review", "model": model}
                emit({"method": "item/completed", "params": {"threadId": tid, "turnId": nt, "item": item}})
            activity("started", "review-model")
            deadline = time.monotonic() + 12
            while not os.path.exists("finish-review") and time.monotonic() < deadline:
                time.sleep(0.02)
            activity("completed")

        if kv.get("NATIVE_STREAM") == "1":
            child = "native_stream"
            spawn = {"parent_thread_id": tid, "agent_path": "/root/stream", "depth": 1}
            emit({"method": "thread/started", "params": {"thread": {
                "id": child, "parentThreadId": None, "source": {"subAgent": {"thread_spawn": spawn}},
            }}})
            emit({"method": "item/agentMessage/delta", "params": {
                "threadId": child, "itemId": item_id, "delta": "CHILD_ONLY",
            }})
            emit({"method": "item/completed", "params": {
                "threadId": child, "item": {"id": item_id, "type": "agentMessage", "text": "CHILD_ONLY"},
            }})
            emit({"method": "turn/completed", "params": {
                "threadId": child, "turn": {"id": "child_turn", "status": "failed"},
            }})
            deadline = time.monotonic() + 12
            while not os.path.exists("finish-parent") and time.monotonic() < deadline:
                time.sleep(0.02)

        if "[MOCK:QUOTA_EXHAUSTED]" in text and CODEX_HOME and "slot_1" in CODEX_HOME:
            emit({
                "method": "turn/completed",
                "params": {
                    "turn": {
                        "id": nt,
                        "status": "failed",
                        "error": {"message": "You have hit your usage_limit_reached on this account. Resets at 2026-12-05T20:00:00Z"},
                    }
                },
            })
            continue

        if text.strip().startswith("[MOCK:ASSISTANT_QUOTA_BANNER]"):
            emit({
                "method": "item/agentMessage/delta",
                "params": {
                    "itemId": item_id,
                    "delta": "⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 41h5m50s.",
                },
            })
            emit({"method": "turn/completed", "params": {"turn": {"id": nt, "status": "completed"}}})
            continue

        if CODEX_HOME and "ECHO" not in kv and "SLEEP_MS" not in kv and "WAIT_FILE" not in kv and "PROPOSE_PLAN" not in kv:
            reply = f"CODEX_REPLY slot={os.path.basename(CODEX_HOME)} prompt={text[:80]}"
            write_rollout(tid, text, reply)
            emit({"method": "item/agentMessage/delta", "params": {"threadId": tid, "turnId": nt, "itemId": item_id, "delta": reply}})
            emit({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": nt, "status": "completed"}}})
            continue

        echo_tok = kv.get("ECHO", f"TURN_{turn_seq}")
        sleep_ms_str = kv.get("SLEEP_MS")
        wait_file = kv.get("WAIT_FILE")
        emit({"method": "item/agentMessage/delta", "params": {"threadId": tid, "turnId": nt, "itemId": item_id, "delta": f"STREAMING={echo_tok}"}})

        interrupted = False
        reply_tokens = [echo_tok]
        if sleep_ms_str or wait_file:
            deadline = None if wait_file else (time.monotonic() + (float(sleep_ms_str) / 1000.0))
            while True:
                if wait_file:
                    if os.path.exists(wait_file):
                        break
                    wait_slice = 0.02
                else:
                    remaining = max(0.0, deadline - time.monotonic())
                    if remaining <= 0.0:
                        break
                    wait_slice = min(0.02, remaining)
                nxt = read_line(wait_slice)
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
                nparams = nmsg.get("params") or {}
                if nmethod == "thread/turns/list":
                    if nrid is not None:
                        emit({"id": nrid, "result": {"data": [{"id": nt, "status": "inProgress", "items": []}]}})
                elif nmethod == "turn/interrupt":
                    if nrid is not None:
                        emit({"id": nrid, "result": {}})
                    emit({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": nt, "status": "interrupted"}}})
                    interrupted = True
                    break
                elif nmethod == "turn/steer":
                    expected_tid = nparams.get("expectedTurnId")
                    if expected_tid and expected_tid != nt:
                        if nrid is not None:
                            emit({"id": nrid, "error": {"code": -32602, "message": f"expectedTurnId mismatch: got {expected_tid}, active {nt}"}})
                        continue
                    if nrid is not None:
                        emit({"id": nrid, "result": {"turnId": nt}})
                    stok = parse_kv_tokens(extract_input_text(nparams)).get("ECHO", "")
                    if stok:
                        reply_tokens.append(stok)
                        if kv.get("STEER_PROGRESS") == "1":
                            emit({"method": "item/completed", "params": {"threadId": tid, "turnId": nt, "item": {
                                "id": item_id, "type": "agentMessage", "text": f"STREAMING={reply_tokens[-2]}",
                            }}})
                            item_id = f"msg_{turn_seq}_{len(reply_tokens)}"
                            emit({"method": "item/agentMessage/delta", "params": {
                                "threadId": tid, "turnId": nt, "itemId": item_id, "delta": f"STREAMING={stok}",
                            }})

        if interrupted:
            continue

        if kv.get("PROPOSE_PLAN") == "1":
            emit({"method": "item/completed", "params": {"threadId": tid, "turnId": nt, "item": {"id": f"plan_{turn_seq}", "type": "proposedPlan", "text": '# Reg Plan\n\n- Step 1'}}})

        joined = "+".join(reply_tokens)
        emit({"method": "item/completed", "params": {"threadId": tid, "turnId": nt, "item": {"id": item_id, "type": "agentMessage", "text": f"REPLY={joined}"}}})
        emit({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": nt, "status": "completed"}}})
    elif rpc_id is not None:
        emit({"id": rpc_id, "result": {}})
"#;

/// Deterministic Antigravity (`agy acp`) mock script covering interrupt/steer rollback, background
/// command & timer watches, native subagents, event-driven brain watcher wakeups, permission holds,
/// and ACP replay deduplication.
pub const MOCK_ANTIGRAVITY_SCRIPT: &str = r#"#!/usr/bin/env python3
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

def emit_update(update):
    emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": SESSION_ID, "update": update}})

def emit_chunk(kind, text):
    emit_update({"sessionUpdate": kind, "content": {"type": "text", "text": text}})

def emit_result(rid, stop_reason):
    emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": stop_reason}})

def append_transcript(session_id, steps):
    logs_dir = os.path.join(DATA_DIR, "brain", session_id, ".system_generated", "logs")
    os.makedirs(logs_dir, exist_ok=True)
    with open(os.path.join(logs_dir, "transcript_full.jsonl"), "a", encoding="utf-8") as fh:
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

def wait_for_file(path, rid, think_loop=False, allow_steer=False):
    next_think_at = time.monotonic() + 0.15
    think_step = 0
    while not os.path.exists(path):
        now_m = time.monotonic()
        if think_loop and now_m >= next_think_at:
            think_step += 1
            emit_chunk("agent_thought_chunk", f"thinking step {think_step}\n")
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
            emit_result(rid, "cancelled")
            return True
        if allow_steer and nmethod == "session/prompt":
            emit_result(rid, "end_turn")
            PENDING_LINES.appendleft(nxt)
            return True
        if nrid is not None and nmethod is not None:
            emit({"jsonrpc": "2.0", "id": nrid, "result": {}})
    return False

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
    return "\n".join(
        b.get("text", "") for b in (params.get("prompt", []) or []) if isinstance(b, dict) and b.get("type") == "text"
    )

def strip_envelopes(raw):
    s = re.sub(r"<orbit-workspace(?:\s[^>]*)?>[\s\S]*?</orbit-workspace>", "", raw)
    s = re.sub(r"<orbit-workspace-delta(?:\s[^>]*)?>[\s\S]*?</orbit-workspace-delta>", "", s)
    return re.sub(r"<WORKSPACE_RULES>[\s\S]*?</WORKSPACE_RULES>", "", s)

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
        emit({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
        continue

    if method in ("session/new", "session/load", "session/fork"):
        if params.get("cwd"):
            CWD = params["cwd"]
            TRACE_PATH = os.path.join(CWD, ".mock_acp_trace.jsonl")
        if method == "session/load" and params.get("sessionId"):
            SESSION_ID = params["sessionId"]
        configure_mcp(params.get("mcpServers"))
        log_trace({"method": method, "meta": params.get("_meta")})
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

    text = strip_envelopes(extract_prompt_text(params))
    kv = parse_kv(text)
    log_trace({"method": "session/prompt", "text": text})

    if kv.get("TITLE"):
        emit_update({"sessionUpdate": "session_info_update", "title": kv["TITLE"].replace("_", " ")})

    if kv.get("STDERR_MSG"):
        sys.stderr.write(kv["STDERR_MSG"].replace("_", " ") + "\n")
        sys.stderr.flush()

    if kv.get("HOLD_PERM"):
        perm_rpc_id = 9000 + STEP_SEQ
        STEP_SEQ += 1
        cmd_str = kv["HOLD_PERM"].replace("_", " ")
        emit_update({
            "sessionUpdate": "tool_call", "toolCallId": f"call_hold_perm_{perm_rpc_id}",
            "title": cmd_str, "kind": "execute", "status": "in_progress",
            "rawInput": {"CommandLine": cmd_str},
        })
        emit({
            "jsonrpc": "2.0", "id": perm_rpc_id, "method": "session/request_permission",
            "params": {
                "sessionId": SESSION_ID,
                "toolCall": {"toolCallId": f"call_hold_perm_{perm_rpc_id}", "title": cmd_str, "kind": "execute", "rawInput": {"CommandLine": cmd_str}},
                "options": [
                    {"optionId": "allow_once", "name": "Allow once", "kind": "allow_once"},
                    {"optionId": "reject_once", "name": "Deny", "kind": "reject_once"},
                ],
            },
        })
        while True:
            resp_line = read_line(None)
            if not resp_line:
                sys.exit(0)
            try:
                if json.loads(resp_line.strip()).get("id") == perm_rpc_id:
                    break
            except Exception:
                continue
        emit_result(rid, "end_turn")
        continue

    if kv.get("WAKEUP_LATE_REPLY_MARKER"):
        marker_path = kv["WAKEUP_LATE_REPLY_MARKER"]
        upgrade_out = (
            f"Tool is running as a background task with task id: {SESSION_ID}/task-upgrade\n"
            "Task Description: Upgrade Hermes Agent\n"
            "Task logs are available at: file:///tmp/upgrade.log\n"
        )
        emit_update({"sessionUpdate": "tool_call", "toolCallId": "call_upgrade_1", "kind": "execute", "status": "in_progress", "rawInput": {"CommandLine": "pipx upgrade hermes-agent"}})
        emit_update({"sessionUpdate": "tool_call_update", "toolCallId": "call_upgrade_1", "kind": "execute", "status": "completed", "rawInput": {"CommandLine": "pipx upgrade hermes-agent"}, "rawOutput": upgrade_out})
        append_transcript(SESSION_ID, [
            {"step_index": 0, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "", "tool_calls": [{"id": "wake_init_0", "name": "run_command", "args": {"CommandLine": "pipx upgrade hermes-agent"}}]},
            {"step_index": 1, "type": "GENERIC", "status": "RUNNING", "content": upgrade_out},
        ])
        STEP_SEQ = max(STEP_SEQ, 10)

        def _late_wakeup_worker(sess_id, mpath):
            time.sleep(0.35)
            append_transcript(sess_id, [
                {"step_index": 2, "type": "SYSTEM_MESSAGE", "status": "DONE", "content": f"[Message] timestamp=2026-11-25T06:02:57Z sender={sess_id}/task-upgrade status=completed"},
                {"step_index": 3, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "", "tool_calls": [{"name": "run_command", "args": {"CommandLine": "hermes --version"}}, {"name": "run_command", "args": {"CommandLine": "hermes auth add --device"}}]},
                {"step_index": 4, "type": "GENERIC", "status": "DONE", "content": "v0.23.4\n"},
                {"step_index": 5, "type": "GENERIC", "status": "RUNNING", "content": f"Tool is running as a background task with task id: {sess_id}/task-oauth\nTask Description: OpenAI OAuth login\nTask logs are available at: file:///tmp/oauth.log\n"},
            ])
            time.sleep(3.5)
            append_transcript(sess_id, [{
                "step_index": 6, "type": "PLANNER_RESPONSE", "status": "DONE",
                "thinking": "Finished upgrade and started OAuth.",
                "content": "WAKEUP_OAUTH_CODE=1NGP-5WS34 — open https://auth.openai.com/codex/device",
                "tool_calls": [],
            }])
            with open(mpath, "w", encoding="utf-8") as mfh:
                mfh.write("done\n")

        threading.Thread(target=_late_wakeup_worker, args=(SESSION_ID, marker_path), daemon=True).start()

    if kv.get("REPLAY_WAKEUP_ON_PROMPT") == "1":
        emit_chunk("agent_thought_chunk", "Finished upgrade and started OAuth.")
        emit_update({"sessionUpdate": "tool_call", "toolCallId": "call_replay_ver", "kind": "execute", "status": "in_progress", "rawInput": {"CommandLine": "hermes --version"}})
        emit_update({"sessionUpdate": "tool_call_update", "toolCallId": "call_replay_ver", "kind": "execute", "status": "completed", "rawInput": {"CommandLine": "hermes --version"}})
        emit_update({
            "sessionUpdate": "tool_call", "toolCallId": "call_replay_oauth", "kind": "execute", "status": "in_progress",
            "rawInput": {"CommandLine": "hermes auth add --device"},
            "rawOutput": f"Tool is running as a background task with task id: {SESSION_ID}/task-oauth\nTask Description: OpenAI OAuth login\nTask logs are available at: file:///tmp/oauth.log\n",
        })
        for part in ["WAKEUP_OAUTH_CODE=1NGP-5WS34 — ", "open https://auth.openai.com/codex/device"]:
            emit_chunk("agent_message_chunk", part)
        emit_chunk("agent_thought_chunk", "Checking OAuth process now.")
        emit_update({"sessionUpdate": "tool_call", "toolCallId": "call_turn2_ps", "kind": "execute", "status": "in_progress", "rawInput": {"CommandLine": "ps aux | grep hermes"}})
        emit_update({"sessionUpdate": "tool_call_update", "toolCallId": "call_turn2_ps", "kind": "execute", "status": "completed", "rawInput": {"CommandLine": "ps aux | grep hermes"}, "rawOutput": {"exitCode": 0, "stdout": "pid 943613\n"}})

    if kv.get("BG_SHELL_GATE"):
        call_suffix = kv.get("BG_TAG", "1")
        bg_cmd = f'python3 -c "import time; time.sleep(60) # {call_suffix}"'
        emit_update({"sessionUpdate": "tool_call", "toolCallId": f"call_done_py_{call_suffix}", "kind": "execute", "status": "completed", "rawInput": {"CommandLine": 'python3 -c "print(1)"'}, "rawOutput": {"exitCode": 0, "stdout": "1\n"}})
        emit_update({"sessionUpdate": "tool_call", "toolCallId": f"call_bg_py_{call_suffix}", "kind": "execute", "status": "in_progress", "rawInput": {"CommandLine": bg_cmd}})
        s0, s1, s2 = STEP_SEQ, STEP_SEQ + 1, STEP_SEQ + 2
        STEP_SEQ += 3
        append_transcript(SESSION_ID, [
            {"step_index": s0, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "", "tool_calls": [{"id": f"tp_done_{s0}", "name": "run_command", "args": {"CommandLine": 'python3 -c "print(1)"'}}, {"id": f"tp_bg_{s0}", "name": "run_command", "args": {"CommandLine": bg_cmd}}]},
            {"step_index": s1, "type": "GENERIC", "status": "DONE", "content": "1\n"},
            {"step_index": s2, "type": "GENERIC", "status": "RUNNING", "content": f"Tool is running as a background task with task id: {SESSION_ID}/task-{s2}\nTask Description: python3 -c"},
        ])
        if kv.get("EMIT_UNCOMMITTED_PROSE") == "1":
            emit_chunk("agent_message_chunk", "PARTIAL_P9_ROLLBACK")

    if kv.get("SUBAGENT_CANCEL_ID"):
        sub_c = kv["SUBAGENT_CANCEL_ID"]
        emit_update({
            "sessionUpdate": "tool_call", "toolCallId": "call_sub_cancel", "title": "Invoke subagent", "status": "completed",
            "rawInput": {"Role": "P9 Live Worker", "Prompt": "Analyze runtime"},
            "content": [{"type": "content", "content": {"type": "text", "text": f"Created subagent: conversationId={sub_c}"}}],
        })
        append_transcript(sub_c, [
            {"step_index": 0, "type": "PLANNER_RESPONSE", "status": "DONE", "thinking": "P9 live subagent inspecting", "content": "", "tool_calls": [{"id": "p9_sub_tool", "name": "run_command", "args": {"CommandLine": "sleep 30"}}]},
            {"step_index": 1, "type": "GENERIC", "status": "RUNNING", "content": f"Tool is running as a background task with task id: {sub_c}/task-1\nTask Description: sleep 30"},
        ])

    if kv.get("SUBAGENT_DONE_ID"):
        sub_d = kv["SUBAGENT_DONE_ID"]
        s0, s1 = STEP_SEQ, STEP_SEQ + 1
        STEP_SEQ += 2
        created_txt = f'Created the following subagent: {{"conversationId": "{sub_d}"}}'
        append_transcript(SESSION_ID, [
            {"step_index": s0, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "", "tool_calls": [{"id": f"call_sub_done_{s0}", "name": "invoke_subagent", "args": {"Role": "P9 Done Worker", "Prompt": "Summarize module"}}]},
            {"step_index": s1, "type": "GENERIC", "status": "DONE", "content": created_txt},
        ])
        emit_update({
            "sessionUpdate": "tool_call", "toolCallId": f"call_sub_done_{s0}", "title": "Invoke subagent", "status": "completed",
            "rawInput": {"Role": "P9 Done Worker", "Prompt": "Summarize module"},
            "content": [{"type": "content", "content": {"type": "text", "text": created_txt}}],
        })
        append_transcript(sub_d, [
            {"step_index": 0, "type": "PLANNER_RESPONSE", "status": "DONE", "thinking": "P9 done thinking", "content": "", "tool_calls": [{"id": "p9_done_tool", "name": "read_file", "args": {"Path": "/repo/Cargo.toml"}}]},
            {"step_index": 1, "type": "GENERIC", "status": "DONE", "content": "read Cargo.toml ok"},
            {"step_index": 2, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "P9 done summary"},
        ])

    if kv.get("SPAWN_CODEX_PROMPT"):
        mcp_call("create_agent", {"provider": "codex", "cwd": CWD, "initial_prompt": kv["SPAWN_CODEX_PROMPT"], "notify_on_finish": True, "mode": "accept_edits"})

    if kv.get("OPEN_RPC_FAILED_THEN_LONG_TIMER_FILE"):
        s_fail, s0, s1, s2 = STEP_SEQ, STEP_SEQ + 1, STEP_SEQ + 2, STEP_SEQ + 3
        STEP_SEQ += 4
        # 1. Earlier 30s schedule fails ("Wait cancelled")
        emit_update({"sessionUpdate": "tool_call", "toolCallId": f"call_sched_30s_{s_fail}", "title": "Run schedule", "status": "in_progress", "rawInput": {"DurationSeconds": 30, "Prompt": "short check"}})
        emit_update({"sessionUpdate": "tool_call_update", "toolCallId": f"call_sched_30s_{s_fail}", "title": "Run schedule", "status": "failed", "rawOutput": {"error": "Wait cancelled"}})
        # 2. 40m timer task-s1 writes to transcript 60ms BEFORE ACP delivers call_sched_40m
        timer_tid = f"{SESSION_ID}/task-{s1}"
        append_transcript(SESSION_ID, [
            {"step_index": s0, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "", "tool_calls": [{"id": f"tp_sched_40m_{s0}", "name": "schedule", "args": {"DurationSeconds": 2400, "Prompt": "40m watchdog"}}]},
            {"step_index": s1, "type": "GENERIC", "status": "RUNNING", "content": f"Tool is running as a background task with task id: {timer_tid}\nTask Description: Timer: 40m, Prompt: 40m watchdog"},
        ])
        time.sleep(0.06)
        emit_update({"sessionUpdate": "tool_call", "toolCallId": f"call_sched_40m_{s0}", "title": "Run schedule", "status": "in_progress", "rawInput": {"DurationSeconds": 2400, "Prompt": "40m watchdog"}})
        emit_chunk("agent_message_chunk", "WATCHDOG_40M_ARMED")
        append_transcript(SESSION_ID, [{"step_index": s2, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "WATCHDOG_40M_ARMED"}])
        if wait_for_file(kv["OPEN_RPC_FAILED_THEN_LONG_TIMER_FILE"], rid, allow_steer=True):
            continue
        emit_result(rid, "end_turn")
        continue

    if kv.get("OPEN_RPC_SUBAGENT_WAIT_FILE"):
        sub_w = kv.get("SUBAGENT_WAIT_ID", f"sub_wait_{SESSION_ID}")
        s0, s1, s2 = STEP_SEQ, STEP_SEQ + 1, STEP_SEQ + 2
        STEP_SEQ += 3
        created_txt = f'Created the following subagent: {{"conversationId": "{sub_w}"}}'
        append_transcript(sub_w, [
            {"step_index": 0, "type": "PLANNER_RESPONSE", "status": "RUNNING", "thinking": "Working on delegated task", "content": ""},
        ])
        emit_update({
            "sessionUpdate": "tool_call", "toolCallId": f"call_sub_wait_{s0}", "title": "Invoke subagent", "status": "completed",
            "rawInput": {"Role": "P22 Native Worker", "TypeName": "self", "Prompt": "Investigate"},
            "rawOutput": {"conversationId": sub_w},
            "content": [{"type": "content", "content": {"type": "text", "text": created_txt}}],
        })
        append_transcript(SESSION_ID, [
            {"step_index": s0, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "", "tool_calls": [{"id": f"call_sub_wait_{s0}", "name": "invoke_subagent", "args": {"Role": "P22 Native Worker", "TypeName": "self", "Prompt": "Investigate"}}]},
            {"step_index": s1, "type": "GENERIC", "status": "DONE", "content": created_txt},
        ])
        emit_chunk("agent_message_chunk", "NATIVE_SUBAGENT_DISPATCHED")
        append_transcript(SESSION_ID, [{"step_index": s2, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "NATIVE_SUBAGENT_DISPATCHED"}])
        if wait_for_file(kv["OPEN_RPC_SUBAGENT_WAIT_FILE"], rid, allow_steer=True):
            continue
        emit_result(rid, "end_turn")
        continue

    if kv.get("OPEN_RPC_WAKE_FILE"):
        s0, s1, s2 = STEP_SEQ, STEP_SEQ + 1, STEP_SEQ + 2
        STEP_SEQ += 3
        timer_tid = f"{SESSION_ID}/task-{s1}"
        emit_update({"sessionUpdate": "tool_call", "toolCallId": f"call_sched_{s0}", "title": "Schedule", "status": "completed", "rawInput": {"DurationSeconds": 1800, "Prompt": "check status"}})
        append_transcript(SESSION_ID, [
            {"step_index": s0, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "", "tool_calls": [{"id": f"tp_sched_{s0}", "name": "schedule", "args": {"DurationSeconds": 1800, "Prompt": "check status"}}]},
            {"step_index": s1, "type": "GENERIC", "status": "RUNNING", "content": f"Tool is running as a background task with task id: {timer_tid}\nTask Description: One-shot timer (30m)"},
        ])
        emit_chunk("agent_message_chunk", "INITIAL_TIMER_ARMED")
        append_transcript(SESSION_ID, [{"step_index": s2, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "INITIAL_TIMER_ARMED"}])
        if wait_for_file(kv["OPEN_RPC_WAKE_FILE"], rid):
            continue
        s3, s4 = STEP_SEQ, STEP_SEQ + 1
        STEP_SEQ += 2
        append_transcript(SESSION_ID, [{"step_index": s3, "type": "SYSTEM_MESSAGE", "status": "DONE", "content": f'[Message] Task id "{timer_tid}" finished.\nsender={timer_tid}\nTimer fired.'}])
        emit_chunk("agent_message_chunk", "WAKEUP_TIMER_DONE")
        append_transcript(SESSION_ID, [{"step_index": s4, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "WAKEUP_TIMER_DONE"}])
        if kv.get("OPEN_RPC_DONE_FILE") and wait_for_file(kv["OPEN_RPC_DONE_FILE"], rid):
            continue
        emit_result(rid, "end_turn")
        continue

    if kv.get("OPEN_RPC_BG_STILL_RUNNING_FILE"):
        s0, s1, s2 = STEP_SEQ, STEP_SEQ + 1, STEP_SEQ + 2
        STEP_SEQ += 3
        bg_tid = f"{SESSION_ID}/task-{s1}"
        bg_log_path = f"/tmp/{SESSION_ID}-task-{s1}.log"
        bg_out = f"Tool is running as a background task with task id: {bg_tid}\nTask Description: ./bench.py\nTask logs are available at: file://{bg_log_path}\n"
        cmd_args = {"CommandLine": "./bench.py", "NotificationTimeoutSeconds": 180, "WaitMsBeforeAsync": 5000}
        emit_update({"sessionUpdate": "tool_call", "toolCallId": f"call_bg_cmd_{s0}", "kind": "execute", "status": "completed", "rawInput": cmd_args, "rawOutput": bg_out})
        append_transcript(SESSION_ID, [
            {"step_index": s0, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "", "tool_calls": [{"id": f"tp_cmd_{s0}", "name": "run_command", "args": cmd_args}]},
            {"step_index": s1, "type": "GENERIC", "status": "RUNNING", "content": bg_out},
        ])
        emit_chunk("agent_message_chunk", "BG_CMD_STARTED")
        append_transcript(SESSION_ID, [{"step_index": s2, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "BG_CMD_STARTED"}])
        if wait_for_file(kv["OPEN_RPC_BG_STILL_RUNNING_FILE"], rid):
            continue
        s3, s4, s5, s6 = STEP_SEQ, STEP_SEQ + 1, STEP_SEQ + 2, STEP_SEQ + 3
        STEP_SEQ += 4
        append_transcript(SESSION_ID, [{"step_index": s3, "type": "SYSTEM_MESSAGE", "status": "DONE", "content": f"<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-03T14:00:00Z sender={bg_tid} priority=MESSAGE_PRIORITY_HIGH content=Background command is still running after 180s: ./bench.py\n</SYSTEM_MESSAGE>"}])
        emit_update({"sessionUpdate": "tool_call", "toolCallId": f"call_mt_{s4}", "title": "Run manage_task", "status": "completed", "rawInput": {"Action": "status", "TaskId": bg_tid}, "rawOutput": f"Task: {bg_tid}\nStatus: RUNNING\n"})
        emit_chunk("agent_message_chunk", "STILL_RUNNING_CHECKED")
        append_transcript(SESSION_ID, [
            {"step_index": s4, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "", "tool_calls": [{"id": f"tp_mt_{s4}", "name": "manage_task", "args": {"Action": "status", "TaskId": bg_tid}}]},
            {"step_index": s5, "type": "GENERIC", "status": "DONE", "content": f"Task: {bg_tid}\nStatus: RUNNING\n"},
            {"step_index": s6, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "STILL_RUNNING_CHECKED"},
        ])
        if kv.get("OPEN_RPC_BG_FINISH_FILE") and wait_for_file(kv["OPEN_RPC_BG_FINISH_FILE"], rid):
            continue
        s7, s8 = STEP_SEQ, STEP_SEQ + 1
        STEP_SEQ += 2
        append_transcript(SESSION_ID, [{"step_index": s7, "type": "SYSTEM_MESSAGE", "status": "DONE", "content": f'<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-03T14:05:00Z sender={bg_tid} priority=MESSAGE_PRIORITY_HIGH content=Task id "{bg_tid}" finished with result:\nCommand exited with code 0.\n</SYSTEM_MESSAGE>'}])
        emit_chunk("agent_message_chunk", "BG_CMD_FINISHED")
        append_transcript(SESSION_ID, [{"step_index": s8, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "BG_CMD_FINISHED"}])
        emit_result(rid, "end_turn")
        continue

    if kv.get("WAIT_FILE") and wait_for_file(kv["WAIT_FILE"], rid, think_loop=(kv.get("THINK_LOOP") == "1"), allow_steer=True):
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

    emit_chunk("agent_message_chunk", reply)
    emit_result(rid, "end_turn")
"#;

/// Install a mock provider script into `mock_bin_dir()` once per test binary and register its
/// `orbit_providers::set_provider_executable_override`.
pub fn install_mock_provider(
    slot: &OnceLock<PathBuf>,
    kind: ProviderKind,
    filename: &str,
    contents: &str,
) -> PathBuf {
    init_orbit_exe_override();
    slot.get_or_init(|| {
        let script = mock_bin_dir().join(filename);
        write_executable_script(&script, contents);
        orbit_providers::set_provider_executable_override(kind, script.clone());
        script
    })
    .clone()
}

pub fn ensure_mock_claude_installed() -> PathBuf {
    install_mock_provider(
        &MOCK_CLAUDE_PATH,
        ProviderKind::ClaudeCode,
        "mock_claude.py",
        MOCK_CLAUDE_SCRIPT,
    )
}

pub fn ensure_mock_codex_installed() -> PathBuf {
    install_mock_provider(
        &MOCK_CODEX_PATH,
        ProviderKind::Codex,
        "mock_codex.py",
        MOCK_CODEX_SCRIPT,
    )
}

pub fn ensure_mock_antigravity_installed() -> PathBuf {
    install_mock_provider(
        &MOCK_ANTIGRAVITY_PATH,
        ProviderKind::Antigravity,
        "mock_agy.py",
        MOCK_ANTIGRAVITY_SCRIPT,
    )
}

/// Install the mock Antigravity script, create its sibling `agy_data` directory, and point
/// `orbit_providers::antigravity::set_agy_data_dir_override` at it. Returns the `agy_data` path.
pub fn ensure_mock_antigravity_with_data_dir() -> PathBuf {
    let script = ensure_mock_antigravity_installed();
    let agy_data_dir = script
        .parent()
        .expect("mock agy script parent")
        .join("agy_data");
    std::fs::create_dir_all(&agy_data_dir).expect("mkdir agy_data");
    orbit_providers::antigravity::set_agy_data_dir_override(Some(agy_data_dir.clone()));
    agy_data_dir
}
