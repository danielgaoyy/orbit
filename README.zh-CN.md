<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/brand/orbit-mark-dark.svg" />
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/brand/orbit-mark-light.svg" />
  <img alt="Orbit" src="docs/assets/brand/orbit-mark-light.svg" width="56" height="56" />
</picture>

# Orbit

**一个 Personal Agent，统筹你所有机器上的 AI 编程代理。**

纯 Rust 开源多主机控制平面，统一驱动 Claude Code、Codex、Antigravity 与 34+ 编码代理。

[English](README.md) | **简体中文** · [文档](https://danielgaoyy.github.io/orbit/zh-cn/) · [下载](https://danielgaoyy.github.io/orbit/zh-cn/download/) · [更新日志](CHANGELOG.md)

[![Release](https://img.shields.io/github/v/release/danielgaoyy/orbit?style=flat&label=release&labelColor=1F232B&color=0F7B55)](https://github.com/danielgaoyy/orbit/releases)
[![CI](https://img.shields.io/github/actions/workflow/status/danielgaoyy/orbit/ci.yml?branch=main&style=flat&label=CI&labelColor=1F232B)](https://github.com/danielgaoyy/orbit/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-MIT%20%2F%20Apache--2.0-475569?style=flat&labelColor=1F232B)](LICENSE-MIT)

</div>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/orbit-desktop-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/orbit-desktop-light.png" />
    <img alt="Orbit Desktop 界面展示：多主机侧边栏、Personal Agent 跨机调度子代理、Plan 计划架与右侧 Tier-3 审批简报栏" src="docs/assets/orbit-desktop-dark.png" width="100%" />
  </picture>
</p>

---

## Orbit 是什么？

Orbit **不**把你绑定在单一模型厂商，也不只是给本地终端套一层壳。它以单个静态 Rust 二进制运行在你自己的每一台机器上（Mac、Linux 构建机、云端 GPU），把你已有的 AI 编程 CLI 统一收敛到**唯一常驻的 Personal Agent** 与**五端原生客户端**之下。

| | 单机 CLI / `tmux` | 云端 SaaS Agent | **Orbit** |
| --- | --- | --- | --- |
| **执行范围** | 单台机器上的单个终端标签 | 厂商远端容器 | **你自己的 Mac + Linux + GPU 全部主机** |
| **引擎锁定** | 单一厂商 CLI | 单一封闭平台 | **Claude Code、Codex、Antigravity、Pi 与 34+ ACP** |
| **会话韧性** | 重启或 SSH 断线即丢失 | 托管在云端 | **独立 `orbit shim` 托管，Daemon 热升级不中断** |
| **隐私与网络** | 手工 SSH / 端口转发 | 代码上传第三方 | **默认回环 + `Noise_NKpsk0` E2EE + 自托管盲中继** |
| **移动与 IM 协同** | 无 | 私有网页端 | **原生桌面、Web PWA、iOS、Android、HarmonyOS 与 IM 卡片** |

---

## 核心亮点

- **单一静态 Rust 二进制** — 内聚 `daemon`、`shim`、`relay`、`pair`、`doctor`、`audit`、`migrate`、`plugin`、`voice` 全套能力，零 Node.js 与 Python 运行时依赖。
- **常驻 Personal Agent 与零 Webhook IM** — 指定任意在线主机作为全局总控，在独立 Git Worktree 并行派发专家、经 CAS 保护的 `BOARD.md` 协同，并将高危 **Tier-3 审批**直推桌面、手机、飞书/Lark、Slack Socket Mode 或 Discord Gateway（内网 NAT 后无需公网端口）。
- **零中断 Shim 进程隔离** — 所有有状态代理与 Raw PTY 运行在脱离会话组的 `orbit shim` 中，升级或重启 `orbit daemon` 绝不杀死运行中的会话。
- **零知识多主机网格** — Happy-Eyeballs 自动竞速局域网直连、Tailscale/SSH、Peer-Bridge 多跳隧道与 `< 6 MB` 自托管盲中继（支持公网 TCP 或零入站端口 Cloudflare Tunnel），配套加密 GitHub Secret Gist 云同步。
- **OS 内核沙箱与防篡改审计链** — 通过 macOS Seatbelt / Linux `bubblewrap` 约束代理工作负载（`/btw` 旁路问答默认开启写时复制/只读隔离），配套 DNS 钉选出站代理与 Ed25519 + SHA-256 安全审计链（`orbit audit verify`）。
- **10 角色任务路由与多账号热切换** — 自动按 Orchestrator / Executor 角色匹配最优模型，每个引擎支持最多 3 个额外隔离账号槽位，配额耗尽一键原地切号续跑。
- **完整代码闭环与离线语音** — CodeMirror 6 + 远端 LSP + FIM 幽灵预测、温热只读 `/btw` 问答、会话与文件时间回溯、三方 Git 冲突解决、两阶段 **Orbit Patrol** PR 巡检、可提交 Git 的 `.orbit/memory/` 跨引擎记忆（FTS5 + RRF）、`wasmi` 沙箱 WASM 插件及端侧 Whisper 离线语音。

---

## 快速开始

### 1. 安装 Orbit

- **桌面端与移动端安装包**：前往 [GitHub Releases](https://github.com/danielgaoyy/orbit/releases) 或 [下载页](https://danielgaoyy.github.io/orbit/zh-cn/download/) 下载 macOS（`.dmg`）、Linux（`.deb`）、Windows（`.msi` / `.exe`）、Android（`.apk`）与 HarmonyOS（`.hap`）。
- **宿主 CLI / Daemon / Relay（macOS、Linux 与 Windows Git Bash）**：

```bash
curl -fsSL https://raw.githubusercontent.com/danielgaoyy/orbit/main/deploy/install.sh | sh
```

- **宿主 CLI / Daemon / Relay（Windows PowerShell 5.1 / 7+）**：

```powershell
irm https://raw.githubusercontent.com/danielgaoyy/orbit/main/deploy/install.ps1 | iex
```

  自动识别 `x64` / `arm64`、校验 `SHA256SUMS.txt`、将 `orbit.exe` 安装到 `%USERPROFILE%\.local\bin` 并写入用户 `PATH`（升级时会安全重命名正在运行的 `orbit.exe` 以保留活跃会话）。宿主数据位于 `%USERPROFILE%\.orbit`，Desktop NSIS/MSI 升级与卸载均不会删除该目录。

> Fork 或企业内网可通过 `ORBIT_GITHUB_REPO=owner/repo` 覆盖发布源。

### 2. 启动并配对第一台主机

```bash
orbit doctor        # 检查身份密钥、内核沙箱后端与已安装的 AI CLI
orbit daemon up     # 启动持久化本地回环守护进程（127.0.0.1:6868）
orbit pair          # 输出 orbit://pair/... 配对码与终端二维码
```

打开 **Orbit Desktop**（自动发现 `127.0.0.1:6868`），或用 **iOS**、**Android**、**HarmonyOS**、**Web WASM PWA** 扫码即可配对。

### 3. 日常高频用法与可选离网中继

```bash
# 在独立 Git Worktree 启动代理并实时流式查看输出
orbit run -p claude --worktree "审计认证密钥轮换路径并补充回归测试"

# 运行两阶段 Orbit Patrol PR 巡检，或校验本机签名审计链
orbit review-pr
orbit audit verify

# 可选：部署零公网入站端口盲中继（或用 `orbit relay up --port 7878` 开放 TCP）
orbit relay tunnel --port 7878 --allow-pubkey <YOUR_HOST_PUBKEY>
orbit use-relay <YOUR_RELAY_URL>

# 可选：通过私有加密 GitHub Secret Gist 跨设备同步全舰队
orbit login --mesh
```

更多中继与防火墙配置见 [deploy/README.md](deploy/README.md)，Personal Agent 与 IM 配置见 [五分钟上手指南](https://danielgaoyy.github.io/orbit/zh-cn/getting-started/quickstart/)。

---

## 工作原理

```mermaid
flowchart TB
  Human["你 · 桌面端 · Web PWA · iOS / Android / HarmonyOS · 飞书 / Slack / Discord"]
  PA["Personal Agent（全局总控）\n跨机舰队上下文 · 条件定时器 · 三级 Guardian 审批"]
  E2EE["Noise_NKpsk0_25519_ChaChaPoly_SHA256\nHappy-Eyeballs 局域网/Tailscale/SSH 直连 或 <6 MB 盲中继"]

  H1["Mac Studio\nClaude Code · 1 ms 局域网\norbit shim（独立隔离）"]
  H2["linux-build-01\nCodex · 独立 Git Worktree\norbit shim（独立隔离）"]
  H3["gpu-h100-cloud\nAntigravity · SSH + Relay\norbit shim（独立隔离）"]
  H4["34+ ACP 代理集群\n共享 BOARD.md · 并行 Worktree\norbit shim（独立隔离）"]

  Human <-->|"目标下达 & Tier-3 审批"| PA
  PA <--> E2EE
  E2EE <--> H1
  E2EE <--> H2
  E2EE <--> H3
  E2EE <--> H4
```

---

## 客户端与支持平台

多主机连接池、端到端加密、SQLite WAL 缓存、Markdown/GFM 解析、语法着色、结构化 Git Diff、Mermaid/DOT 图表渲染、二进制 Range 流式媒体与 VT100 终端网格全部收敛在 [`crates/orbit-client-core`](crates/orbit-client-core)。

| 平台 | 支持基线 | 技术栈与桥接方式 | 目录 |
| --- | --- | --- | --- |
| **Desktop** | macOS（Apple Silicon）、Linux（`x64`/`arm64`）、Windows（`x64`/`arm64`） | Tauri v2 + React 19 + Base UI + CodeMirror 6 + xterm.js WebGL | [`apps/desktop`](apps/desktop) |
| **Web PWA** | 主流桌面与移动浏览器 | React 19 + `orbit-client-wasm`（浏览器内 `Noise_NKpsk0` E2EE） | [`apps/web`](apps/web) |
| **iOS** | iOS `16.4+` | Swift + SwiftUI + Live Activity · Mozilla UniFFI | [`apps/ios`](apps/ios) |
| **Android** | Android 10+（`API 29–36`） | Kotlin 2.1 + Jetpack Compose Material 3 · Mozilla UniFFI | [`apps/android`](apps/android) |
| **HarmonyOS** | HarmonyOS `7.0+`（`API 26`） | Stage 模型 + ArkTS + ArkUI V2 · `ohos-rs` N-API | [`apps/harmony`](apps/harmony) |
| **Host CLI** | macOS、Linux（`x64`/`arm64`）、Windows（`x64`/`arm64`） | 单一静态 Rust 二进制（`daemon` / `shim` / `relay` / CLI） | [`crates/orbit-cli`](crates/orbit-cli) |

---

## 从源码构建

需要 Rust 稳定版（Edition 2024）与 Node.js 22+（Desktop / Web / Docs）。移动端 SDK 依赖见 [CONTRIBUTING.md](CONTRIBUTING.md)。

<details>
<summary>展开查看 Rust Workspace、Desktop、Web PWA、文档站与移动端构建命令</summary>

```bash
# Rust Workspace（格式化、严格 Clippy 与全量单测）
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
TMPDIR=/tmp cargo test --workspace -- --test-threads=4

# 桌面端（Tauri v2）
cd apps/desktop && npm ci && npm test
npm run tauri dev      # 本地开发（自动发现 127.0.0.1:6868）
npm run tauri build    # 打包原生安装器（.dmg / .deb / .msi / .exe）

# Web WASM PWA
rustup target add wasm32-unknown-unknown
(cd apps/web && npm ci && npm run build)

# 双语官网与文档中心（Astro Starlight + Pagefind）
(cd apps/docs && npm ci && npm run dev)

# 原生移动端
./apps/ios/scripts/build-rust-xcframework.sh && (cd apps/ios && xcodegen generate)
./apps/android/scripts/build-rust-android.sh && (cd apps/android && gradle assembleDebug --no-daemon)
./apps/harmony/scripts/build-rust-ohos.sh
```

</details>

---

## 文档与社区

- **用户文档**：[Orbit 双语官网与使用指南](https://danielgaoyy.github.io/orbit/zh-cn/) · [自托管中继指南](deploy/README.md) · [获取支持与提问](.github/SUPPORT.md)
- **架构与安全**：[ARCHITECTURE.md](ARCHITECTURE.md) · [SECURITY.md](SECURITY.md) · [全仓文档索引](docs/README.md)
- **参与贡献**：[CONTRIBUTING.md](CONTRIBUTING.md) · [CHANGELOG.md](CHANGELOG.md) · [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)

## 开源协议

采用 [MIT](LICENSE-MIT) 与 [Apache-2.0](LICENSE-APACHE) 双协议开源，可任选其一。
