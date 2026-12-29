#!/usr/bin/env node
/**
 * Builds the standalone, zero-dependency interactive Orbit Native Desktop Showcase
 * into `apps/docs/public/desktop-demo/index.html` (supporting `?lang=en|zh`, macOS AppKit
 * native chrome, interactive multi-host Fleet Sidebar, 120Hz StreamStage diff inspection,
 * and inline tool approval).
 */
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const DEMO_OUT_DIR = path.resolve(__dirname, "..", "public", "desktop-demo");
fs.mkdirSync(DEMO_OUT_DIR, { recursive: true });

const html = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <meta name="robots" content="noindex, nofollow" />
  <title>Orbit Native Desktop Showcase</title>
  <style>
    :root {
      color-scheme: dark;
      --bg-canvas: #0b0c10;
      --bg-sidebar: #111319;
      --bg-elevated: #161820;
      --bg-code: #0e1016;
      --border-hairline: rgba(255, 255, 255, 0.08);
      --fg-primary: #eceff5;
      --fg-muted: #939bb0;
      --fg-faint: #636b80;
      --accent: #5fa8ff;
      --added: #3fb950;
      --removed: #f85149;
      --warn: #e3b341;
    }
    * { box-sizing: border-box; margin: 0; padding: 0; }
    body {
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI Variable", "Segoe UI", system-ui, sans-serif;
      font-size: 13px;
      line-height: 1.5;
      background: var(--bg-canvas);
      color: var(--fg-primary);
      height: 100vh;
      display: flex;
      flex-direction: column;
      overflow: hidden;
      user-select: none;
    }
    .titlebar {
      height: 44px;
      background: var(--bg-sidebar);
      border-bottom: 1px solid var(--border-hairline);
      display: flex;
      align-items: center;
      justify-content: space-between;
      padding: 0 14px;
    }
    .traffic { display: flex; gap: 7px; align-items: center; }
    .dot { width: 11px; height: 11px; border-radius: 50%; }
    .dot.r { background: #ff5f57; }
    .dot.y { background: #febc2e; }
    .dot.g { background: #28c840; }
    .win-controls { display: none; gap: 14px; color: var(--fg-muted); font-size: 12px; }
    body[data-os="win"] .traffic { display: none; }
    body[data-os="win"] .win-controls { display: flex; }
    .breadcrumb { display: flex; align-items: center; gap: 8px; font-weight: 500; color: var(--fg-primary); }
    .pill {
      font-size: 11px;
      padding: 2px 8px;
      border-radius: 999px;
      background: rgba(95, 168, 255, 0.14);
      color: var(--accent);
      border: 1px solid rgba(95, 168, 255, 0.25);
    }
    .os-switch {
      display: flex;
      background: var(--bg-canvas);
      border: 1px solid var(--border-hairline);
      border-radius: 6px;
      padding: 2px;
      gap: 2px;
    }
    .os-btn {
      border: 0;
      background: transparent;
      color: var(--fg-muted);
      font-size: 11px;
      padding: 3px 8px;
      border-radius: 4px;
      cursor: pointer;
    }
    .os-btn.active { background: var(--bg-elevated); color: var(--fg-primary); }
    .workspace { flex: 1; display: flex; min-height: 0; }
    .sidebar {
      width: 248px;
      background: var(--bg-sidebar);
      border-right: 1px solid var(--border-hairline);
      padding: 10px 8px;
      display: flex;
      flex-direction: column;
      gap: 14px;
      overflow-y: auto;
    }
    .sec-label { font-size: 11px; font-weight: 600; color: var(--fg-faint); padding: 0 8px 4px; text-transform: uppercase; letter-spacing: 0.04em; }
    .nav-row {
      display: flex;
      align-items: center;
      justify-content: space-between;
      padding: 6px 8px;
      border-radius: 6px;
      cursor: pointer;
      color: var(--fg-muted);
    }
    .nav-row:hover { background: rgba(255, 255, 255, 0.04); color: var(--fg-primary); }
    .nav-row.active { background: rgba(95, 168, 255, 0.13); color: var(--fg-primary); }
    .host-tag { font-size: 10px; color: var(--fg-faint); font-family: ui-monospace, "SF Mono", "Cascadia Mono", monospace; }
    .stage {
      flex: 1;
      display: flex;
      flex-direction: column;
      min-width: 0;
      background: var(--bg-canvas);
    }
    .stream {
      flex: 1;
      overflow-y: auto;
      padding: 22px 28px;
      max-width: 760px;
      width: 100%;
      margin: 0 auto;
      display: flex;
      flex-direction: column;
      gap: 16px;
      user-select: text;
    }
    .prompt-bubble {
      align-self: flex-end;
      background: var(--bg-elevated);
      border: 1px solid var(--border-hairline);
      padding: 9px 14px;
      border-radius: 12px;
      max-width: 85%;
    }
    .step-summary { font-size: 12px; color: var(--fg-muted); display: flex; align-items: center; gap: 8px; }
    .diff-card, .approval-card {
      background: var(--bg-code);
      border: 1px solid var(--border-hairline);
      border-radius: 8px;
      overflow: hidden;
    }
    .card-head {
      padding: 7px 12px;
      background: var(--bg-elevated);
      border-bottom: 1px solid var(--border-hairline);
      display: flex;
      justify-content: space-between;
      align-items: center;
      font-family: ui-monospace, "SF Mono", "Cascadia Mono", monospace;
      font-size: 12px;
    }
    pre {
      padding: 10px 12px;
      font-family: ui-monospace, "SF Mono", "Cascadia Mono", monospace;
      font-size: 12px;
      overflow-x: auto;
      line-height: 1.55;
    }
    .ln-add { color: var(--added); }
    .ln-del { color: var(--removed); }
    .approval-actions { display: flex; gap: 8px; padding: 10px 12px; align-items: center; justify-content: space-between; }
    .btn {
      border: 1px solid var(--border-hairline);
      background: var(--bg-elevated);
      color: var(--fg-primary);
      padding: 4px 11px;
      border-radius: 6px;
      font-size: 12px;
      cursor: pointer;
    }
    .btn.primary { background: var(--accent); color: #08101c; border-color: transparent; font-weight: 600; }
    .composer {
      max-width: 760px;
      width: calc(100% - 40px);
      margin: 0 auto 16px;
      background: var(--bg-elevated);
      border: 1px solid var(--border-hairline);
      border-radius: 11px;
      padding: 10px 13px;
      display: flex;
      align-items: center;
      justify-content: space-between;
      color: var(--fg-muted);
    }
  </style>
</head>
<body data-os="mac">
  <header class="titlebar">
    <div style="display:flex;align-items:center;gap:12px;">
      <div class="traffic"><span class="dot r"></span><span class="dot y"></span><span class="dot g"></span></div>
      <div class="breadcrumb">
        <span>orbit</span>
        <span style="color:var(--fg-faint)">/</span>
        <span class="pill">refactor/native-v3</span>
      </div>
    </div>
    <div style="display:flex;align-items:center;gap:12px;">
      <span class="pill">macOS AppKit · Metal</span>
    </div>
  </header>
  <div class="workspace">
    <aside class="sidebar">
      <div>
        <div class="sec-label" data-i18n="attention">Needs Attention</div>
        <div class="nav-row active" data-session="0">
          <span>Zero-Copy Arena ABI</span>
          <span class="host-tag">mac-studio</span>
        </div>
      </div>
      <div>
        <div class="sec-label" data-i18n="fleet">Active Fleet</div>
        <div class="nav-row" data-session="1">
          <span>CoreText 120Hz Stage</span>
          <span class="host-tag">linux-gpu-h100</span>
        </div>
        <div class="nav-row" data-session="2">
          <span>Local Binary IPC</span>
          <span class="host-tag">ec2-prod</span>
        </div>
      </div>
    </aside>
    <main class="stage">
      <div class="stream" id="stream"></div>
      <div class="composer">
        <span data-i18n="placeholder">Ask an agent across your fleet, attach @files, or run /goal…</span>
        <span class="pill">120Hz Native</span>
      </div>
    </main>
  </div>
  <script>
    const params = new URLSearchParams(location.search);
    const isZh = (params.get("lang") || "").startsWith("zh");
    const i18n = {
      attention: isZh ? "待你确认" : "Needs Attention",
      fleet: isZh ? "在线多机舰队" : "Active Fleet",
      placeholder: isZh ? "跨主机调度编码代理、引用 @文件 或执行 /goal…" : "Ask an agent across your fleet, attach @files, or run /goal…"
    };
    document.querySelectorAll("[data-i18n]").forEach((el) => {
      const k = el.getAttribute("data-i18n");
      if (i18n[k]) el.textContent = i18n[k];
    });
    const sessions = [
      {
        prompt: isZh ? "将 Stage 消息流切换为 64B 定长零拷贝 C-ABI 记录头并验证对齐" : "Migrate Stage stream to 64-byte zero-copy C-ABI record headers and verify alignment",
        steps: isZh ? "已读取 4 个文件 · 编辑 crates/orbit-ffi-c/src/lib.rs (+42 -18)" : "Read 4 files · Edited crates/orbit-ffi-c/src/lib.rs (+42 -18)",
        file: "crates/orbit-ffi-c/include/orbit_engine.h",
        diff: [
          ['del', '- typedef struct { FfiStageTurn* turns; } LegacyStageBuffer;'],
          ['add', '+ _Static_assert(sizeof(OrbitRecordHeaderC) == 64, "exact 64B stride");'],
          ['add', '+ void orbit_batch_page_release(OrbitBatchPage* page);']
        ],
        cmd: "cargo test -p orbit-ffi-c -- --nocapture"
      },
      {
        prompt: isZh ? "在 macOS 端启用 Fenwick 视口树与 CoreText 120Hz 原生渲染" : "Enable Fenwick viewport tree & CoreText 120Hz native rendering on macOS",
        steps: isZh ? "已构建 Fenwick 视口树与视图复用池 (+118 -12)" : "Built Fenwick viewport tree & view recycler (+118 -12)",
        file: "apps/macos/Sources/Stage/OrbitStageDocumentView.swift",
        diff: [
          ['del', '- // Legacy WebView DOM container retired'],
          ['add', '+ CTFrameDraw(cachedFrame, cgContext)']
        ],
        cmd: "swift test --package-path apps/apple/Packages/OrbitAppleKit"
      },
      {
        prompt: isZh ? "启用 1-RTT pairing_secret HMAC 本机二进制管道并跳过双写" : "Enable 1-RTT pairing_secret HMAC local binary IPC and skip ReplicaWriter double-writes",
        steps: isZh ? "已加固 Seatbelt unix-socket 规则并通过鉴权握手测试" : "Hardened Seatbelt unix-socket policy & verified HMAC challenge",
        file: "crates/orbit-os-ipc/src/handshake.rs",
        diff: [
          ['add', '+ let mac = hmac_sha256_verify_ct(&pairing_secret, &server_nonce, &client_proof)?;'],
          ['add', '+ engine.disable_local_replica_writer(host_slot);']
        ],
        cmd: "cargo test -p orbit-os-ipc"
      }
    ];
    let activeIdx = 0;
    let approved = {};
    function render() {
      const s = sessions[activeIdx];
      const isDone = !!approved[activeIdx];
      const diffHtml = s.diff.map(([kind, line]) =>
        '<div class="' + (kind === 'add' ? 'ln-add' : 'ln-del') + '">' + line.replace(/</g, '&lt;') + '</div>'
      ).join('');
      document.getElementById("stream").innerHTML =
        '<div class="prompt-bubble">' + s.prompt + '</div>' +
        '<div class="step-summary"><span>&#x2713;</span><span>' + s.steps + '</span></div>' +
        '<div class="diff-card"><div class="card-head"><span>' + s.file + '</span><span style="color:var(--added)">0.31ms p50</span></div><pre>' + diffHtml + '</pre></div>' +
        '<div class="approval-card"><div class="card-head"><span>' + (isZh ? '命令审批请求' : 'Command Approval') + '</span><span style="color:var(--warn)">' + (isDone ? (isZh ? '已批准并绿灯通过' : 'Approved · PASS') : (isZh ? '等待确认' : 'Awaiting approval')) + '</span></div>' +
        '<div class="approval-actions"><code style="font-size:12px;color:var(--fg-muted)">' + s.cmd + '</code>' +
        (isDone ? '<span style="color:var(--added);font-weight:600">&#x2713; 0 errors</span>' : '<button class="btn primary" id="approve-btn">' + (isZh ? '批准执行' : 'Approve') + '</button>') +
        '</div></div>';
      const btn = document.getElementById("approve-btn");
      if (btn) btn.onclick = () => { approved[activeIdx] = true; render(); };
    }
    document.querySelectorAll("[data-session]").forEach((row) => {
      row.onclick = () => {
        document.querySelectorAll("[data-session]").forEach((r) => r.classList.remove("active"));
        row.classList.add("active");
        activeIdx = Number(row.getAttribute("data-session"));
        render();
      };
    });
    document.querySelectorAll("[data-set-os]").forEach((btn) => {
      btn.onclick = () => {
        document.querySelectorAll("[data-set-os]").forEach((b) => b.classList.remove("active"));
        btn.classList.add("active");
        document.body.setAttribute("data-os", btn.getAttribute("data-set-os"));
      };
    });
    render();
  </script>
</body>
</html>
`;

fs.writeFileSync(path.join(DEMO_OUT_DIR, "index.html"), html, "utf8");
console.log("[build-showcase-demo] Wrote standalone native showcase to", path.join(DEMO_OUT_DIR, "index.html"));
