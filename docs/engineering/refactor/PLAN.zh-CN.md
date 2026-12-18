# Orbit 全量重构规划

审阅稿 · 2026-12-15 · 分支 `refactor/orbit-slimdown` · 基线 `origin/main` @ `d5fd60e97e0a23ad680244d1f1d52ec9d79c30c0`（v0.15.25）

本页保留实施前的计划与线索。当前代码、已修复问题和验证结果见 [阶段交接](HANDOFF.zh-CN.md) 与 [审阅台账](PROGRESS.zh-CN.md)。

## 1. 目标与约束

保留 Orbit 在各平台已有的界面、交互和端到端能力，减少重复实现与重复计算。让维护者能沿着一个操作快速找到入口、状态所有者、持久化边界、平台回调和恢复路径。用同环境数据验收响应速度、内存、耗电和发布产物体积。

- **UI 与操作等价。** 保留文案、布局、主题、动效、焦点、键盘和手势、滚动锚点、弹窗顺序、无障碍语义及字号缩放。分别比对正常、空白、加载、失败、离线和恢复状态，以及各平台现有差异。
- **功能与数据等价。** 保留默认值、入口、通知、权限结果、事件顺序、失败与重试、离线数据和升级兼容性。CLI 参数、退出码、JSON 输出，Wire/IPC/FFI/插件契约和已有数据库、偏好、草稿、绑定也是兼容面。
- **核心架构。** 保持静态 `orbit` 单二进制、`shim` 独立存活、`(host_id, agent_id)` 与主机游标隔离、回环默认与盲中继边界、端到端加密、原生客户端的薄 UI 分工。共用的业务规则归已有 Rust Core，平台负责渲染、生命周期、权限、交互及系统集成。见 [架构总览](../../../ARCHITECTURE.md)、[工程约束](../../../AGENTS.md)、[客户端契约](../../architecture/client-bridge.md)。
- **可读性。** 优先让类型表达范围和合法状态，让事务、锁、任务取消与错误传播在调用处可追踪。抽取前对照同类调用者与失败语义。按职责拆分高耦合模块，复用行为相同的逻辑，删去已证明无入口的实现。名字、注释、类型与必要的测试都保留应有的信息密度。

## 2. 基线盘点与首批线索

基线包含 **1,751 个 Git 跟踪文件**，其中 1,696 个文本文件共 **1,400,817 行**，55 个二进制文件。统计为物理行，含空行与注释。下表的路径口径供阅读排期使用，实施时再标出内联测试、生成资源、锁文件和数据夹具，建立可复算的手写运行时代码口径。各文件的 blob、行数、字节数和归属见 [基线文件清单](baseline.json)。

| 初始归类 | 文件数 | 物理行数 |
| --- | ---: | ---: |
| 源码及脚本，含源码内联测试 | 1,009 | 982,426 |
| 由路径识别的测试与 Smoke | 147 | 219,118 |
| 由路径或标识识别的生成源码 | 9 | 82,874 |
| 其他文本，包括配置、生成资源、锁文件、资料和夹具 | 531 | 116,399 |

- **客户端核心。** `handle_inbound_wire_for_gen` 横跨连接代际校验、状态修改、副本写入排队与通知派发。先用用例固定锁内外边界和副作用顺序，再逐事件族整理。Stage 的增量更新、历史头部拼接、重置和 WASM 投影有不同的执行路径，适合用同一事件录制对照输出。见 [入站处理](../../../crates/orbit-client-core/src/app_core/inbound.rs)、[Stage 缓存](../../../crates/orbit-client-core/src/app_core/stage_cache.rs)、WASM Host（`crates/orbit-client-wasm/src/host.rs`，已退役）。
- **移动端 Store。** HarmonyOS、iOS、Android 三个主 Store 分别约 16.9k、11.6k、8.0k 行。iOS 已有 Stage 流状态模块，HarmonyOS 已有 `OrbitStageStore` 等子 Store，Android 已有 reducer。先沿现有职责检查状态写入、订阅与生命周期，核对仍有多个所有者的状态。见 [HarmonyOS Store](../../../apps/harmony/entry/src/main/ets/model/OrbitHarmonyStore.ets)、[iOS Store](../../../apps/ios/Sources/Store/OrbitIosStore.swift)、[Android Store](../../../apps/android/app/src/main/java/dev/orbit/android/store/OrbitAndroidStore.kt)。
- **媒体。** HTTP Range 播放与远程下载各维护一套分块调度，下载分支还会复制缓存命中的块。可先验证分块获取与字节所有权能否共用，保持两条路径各自的 HTTP 响应、取消、错误和原子落盘行为。见 [媒体服务](../../../crates/orbit-client-core/src/media_server.rs)。
- **运行时。** Claude/Codex 大文件包含大量内联测试，Provider 已共用 `ActorRuntimeCore`。Daemon 的 prompt 投递、回执和 cold reattach 涉及跨进程持久化，重构前按状态和故障窗口建立对照用例。见 [Provider 公用运行时](../../../crates/orbit-providers/src/driver/actor_common.rs)、[Prompt 投递](../../../crates/orbit-daemon/src/manager/prompt_delivery.rs)。
- **待复测。** `ReplicaWriteOp::ReplaceTimeline` 当前忽略替换结果后仍执行元数据写入。用合成数据模拟写入失败，观察恢复后的事件、查询索引与游标是否一致，确认后独立修复。Nightly 跨环境压力测试标记了 `#[ignore]`，工作流的命令缺少显式执行它的参数。基线用定向命令运行，记录实际用例数并核对使用的二进制。见 [副本写入器](../../../crates/orbit-client-core/src/app_core/replica_writer.rs)、[压力用例](../../../crates/orbit-cli/tests/e2e_stress_cross_env.rs)、[Nightly 配置](../../../.github/workflows/nightly.yml)。

## 3. 逐行审阅与进度记录

固定基线文件清单。先画出模块依赖和用户操作的完整链路，再按模块分批逐行阅读，每批读完相关边界、调用者与测试再修改。`rg`、调用图和覆盖率用于定位与核验。Goal 执行期间记录阅读台账，便于跨会话续读。

1. 从清单派生台账。每条记录含基线 SHA、文件、Git blob、已读起止行、归属模块和状态。大文件按完整职责或代码块拆段，每段记录负责人、输入输出、边界条件、依赖的契约及需要验证的问题。支持 `待读`、`阅读中`、`已读`、`待复核` 状态。
2. 覆盖所有仓库跟踪的源码、测试、构建和发布脚本、运行时配置与模板。内联测试、SQL 迁移、条件编译、旧版兼容路径、生成的 Rust/Swift/Kotlin/TS/C 代码同样逐行读。生成代码同时追到输入、生成器和输出校验。锁文件、长数据夹具和二进制资源按依赖图、结构化记录、来源或生成校验覆盖。嵌入其中的代码按源码审阅。
3. 对每个基线代码文件核对已读区间的并集是否覆盖第 1 行到最后一行，处理重命名、删除和代码移动的归属。在最终提交重新阅读全部新增与修改行及受影响调用边界。批次收尾报告 `已读 / 应读` 的文件数和行数、待复核项、保留/合并/修复/删除理由及关联证据。
4. 判断代码能否删时检查源码引用、IPC/FFI 注册、CLI/插件入口、动态加载、各平台与 feature flag、旧数据和运行时配置。发现行为缺陷时记录用户影响与复现条件，先补能失败的测试，再以独立提交修复。与冻结的 UI 或公开契约有冲突的修复单独列出供审阅。

建议台账目录与本稿同路径。只有读到代码并理解其在调用链中的作用才登记区间。当前文件清单记录的是基线范围，逐行阅读进度从执行阶段开始登记。

## 4. 端到端行为矩阵

按“入口 → 权威状态 → 持久化或派发 → 投影 → 用户可见结果”建立用例。先从 CLI 帮助、工具/路由注册、FFI/IPC、客户端入口和已有测试反推功能清单，再补齐下表。每个用例标明已支持的平台、失败路径、验证方式和基线证据，平台能力按各自的现状验收。

| 行为域 | 必须覆盖的路径 |
| --- | --- |
| 主机与传输 | 两台主机包含同名会话时的数据与操作隔离，配对、直连/SSH/Relay、断线重连、代际切换、旧 daemon 能力降级 |
| 会话与输入 | 创建、分叉、归档/恢复、历史搜索/导出、附件、草稿与跨设备同步，排队/改序/取消、运行中 `Steer`、停止和 `Rewind` |
| Stage/Sidebar | 首屏尾部、向上补页时尾部继续流式更新、合并/重置与滚动锚点、目录与提纲、个人代理、原生子代理与 Crew、切主机后拒收上一代响应 |
| 审批与计划 | 权限申请、提问、审批/拒绝/超时，计划、占用率与额度，各端 Decision Dock、横幅与状态顺序 |
| 工具与媒体 | 多终端槽、断线重绑、文件读写/大文件预览、Git diff 与暂存、LSP、图片/音视频/PDF、Range/缓存/下载、预览路由与外链 |
| 编排与工作区 | `/goal`、`/btw`、子代理/Peer、等待/取消/完成通知、定时器与自动化、Worktree 双向交接、`BOARD.md` CAS、历史 `@handle`、冲突处理 |
| Provider 与后台能力 | Codex/Claude/Antigravity/Pi/ACP，模型与账号切换、失效回退、进程重接、记忆、IM、推送、语音、FIM、PR Patrol、插件与扩展 |
| 账号与安全 | OAuth/Cloud Sync、偏好合并、凭据与本机存储保护、权限和授权边界、沙箱与审计 |
| 部署与外部兼容 | CLI 子命令、安装/升级/服务启停、混合版本与回滚、Windows/macOS/Linux 包、移动包、Web/PWA 和双语站点演示 |

UI 验收在同一平台、构建方式、系统字体、缩放、语言与屏幕配置下采集前后对照。覆盖明暗模式、窗口大小、减少动态效果及 `en` / `zh-CN` / `ja`。稳定画面比较像素和元素位置，动态数据使用固定夹具或仅遮罩时间等确实非确定的区域。对焦点恢复、键盘/手势、拖拽/调整尺寸、历史翻页与滚动、选中态、对话框叠层及无障碍树补操作断言。Desktop/Web 共享 React 时分别验证 Tauri 路径和浏览器路径。现有规范见 [设计与动效](../../design/README.md)、[桌面设计系统](../../design/desktop-design-system.md)、[Side Panel](../../design/side-panel.md)。

## 5. 实施顺序

每批包含一组可单独验证和回滚的变更。用既有单测和 E2E 固定行为，针对覆盖空白补少量对照用例。先证明等价，再提交以数据支持的性能调整。每批记下受影响入口、已读区间和实际运行的验证。

### 模块划分与文件组织

按职责、状态所有权和调用边界拆文件。模块入口负责接线，子模块负责完整的一类行为。沿用现有公开入口和类型导出，优先缩小内部可见性。四位数的手写文件优先检查，行数只用于定位问题，拆分位置由共同变化的逻辑和依赖方向决定。

| 现有集中点 | 拆分与收敛方向 |
| --- | --- |
| `orbit-client-core` 的 `media_server.rs` | 入口持有服务和访问凭据，子模块按 HTTP、缓存、远端读取、下载组织。Range 播放与下载共用分块读取和有序并发逻辑，调用端负责各自的响应、错误与落盘。 |
| `app_core/inbound.rs`、`app_core/stage_cache.rs` | 入站入口保有 host/generation 校验和事件分发，按会话事件、Git/工作区、连接/主机拆处理逻辑。舞台投影、订阅分页、搜索导出各有明确归属，将可复用的投影放回已有 `stage` 模块。写锁内完成内存更新，按现有顺序在锁外入队、发通知。 |
| `orbit-daemon/manager/prompt_delivery.rs`、Provider 的 `claude.rs` / `codex.rs` | 投递代码围绕队列、请求准备、结果提交与恢复组织。Provider 分离驱动生命周期、协议事件解码和配置，重用已有 `driver/actor_common.rs`。先保留各 Provider 独有行为，逐个清理重复。 |
| Desktop 的 `state/slices`、`orbit-store.ts`、`lib/ipc/types.ts` | Stage 按流与分页、草稿与附件、提交与队列组织，Workspace/Fleet 沿同一方法梳理。Store 保有注册与跨域调度。IPC 类型按契约所属功能分组，保留稳定导出并检查 Tauri 与 Web mock 对齐。 |
| `OrbitIosStore.swift`、`OrbitAndroidStore.kt`、`OrbitHarmonyStore.ets` | 先围绕已有 Stage、Composer、Fleet 状态文件与 reducer 整理方法；明确每个可变状态的唯一写入归属。应用入口处理平台生命周期和桥接，功能模块负责状态更新。 |
| `app_core/tests.rs`、`fast_mode_orchestrator_tests/part*.rs` 及 Provider 内联测试 | 按行为场景组织测试文件，比如分页、投递、恢复与权限。用现有 fixture 或按真实重复提取辅助函数，检查拆分前后测试发现数量。 |

每组改动先核对调用方和同类实现。能直接读懂的小函数、小文件移动和命名清理，走现有检查与邻近测试。共享状态、并发、持久化、协议和可观察行为变更补针对性回归测试。性能热点先确认实际开销再优化，保持模块之间的依赖方向清晰。

每批改动验证后提交到重构分支，拉取并合并 `origin/main`。准备改动冲突概率较高的目录前也先检查上游。合并后按受影响范围复验，并在审阅台账中记录上游提交以及新增或改动的文件，纳入后续逐行覆盖。

### 0. 固定行为与性能基线

建立安静的基线工作树、独立的临时 `ORBIT_HOME`、可重放事件录制、旧数据迁移样本和截图。记录工具链、编译配置、目标平台、设备和测试命令。先执行静态检查、全量构建/测试与重点工作流，确认失败和跳过项在基线是否已存在。基线与候选共享输入和负载。媒体试点先完成 Byte Range、变更中的远端文件、取消、旧 daemon 回退与下载行为的对照。

### 1. 媒体与文件链路试点

阅读 Core、daemon、协议、各桥接和 UI 的完整读写链路。先尝试合并媒体块获取与缓存命中处理，以现有类型传递字节所有权，保留有界并发、稳定输出顺序、缓存预算、旧版本回退和响应语义。以常见尺寸与大文件、冷热缓存、完整和部分请求、并发播放/下载验证首字节延迟、吞吐、峰值内存及文件校验一致性。这个试点同时验证用例、测量与回滚流程是否适合推广。

### 2. Rust 客户端数据流

原生客户端接收入站消息后更新作用域内的内存状态。SQLite 异步写入负责离线恢复，界面按通知拉取新 revision。用例分别核对写入排队与提交、连接代际、连续游标、通知和跟进请求，保留每个动作的先后约束。

```mermaid
flowchart LR
    wire["WireMessage"] --> state["校验连接代际并更新主机状态"]
    state --> replica["异步写入 SQLite 副本"]
    state --> notify["按作用域发出 CoreNotification"]
    notify --> pull["客户端按 revision 拉取投影"]
    pull --> ui["Stage / Sidebar"]
```

逐个事件族整理锁内状态转移和锁外副作用。沿 `stage_cache.rs`、`stage/`、`sidebar.rs` 和 WASM Host 对照相同输入的公共投影，核对流式尾部、头部插入、辅助 revision、分支替换和恢复快照。用基线数据定位重复快照、锁竞争、序列化、全量扫描及多发通知，逐项验证缓存上界和退出释放。依次覆盖 composer/outbox、搜索、Git、工具、终端、Fleet、Cloud Sync。首批关注两主机同名会话、活跃流中翻页、SQLite 写入失败后的回补。

### 3. 桥接层、Desktop/Web 与三个移动端

按 Stage/Sidebar、Composer、侧栏工具、Settings 的垂直链路推进。核对 Tauri、WASM、UniFFI、N-API 的请求、结果、订阅状态与错误映射，使用现有类型及工具做契约对照。合并确实等价的映射或 reducer，保留平台原生导航、事务/调度边界和缓存策略。检查 Desktop `useOrbitSelector` 引用稳定性、iOS 主线程 FFI、Android `StateFlow` 更新面、HarmonyOS `@Trace` 粒度与异步请求 guard。优先整理各 Store 内多个写点、重复刷新和未释放订阅，针对相同事件复用已有投影。每个跨端改动同时检查主 Stage、Peer/Subagent、侧栏和设置的同类入口。由仓库脚本校验或再生绑定、资源和 mock。

### 4. Host Runtime、Provider、Store 与编排

以明确的过程逐个梳理 `orbit-cli`、`orbit-daemon`、`orbit-providers`、`orbit-shim` 和 `orbit-store` 的职责。优先使用现有 Provider `driver/*` 公共原语和 `OrbitStore` 事务接口，找出相同的状态转移及查询。依次检查 prompt 发送/排队/steer、回执/settlement、断点重接和 shim/PTY、权限和工具、Workspace/Peer/Goal 调度。保留各 Provider 协议、进程语义、权限决策、账本及幂等边界。用真实 daemon 和可控的测试 Provider 比较崩溃恢复、重复投递、游标缺口、数据库部分失败及冷热重启。混合版本验证包括新客户端对旧 daemon、旧客户端对新 daemon，以及新 daemon 重接仍在运行的旧 shim。

### 5. 其余模块、构建与发布产物

逐项读完 Relay/加密、网络边界、浏览器集成、通知/IM/语音、插件/技能、站点、示例、资源生成器、安装器和发布工作流。检查 Cargo/JS/原生依赖启用原因、重复依赖、按需加载与发布静态资源，按真实产物和目标平台选取项目。有可验证收益再调整 feature、打包或资源生成。安装器、服务、普通用户入口和受支持目标的包验证提供回归证据。契约、架构或质量检查变化同批更新权威文档及索引，遵守现有工作流。见 [发布流程](../../engineering/release-workflow.md)、[部署](../../../deploy/README.md)、[签名说明](../../engineering/release-signing.md)。

### 6. 全量复验与交付

核对基线阅读覆盖与最终 diff，按行为矩阵贯通 Desktop、Web、iOS、Android、HarmonyOS、Host CLI 与实际 daemon，补实机能耗和发布包对照。每个域标明仍需平台或设备验证的条目与证据状态。分支保留独立可回滚的提交，适合独立合并的改动按 PR-first 流程进入 `main`。合并门槛以 PR 的六项必需检查及触及的平台检查为准。

## 6. 性能与减重验收

前后使用相同的 release 配置、架构、设备/Runner、录制、主机数、网络条件与数据规模。分别采集冷启动、预热和稳态样本。控制电源模式、屏幕亮度、刷新率和温度，交替测试基线和候选以估计波动。针对尾延迟报告样本数、p50/p95/p99 与原始数据。

| 场景 | 观察指标 |
| --- | --- |
| 冷启动、离线打开、恢复前台、多主机重连 | 可交互时间、首屏/首个增量、连接延迟、CPU 时间、唤醒与网络请求数 |
| 对话流式输出、长历史分页、频繁切换、多会话并发 | 事件到像素延迟、帧时间、掉帧、Stage reset 次数、每条通知的 FFI/IPC 字节、队列深度、主要分配、RSS/PSS 峰值 |
| 编辑/Git/终端、多媒体与索引 | 操作和首字节延迟、吞吐、请求数与传输量、锁持有时间、SQLite 事务/fsync、缓存占用、命中和关闭后的释放 |
| 前台闲置、后台、断网循环、长时运行 | 单位时间 CPU 与 OS 唤醒、轮询/定时器数、磁盘写入及稳定期内存斜率。支持的平台记录能量或系统能耗指标 |
| 生产构建与发布包 | CLI/daemon 单二进制、Desktop 包与首屏/总 JS、WASM、移动安装包及原生库体积。同架构比较原始与压缩体积，确认功能和目标覆盖一致 |

复用 Desktop Store 测试和 CDP Smoke、iOS Chaos UI 严格门槛、HarmonyOS 的 `stream-500` 回放与真机性能报告、CLI 压测用例。可拆出稳定的测试输入和计数指标时，优先加到已有测试。能耗结论来自实机数据，CPU、唤醒、网络与 I/O 计数用于解释原因。见 [测试与 CI](../../engineering/testing-and-ci.md)、[iOS 压测](../../../apps/ios/UITests/OrbitMobileChaosUITests.swift)、[HarmonyOS 性能报告脚本](../../../apps/harmony/scripts/perf/report.mjs)。

验收建议采用仓库已有绝对门槛和实测波动范围。严格检查零功能回归、缓存/队列有界及停用后释放。对可重复且超出基线波动的性能退化继续定位，优化项以对应场景的可重复改善验收。每批报告手写运行时代码净增减、删除的重复决策和状态所有者数量、测试与生成物变化、包体积和依赖变化。第一轮对照完成后给出各域减重目标，再用同一口径结算整体收益。

## 7. 验证命令与交付物

本轮已通过文档索引、版本同步、Desktop guard 和 Mobile guard 四项静态检查。完整运行态基线、视觉比对、设备能耗和逐行审阅属于实施阶段的交付。后续优先按仓库各级 `AGENTS.md` 与 `docs/README.md` 的路由读取对应文档，实际流水线命令以同一 SHA 的配置为准。

- **通用 Rust。** `cargo fmt --all -- --check`、`cargo clippy --workspace --all-targets -- -D warnings`、`TMPDIR=/tmp cargo test --workspace -- --test-threads=4`、临时 `ORBIT_HOME` 下运行 `cargo run -p orbit-cli -- doctor`。覆盖现有四组 E2E，按领域补真实 daemon 测试。跨环境压力测试用 `ORBIT_STRESS_BIN` 指定本次构建的 release 二进制，执行 `TMPDIR=/tmp cargo test -p orbit-cli --test e2e_stress_cross_env -- --ignored --nocapture`。保存实际二进制与测试通过、失败、跳过和执行数。
- **Desktop。** Desktop `npx tsc -p tsconfig.app.json --noEmit`、`npm test`、`npm run build`、`npm run test:smoke`，独立执行 Tauri manifest 的 `fmt` / `clippy` / `test`（`apps/web` 与 `orbit-client-wasm` 已在 Apple Native Phase 0 退役）。共用桌面代码时顺手核对 docs demo 的构建路径。
- **桥接与资源。** `bash scripts/sync-bindings.sh --check`、`bash scripts/check-ohos-dts-sync.sh --print-count`、`cargo run -p orbit-ffi-ohos --bin export_dto_fixtures -- --check`、`node scripts/check-harmony-dto-contract.mjs`，以及现有图标、翻译与资源生成校验。校对注册名、参数/返回值、缺省值、顺序、回调、权限及错误映射。
- **原生平台与发布。** iOS XCFramework、LogicTests、模拟器 Smoke 和严格 Chaos。Android 双 ABI JNI、`testDebugUnitTest`、`lintDebug`、`assembleDebug`。HarmonyOS host `stage_replay`、两种 HAP 构建、真机 Hypium/Smoke/性能脚本。Linux、macOS、Windows 的实际发布产物通过相应 artifact 检查。使用适合的平台 Runner 与设备，按证据区分编译、模拟器和真机结果。见 [各平台规则](../../README.md)、[测试与 CI](../../engineering/testing-and-ci.md)。

每个可审阅批次附提交、受影响的行为用例、基线与候选证据、缺陷修复、未决验证和回滚点。最后交付全量阅读台账、端到端行为矩阵、平台验证记录、性能/能耗与体积前后对照，以及每个保留或移除实现的关键判断。Goal 的完成条件是覆盖全部代码、已有能力和外观通过对照、适用检查实际执行，以及已落地的性能与瘦身收益可以复算。
