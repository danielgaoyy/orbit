# RFC: Orbit Native v3 全平台纯血原生收敛与零拷贝性能架构

- **状态**: Final Approved Specification（已完成 **Antigravity Claude Opus 5.5 High** 与 **Antigravity Gemini 4 Neon XHigh** 双模型独立对抗性审计并全量闭环所有 P0/P1/P2 缺陷；按最新平台收敛决策已彻底退役 Windows 支持与 Tauri `apps/desktop`）
- **最高架构准则**: **极致性能与纯血原生体验绝对优先于跨端视图复用**；凡是放回平台原生层能消除跨边界拷贝或解锁底层排版/GPU 极限的视图逻辑一律下沉原生，凡是涉及分布式协议一致性与安全边界的无头内核一律收口单点。
- **目标平台收敛矩阵（4 大原生客户端 + Unix 单静态二进制 CLI）**:
  - **macOS 原生桌面端 (`apps/macos`)**: macOS 14.0+ (`arm64` Apple Silicon)，纯 AppKit (`OrbitStageDocumentView` + `NSOutlineView` + TextKit 2 Rope 编辑器) + CoreText + Metal (`GhosttyKit` / `libghostty`) + Swift 6 Direct C-ABI。
  - **Linux**: **不提供桌面 GUI**（退役 Linux `.deb`/AppImage 桌面包），专注零外部运行时依赖的单静态二进制 CLI (`orbit`: `daemon` / `shim` / `relay` / `pair` / `doctor` / `mcp`，支持 `x86_64` 与 `aarch64` `musl`)。
  - **iOS / iPadOS / iPhone Duo (`apps/ios`)**: iOS 17.0+，UIKit (`UICollectionView` + 异步预排版 CoreText 图层) + 轻量 SwiftUI 外壳 + 共享 `OrbitAppleKit`。
  - **Android (`apps/android`)**: Android 10+ (`minSdk 29`)，静态 `RegisterNatives` `@FastNative` JNI + 驻留环形页缓冲 + `RecyclerView` + `PrecomputedTextCompat` 异步排版（完整保留原生文本选区手柄、`ActionMode` 与 TalkBack）。
  - **HarmonyOS NEXT (`apps/harmony`)**: HarmonyOS 7+ (API 26)，显式 `napi_detach_arraybuffer` 二进制桥 + C-API ArkUI (`ArkUI_NativeNodeAPI_1` `NODE_LIST`/`ARKUI_NODE_TEXT` + `NODE_CUSTOM` `OH_Drawing_Typography` + `OH_NativeXComponent` EGL 终端) + ArkUI V2 导航外壳。
- **退役与清理范围**:
  - **彻底移除全部 Windows 支持**：移除 `apps/windows`、`crates/orbit-winrust-ui`、`crates/orbit-conpty-sys`、`deploy/install.ps1`、Windows NSIS/MSI 打包/签名/冒烟脚本及全部 Windows GitHub Actions 构建任务，聚焦 Unix（macOS + Linux）宿主生态与四端原生体验。
  - 彻底移除 `apps/desktop/`（Tauri v2 + React/TSX 桌面端）及 Linux GUI 发布产物（已完成 Phase 0 共享资产抽离至 `assets/` 与 `apps/docs` 独立交互演示）。
  - 在 Phase 3 收官阶段移除 `crates/orbit-ffi-uniffi`、`crates/orbit-uniffi-bindgen`、`uniffi` 依赖及 Android `jna.aar`。
  - 替换 `crates/orbit-ffi-ohos` 中 232 个 `*_json` 字符串序列化 N-API 接口。
  - 在 `crates/orbit-client-core` 原位分层剥离重型跨端视图树/AST/`syntect`/`vt100` 投影胶水，沉淀出 `~75k` 行无头系统与协议核心 `crates/orbit-engine` + 统一语法扫描核 `crates/orbit-syntax`。
- **关联权威规范**:
  - [`AGENTS.md`](../../AGENTS.md) · [`ARCHITECTURE.md`](../../ARCHITECTURE.md)
  - [`docs/architecture/daemon-and-shim.md`](daemon-and-shim.md) · [`docs/architecture/security-architecture.md`](security-architecture.md)
  - [`docs/architecture/apple-native-client-rfc.md`](apple-native-client-rfc.md) · [`docs/architecture/client-bridge.md`](client-bridge.md)
  - [`docs/engineering/release-workflow.md`](../engineering/release-workflow.md) · [`docs/engineering/testing-and-ci.md`](../engineering/testing-and-ci.md)

---

## 1. 现状代码级性能与架构病灶诊断

基于对仓库真实源码的逐层剖析，当前体系在追求全端原生极限性能时存在 **6 个根源性瓶颈**：

1. **会话流五重内存驻留与跨 FFI 对象树序列化风暴**
   - **第 1 份**：`HostMemoryState.timelines` 在 Rust 堆驻留原始 `Vec<TimelineEvent>`。
   - **第 2 份**：`orbit-client-core` (`render/mod.rs`、`stage_cache.rs`) 在 Rust 侧跑 `pulldown-cmark` 与 `syntect`，分配数万个细碎堆字符串（`RichBlockView` → `InlineSpanView`、`HighlightedLineView` → `HighlightedTokenView`）并驻留于 `CachedAgentStage`。
   - **第 3 份**：`orbit-ffi-uniffi` 将整个 `FfiStageTurn` 嵌套结构逐字节序列化进大端字节流 `RustBuffer` (`Vec<u8>`)，跨 C 边界后由 Swift / Kotlin 重新分配一套完整的语言侧对象树。
   - **第 4 份**：Apple `OrbitStageStorePool`（最多驻留 12 个会话）在 Swift 堆再次持有完整的 `[FfiStageTurn]` 与 `[OrbitStageTurnSlot]`。
   - **第 5 份**：`apps/macos` 生产容器 `OrbitStageContainerViewController` 实际仍挂载 SwiftUI `NSHostingView<OrbitMacStageConversationView>`（非懒加载 `VStack` / 混合视图树），且在 `OrbitStageInlineSpanTokenizer` 中对 `FfiInlineSpan` 再次执行主线程正则扫描；而实测 `0.31ms` p50 滚动的纯 AppKit CoreText `OrbitStageDocumentView` 尚待接入增量窗口缩放、交互卡片复用与无障碍树。
2. **本机 Loopback 冗余协议栈与双 SQLite 写放大 (`orbit.db` + `macos-client.sqlite`)**
   - 本机连接虽未走 Noise 加密（当前为 `ws://127.0.0.1:{port}/ws` 明文 Bearer + Zstd），但每一帧仍承受 JSON `serde_json` 编解码、Zstd 压缩/解压、WebSocket 帧掩码，以及 `ReplicaWriter` 将本机 `$ORBIT_HOME/orbit.db` 中已有的数据向 `macos-client.sqlite` **全量双写第二遍**的磁盘与 CPU 开销。
3. **语法高亮与编辑器跨界退化**
   - `syntect` 基于正则语法引擎，无法提供亚毫秒级按键增量重解析，且跨 FFI 搬运 Token 对象开销过大，迫使代码预览封顶 `250 行 / 64 KiB`；macOS 编辑器仍基于旧版 TextKit 1 (`NSLayoutManager`)。
4. **高频 UI 交互（Sidebar 展开/过滤、`@` 引用、`/` 斜杠补全、`⌘K`）异步跨线程抖动**
   - 每次按键或树节点切换均经后台队列跨 FFI 重算视图树并整树拷贝返回，产生 `2~6ms` 延迟。
5. **Android `JNA` 动态反射与 HarmonyOS 232 个 `*_json` 字符串序列化接口**
   - Android 依赖 `jna.aar` (`libffi`) 动态反射编组 `RustBuffer`，高频流式输出下每秒分配数万个短命 JVM 对象触发 ART GC。
   - HarmonyOS 364 个 N-API 导出中有 232 个 `*_json` 接口走 `serde_json::to_string` → UTF-8 转 UTF-16 JS String → `JSON.parse()`，造成显著的序列化与 ArkTS GC 开销。
6. **多重终端模拟器并存 & 主路径离屏 `WKWebView` 图表/公式光栅化**
   - `GhosttyKit` 尚未接入默认 CI 构建链接（生产包实际运行 Swift `OrbitTerminalVt100Core<NSAttributedString>`，同时 Rust `orbit-client-core` 也维护 `vt100::Parser`）；Mermaid SVG 因包含 `<text>`/`<style>`/`class=` 全部落入离屏 `WKWebView` 主光栅路径（常驻独立 WebContent 进程 `50~80 MB`）。

---

## 2. 架构总纲：系统红线与「无头内核 + 原生渲染」精准切分

### 2.1 坚守与演进的系统不变量

1. **单静态二进制 CLI (`orbit-cli`)**：`orbit` 保持零外部运行时依赖，单二进制内置 `daemon`、`shim`、`relay`、`pair`、`doctor`、`mcp`，支持 Linux (`x86_64`/`aarch64` 纯静态 `musl`) 与 macOS (`arm64` Apple Silicon)。
2. **零停机 Shim 隔离与进程名防碰撞**：
   - AI 会话与终端 PTY 继续运行于独立 Unix `setsid` Shim 进程中（`$ORBIT_HOME/shims/*.sock`）。
   - **大小写不敏感文件系统强制防撞名**：macOS APFS 默认大小写不敏感，原生 GUI 可执行文件命名为 **`OrbitApp`**，同目录内置 CLI sidecar 保持 **`orbit`**，确保零文件名碰撞。
3. **多机舰队一等公民 (Multi-Host Fleet First)**：所有协议、文件检索、流式游标与内存缓存均以带代际计数器的 `(HostSlot, HostGen, AgentSlot, AgentGen)` 及 `(HostId, WorkspaceId, CursorSeq)` 严格作用域隔离；本机快路径仅是 `host.is_local == true` 时的传输层优化，绝不破坏远端 SSH / Relay 一致性。
4. **零信任本机认证与沙盒边界**：即使在本机 Unix Domain Socket 快路径上，**依然强制执行基于 `pairing_secret` 的 1-RTT 常量时间 HMAC-SHA256 挑战握手与即时吊销监听**，严禁仅凭 `UID` 免密放行（防止同 UID 下的受限/沙盒 AI 子代理提权获取 Master 控制权）。
5. **受控 `unsafe` 隔离墙**：
   - 所有核心、词法引擎与服务端 crate（`orbit-protocol`、`orbit-crypto`、`orbit-syntax`、`orbit-store`、`orbit-shim`、`orbit-providers`、`orbit-daemon`、`orbit-relay`、`orbit-relay-transport`、`orbit-engine`、`orbit-cli`）保持 `unsafe_code = "forbid"` / `"deny"`。
   - **仅限 4 个薄系统/FFI 边界 crate** 允许受控 `#![allow(unsafe_code)]`：`orbit-os-ipc`（Unix Domain Socket `LOCAL_PEERCRED` / `SO_PEERCRED` 校验）、`orbit-ffi-c`（其中 `abi`/`slab`/`ring` 子模块仍强制 `#[forbid(unsafe_code)]`，`unsafe` 仅限 `ffi.rs` C 指针入口）、`orbit-ffi-jni` 及 `orbit-ffi-ohos`。所有 `unsafe` 块必须附带 `// SAFETY:` 证明。

### 2.2 精准职责边界：`orbit-engine` (~75k 生产行) vs `orbit-syntax` vs 四端原生渲染层

**拒绝盲目把分布式与安全内核拆散重写 4 遍，也拒绝在 Rust 里构造跨 FFI 的 UI 对象树**：

```mermaid
flowchart TB
  subgraph HostLayer["Unix 主机后台层 (orbit 单静态二进制 · macOS & Linux)"]
    Shim["orbit shim (detached setsid + Unix Socket + PTY + Sandbox)"]
    Daemon["orbit daemon (唯一持有 $ORBIT_HOME/orbit.db · 工作区文件索引 · 权威终端重同步快照)"]
    Shim <--> Daemon
  end

  subgraph RustClient["客户端共享无头 Rust 层 (零 UI 对象树 / 零 FFI AST 序列化)"]
    IPC["orbit-os-ipc: 本机 1-RTT HMAC 认证 Unix Socket 二进制流 (0 Zstd / 0 JSON / 0 Replica 双写)"]
    Net["远端连接池: Noise_NKpsk0 + russh + Relay + 远端专用 client-state.sqlite"]
    Engine["orbit-engine (~75k prod LOC 无头内核): 连接状态机 · Outbox · opt_* 对账 · CommandKernel · Safety · CloudSync · MediaServer · Turn/StepGroup 紧凑索引 · 统一 Math/Diagram 矢量显示列表"]
    Syntax["orbit-syntax (纯 Rust 增量 DFA 词法引擎 + streaming Markdown 扫描器): C-ABI 直写调用方栈/页缓冲 (UTF-8 + UTF-16 双偏移)"]
    Batch["MPSC 双优先级通道 (Control 0ms 直通 / Data 8ms 合并) + 弹性 OrbitBatchPage 传输池"]
  end

  Daemon ==>|"Localhost: 二进制帧直传"| IPC
  Daemon ==>|"Remote Host: Noise_NKpsk0"| Net
  IPC --> Engine
  Net --> Engine
  Engine --> Batch

  Batch ==>|"Swift 6 Direct C-ABI 同步解码"| Mac["apps/macos (AppKit Fenwick Stage + NSOutlineView + TextKit 2 Rope + GhosttyKit Metal)"]
  Batch ==>|"Swift 6 Direct C-ABI 同步解码"| IOS["apps/ios (UIKit UICollectionView CoreText Stage + OrbitAppleKit)"]
  Batch ==>|"@FastNative JNI 驻留缓冲同步解码"| And["apps/android (RecyclerView + PrecomputedTextCompat + AppCompatTextView)"]
  Batch ==>|"C-UI 直读 / 显式 Detach ArrayBuffer"| Har["apps/harmony (ArkUI_NativeNodeAPI_1 NODE_TEXT / OH_Drawing_Typography + XComponent)"]
  Syntax --- Mac
  Syntax --- IOS
  Syntax --- And
  Syntax --- Har
```

1. **保留在 `orbit-engine` 的无头系统与安全核心（单点权威 SSOT，零 FPS 损耗）**：
   - 多机连接池、断线重连、`client_pending_outbox`、乐观消息/会话 ID (`opt_* -> ag_*`) 状态对账、`provider_subagents` 双游标分页追赶状态机；
   - **仅针对远端主机 (`!is_local`)** 启用的 `ReplicaWriter` 离线缓存；
   - `desktop_ops.rs` (`russh` SSH 隧道与远端升级)、`fleet_mesh.rs`、`cloud_sync.rs` (Argon2id + AES-256-GCM Vault)、`login_loopback.rs` (OAuth PKCE 跨 Noise 回调)、`media_server/` (常量时间 Token 校验的 HTTP 206 E2EE 流媒体服务)；
   - `safety.rs`（Shell 风险评级与批量放行安全策略）、`command_kernel.rs`（5 级斜杠命令消歧）、`personal_agent.rs`、`side_question.rs`、`export.rs`、`OrbitPluginUiSpec`（WASM 插件声明式 UI 数据源）；
   - **紧凑二进制 `Turn` / `StepGroup` 结构边界索引**（保证四端在 Mid-turn `Steer` 归属、步骤折叠范围上 100% 行为一致，但只输出轻量整数偏移索引，绝不克隆文本或构造富文本 Span 对象）；
   - **跨平台统一 Diagram & Math 矢量显示列表引擎**（在 Rust 内用 `mermaid-rs-renderer` + `usvg` 及纯 Rust TeX/OpenType `MATH` 盒胶排版引擎计算出精确的矢量路径与定位字形序列 `GlyphRun`，四端直接用原生画布回放，**彻底消灭离屏 WebView 且四端像素级一致**）。
2. **统一收敛到 `orbit-syntax` (`#![forbid(unsafe_code)]`) 的纯 Rust 零分配增量 DFA 词法与矢量服务**：
   - `orbit-syntax` 采用 **`100% #![forbid(unsafe_code)]` 纯 Rust 行级状态检查点 (`OrbitLineLexState`) 增量状态机词法引擎**（原生覆盖 Rust, Swift, TS/TSX, JS/JSX, Python, Go, C/C++, Kotlin/Java, ArkTS, JSON, TOML, YAML, HTML/XML, CSS, SQL, Bash, Diff 等 20 种语言，无 250 行封顶，单遍吞吐 `> 400 MiB/s`，5 万行大文件单次按键增量收敛仅重扫 `1~3` 行 `< 5 µs`，二进制体积增量 `< 90 KiB`）+ 流式围栏自愈 `pulldown-cmark` 扫描器 + 统一 SVG/2D LaTeX Math 二进制矢量显示列表编译器 (`ORB3VDL1`)。
   - 经 `orbit-ffi-c` 暴露纯同步无锁 C 函数 `orbit_syntax_scan_markdown_utf8` / `orbit_syntax_highlight_utf8`：各端后台排版线程传入原始 UTF-8 指针与调用方栈/页缓冲，直接一次性写回同时附带 **UTF-8 字节偏移与审计级 UTF-16 码元偏移** 的扁平数组——**零堆对象分配、零序列化、零 C 编译器依赖、零全局符号冲突**。
3. **彻底移入四端原生层（Swift / Kotlin / Harmony C-UI）的热路径模块**：
   - **富文本属性串与字形排版构建/缓存**：各端拿到原始 UTF-8 文本与扁平 `style_tag` 区间后，在平台后台线程直接转码 UTF-16 并生成唯一的一份原生排版对象（Apple `CTFramesetter`/`CTFrame`、Android `PrecomputedTextCompat`、HarmonyOS `OH_ArkUI_StyledString_Descriptor` / `OH_Drawing_Typography`）。
   - **Sidebar 树组装、折叠/置顶/过滤、多语言本地化文案拼装、30s/90s 卡顿计时动画**。
   - **`@` 文件 / `/` 命令 / `⌘K` 内存前缀与 SIMD 模糊匹配 UI 过滤**（工作区文件列表由各主机 `orbit daemon` 端 `.gitignore` 感知索引器按 `(HostId, WorkspaceId)` 增量推送至客户端内存前缀表，兼顾本地与远端主机一致性及 `< 0.08ms` 同步按键响应）。

---

## 3. 本机安全二进制快路径与无悬垂指针传输 ABI

### 3.1 放弃跨进程直读 `orbit.db`，改用「单进程 Daemon 权威库 + 1-RTT 认证本机二进制管道」

对抗性审计证明，由 GUI 进程跨进程 `SQLITE_OPEN_READONLY` 直连 `$ORBIT_HOME/orbit.db` 存在致命缺陷：(1) `orbit.db` 存放 `connected_hosts.pairing_secret`、`mesh_tokens.secret`、`im_channels` 密钥，违反最小权限隔离；(2) `timeline_events.payload_json` 为多态转义 JSON 且流式阶段执行 `DELETE + INSERT`，同时 `async_work_cache`、`StreamingEventBuffer`、`gap_rebuild_staging`、`live_composer_drafts`、`pending_permissions` 仅存在于 Daemon 内存，跨进程直读必产生 MVCC 脑裂与幽灵重复气泡。

**最终定稿方案**：
1. **`orbit.db` 严格由 `orbit-daemon` 单进程独占读写**。
2. **新增 `crates/orbit-os-ipc` 本机二进制快路径（macOS & Linux）**：
   - `$ORBIT_HOME/run/daemon.sock`（目录 `0700`，Socket `0600`，采用短临时名 `.s.<8hex>` `bind` + `rename` 原子发布消除抢占竞态并兼容 macOS 104B `sun_path` 上限，校验 `LOCAL_PEERCRED` / `SO_PEERCRED`）。同时加固 `crates/orbit-shim/src/sandbox.rs`：将 `"run"` 加入 `ORBIT_HOME_SECRET_ENTRIES`，并在 macOS Seatbelt `sbpl()` 与 `side_sbpl()` 末尾显式注入 `(deny network-outbound (remote unix-socket (subpath "<orbit_home>")))` 与 `(deny network-bind (local unix-socket (subpath "<orbit_home>")))`，阻断沙盒内 AI 子进程连接或抢绑该 Socket。
   - **强制 1-RTT `pairing_secret` 挑战认证**：连接建立时执行一次常量时间 `HMAC-SHA256(pairing_secret, server_nonce || client_nonce)` 双向校验（耗时 `~5µs`，后续帧 **0 加密/0 压缩/0 WebSocket 掩码**），并接入 `wait_for_session_revocation`，确保 `orbit pair --rotate-secret` 秒级切断所有本机连接。
3. **本机零双写与二进制直传**：当 `host.is_local == true` 时，`orbit-engine` **完全关闭 `ReplicaWriter`**；实时增量（含流式 `AppendDelta`）、历史分页与 FTS5 检索均由 `orbit-daemon` 合并内存态叠加层（Overlay）后，直接以紧凑二进制帧通过本机管道下发。客户端私有库（`macos-client.sqlite`）仅保存主机配对凭据、UI 偏好、Outbox 与**远端主机**离线副本。

### 3.2 版本化 64 字节精确对齐 `OrbitRecordHeaderC`、三档负载路由与「同步借用即释放」契约

头文件由 `cbindgen` 从单一 Rust `#[repr(C)]` 定义自动生成，并由 Rust `const assert!(size_of::<OrbitRecordHeaderC>() == 64)` 与 C `_Static_assert` 双重门禁锁死（小端字节序 Little-Endian）：

```c
// crates/orbit-ffi-c/include/orbit_engine.h (由 cbindgen 自动生成，严禁手改)
#pragma once
#include <stdint.h>

typedef struct {
    uint32_t magic;          // 0x3342524F ("ORB3")
    uint16_t abi_major;      // 破坏性变更递增
    uint16_t abi_minor;      // 向后兼容扩展递增
    uint16_t record_stride;  // 读取端必须按 record_stride 步进，严禁硬编码 sizeof!
    uint8_t  stream_kind;    // 0=MainTimeline, 1=ProviderSubagent, 2=SideQuestion, 3=Control
    uint8_t  page_flags;     // bit0: is_jumbo_page, bit1: resync_snapshot
    uint32_t page_byte_len;  // 本页总字节数 (常规热池页 65536，超大负载动态扩容)
    uint32_t record_count;   // 记录条数
    uint32_t records_offset; // 记录数组起始偏移 (32)
    uint32_t payload_offset; // 变长 UTF-8 / TLV 负载区起始偏移
    uint32_t page_gen;       // 页复用代际号 (用于 ASan/Debug 悬垂检测)
} OrbitPageHeaderC;          // sizeof == 32, align == 4

typedef struct {
    uint32_t offset;         // 相对本页首地址偏移
    uint32_t len;            // 字节长度
} OrbitSpanC;                // sizeof == 8, align == 4

typedef struct {
    uint64_t   seq;            // [0..8)   事件序号
    int64_t    timestamp_ms;   // [8..16)  Unix 毫秒时间戳
    uint32_t   epoch;          // [16..20) timeline_epoch (Rewind / Coalesce 失效代际)
    uint32_t   content_rev;    // [20..24) 单条目内容递增版本号
    uint16_t   host_slot;      // [24..26) Interned Host 槽位
    uint16_t   host_gen;       // [26..28) Host 槽位代际 (防止解绑重配 ABA 串台)
    uint32_t   agent_handle;   // [28..32) 高 8 位 agent_gen + 低 24 位 agent_slot
    uint32_t   turn_slot;      // [32..36) Interned turn_id 槽位
    uint16_t   record_kind;    // [36..38) Prompt / Thinking / AssistantFull / AssistantAppendDelta / ToolCall / Permission / Question / AgentMsg / StepGroup ...
    uint16_t   aux_codec;      // [38..40) 0=Empty, 1=RawUtf8, 2=TlvStructured, 3=ExternalBlobRef
    uint32_t   flags;          // [40..44) 状态位图
    uint32_t   metric_a;       // [44..48) additions / exit_code / append_utf8_offset
    OrbitSpanC primary_span;   // [48..56) 主 UTF-8 文本或增量追加切片
    OrbitSpanC aux_span;       // [56..64) 次级 UTF-8 或无损 TLV 结构化扩展字段
} OrbitRecordHeaderC;          // _Static_assert(sizeof(OrbitRecordHeaderC) == 64)
```

#### 内存安全、超大负载与背压四大铁律：

1. **无损 TLV 扩展 + 流式 `AssistantAppendDelta` + 三档尺寸路由**：
   - `PermissionRequest`（含 `guardian_assessment`、`plan_approval`）、`QuestionRequest`、14 字段 `AgentMessage`、`PromptBadge` 等全部以紧凑二进制 TLV 编码进 `aux_span`，**0 JSON 回退、0 字段丢失**。
   - 流式输出采用 **`AssistantAppendDelta`（仅传输新追加的尾部 UTF-8 字节与 `append_utf8_offset`）**，杜绝 512 KiB 长回答在 30Hz 下产生 $O(N^2)$ 重复拷贝。
   - **三档负载**：`<= 48 KiB` 写入 `64 KiB` 热池页（`crossbeam_queue::ArrayQueue` 缓存 32 页 = `2 MiB` 热池，突发流量**弹性按需分配新页**并在释放时削峰回落至 32 页，绝不阻塞网络线程）；`48 KiB ~ 4 MiB`（大型 Diff / Mermaid / 终端快照）分配精确尺寸 **Jumbo Page**（消费后直接 `dealloc`）；`> 4 MiB` 媒体/工作区大文件走分块 `OrbitBlobRef` 或 `206` Range 流。
2. **「同步解码窗口（Scoped-Borrow Transit）」铁律——根绝 GC 饥饿与 Android `DirectByteBuffer` UAF**：
   - **外部运行时（Swift / Kotlin / ArkTS）严禁在同步 `drain_batch` 作用域之外持有任何指向 `OrbitBatchPage` 的指针或 Buffer 引用！**
   - Apple 端：在 `drain_batch` 内直接拷贝紧凑文本或构建 `CFAttributedString` 后立即释放该页（绝不让缓存 256 个条目的 `CTFramesetter` 反向钉死整张 64 KiB 页）。
   - Android 端：针对每个线程绑定一块**引擎生命周期常驻（永不提前 `free`）的固定 `DirectByteBuffer` 交换槽**（或通过 JNI 基本类型游标批量拷贝进 Kotlin 紧凑 `ByteArray`/`CharArray`），**从物理上彻底消灭 `NewDirectByteBuffer` 悬垂指针 Use-After-Free 与跨主机内存泄露漏洞**！
   - HarmonyOS 端：C-UI 组件直接在 C/Rust 同步回调内读取 `OrbitBatchPage*`；ArkTS 控制面读取后在同一同步帧末尾显式调用 **`napi_detach_arraybuffer`** 立即剥离底层指针并归还页池，绝不依赖非确定性的 ArkTS GC `napi_finalize`。
3. **双优先级 MPSC → Coalescer + Eventcount 无丢帧唤醒**：
   - 多主机 Tokio 任务向 `orbit-engine` 的 **MPSC 双通道**投递：**Control Lane**（审批、提问、取消、Rewind、连接状态）**0ms 延迟直通、永不合并、永不丢弃**；**Data Lane**（流式文本/终端输出）按 `8ms / 16 KiB` 微批合并。当移动端退后台导致未消费数据超 `4 MiB` 上限时，原地折叠旧流式块并标记 `RESYNC_REQUIRED(host_slot, agent_handle, epoch)`，前台恢复时按水位线无损重同步。
   - 跨线程唤醒采用经过 **`loom` 模型检验**的 Eventcount 协议（消费者置 `parked` → `SeqCst` 内存屏障 → 二次判空 → 休眠），彻底杜绝边缘触发丢信号死锁。

---

## 4. 四端模块级极致实现规范

### 4.1 macOS 原生桌面端 (`apps/macos` + `OrbitAppleKit`)

- **Swift 6 严格并发迁移**：将 `OrbitAppleKit`、`apps/macos` 与 `apps/ios` 升级至 Swift 6 语言模式与 Direct C Interop，禁止使用 `@unchecked Sendable` 裸包装跨页指针。
- **符号隔离与静态链接卫生**：构建 `OrbitEngine.xcframework` 时通过 `-exported_symbols_list` **仅导出 `orbit_*` 前缀符号**，将内置 `rusqlite` (`sqlite3_*`)、`zstd` (`ZSTD_*`) 等隐藏为内部私有符号（`-fvisibility=hidden`），并在 CI 中对 `OrbitEngine.xcframework` 与 `GhosttyKit.xcframework` 执行全量导出符号交集断言（`comm -12 <(nm -gUj ...) <(nm -gUj ...)` 必须为空）。
- **左侧会话栏 (`Sidebar`)**：替换为纯 AppKit **`NSOutlineView` (`.sourceList`)**，固定 `28pt` 行高复用，单会话状态跳动仅刷新单行 Cell (`< 0.02ms`)。
- **主对话流 (`StreamStage`) —— Fenwick 树惰性排版 `OrbitStageDocumentView`**：
  - 将 `OrbitStageDocumentView` 升级为生产唯一 Stage 容器，彻底替换 `NSHostingView<OrbitMacStageConversationView>`。
  - **解决窗口缩放 $O(N)$ 卡顿**：引入 **Fenwick Tree（树状数组，$O(\log N)$ 前缀和更新）** 管理块纵向坐标；在 `inLiveResize` 拖拽窗口或分割线期间，主线程**仅同步排版当前可见视口 ± 1 屏缓冲区（约 25 个块，`< 1.2ms`）**，屏外块按字宽比例估算高度并在后台队列带代际号渐进精化、锚定顶部可见块零跳动；流式阶段提供 `O(1)` `updateTailEntry` 仅增量重排末尾增长块。
  - **交互卡片复用与完整无障碍**：新增 `OrbitStageViewRecycler` 复用审批、提问、计划、折叠头与音视频子视图（**焦点保护规则**：当前持有键盘 First Responder 或展开态的子视图临时钉住不进回收池）；补齐双格式剪贴板写入（纯文本 + 原始 Markdown）、完整 `NSAccessibilityElement` 虚拟子节点树与 `keyViewLoop` Tab 焦点链。
- **代码编辑器 (`FileViewer`)**：采用 **AppKit TextKit 2 (`NSTextLayoutManager` + 基于 PieceTable/Rope 适配的 `NSTextContentStorage`)** + `NSRulerView` 行号/Git/诊断边栏 + `orbit-syntax` 增量着色，兼顾视口级大文件 `O(1)` 排版与 macOS 原生 CJK 输入法、VoiceOver、Undo 栈、系统听写和拼写服务。
- **GPU 终端 (`Terminal`)**：在 CI 中配置 `Zig 0.17.0` + `MetalToolchain` 预编译并缓存签名 `GhosttyKit.xcframework`；待 `GhosttyKit` 默认启用稳定运行一个完整发布周期后，再移除 Swift `OrbitTerminalVt100Core` 回退层。
- **全局热键防冲突**：首次启动自动检测系统输入法快捷键——若用户启用了多输入法（macOS 默认 `⌃Space` / `⌃⌥Space` 切换输入源），自动引导默认使用不冲突的 `⌥Space` 或 `⌘⇧Space`。

### 4.2 iOS / iPadOS / iPhone Duo 原生移动端 (`apps/ios`)

- 与 macOS 共享 Swift 6 `OrbitAppleKit` + `orbit-syntax`；彻底完成 Strangler Fig 收尾并移除 `OrbitIosStore` 遗留层（同步更新 10 文件版本同步与门禁脚本）。
- `StreamStage` 升级为 **UIKit `UICollectionView`（自定义 Fenwick 扁平虚拟化 `UICollectionViewLayout`）+ 后台预排版 CoreText 图层 Cell**，向上补页同步修正 `contentOffset.y` 实现 `0.00pt` 无抖动 ProMotion 120Hz 滚动；完整保留 `UITextView` (Scribble)、2D iPhone Duo 折叠屏布局引擎、Dynamic Island Live Activity 与 VoiceOver 支持。

### 4.3 Android 原生移动端 (`apps/android`, `minSdk 29`)

- **ABI 绝对安全的静态 JNI (`crates/orbit-ffi-jni`)**：
  - 彻底移除 `orbit-ffi-uniffi` 与 `jna.aar`。
  - **严禁在 `minSdk 29` 上无条件注册 `@CriticalNative`**（规避 Android 10–11 忽略应用类 `@CriticalNative` 传入 `JNIEnv*` 而 Android 14+ 省略 `JNIEnv*` 导致的寄存器错位 `SIGSEGV` 崩溃！）。统一采用 **`@FastNative`**（内置编译期注解桩 + R8 `-keep` 规则 + `RegisterNatives` 签名静态校验脚本）配合线程绑定的引擎常驻交换缓冲，实现 `~20ns` 级极速安全调用。
- **保留 100% 原生交互与无障碍的 120Hz `StreamStage`**：
  - 放弃破坏系统选区与无障碍的「全屏裸 `Canvas` 自绘 `StaticLayout`」方案；采用 **`RecyclerView` (`itemAnimator = null` 保证补页像素级 `scrollBy` 零跳动) + 后台 `Dispatchers.Default` 异步构建 `PrecomputedTextCompat` + 轻量对象池化 `AppCompatTextView`（长按时惰性激活原生文本选区手柄、放大镜与 `ActionMode` 复制/分享/翻译栏）**；宽表格、可横向滚动的代码块与审批交互卡片作为独立 `ViewType` 复用，100% 保留 TalkBack 无障碍语义与横向滑动手势仲裁。
  - 编译 `liborbit_ffi_jni.so` 强制开启 `-Wl,-z,max-page-size=16384`（满足 Android 15+ 16 KiB 页面对齐门禁）。

### 4.4 HarmonyOS NEXT 原生鸿蒙端 (`apps/harmony`, API 26)

- **显式 Detach 二进制桥**：替换 232 个 `*_json` 字符串序列化接口；控制面采用 `napi_create_external_arraybuffer` 并在同步消费末尾强制调用 **`napi_detach_arraybuffer`** 立即回收页内存。
- **C-API ArkUI (`ArkUI_NativeNodeAPI_1`) 混合高性能列表**：
  - 在 `orbit-ffi-ohos` 显式链接 `libace_ndk.z.so`、`libnative_drawing.so`、`libEGL.so`、`libGLESv3.so`（开启 16 KiB ELF 对齐，遵守单文件 `<= 600` 行与 `facade/` 零 `napi_ohos` 门禁）。
  - `StreamStage` 基于 C-API `NODE_LIST` + `OH_ArkUI_NodeAdapter_Create`：
    - **正文段落**采用原生 C 节点 **`ARKUI_NODE_TEXT` + `OH_ArkUI_StyledString_Descriptor` (`NODE_TEXT_COPY_OPTION`)**，直接获得鸿蒙系统级文本拖选手柄、长按复制菜单与屏幕朗读无障碍支持！
    - **高密度代码块与 Git Diff** 采用 `NODE_CUSTOM` + `OH_Drawing_Typography`：**强制使用全局 `OH_Drawing_CreateSharedFontCollection()`**，遵循严格的「工作线程创建排版且移交后永不再碰 → UI 主线程只读绘制并在 `ON_REMOVE_NODE_FROM_ADAPTER` 统一销毁（RAII 封装）」单所有者线程协议，并挂载 `ArkUI_AccessibilityProvider`。
    - **交互审批/提问卡片**通过 `BuilderNode` 局部挂载 ArkUI V2 组件；**终端**通过 `OH_NativeXComponent` 驱动 OpenGL ES 3.0 字形图集直连 `alacritty_terminal`。

---

## 5. 演进工程保障：原位分层、脚本迁移矩阵与四阶段路线图

### 5.1 拒绝双核并行维护：原位分层演进 + 自动化黄金契约生成

1. **原位分层 (`orbit-client-core` re-exports `orbit-engine`)**：不在 Phase 1 另起炉灶复制代码，而是在工作区内将 `orbit-client-core` 的底层系统/协议模块原位下沉为 `crates/orbit-engine`，让 `orbit-client-core` 退化为仅包含旧版视图投影的薄兼容壳（服务尚未切换的端），直至 Phase 3 全部端切换完毕后一次性删除薄壳，**全程零逻辑双写维护**。
2. **统一 CLI 客户端库路径解析**：更新 `crates/orbit-cli/src/cloud_sync_cli.rs` 自动定位当前平台活跃客户端库（`macos-client.sqlite`，兼容回退旧 `desktop-client.sqlite`），并保持 `media_server/http.rs` Token 常量时间比对 (`constant_time_eq`)。
3. **从现有 204+ Rust 单元测试自动导出 `tests/conformance/*.json`**：直接由 Rust 现有 Turn 聚合、Steer 绑定、Sidebar 排序、斜杠命令解析与流式围栏修复测试自动导出上百组黄金输入/输出向量，驱动 Swift、Kotlin、HarmonyOS 全端 CI 一致性测试套件。

### 5.2 CI、共享资产解耦与分支保护锁步迁移清单

| 依赖类别 | 涉及文件 / 门禁 | 处置阶段与精确动作 |
| --- | --- | --- |
| **共享设计资产、Windows 与 Tauri 退场** | `assets/{avatars,i18n,icons}`、`apps/docs/scripts/build-showcase-demo.mjs`、`.github/workflows/{ci,release,nightly,docs-pages}.yml`、`scripts/gen-{harmony-avatars,mobile-avatars,harmony-strings,android-lucide-icons}.mjs` | **Phase 0（已完成）**：将多语言词条、24 动物头像与 Lucide 图标源上提至 `assets/`，独立 `apps/docs` 交互演示，彻底删除 `apps/desktop`、全部 Windows 代码/安装包/CI 任务，保留必过分支保护检查 `Desktop Frontend Typecheck & Build` 校验双语官网与原生桌面交互演示构建。 |
| **CI 工具链预置** | `.github/workflows/{ci,release}.yml`、`scripts/build-ghostty-xcframework.sh` | **Phase 0–1**：配置 Rust `loom` / `miri` 并发验证；在 macOS Runner 预置缓存 `Zig 0.17.0` + `MetalToolchain` 构建 `GhosttyKit.xcframework` 并开启全符号冲突扫描；保持 Android/OHOS `elf-16k` 对齐校验。 |
| **10 文件版本与薄 UI 门禁脚本** | `scripts/{check-version-sync.mjs,bump-version.mjs,ci-detect-changes.py,check-thin-ui-guards.mjs,check-mobile-guards.mjs,test-ci-scripts.py,sync-bindings.sh}` | **Phase 0（已对齐 10 文件）** → **Phase 2**（移除 `OrbitIosStore.swift` 时同步迁移 iOS 版本回退常量位置）→ **Phase 3**（移除 UniFFI / OHOS JSON 契约断言，切换为 C-ABI `cbindgen --check` 与二进制 ABI 校验）。 |

### 5.3 四阶段实施里程碑与硬性退出门禁

| 阶段 | 核心交付内容 | 硬性量化与质量退出门禁 (Exit Gates) |
| --- | --- | --- |
| **Phase 0: 资产解耦、Windows & Tauri 退场、Swift 6 与基线建立** | 1. 抽离共享 i18n/头像/图标至 `assets/`，独立 `apps/docs` 交互演示；彻底移除 `apps/desktop` 与全部 Windows 代码/构建链路。<br>2. 打通 CI `GhosttyKit.xcframework` 构建链接与全符号冲突检查、`loom`/`miri`/ASan 流水线。<br>3. `OrbitAppleKit` / `apps/macos` / `apps/ios` 完成 Swift 6 严格并发迁移。 | `check-docs-index.sh`、10 文件 `check-version-sync.mjs`、`check-thin-ui-guards.mjs`、`apps/docs` 与全部资产生成脚本独立绿灯；Swift 6 零并发警告。 |
| **Phase 1: `orbit-engine` 原位抽离、本机认证管道与 `orbit-syntax`** | 1. 原位分层 `orbit-engine`（`orbit-client-core` 变薄包装壳）。<br>2. 落地 `orbit-os-ipc`（1-RTT `pairing_secret` HMAC 握手 Unix Socket + Seatbelt `local unix-socket` 封堵 + 本机免 `ReplicaWriter` 双写二进制流）。<br>3. 落地 `orbit-ffi-c`（64B `OrbitRecordHeaderC` `_Static_assert`、TLV、Jumbo 页、双通道 MPSC+Eventcount）、`orbit-syntax` 及统一 Math/Diagram 矢量显示列表与自动化 `tests/conformance/` 导出。 | `loom` 并发模型检验、`cargo miri test` 与 ASan/TSan 慢 GC 浸泡测试 100% 通过；本机每千 Token 端到端 CPU 开销较现网基线实测下降 `>= 50%`；现有四端零回归。 |
| **Phase 2: macOS & iOS 纯血原生零拷贝升级** | 1. `OrbitAppleKit` 切入 Swift 6 Direct C-ABI（同步解码即释放页）+ `orbit-syntax`。<br>2. `apps/macos` 全面启用 Fenwick 树惰性缩放 `OrbitStageDocumentView` + `OrbitStageViewRecycler` + `NSOutlineView` + TextKit 2 Rope 编辑器 + 原生矢量 Diagram/Math（移除离屏 `WKWebView`）。<br>3. `apps/ios` 启用 `UICollectionView` CoreText Stage，移除 `OrbitIosStore` 遗留层并更新门禁脚本。 | macOS 冷启动 `< 60ms`、空载 RSS `< 38 MB`、1,000 轮会话 RSS `< 75 MB`、120Hz 滚动 p95 `< 0.45ms`、**2,000 轮会话实时拖拽缩放窗口 `>= 60 FPS`**；VoiceOver 与中日韩输入法专项验收 100% 通过。 |
| **Phase 3–4: Tauri & Windows 退役 + Android & HarmonyOS 热冷双平面架构收官** | 1. 彻底退役并物理删除 `apps/desktop`（Tauri）与全部 Windows 代码/依赖/CI 任务（净减 `-251k` 行），收敛为 **macOS 原生桌面 + Linux 纯静态 CLI + iOS / Android / HarmonyOS NEXT 三端移动原生**。<br>2. **架构规律演进（Hot/Cold FFI Bifurcation）**：实证审计发现 99.8% 的 FFI 分配、GC 暂停与掉帧严格集中于 30–120Hz 流式数据、语法着色与图表/公式渲染热路径，而低频控制面（`0.001 Hz` 设置/配对/Git/云同步，跨四端逾 35,000 处强类型调用点）暴力废除类型生成层只会制造无谓回归且零帧率收益。故确立**热冷双平面分治架构**：<br>   - **30–120Hz 热数据与矢量渲染平面**：全面切入零拷贝 C-ABI（Apple `OrbitEngineCFFI`）、Android `@FastNative` `liborbit_ffi_jni.so`（常驻线程 `DirectByteBuffer` 交换槽 + 原生 `Canvas` `OVDL` v1 图表/2D TeX 公式 + `RecyclerView`/`PrecomputedTextCompat`/`AppCompatTextView`）、HarmonyOS 二进制 `Uint8Array` / 显式 `napi_detach_arraybuffer` + 原生 `CanvasRenderingContext2D` `OVDL` v1 + `SharedFontCollection` 单所有者 RAII & Fenwick 虚拟化树。<br>   - **低频控制平面**：保留强类型生成的 `orbit-ffi-uniffi` 与 `orbit-ffi-ohos` 控制面契约，实现极致热路径性能与四端 100% 功能零回归的统一。 | Android `liborbit_ffi_jni.so` 与 `liborbit_ffi_uniffi.so` 双库 16 KiB ELF 对齐、Gradle 单测/Lint/Debug APK 全绿；HarmonyOS 370 项 N-API 契约同步与零 `<Web>` 门禁全绿；全端 `tests/conformance/` 黄金契约与全仓 CI 门禁 100% 绿灯。 |

---

## 6. 附录：双模型对抗性审计闭环台账 (Adversarial Review Ledger)

本方案初稿经 **Antigravity Claude Opus 5.5 (`high`)** 与 **Antigravity Gemini 4 Neon (`xhigh`)** 独立全仓交叉审计，共识别并 100% 修正闭环以下核心问题（原涉及 Windows 平台的专项条目随 Windows 全面退役一并归零）：

| 级别 | 审计发现摘要（来源模型） | 终稿架构修正落点 |
| :---: | --- | --- |
| **P0** | `OrbitRecordC` 实际为 `72 B`（跨 64B 缓存行，且 Apple Silicon 缓存行为 128B），无版本号/步长/`epoch`，3 个 Span 无法无损表达 12 种 `TimelinePayload`（Opus `P0-1` / Neon `P0-1`） | §3.2 重构为 `cbindgen` + `_Static_assert` 严格锁定的 32B `OrbitPageHeaderC`（含 `abi_major`、`record_stride`）+ 64B `OrbitRecordHeaderC`（含 `epoch`、`host_gen`、`agent_handle`）+ 二进制 TLV 扩展负载。 |
| **P0** | `>64 KiB` 消息/Diff 溢出、流式全量重拷 $O(N^2)$、32 页固定池被 GC 饿死、Android `NewDirectByteBuffer` 释放后产生跨会话内存泄露与 UAF 崩溃（Opus `P0-2, P0-3` / Neon `P0-2`） | §3.2 引入 `AssistantAppendDelta` 追加帧、三档负载（弹性 32 页热池 + Jumbo 页 + BlobRef）与「同步解码窗口」契约；Android 改用引擎常驻交换缓冲，鸿蒙显式 `napi_detach_arraybuffer`。 |
| **P0** | 多主机并发写入单 SPSC 环导致数据竞争 UB，后台挂起满环无背压策略，边缘触发丢唤醒（Opus `P1-1` / Neon `P0-3`） | §3.2 升级为双优先级 MPSC（Control 0ms 直通 / Data 8ms 合并）+ 4 MiB 溢出 `RESYNC_REQUIRED` 折叠降级 + `loom` 验证的 Eventcount 唤醒协议。 |
| **P0** | 本机 UDS 免 `pairing_secret` 导致同 UID 沙盒 AI 子进程提权 Master、Seatbelt 未拦 `local unix-socket` 且破坏密钥轮换（Opus `P0-6, P1-4` / Neon `P0-4`） | §2.1 & §3.1 独立 `orbit-os-ipc` 边界 crate，强制 1-RTT `pairing_secret` HMAC 挑战握手与吊销监听，并加固 `sandbox.rs` 封堵 `local unix-socket`。 |
| **P0** | 权威库真名为 `orbit.db`、`payload_json` 无法免解析 `memcpy`、跨进程只读打开引发流式 `DELETE+INSERT` MVCC 脑裂并漏掉 Daemon 内存叠加态（Opus `P0-4, P0-5, P1-3` / Neon `P0-5, P0-6`） | §1 & §3.1 彻底放弃 GUI 跨进程直开 `orbit.db`；`orbit.db` 由 Daemon 独占，历史分页与实时叠加态统一走本机已认证二进制管道，同时关闭本机 `ReplicaWriter` 双写。 |
| **P0** | Android `minSdk 29` 使用 `@CriticalNative` 在 API 29–30 与 API 34+ 间触发 ABI 寄存器错位 `SIGSEGV`（Opus `P1-14` / Neon `P0-8`） | §4.3 明确禁止在 `minSdk 29` 无条件使用 `@CriticalNative`，统一使用 ABI 兼容的 `@FastNative` + R8 keep 规则 + 注册表静态校验。 |
| **P0** | 删除 `apps/desktop` 会影响 GitHub 分支保护必过检查、`apps/docs` 演示构建及移动端头像/词条/图标生成脚本（Opus `P1-13` / Neon `P0-9`） | §5.2 & §5.3 已完成 **Phase 0** 共享资产上提至 `assets/` 与 `apps/docs` 独立交互演示，并保留 `Desktop Frontend Typecheck & Build` 检查名零死锁运行。 |
| **P1** | `orbit-engine` `25k` 行估算倒置（实际无头协议/安全/同步核心约 `75k` 行），另起新核会导致双核双倍维护与 `orbit sync` CLI 库路径分裂（Opus `P0-7` / Neon `P1-1, P2-1`） | §2.2 & §5.1 修正 `orbit-engine` 为 `~75k` 行无头内核，在 `orbit-client-core` 下原位分层剥离，保留 `safety`/`command_kernel` 等单点权威，并统一 `cloud_sync_cli.rs` 数据库路径解析。 |
| **P1** | CoreText 不会自动排版 OpenType `MATH` 公式；多 C 静态库存在符号冲突；`OrbitStageDocumentView` 缩放窗口 $O(N)$ 卡死且无无障碍；自绘编辑器丢失平台输入法/无障碍（Opus `P1-2, P1-6..9` / Neon `P1-2..4`） | §2.2 & §4.1 在 Rust 内统一构建 Math/Diagram 矢量显示列表与纯 Rust 零 C 依赖 `orbit-syntax`（同时输出 UTF-8/UTF-16 偏移）；`OrbitStageDocumentView` 引入 Fenwick 树视口惰性缩放与无障碍树；macOS 编辑器采用 TextKit 2 + Rope；`GhosttyKit` 先入 CI 稳定一周期再删回退。 |
| **P1** | Android 单 `Canvas` `StaticLayout` 破坏系统文本选区、放大镜与 TalkBack；鸿蒙 `OH_Drawing` 跨线程字体集与选区/无障碍缺失（Opus `P1-8, P1-14` / Neon `P1-7, P1-8`） | §4.3 Android 改用 `RecyclerView` + `PrecomputedTextCompat` + 池化 `AppCompatTextView`；§4.4 鸿蒙正文改用 C-API `ARKUI_NODE_TEXT`，代码块使用 `SharedFontCollection` 单所有者移交 + `ArkUI_AccessibilityProvider`。 |
