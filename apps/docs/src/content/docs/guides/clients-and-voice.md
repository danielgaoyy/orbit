---
title: Five Native Clients & Offline Voice
description: One pure-Rust client core powering Desktop, Web WASM PWA, iOS (+ Live Activity), Android, and HarmonyOS 7+, plus binary Range media streaming, detached raw PTYs, and local offline voice input.
---

Orbit refuses to duplicate state machines, protocol parsers, or diff engines across client codebases. **All domain logic lives once in pure Rust (`orbit-client-core` + `orbit-store`)**, while five thin native interfaces focus strictly on platform ergonomics and 120 Hz rendering.

## One Rust core, five native interfaces

| Client | UI Stack | Bridge to Rust Core | Platform Highlights |
| --- | --- | --- | --- |
| **Desktop** (macOS / Linux / Windows) | Tauri v2 + React 19 + Tailwind v4 + Base UI + `@xterm/xterm` WebGL | In-process Tauri IPC + typed channels | 3-pane GPU layout, CodeMirror 6 + LSP + FIM, system tray, QR pairing, `en`/`zh-CN`/`ja` i18n |
| **Web WASM PWA** | Browser / Installable PWA | `orbit-client-core` compiled to WebAssembly | Zero-install access from any browser or tablet with direct in-browser `Noise_NKpsk0` E2EE |
| **iOS (`16.4+`)** | Native Swift + SwiftUI | Mozilla UniFFI (`OrbitCoreFFI.xcframework`) | Full multi-host sidebar, **Live Activity / Dynamic Island** progress, native haptics & media player |
| **Android (`API 29–36`)** | Kotlin 2.1 + Jetpack Compose Material 3 | Mozilla UniFFI JNI/JNA bindings | Edge-to-edge Material 3, multi-host sidebar, Chrome Custom Tabs link routing, instant approvals |
| **HarmonyOS (`7.0+ / API 26`)** | Stage Model + ArkTS + ArkUI V2 | `ohos-rs` (`napi-ohos`) `liborbit_ohos.so` | Virtualized 120 Hz lists, cached native SVG diagrams, native media streaming, full Contract v2 parity |

## High-performance reactive dataflow

- **Pull-on-Notify deltas**: Instead of re-serializing large JSON snapshots on every streamed token, the Rust core coalesces bursts in SQLite WAL and emits lightweight invalidation signals so clients pull only changed turns.
- **O(K) tail-first pagination & full-history outline**: Long thousand-turn sessions load their tail window immediately and prepend older pages in O(K) time on scroll. The **Outline Rail** displays every user prompt across the entire session from SQLite's index without loading off-page payloads.
- **Zero-Base64 multimodal Range streaming**: Images, video, audio, and PDFs (up to 2 GiB) stream over binary wire frames through a local authenticated HTTP/1.1 `206 Partial Content` media server — enabling instant scrubbing and zero Base64 memory bloat across Desktop and all three mobile clients.
- **Native Rust Markdown, Highlighting & Diagrams**: GFM AST parsing, zero-C `syntect` light/dark syntax highlighting, structured diffs, and pure-Rust Mermaid + Graphviz DOT SVG rendering with XSS sanitization all run inside Rust Core.
- **Dual-path cross-device preferences & live drafts**: Pinned threads, unread cursors, sidebar layout preferences, and active composer drafts synchronize seamlessly across connected devices.

## Detached Raw PTY terminals

Orbit treats remote shell access as a first-class sibling to AI agents:

- Managed by `orbit shim` via `portable-pty` and modeled in Rust Core with a VT100 screen grid and dirty-row deltas.
- Desktop streams raw binary frames directly into `@xterm/xterm` WebGL with OSC 133 command markers, search, multi-slot tabs, and detached floating terminal windows.
- Mobile clients render synchronized terminal buffers and quick-key bars. Because every PTY runs inside a detached `orbit shim`, restarting `orbit daemon` or switching from Wi-Fi to 5G never interrupts running builds or `tmux` sessions.

## Local Offline Voice Input

Speak naturally to your coding agents or Personal Agent from Desktop or CLI **without streaming microphone audio to a third-party speech cloud**:

- **On-device Voice Activity Detection (VAD) + local Whisper / SenseVoice transcription** converts speech into clean, punctuated prompts entirely offline (with optional Kokoro local TTS or host-authorized OpenAI-compatible audio endpoints).
- Manage models directly from Desktop (**Settings → Voice**) or the CLI (`orbit voice status`, `orbit voice models`, `orbit voice download whisper-base-q5`, `orbit voice transcribe recording.wav`).
- High-risk, plan, and human-only approvals always require visual confirmation — voice approvals are strictly gated to explicit confirmation of assessed Low/Medium requests.
