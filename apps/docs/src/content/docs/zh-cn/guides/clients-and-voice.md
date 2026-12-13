---
title: 五端原生客户端与离线语音
description: 一套纯 Rust 内核驱动 Desktop、Web WASM PWA、iOS（含灵动岛）、Android 与 HarmonyOS 7+，支持二进制 Range 流式媒体、不死 PTY 终端与本地离线语音输入。
---

Orbit 拒绝在五套客户端里重复维护状态机、协议解析和 Diff 引擎。**所有领域逻辑唯一收敛于纯 Rust（`orbit-client-core` + `orbit-store`）**，五套薄原生界面专注于平台交互质感与 120 Hz 丝滑渲染。

## 一套纯 Rust 内核，五端极致原生体验

| 客户端 | 界面技术栈 | 与 Rust 内核桥接方式 | 平台亮点 |
| --- | --- | --- | --- |
| **Desktop**（macOS / Linux / Windows） | Tauri v2 + React 19 + Tailwind v4 + Base UI + `@xterm/xterm` WebGL | 进程内 Tauri IPC + 强类型 Channel 流 | GPU 三栏布局、CodeMirror 6 + LSP + FIM、系统托盘、二维码配对、`en`/`zh-CN`/`ja` 三语 |
| **Web WASM PWA** | 浏览器 / 可安装 PWA | `orbit-client-core` 编译为 WebAssembly | 零安装即开即用，在浏览器内直接完成 `Noise_NKpsk0` 端到端加密握手 |
| **iOS（`16.4+`）** | 原生 Swift + SwiftUI | Mozilla UniFFI（`OrbitCoreFFI.xcframework`） | 全机群多主机侧栏、**Live Activity 灵动岛**实时进度、原生触觉与音视频预览 |
| **Android（`API 29–36`）** | Kotlin 2.1 + Jetpack Compose Material 3 | Mozilla UniFFI JNI/JNA 强类型绑定 | Material 3 沉浸式布局、全机群侧栏、Chrome Custom Tabs 外部链接路由与即时审批通知 |
| **HarmonyOS（`7.0+ / API 26`）** | Stage 模型 + ArkTS + ArkUI V2 | `ohos-rs`（`napi-ohos`）`liborbit_ohos.so` | 120 Hz 虚拟化列表、原生缓存 SVG 图表、原生流式媒体与完整 Contract v2 对齐 |

## 高性能响应式数据流

- **Pull-on-Notify 增量拉取**：Rust 内核在 SQLite WAL 合并高频流式事件并仅推送轻量失效信号，客户端按版本号拉取变更回合，避免每个 token 都全量序列化。
- **O(K) 尾部分页与全历史大纲导轨**：千轮长会话首屏秒开尾部窗口，向上滚动以 O(K) 增量前插历史页；右侧 **大纲导轨（Outline Rail）** 直接基于 SQLite 索引呈现全会话每一条人类提示，无需加载历史大包体。
- **零 Base64 二进制多模态 Range 流式播放**：图片、视频、音频与 PDF（最高 2 GiB）经由二进制线协议帧与本机鉴权 HTTP/1.1 `206 Partial Content` 媒体服务直出，支持桌面端与三端移动端即点即播与流畅拖拽定位。
- **原生 Rust Markdown、高亮与图表渲染**：GFM AST、零 C 依赖 `syntect` 深浅色语法着色、结构化 Diff 及纯 Rust Mermaid / Graphviz DOT SVG 渲染（含 XSS 清洗）全部在 Rust 内核完成。
- **双通道跨端偏好与实时草稿同步**：置顶会话、未读游标、侧栏排序筛选与输入草稿可在已连设备间实时同步。

## 独立隔离的 Raw PTY 终端

Orbit 将远程交互式 Shell 与 AI 代理置于同等地位：

- 由 `orbit shim` 通过 `portable-pty` 托管，并在 Rust 内核以 VT100 屏幕网格与脏行增量建模。
- 桌面端将原始二进制帧直通 `@xterm/xterm` WebGL，支持 OSC 133 命令锚点、搜索、多槽位标签页与独立悬浮终端窗。
- 移动端提供清晰的同步终端缓冲区与快捷按键栏。由于所有 PTY 运行于独立 `orbit shim`，重启 `orbit daemon` 或手机从 Wi-Fi 切换至 5G 均不会打断正在跑的构建或 `tmux` 会话。

## 本地离线语音输入

在桌面端或 CLI 中直接用自然语言向编码代理或 Personal Agent 下达指令，**全程无需将麦克风音频上传第三方云端语音服务**：

- **端侧语音活动检测（VAD）+ 本地 Whisper / SenseVoice 离线转写**将语音转为清晰标点的工程提示词（可选配本地 Kokoro TTS 或宿主授权的 OpenAI 兼容音频端点）。
- 可在桌面端 **设置 → 语音** 或 CLI 直接管理模型（`orbit voice status`、`orbit voice models`、`orbit voice download whisper-base-q5`、`orbit voice transcribe recording.wav`）。
- 高危操作、计划审批与 `human_only` 闸门始终强制视觉确认；语音审批仅面向已评估的低/中危请求并要求显式复述确认。
