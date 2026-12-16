---
title: CLI 命令、全栈架构与可观测性
description: orbit 单二进制完整子命令速查、14 个 Rust Crate 与 6 个 App 的全栈仓库拓扑、Shim 热升级不变量，以及预算告警、自动压缩与 OpenMetrics / OTLP 可观测性。
---

## `orbit` CLI 子命令速查

全部命令均编译在单一静态 `orbit` 可执行文件（`crates/orbit-cli`）中。

### 主机、守护进程、中继与云同步

| 命令 | 说明 |
| --- | --- |
| `orbit doctor [--bundle PATH]` | 检查身份密钥、内核沙箱状态、中继连通性与本机已安装的 AI CLI；`--bundle` 导出脱敏诊断包（守护进程未启动时同样可用）。 |
| `orbit daemon up \| status \| restart \| down` | 管理本机持久化守护进程（默认监听 `127.0.0.1:6868`，Windows 支持 `--service` 注册 SCM 服务）。 |
| `orbit relay up \| tunnel \| allow \| status \| down` | 启动与管理 `< 6 MB` 自托管零知识中继（`up` 公网 TCP，`tunnel` 零入站端口 Cloudflare Tunnel）。 |
| `orbit use-relay [HOST:PORT \| SSH_ALIAS]` | 挂载中继地址、经 `~/.ssh/config` 自动部署中继，或加 `--clear` 切回局域网/Tailscale 直连。 |
| `orbit pair [--rotate-secret]` | 输出多机 `orbit://pair/...` 配对码与终端二维码；`--rotate-secret` 轮换密钥并断开现有 E2EE 会话。 |
| `orbit login \| sync \| logout` | 基于 Cloudflare Workers + D1 的零知识加密 Orbit 云同步（支持 `--provider github\|google`、`--mesh` 自动编织多机 Mesh、`--device-link-stdin` 导入 Device Link）。 |
| `orbit upgrade [--all] [--force]` | 经 SHA-256 校验的自升级与热重启（`--all` 优先升级已连接的远端舰队主机）。 |

### 代理编排、工作树与自动化

| 命令 | 说明 |
| --- | --- |
| `orbit run -p <provider> [--worktree] "<prompt>"` | 启动并流式观察（或 `--no-wait` 后台启动）`claude`、`codex`、`antigravity`、`pi` 或 `--provider acp --acp-agent <id>` 会话。 |
| `orbit ls \| inspect \| logs \| send \| wait \| stop` | 列出会话、查看详情、拉取历史、追加消息、同步等待收敛或中断运行中的代理。 |
| `orbit fork <agent_id> [--worktree] [--at-seq N]` | 原地或在全新隔离 Git Worktree 中分叉已有会话。 |
| `orbit archive \| unarchive \| detach \| delete \| mode` | 管理会话生命周期、将子代理提升为顶层会话，或切换权限模式。 |
| `orbit agent / workspace / script / terminal` | 管理子代理、Mission Workspace、Worktree Handoff、`orbit.json` 开发脚本与独立 PTY 终端。 |
| `orbit schedule / heartbeat` | 创建与管理支持 IANA 时区的 Cron 定时任务与周期性代理心跳。 |
| `orbit review-pr` | 在本地或 CI 运行两阶段 **Orbit Patrol** PR 巡检。 |

### 安全、扩展、语音与配置

| 命令 | 说明 |
| --- | --- |
| `orbit audit verify \| export` | 校验本机 SHA-256 + Ed25519 安全审计链或导出升序 JSONL 归档。 |
| `orbit permit / profile / host / config` | 管理持久化权限规则、代理配置模板、Mesh 主机/Token 与守护进程配置。 |
| `orbit plugin list \| install \| enable \| disable \| remove \| invoke` | 安装、启停与调用 `wasmi` 沙箱 WebAssembly 插件。 |
| `orbit acp / skill / mcp` | 探测测试 34+ ACP 代理、同步受管 Skill 或启动 stdio MCP 桥接。 |
| `orbit voice status \| models \| download \| transcribe` | 查看语音后端、下载 SHA-256 校验的离线语音模型与本地转写 WAV 音频。 |
| `orbit migrate [--from <ide>] [--apply]` | 预览或导入 Claude Code、Codex、Antigravity、Cursor 或 VS Code 的 MCP 与规则配置。 |
| `orbit quotas` | 查看各引擎与多账号槽位的 5 小时 / 周度实时配额余量。 |

## Rust 全栈拓扑（14 个 Crate + 6 个 App）

```text
orbit/
├── crates/
│   ├── orbit-protocol/        # 线协议、状态枚举、Zstd 帧压缩
│   ├── orbit-crypto/          # Noise_NKpsk0 E2EE、Relay PoP、云同步 Vault
│   ├── orbit-store/           # SQLite WAL、FTS5 记忆、安全审计链
│   ├── orbit-shim/            # setsid 脱离会话进程壳、PTY、出站代理
│   ├── orbit-providers/       # 原生 CLI 驱动 + 34+ 通用 ACP 注册表引擎
│   ├── orbit-daemon/          # 调度路由、IM 长连接、沙箱、LSP、Git、插件
│   ├── orbit-relay/           # < 6 MB 零知识端到端盲中继
│   ├── orbit-relay-transport/ # 共享 Relay 与 ssh+relay 隧道客户端传输层
│   ├── orbit-client-core/     # 共享 MVU 内核、连接池、Diff、VT100、Range 媒体服务
│   ├── orbit-client-wasm/     # 浏览器 Web PWA WASM 客户端桥接
│   ├── orbit-ffi-uniffi/      # UniFFI 绑定导出（iOS & Android）
│   ├── orbit-uniffi-bindgen/  # 独立轻量 UniFFI 绑定生成器
│   ├── orbit-ffi-ohos/        # ohos-rs N-API 绑定导出（HarmonyOS 7+）
│   └── orbit-cli/             # 单一静态多角色二进制
└── apps/
    ├── desktop/               # Tauri v2、React 19、CodeMirror 6、xterm
    ├── web/                   # 浏览器与可安装 WASM PWA
    ├── ios/                   # Swift + SwiftUI + Live Activity
    ├── android/               # Kotlin 2.1 + Jetpack Compose Material 3
    ├── harmony/               # Stage 模型 + ArkTS + ArkUI V2
    └── docs/                  # Astro Starlight 双语文档与门面站
```

## 进程隔离不变量（`orbit shim`）

`orbit daemon` 绝不将 `claude`、`codex`、`agy`、`pi`、ACP 代理或用户 PTY 作为直接子进程拉起。所有有状态工作负载均运行于脱离会话组（`setsid`）的 `orbit shim` 中，经由 `$ORBIT_HOME/shims/<shim-id>.sock` 通信：

- 升级或重启 `orbit daemon` 时，新进程依据持久化序列游标无缝重附存活的 `shim`，不中断任何进行中的对话或终端。
- 在全仓 `unsafe_code = "deny"` 约束下，Unix 进程组终止严格校验 `pgid > 1` 并在负 PGID 前强制传入 `--`（`/bin/kill -s TERM -- -<pgid>`），避免现代 Linux（`procps-ng`）`getopt_long` 误解析。

## 成本预算、自动压缩与可观测性

- **定价与 UTC 预算告警**：内置 API Token 估算单价可在 `$ORBIT_HOME/model-pricing.json` 按模型或 `provider/model` 覆盖；在 `config.json` 设置 `daily_budget_usd` 与 `monthly_budget_usd` 即可开启 UTC 周期预算提醒。
- **上下文自动压缩**：在 `config.json` 配置 `auto_compact_threshold_pct`（`50`–`95`）可自动压缩超长上下文，也可对任意空闲会话按需触发压缩。
- **OpenMetrics 指标暴露**：`GET /metrics`（严格限定回环来源 + 校验 `Origin` + 活跃配对密钥 Bearer 鉴权）输出聚合运行计数器。
- **OTLP 日志导出与结构化日志**：配置 `OTEL_EXPORTER_OTLP_ENDPOINT` 或 `config.json` 中的 `telemetry_endpoint` 可批量上报静态元数据日志至 `<base>/v1/logs`，设置 `ORBIT_LOG_FORMAT=json` 可启用结构化 JSON 本机日志。
