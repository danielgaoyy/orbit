# Orbit 重构进度

## 基线与同步

- `refactor/orbit-slimdown` 起点为 `d5fd60e97e0a23ad680244d1f1d52ec9d79c30c0`。文件与 blob 清单见同目录 `baseline.json`。
- `1735c58d` 合并 `origin/main` 的 `2d93ee05`，无冲突。相对基线新增 `apps/desktop/src/state/stage-history.test.ts`，并修改 11 个文件。增量范围使用 `git diff --name-only 1735c58d^1 1735c58d` 获取，桌面 Stage 与分页代码按合并版本审阅。
- `7ca303eb` 批次重新拉取并合并 `origin/main`。远程主线仍为 `2d93ee05`，已包含在重构分支。
- 收尾提交为 `f478118b6c9bbc80d2133c1a9e0f34d2f253e7e4`，推送前再次确认分支包含 `origin/main` 的 `2d93ee055f5de076eb21d07d651700eafc9261e9`。接手入口见 [阶段交接](HANDOFF.zh-CN.md)。

## 逐行审阅

| 基线及文件 | Blob | 行 | 状态、边界与证据 |
| --- | --- | --- | --- |
| `d5fd60e9:crates/orbit-client-core/src/media_server.rs` | `b3a5febf2af568c86266d9f997274f2c488ed115` | 1–1972 | 已读。入口与票据、HTTP Range、缓存、远端 RPC、下载和测试。`954c0121` 拆分文件并统一远端有序读，`c3f8bc88` 收敛 HTTP Range 响应和整文件缓存，`8ce1797e` 覆盖真实远程路径。 |
| `d5fd60e9:crates/orbit-client-core/src/app_core/replica_writer.rs` | `d89fe1ef86bc1e20689d366d81b202cc177addbe` | 1–433 | 已读。`bc880a8b` 保留批次容量。`dfebcb4c` 修复了 `ReplaceTimeline` 写入失败后元数据被覆盖的问题，新增回归测试。 |
| `d5fd60e9:crates/orbit-client-core/src/app_core/inbound.rs` | `ec6c8a0cc469cee925e9ea745ee9aafe5e80108a` | 1–5089 | 已读。`c1870dd6` 迁出预览生命周期，`ff9ecbd5` 迁出二进制帧，`92d976c4` 迁出类型化单次回复并保留 generation 校验。`d805a432` 和 `1fb86d9a` 迁出 Git 状态、diff、mutation 与切换分支回包，复用 diff 缓存失效和状态路径归一化，按原顺序在锁外补发 diff、状态与通知。主分发文件从 5,089 行降至 3,084 行。接手后补齐通用错误、实时分发和锁外效果，区间见下。 |
| `d5fd60e9:crates/orbit-client-core/src/app_core/workspace_ops.rs` | `23d3394674880ba0892164fcde75aa4b0e7d4349` | 1706–2024 | 部分已读。`c1870dd6` 迁出预览监听和关闭入口；调用签名与所属 `OrbitAppCore` 保持。 |
| `d5fd60e9:crates/orbit-client-core/src/app_core/stage_cache.rs` | `a0172de0b65de8439c06efcedc8c9dd94e54a0c1` | 1–3861 | 已读。`e2f5c203` 迁出对话搜索和完整历史导出，`97f5bc14` 迁出来源受限的副本读取、订阅、重连补拉、预热、分页和缺口看门狗。Stage 缓存从 3,861 行降至 2,726 行。 |
| `d5fd60e9:crates/orbit-store/src/client_replica.rs` | `3ac9b429d92dbbcf30dd6c9784b69f66228b2c0b` | 616–692、716–735 | 部分已读。`dfebcb4c` 把替换事件、FTS 和游标元数据放进同一 SQLite 事务，复用原替换逻辑，无数据库迁移。 |
| `d5fd60e9:crates/orbit-providers/src/codex.rs` | `5c517cc9423e85ec908702467180818855d795c3` | 1–33、2920–3121、3706–3751、6224–6327、8383–8466 | 部分已读。`3d6a7a0d` 迁出累计用量、上下文占用投影与两项单元测试，保留 actor 的通知顺序和历史回放过滤。 |
| `d5fd60e9:crates/orbit-providers/src/claude.rs` | `2686d565d2e3fdd0e4cdbded1b505cfe478dbec1` | 1–42、723–750、1140–1169、1260–1353、2865–2948、3310–3382、3688–3724、3900–4211、4244–4357、9272–9369 | 部分已读。`7ca303eb` 将逐步用量状态集中到 `ClaudeStepUsage`，每条有效帧按新增量更新四个计数，保留消息去重、逐字段最大值、饱和相加和重连时的挂起与恢复。结果模型累计和其它状态机仍待审阅。 |
| `d5fd60e9:crates/orbit-daemon/src/manager/prompt_delivery.rs` | `d3b57f36bd78374c94df26572962bd05f449eb75` | 132–207、4369–4796 | 部分已读。`f478118b` 迁出交接历史、路径规则、首轮记忆（含 Hermes）和工作区上下文。两段代码迁移前后逐字一致。投递、回执、恢复路径仍待逐行审阅。 |

## 验证

- 原始媒体模块 6 项测试通过。拆分后加跑本机 HTTP 206 与错误票据用例，7 项通过。合并分块管线后补缓存顺序和共用数据缓冲回归测试。
- `orbit-client-core` 全量 386 项通过，1 项由项目忽略。测试进程软文件描述符上限提升到 4096，系统默认 256 对全量测试不足。客户端核心 Clippy 和 Rust workspace 格式检查通过。
- 合并后桌面分页与历史加载 10 项通过。媒体新增本机 HEAD、416 和真实 daemon 跨 3 块的 Range 测试。真实 daemon 集成套件 6 项全过。
- 预览迁移后全量客户端通过，移除无用导入后重新运行 workspace 格式、客户端核心 Clippy 及 3 项预览测试，全部通过。
- 终端迁移后 15 项测试通过，搜索迁移后 4 项测试通过。RPC 回复、搜索和导出迁移后客户端全量 386 项通过、1 项忽略，Clippy 与 workspace 格式检查通过。
- Stage 同步和 Git 回包迁移后客户端全量各为 386 项通过、1 项忽略，客户端 Clippy 与 workspace 格式检查通过。
- 副本替换故障回归在修复前失败（旧事件仍在，游标由 4 错写成 1），修复后通过。`orbit-client-core` 全量 387 项通过、1 项忽略，`orbit-store` 全量 121 项通过。两包 Clippy 和 workspace 格式检查通过。
- Codex 用量迁移后，指定仓库验证使用的 `TMPDIR=/tmp`，Provider 全量 289 项通过，1 项文档测试由项目忽略。macOS 默认临时目录过长时，首次运行的 23 项 mock shim 用例无法通过，使用短路径后全部通过。Provider Clippy 和 workspace 格式检查通过。
- Claude 逐步用量改为增量后，Provider 全量 290 项通过，1 项文档测试由项目忽略。更新的去重用例包含旧帧重到、增量累加和新轮重置，原成本归属断言独立保留。Provider Clippy 和 workspace 格式检查通过。尚未测量本项的实机用量处理时延或总功耗。
- 桌面全量测试在本机 Node 26.13.1 并行执行时遇到 Vite 优化缓存目录重命名冲突（`ENOTEMPTY`）。用同一 Node 版本按 `--test-concurrency=1` 串行运行所有 `src/**/*.test.ts`，退出码为 0。CI 使用 Node 22，本机本轮使用 Node 26，尚未复现 CI 配置。
- Daemon 上下文拆分后，`orbit-daemon --lib manager::tests` 122 项通过，527 项被过滤。Daemon 严格 Clippy、workspace 格式检查和 `git diff --check` 均通过。
- 在 `7ca303eb` 启动的 Rust workspace 全量测试中，daemon 649 项、Core 387 项、Harmony Rust facade 集成 6 项均通过。Provider 中 `pi_auto_compaction_events_emit_live_and_completed_notices` 有一次启动超时，导致整轮提前退出。该用例单独重跑通过，随后以 `f478118b` 重跑 Provider 全套 290 项通过，1 项文档测试忽略。
- 继续按范围读取入站主分发、舞台数据流及调用路径。性能与功耗对照、平台全量验证留在后续阶段。

## 接手批次一 · 会话摘要与时间线

Codex 在独立 worktree 检出 `f68f6e4c`。按 `git ls-tree -rzl d5fd60e9` 复核清单的 1,751 条记录。重新 fetch 后主线仍为 `2d93ee05`，已包含在分支内。对照 `git diff -U0 d5fd60e9 f68f6e4c` 及原文，补齐基线 inbound 的 316–348、566–2126、3632–3863、3880–4965、5069–5089 和 stage_cache 的 1–286、511–687、739–2673、3217–3230、3547–3861。两文件基线 2/2、8,950/8,950 行，交接版本 2/2、5,810/5,810 行。下表前两项已读，其余只计列明的区间。未读部分继续保留。

| 文件（`f68f6e4c`） | Blob | 实读行 | 边界 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/inbound.rs` | `0d056f3d3247824f87cf14eba2739c555c59d044` | 1–3084 | 代际、单次回复、全量摘要与实时帧、错误清理、持久化排队及通知 |
| `crates/orbit-client-core/src/app_core/stage_cache.rs` | `c46d415432c8f236f5d1fa706cc0c8d532619a1d` | 1–2726 | 投影重建、复用、增量与页首拼接、子代理。相关测试位于 tests.rs |
| `crates/orbit-client-core/src/app_core/state.rs` | `5bc9ef51d6acf7df8c564f2d7845fef1ce59a8dc` | 508–704、1000–1080、1610–1702、2147–2178 | 时间线最大序号在构造、折叠、移除、保留本地事件和补页时的更新 |
| `crates/orbit-client-core/src/viewmodel.rs` | `d5f3d3bbdec80cd541daacee5005cac0ae821161` | 1150–1575 | 事件折叠与序号保留 |
| `crates/orbit-client-core/src/app_core/transport.rs` | `58b418febdc910838be25bb9a2c2fb94a01eda36` | 502–714、1295–1328 | 连接切换、代际与追平标记 |
| `crates/orbit-client-core/src/app_core/timeline_sync.rs` | `60c0a919d3a8516746bd483553e9cc0bf30417b1` | 1–187 | 按来源取副本与订阅起点 |
| `crates/orbit-client-core/src/app_core/replica_writer.rs` | `eba28f1286d36f128feca33640a60f2a5faeef26` | 90–160、179–264、300–400 | 异步队列与写入边界 |
| `crates/orbit-client-core/src/app_core/git_review/responses.rs` | `02f7fbff2c4a1a1f14fa935ff127ef98ca0f9509` | 1–90 | Git 后续请求与通知 |
| `crates/orbit-client-core/src/app_core/mod.rs` | `c146d2bdd91eaa7e3cc11e96948fe1fb8c890a52` | 1–88 | 模块依赖 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `1b883ae8a2c1b2f86c27d0a8e6a13dd2a2cfb5ca` | 1–128、1841–2172、6433–6665、8672–8945、9113–9340、14736–14905、24441–24648 | 提纲、连接、Stage 分页及缺口回补夹具 |
| `crates/orbit-store/src/client_replica.rs` | `995c8fd924aece72a75c17e6865c860e647211dc` | 377–395、549–607、629–706 | 来源、连续游标和替换事务 |
| `crates/orbit-store/src/search.rs` | `f5879754ec5d69b9e8219e4835b455ad50a8caeb` | 690–724 | 索引写入 |
| `crates/orbit-protocol/src/router.rs` | `41c5f0cd73878ab0eefcea3774809f4e84ae31c8` | 412–433 | 路由协议 |
| `crates/orbit-protocol/src/agent.rs` | `dfdb7bb4044a7d15a63c37c2c8aca9d44a03ef0c` | 1025–1092 | 会话摘要 |
| `crates/orbit-cli/tests/e2e_orchestration.rs` | `956dfe7c15bec8838860cc21c69e2712366f82c0` | 1230–1284 | 跨主机上线等待 |
| `crates/orbit-cli/tests/common/mod.rs` | `39db9c9ece5d19fd0d71ddc4c54313b01dc5b611` | 226–248 | 事件等待与超时 |
| `crates/orbit-client-wasm/src/host.rs` | `483c98b2b2bb37c3c08684281a364112dba8b2c8` | 190–257、499–621 | 独立 revision 和窗口投影 |
| `crates/orbit-client-core/src/stage/mod.rs` | `cafa5b1e6688f4d1a179d10f752688fb80ae2536` | 793–880 | Stage 输出字段与坐标 |
| `apps/desktop/src-tauri/src/commands/stage.rs` | `c3418aaa2c699dfca981d4c39c64b9a6ab9f07b3` | 38–66 | 桌面尾窗请求 |
| `crates/orbit-ffi-uniffi/src/methods/fleet_stage.rs` | `d00e3fe9a0f6108721da30021d6ccb4d9f116efe` | 89–117 | 原生窗口请求 |
| `crates/orbit-ffi-ohos/src/facade/stage.rs` | `5212cc7036257d207b06ffe179a817c6a7a2a5ee` | 222–271 | HarmonyOS 窗口请求 |

写锁内先拦截过期连接，再解析回复和更新当前主机状态。实时事件仅在追平后推进对应会话的连续游标。失效后的重新订阅先于副本排队，随后处理一般订阅、缺口回补、终端与祖先，再派发 Fleet、主机及时间线等通知。终端监听交接期间的代际检查仍待专项复核。

全量与单条摘要共用一处重置、序号校正和缺口判断。初次快照可因序号回退而清空缓存，已加载的同代摘要保留先到的实时帧。两个入口原来各按事件数扫描最大值，现各取一次已有的 `CachedTimeline.max_seq`，移除快照临时表中未使用的一个 u64 字段。保留提纲回退及各自的通知条件。按 `git diff --numstat f68f6e4c`，运行时 +76/−87，净减 11 行，测试 +69/−6，净增 63 行。依赖、绑定及生成物未变，未测量实机速度、RSS、功耗或发布体积。

| 本批复核 | Blob | 行 | 验证 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/inbound.rs` | `0703ded1dcb815cda4ee6b454bc330851173b21b` | 41–86、345–351、373–387、651–663、713 | 共用判断及两个调用点 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `6c2d75e80707b22bddd8d402396d917b894a589a` | 24441–24550 | 复用摘要夹具，增加两主机同名会话、旧连接与首轮回退用例 |

- 新测试先在原实现通过。Linux，Rust 1.100.1，`TMPDIR=/tmp`、独立 `ORBIT_HOME`，`cargo test -p orbit-client-core -- --test-threads=4` 通过 388，忽略 1。Core 严格 Clippy、workspace 格式和 diff 空白检查通过。
- 交接版本全量首次在跨主机场景 11、17 退出。清除继承的 Orbit 会话变量后运行 `cargo test --workspace --no-fail-fast -- --test-threads=4`，编排 19、Provider 290（含 Pi）通过。全轮 1,823 通过、2 失败、10 忽略。Daemon R24、R25 观察到 D 的文本落入 A。同一测试二进制只选这两项串行重跑 3 轮均通过，daemon 四线程完整重跑也通过 649 项并忽略 1 项。并行失败的触发条件仍待确定。

## 接手批次二 · Stage 全量、增量与前插响应

以 `50193fb3` 为起点。缓存构建、事件投影和提交留在原模块。将读接口及其窗口规则集中到 `stage_cache/views.rs`。沿上一批所列的 Tauri、UniFFI、OHOS 与 WASM 调用点核对坐标。绝对索引的接口只在重置时应用尾窗，带正数上限的相对窗口接口首屏报告 `reset=false`，有旧窗口时保留扩大后的客户端窗口。前插继续按两枚锚点验证边界，头部拼接期间可附带改动过的尾部。共享版本失效判定、变更位置、回合编号和历史标记读取。仍先读 Stage 缓存快照，再读取历史标记。

| 文件 | Blob | 实读、变更映射 | 边界 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/stage_cache.rs` | `c46d415432c8f236f5d1fa706cc0c8d532619a1d` | 1411–2227、2398–2411 | 从第一个 Stage 读方法至前插回包，以及 DTO 请求入口。源行已在上一批计入覆盖 |
| `crates/orbit-client-core/src/app_core/state.rs` | `5bc9ef51d6acf7df8c564f2d7845fef1ce59a8dc` | 356–380、520–656、2153–2178 | 缓存引用、游标与历史标记 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `6c2d75e80707b22bddd8d402396d917b894a589a` | 2172–2467、8672–8945、9113–9881、23977–24388、24891–25152、25213–25421、26751–26806 | 读路径、回退、辅助字段、竞态、边界及复用 |
| `crates/orbit-client-core/src/app_core/stage_cache/views.rs` | `7bdd8a30f2a798a79c6489749fdffd11f21cf866` | 1–558 | 新模块，源自上表 Stage 读接口。完整复核 |
| `crates/orbit-client-core/src/app_core/stage_cache.rs` | `7218644bbcd1359d966a48b4453c7b907f2c7218` | 1–7、1401–1423、1574–1587 | 接线及原文件两个切点 |

- `stage_cache.rs` 2,726 → 1,896 行，新模块 558 行，两文件合计 2,454，手写运行时代码净减 272 行。测试、依赖和生成物无变化。四个重复的已缓存/未缓存响应构造收敛为两个。扫描历史最小序号仍发生在读锁内，本批未采集耗时、内存、能耗与安装包变化。
- 临时对照程序使用 6 回合、固定时间 1700000000、空主机/首屏/1 帧更新/70 次同序号更新四阶段。遍历从 0、首版本、当前版本减 1、当前版本及 u64::MAX 开始的版本请求，交叉无、匹配、失配的辅助版号，绝对/相对窗口及前插锚点。两边 2,760 条 JSON，共 19,709,575 字节，用 `cmp` 逐字节一致。SHA-256 均为 `9489763f8f97946753008bc904e962c29234a5536d31c33c3e27c111235f11c1`。本机证据目录 `/tmp/slim-orbit-evidence` 中保留 `probe.rs`、`stage0.json`、`stage1.json`。
- Core 全套 388 项通过，1 项忽略。Core 严格 Clippy、workspace 格式和 diff 空白检查通过。需要继续复验平台视觉与真机指标。

## 接手批次三 · Stage 测试归档

在 `259467a1` 中将以下已读区间迁到 `tests/stage_views.rs`，包含 14 项测试和两项专用夹具。保留会话摘要测试也使用的 `core_with_stage_turns`。按源行重建新区间并与新文件逐字节对照，只增加模块接线和导入，共 +3 行测试代码。运行时代码、依赖和生成物未改。

| 文件 | Blob | 实读行 | 边界 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/tests.rs` | `6c2d75e80707b22bddd8d402396d917b894a589a` | 2172–2467、8729–8944、9113–9880、23977–24389、24891–25152、25213–25421 | 从上一批已读区间迁移 Stage 用例与夹具 |
| `crates/orbit-client-core/src/app_core/tests/stage_views.rs` | `dc97c95fb8e1d6ccea3b67419841f64f02bff974` | 1–2165 | 核对原区间与迁移内容 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `ca6973257a94907da24f96592e3402b4b83d7c53` | 1–10 | 确认测试模块接线 |

编译两版测试并比较 `--list`，去掉新增的模块前缀后同为 389 项，列表完全一致。新模块单独运行 14 项全部通过。运行中的 workspace 复验将另记结果。

## 接手批次四 · 投递重试的锁顺序

已读完交接版本 `prompt_delivery.rs`。原始基线的两段迁出代码（132–207、4369–4796）此前已读，逐段核对其余行与交接版本的映射后，基线 4,944/4,944 行、交接版本 4,440/4,440 行均已读。队列路径和直接投递路径先预留 channel 容量，再写入持久化 intent，代际、channel 和等待回执标记在发送边界校验。消息回执在锁外等待，C1 提交消息，C2 严格回放，C3 清理待投递记录。冷重连及离线回放按 shim 代际和物理实例判断何时允许采用正、负证据。

| 文件 | Blob | 实读行 | 边界 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/manager/prompt_delivery.rs` | `d3b57f36bd78374c94df26572962bd05f449eb75` | 1–4944 | 基线原文与迁移区间对照 |
| `crates/orbit-daemon/src/manager/prompt_delivery.rs` | `794e34300ec7bcecca44c262a4e91e2efe1d1027` | 1–4440 | 队列、直接投递、实例与代际校验、回执、离线回放与收尾 |
| `crates/orbit-daemon/src/manager/driver_supervisor.rs` | `5d948e82dbbda4fb7349412fc75eb8ad01866741` | 2377–2527 | cold reattach 交叉校验、激活与确认 |
| `crates/orbit-daemon/src/manager/spill_journal.rs` | `7cb531ce1603750c325fab2ebbad885ef04871d1` | 2506–2540 | shim 实例查找中的读锁与 SQLite 回退 |
| `crates/orbit-daemon/src/manager/ingest.rs` | `af0661b2ef2c29318fe1985c23a894911fa3d9c9` | 517–567 | 接收回调与迟到确认 |
| `crates/orbit-daemon/src/manager/mod.rs` | `abb965e6c26717f5afdfcf9c34eea8718a8b54ed` | 66–110、1582–1603 | 模块接线与当前代际 |
| `crates/orbit-daemon/src/manager/tests/mod.rs` | `bbff0cddb773ecc19ac5400b9552a4dd2bb925d4` | 1–130 | 管理器测试接线和夹具 |
| `crates/orbit-daemon/src/manager/tests/p1_primitives.rs` | `352b43c7ae4f01d152b60c01cf1e412bba534855` | 1–82 | 既有锁测试模式 |
| `crates/orbit-daemon/src/manager/tests/fast_mode_orchestrator_tests/part2.rs` | `a26e2ebf745f28b979acf27cc0c203a89507125d` | 12448–12608、13482–13633 | R24 和 R25 并发出现过的断言与夹具 |
| `crates/orbit-store/src/prompt_queue.rs` | `89005d82d4934d2b0ab3f4695803353da2482a73` | 43–82、808–877、990–1021、1416–1468 | intent 数据、写入与撤销 |
| `crates/orbit-store/src/shim_recovery.rs` | `2e320a6a52262a9144540559281211e3d9aa68c0` | 1544–1582 | 持久化实例标识 |
| `crates/orbit-daemon/src/manager/prompt_delivery.rs` | `18b6a0548c3be3f91d1904185fd24659fbb384cc` | 1468–1497 | 保留代际与实例判断，将查询移出持锁范围 |
| `crates/orbit-daemon/src/manager/tests/mod.rs` | `3b97dbf512cebaa3d4a8ecf58c7558975acfc7de` | 1–8 | 注册回归测试模块 |
| `crates/orbit-daemon/src/manager/tests/prompt_delivery.rs` | `cebd66fccd9209bf2d85306e316ba647e8d97366` | 1–48 | 用排队写者固定读锁重入的触发顺序 |

分类器原来持有 `live_agents` 读锁调用会再次读同一把锁的 `live_shim_instance_id`。已排队写者会阻塞后来的读者，造成两者互等。现按同文件中队列及直接投递的做法，获取代际快照后释放锁，再查找物理实例。运行时代码 +5/−5，新增 49 行测试含接线。

- 同一回归先在原代码下复现超时，修复后通过。管理器全套 123 项通过（528 项过滤）。Daemon 严格 Clippy、workspace 格式和 diff 空白检查通过。
- `2d340502` 的 Rust workspace 四线程全量复验通过 1,825 项、失败 1 项、忽略 10 项。Daemon 649 项与 Provider 290 项通过。编排场景 11 在 B 主机已连接后未收到能力探测的成功响应。用同一编排测试二进制单独重跑通过。交接版本也出现过同一断言失败。能力探测走独立 RPC 并设 5 秒超时，仍需确认失败的具体原因。未将重跑替代全量结果。

## 接手批次五 · 离线投递回放

从投递模块抽出离线崩溃窗口回放和其私有分支枚举。将回放约束的注释移到对应方法。保留回放入口签名、取消辅助方法及事务和缓存更新的先后。原投递文件 4,440 → 3,600 行，回放模块 846 行，加上模块接线净增 7 行。

| 文件 | Blob | 实读行 | 边界 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/manager/prompt_delivery.rs` | `18b6a0548c3be3f91d1904185fd24659fbb384cc` | 21–29、539–553、605–1420 | 枚举、注释和方法源区间，计入上一批覆盖 |
| `crates/orbit-daemon/src/manager/prompt_delivery.rs` | `7ef1b53ee9489d08b7198a0c2fb7076a6b6d5cff` | 1–22、523–586 | 两处迁出边界和辅助方法可见性 |
| `crates/orbit-daemon/src/manager/prompt_recovery.rs` | `667cb5e92f3b230018b41633c072f1a00abb4ed4` | 1–846 | 新模块核对原行映射，方法体字节一致 |
| `crates/orbit-daemon/src/manager/mod.rs` | `53ed848025d72a9ae10fdd93383a9ce240154ab3` | 69–79 | 注册模块 |

- Rust workspace 严格 Clippy 和格式检查通过。四线程 workspace 执行 1,826 项通过、1 项失败、10 项忽略，其中 daemon 650 项、Core 388 项、Provider 290 项通过。编排场景 11 的远端能力发现断言失败，交接版本有同样失败记录。
- 同一 daemon 二进制单跑四线程管理器 122 项通过、1 项失败。R24-01 在 A 回合观察到 D 的迟到帧，与交接版本错误一致。并行触发条件仍待定位。

## 上游增量 · `48d635ae` 的提纲与 iOS 舞台

以 `2d93ee05..48d635ae` 对照删除和加入的源码行。下表仅计变更区间，原有未读区间仍待逐行覆盖。`88103910` 合入，无冲突。

| 文件 | 合入前 blob · 实读行 | 上游 blob · 实读行 |
| --- | --- | --- |
| `apps/desktop/src/components/composer/composer-plan-shelf-model.ts` | `0351186af8569645061b97d7746942346c5cf556` · 52、60、79–85、87、164、219–220、222–223、230–231、236–243 | `a4f12ac61d3259bcd58810c7e0592f56fc73ea4b` · 78–81、201、213–215、217、224–225、230–245 |
| `apps/desktop/src/components/composer/composer-plan-shelf.test.ts` | `e26479976f3065427244527d51f736788f17b8b2` · 86–94、104–111、113–118、165、167–170、172–173、203、321–323、482、484、486 | `3d944ac69d3c1e4afc6b26a1cd7778ec48d23acc` · 86–89、92–103、111–118、166、168–171、173、203–207、323–351、354–356、515、517、519 |
| `apps/desktop/src/components/composer/composer-plan-shelf.tsx` | `237741f3e0056d54af655e4e30989d990436372d` · 8、63–64、174–175、281、305 | `a10e44c1fdc0f9113363562b6b3b5cc7e35586a1` · 171–172 |
| `apps/desktop/src/lib/i18n/locales/en.ts` | `fc577a941a31f08f479bbfc3a19658c2b813df59` · 500 | `cbcfb8108c3f15e97dbe12fd894be391350779c7` · — |
| `apps/desktop/src/lib/i18n/locales/ja.ts` | `769300199e36f0cbc094faaf23c84aefe8cc86ee` · 501 | `4b52b543fa0836e6a10132008a1c5d0dfb3c125f` · — |
| `apps/desktop/src/lib/i18n/locales/zh-CN.ts` | `894237f2c9f1850d0e02e7b82f1449a7d1f54ebb` · 493 | `9af55c163a900b098a9e5e789d808e8ac0eb9fa9` · — |
| `apps/harmony/entry/src/main/ets/components/composer/OmniComposer.ets` | `97c63147a17a563970cff2421a8cdbbb47f1e8d3` · 2588、2591、2601、2786、2792、2796、2817 | `6b8c2b6216a9b9fc5b1b3e00fd2340f8407f6459` · 2588、2591–2592、2602、2787、2793、2797、2807、2819–2821 |
| `apps/harmony/entry/src/main/ets/model/helpers/OrbitWorkspaceLogic.ets` | `c1b3eb71c2739423acc0559afab36b2c9692f446` · 920 | `42caa5077cb6f9c8d7e3ab245b9175a481bac0dc` · 920–922 |
| `apps/harmony/entry/src/ohosTest/ets/test/OrbitPr2.test.ets` | `0116a539575743d75fc418d465a4c5f3927e1d26` · — | `e6ee47ac807a2ec283bc5abe649ca9dc2d850e65` · 4071、4074–4075 |
| `apps/ios/Sources/Composer/OmniComposerView.swift` | `9e01719b61f323eb274eb0314508866ec2fe0016` · 243–253、257、440、450 | `ea18889ace55b1f95416f9b3a4845dcba7c7c565` · 243–250、254、437、447 |
| `apps/ios/Sources/Stage/PlanReviewCardView.swift` | `b7c58a8d63ea33cf2c06f9e96c991314e8312e82` · 885、1003、1008、1022、1050、1057、1070、1075、1086、1093 | `1e4d6b29ab9be196438459580c248510c81201ab` · 885、1003、1008、1022、1050、1057、1059–1063、1075、1080–1082、1093、1100–1106 |
| `apps/ios/Sources/Stage/StageRowViews.swift` | `a4d31517aa028d3cda679741a570f6d627a8ef5c` · 3337、3583、3586、3702、3801–3806、3809–3814 | `ede3dff9f7eceb6ceb4109a0e60e7e578b314db1` · 3337、3357、3425、3585、3588–3608、3724–3729、3779、3801–3802、3828–3829、3833、3836 |
| `apps/ios/Sources/Stage/StreamStageView.swift` | `379426f36e8153a24e952d31ad317fd19af3f7cd` · 146、202、206、208、239–244、606–607、613、620、774、789、845、854、908–909、938–939、957–960、3156、3166、3208、3304–3305、3319、3337、3421、3442、3452、3460–3461、3470–3471、3473–3474、3611 | `074765fec4aafe495c467b4f13ff2a73b622eb28` · 26、33–38、43、154–155、211–219、223、225、248–253、258、263–266、628–635、641、648、802–806、818、822、824、828、879–895、897、906、960–969、998–1007、1025–1033、3229–3231、3241、3283–3284、3380–3381、3395–3396、3418、3498–3499、3520、3526、3530–3531、3533、3541–3545、3555–3563、3700–3708 |
| `apps/ios/Sources/Store/OrbitIosLogic.swift` | `fed3738de72e0d79c0e106ae70c8c23a58beeb86` · 6626–6627 | `ee7a80111bedf4366dacf55432b1cee0968853fe` · 1411–1506、6722–6726 |
| `apps/ios/Sources/Store/OrbitIosStore.swift` | `7215bc680dd802d847d3b9d6511c3d4d45fa48ce` · 1736、1836、4963 | `77bad1943c9bf90c3d5129052c30ccb27b8ea952` · 1736–1739、1839、4966–4969 |
| `apps/ios/Sources/Theme/OrbitTheme.swift` | `4954176ceb2eb865ccc8c5c1cd3326de7f3b753c` · 1299、1311–1337、1351、1370–1396、1402、1407、1414–1437 | `525d90693c0445cffdd905ceef1989805bb3ec2b` · 1310–1324、1356–1370、1376–1377、1388–1400 |
| `apps/ios/Tests/OrbitIosLogicTests.swift` | `dd4e1dbc961b585a29c2659e10f94200625755e2` · 3589 | `01dfb38dbe288de28a83520bb4593cc7a4cb1cf3` · 3589、3599–3619、3631、3649–3805、4175 |
| `docs/design/desktop-design-system.md` | `bc16bf63c869379a9ac5f854b84dfceba0b3a00b` · 118 | `761cc7099e768279a533b6518b3513222e66f386` · 118 |

- Node 22 Desktop TypeScript 检查、599 项单测和生产构建通过。Linux 的 Chrome CDP Smoke 7 项通过，各场景控制台错误为 0。
- 用未修改的 `OrbitIosLogic.swift` 编译并运行两项上游新增或扩展用例，提纲退场及 Stage 活动与滚动逻辑均通过。环境为 Linux Swift 6.3。iOS 模拟器渲染和设备验收待做。
- HarmonyOS 的源码 guard、d.ts 同步、DTO 及三语资源检查通过。Hypium 及实机交互待做。

## 上游增量 · `d8900673` 的版本同步

`c4af871d` 合入上游 v0.15.26 版本同步，无冲突。对照 `48d635ae..d8900673` 的新增和删除行，覆盖版本号、发布说明、应用回退版本和 Smoke 夹具。16 处发布版本同步检查通过。

| 文件 | 合入前 blob · 实读行 | 上游 blob · 实读行 |
| --- | --- | --- |
| `CHANGELOG.md` | `99403534148cc51512a36c1a97b14afbbecd93bd` · — | `b29cd7421ea20cf12eb5c947cd434614e4e02127` · 13–21 |
| `Cargo.lock` | `862ed7e464ed1b58ba9b9b7ddb0538b6028314ad` · 2437、2470、2499、2512、2533、2584、2604、2619、2631、2652、2670、2687、2703、2722 | `5b935e96f1fab2953bf93836d82daa99a7551df9` · 2437、2470、2499、2512、2533、2584、2604、2619、2631、2652、2670、2687、2703、2722 |
| `Cargo.toml` | `fd1fdb9f3930aabcb69faf864fb69b989c259925` · 24 | `ab45519689ec9acc8bda9a32336774e5cf88c190` · 24 |
| `apps/android/app/build.gradle.kts` | `bcd24300625a0dcdcb63011d03143e3984d3f614` · 49–50 | `f9ac46d4cc48e135e33b413dfbef07fa597cf4a6` · 49–50 |
| `apps/desktop/package-lock.json` | `483d340452cab7ad8e8bab029111b6ef69d448b3` · 3、9 | `3c62ef3267a26cda01f7ce9897d4a0f13f6bb9be` · 3、9 |
| `apps/desktop/package.json` | `8e322f4093bdb0f0bc1c8d17e5206dcee86c62f2` · 4 | `885840c82ddd621c068108f75122740c3cf39fcd` · 4 |
| `apps/desktop/scripts/smoke-render.mjs` | `b1107e9c94e4a4122a389901fdc4aac2adc7f7ee` · 79、213、215 | `fda7048b7162c65d757ea578b8c2edccb345deaf` · 79、213、215 |
| `apps/desktop/src-tauri/Cargo.lock` | `892ac8233b344f695d1ad320a2987de700df7dc0` · 3250、3279、3300、3328、3340、3361、3378、3394 | `97c363a77d6e5a59757dd884010d455f7e79aef3` · 3250、3279、3300、3328、3340、3361、3378、3394 |
| `apps/desktop/src-tauri/Cargo.toml` | `656a8f4a8699a257cbb34ac650d4af1629aee221` · 3 | `8dda09d000880a9832577e60c42d027d70899260` · 3 |
| `apps/desktop/src-tauri/tauri.conf.json` | `88690ad056c8bc8b48259c034a02aaeedee132d6` · 4 | `8db2024362f004e53b23662fd72da4da112ba8a1` · 4 |
| `apps/desktop/src/components/settings/general-section.tsx` | `3791de539659725f8f3c2eaae444151bd4c48317` · 49 | `01c327d73b060f2d16c0b7b031adb87381f9749d` · 49 |
| `apps/desktop/src/lib/ipc/client.ts` | `ac5a9e196a15061e5f4625b36762a62b08aa3baa` · 783 | `4ead211bd6ce3abaf6a9ffdf740cc993e2568381` · 783 |
| `apps/docs/package-lock.json` | `fbbd62b912fe6744a59593d6da744ecb77d1dd6f` · 3、9 | `d347d26b5f6ce6556e48b812c9a6ae7fac20165f` · 3、9 |
| `apps/docs/package.json` | `522254892eaafb91e469868fcc622583fd983efe` · 4 | `542a5c76273c5201fe3587a7e719fb6796794f2f` · 4 |
| `apps/docs/src/data/landing-copy.ts` | `d38aec02fb3cc41da9b0749f35a8204bc26c14df` · 3 | `2347bd5dc72bef944f6ead421a7ff25744801f2a` · 3 |
| `apps/harmony/AppScope/app.json5` | `3b19bd7b4f423122d7b89b2bce914901e5c2f126` · 5–6 | `726d0a05fe8f0941f2d29f423ef1e6b791f5d8cb` · 5–6 |
| `apps/ios/Sources/Store/OrbitIosStore.swift` | `77bad1943c9bf90c3d5129052c30ccb27b8ea952` · 10556 | `da981274cacafcd6bc03a79bdea24f4efd50822b` · 10556 |
| `apps/ios/project.yml` | `3e59bf7bdaa3271e2a7b8999098847e5b9c965da` · 13–14 | `daa25b40db7dd6752e02ae7612b14d0155f7a41e` · 13–14 |

## 里程碑一合入与接手批次六 · 远程路由能力探测

[PR #264](https://github.com/danielgaoyy/orbit/pull/264) 在 `92e9d30b` 上 13 项检查通过。合入 `main` 的 `9e8aef94` 与被测版本共享同一棵树 `182b35c24d21aa9efa8424a327a3496599d5f21c`。v0.15.26 下本地 Desktop 类型、599 项测试、生产构建与七项 Chrome Smoke 通过。WASM 目标检查、临时主目录下的 doctor 通过。各端视觉、实机和性能仍待验收。

| 文件 | Blob | 实读行 | 边界 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/personal_router.rs` | `698fdf995f4a665fca46f76397dc34fd0a54fc4d` | 1–100、475–616、1700–1795、1845–1919、2030–2235 | 本机能力、远程发现、版本解析与测试 |
| `crates/orbit-daemon/src/connected_hosts.rs` | `361023851b8e707eabd62dbe12e809e8f5544627` | 757–827 | 远程请求、回复与超时 |
| `crates/orbit-daemon/src/server/rpc_fleet.rs` | `1d2130e876b90be027412d6156206386c24ad60a` | 644–663 | 远端能力请求处理 |
| `crates/orbit-daemon/src/platform.rs` | `f4acd2145b4b1b1e32bf43fba58af3b0e945b976` | 1–56 | 无窗口命令构造 |
| `crates/orbit-daemon/src/side_context.rs` | `2ca782e7da5a4c00605ebef1c0b4c02fb9d080af` | 36–80 | 已有子进程超时处理 |
| `crates/orbit-cli/tests/e2e_orchestration.rs` | `956dfe7c15bec8838860cc21c69e2712366f82c0` | 1170–1310 | 跨主机发现与路由 |
| `crates/orbit-cli/tests/common/mocks.rs` | `a2478768aa55c8709d4a067705f2077dddc8f1d6` | 1273–1310 | 测试环境中的可执行文件 |
| `crates/orbit-providers/src/acp_registry.rs` | `f425acfb829a3b98398be8b922d72387f3eebaf8` | 847–894 | ACP 探测 |
| `crates/orbit-providers/src/lib.rs` | `4ca0bc7a51e4b33d085a5dffeba172c367e066b6` | 518–722 | Provider 发现入口 |
| `crates/orbit-providers/src/shell_snapshot.rs` | `8591344604b152cea7d848a1b98a2f0f29c32b13` | 1175–1215 | 登录环境与测试 PATH |
| `crates/orbit-daemon/src/personal_router.rs` | `0fd776d73b366c06cb435d890b8e2ed3e53fd53f` | 41–49、502–535、1753–1760、1887–1908、2213–2232 | 版本探测限时与快慢两条回归路径 |

场景 11 在 `ORBIT_DISABLE_SHELL_SNAPSHOT=1` 下将 PATH 首项指向只处理 `hermes --version` 的脚本。立即输出版本时通过，先 sleep 6 秒时在 1267 行断言远端在线失败。独立复现了一个足以导致断言失败的条件，不能据此认定历史失败均由此触发。

- 远程 RPC 仍为 5 秒。本机发现仍在阻塞线程做文件检查，版本改用已有 Tokio 无窗口命令，4 秒后取消并终止子进程。超时只缺少版本字符串，保留安装状态及其他能力。其他探测或传输本身若超过余量，RPC 仍会超时。运行时代码净增 10 行，测试新增 20 行。无依赖、协议与存储变更。
- 同一慢脚本的场景 11 修复后通过。路由单测 6 项、严格 workspace Clippy、格式、文档索引、16 处版本和 diff 检查通过。
- 首次 workspace 链接时磁盘耗尽，清理本工作树构建产物并隔离主目录，设置 `CARGO_PROFILE_DEV_DEBUG=0 CARGO_PROFILE_TEST_DEBUG=0 TMPDIR=/tmp`，执行 `cargo test -j 3 --workspace --no-fail-fast -- --test-threads=4`。共 1,828 通过、0 失败、10 忽略，含 daemon 651、Core 388、Provider 290，场景 11 和 Pi 自动压缩用例均通过。忽略的压力用例单独跟踪。R24 在该轮通过，另有延迟注入可复现错归，下一批单独处理。

## 接手批次七 · Shim 回执与回复归属

在 `92e9d30b` 的隔离工作树重跑 R24-01，在测试用 prompt D 的换行 flush 后、采样完成序号之前额外等待 75 毫秒。测试中 turn A 的 AAA-final 后多出 turn D 的流式帧。移植修复后，以同一延迟重跑 R24 与 R25 两组测试均通过。延迟仅用于测试工作树。

Shim 在 stdout 屏障后登记分派边界，同一把账本锁也供带内和带外查询使用。写尾部期间，查询在现有 `InFlight` 状态附带 `terminator_started`。Provider 沿现有暂存、游标钳制与顺序回放路径等待确认。验证旧 Shim 省略字段时新读端默认 false，旧读端可解析新返回值，退出快照沿用原有序列化。运行时代码净增 23 行，测试净增 55 行。

| 文件 | Blob | 实读行 | 边界 |
| --- | --- | --- | --- |
| `crates/orbit-shim/src/stdio.rs` | `1714729ed721e50e65c265efbd8f5b18a293a925` | 1–1517 | 串行 stdin、stdout 屏障、双路查询、附着和退出 |
| `crates/orbit-shim/src/lib.rs` | `17524aeeb44d2000274449af0cbf1ca0911d372c` | 1–117 | 公共边界 |
| `crates/orbit-shim/src/ledger.rs` | `e1074b13357c903c1458a5ec4bf8bdd1c8043a7a` | 1–196、1448–2124 | 写账本、分派记录与退出快照 |
| `crates/orbit-shim/src/client.rs` | `8fb6212ac7eb54471c16f47d35381804ff2e1c94` | 1–90、109–175、270–304、334–477、570–638、1030–1148、1179–1209 | 确认回执与查询接口 |
| `crates/orbit-shim/src/frame.rs` | `9a9fbf9fcd7511213cc807d76a128064d991afce` | 139–227、280–312 | IPC 帧 |
| `crates/orbit-shim/src/tests.rs` | `0fee7777410ba95ab93ee9bd3717722a30ccf853` | 1–55、2218–2254、2330–2405、2450–2480、2499–2542、2549–2584、2620–2668、3640–3700 | 回执、屏障、去重、退出测试 |
| `crates/orbit-providers/src/driver/attribution.rs` | `ec7cdd452c006ebcc480a73fcf69755c8ac0b5c9` | 1–270、2300–2744 | 暂存、游标和运行时归属判定 |
| `crates/orbit-providers/src/driver/actor_common.rs` | `439e94eb24609c9564c80c5d73b567fa51760e93` | 1–124、785–950 | 帧落库及回放 |
| `crates/orbit-providers/src/driver/tests.rs` | `d5b7f7f0be14a25df071ad6f9cef99061568bddb` | 1–42、461–490 | 延迟和边界测试 |
| `crates/orbit-providers/src/acp/actor.rs` | `ce85efa843258f4abe20dc46c97a4c7f1fa03221` | 1665–1816 | ACP 帧分发 |
| `crates/orbit-providers/src/antigravity/tests.rs` | `790ab393ba3c7401171e23440f1ceba9b5767438` | 13950–14020 | 确认超时重试夹具 |
| `crates/orbit-daemon/src/manager/driver_supervisor.rs` | `5d948e82dbbda4fb7349412fc75eb8ad01866741` | 1198–1292、2374–2552 | 冷重接与投递队列 |
| `crates/orbit-daemon/src/manager/prompt_delivery.rs` | `7ef1b53ee9489d08b7198a0c2fb7076a6b6d5cff` | 644–774 | 结果提交和激活 |
| `crates/orbit-daemon/src/manager/ingest.rs` | `af0661b2ef2c29318fe1985c23a894911fa3d9c9` | 660–761 | 帧归属持久化 |
| `crates/orbit-daemon/src/manager/prompt_recovery.rs` | `667cb5e92f3b230018b41633c072f1a00abb4ed4` | 169–239 | 离线查询 |
| `crates/orbit-daemon/src/manager/tests/fast_mode_orchestrator_tests/part2.rs` | `a26e2ebf745f28b979acf27cc0c203a89507125d` | 11925–13048、13482–13633 | R24 与 R25 对照 |
| `docs/README.md` | `1934b44c08b1bb0576eb34ad6e4a999b425870f9` | 35 | 规范入口 |
| `docs/architecture/daemon-and-shim.md` | `8b56e6dbeda4ad86878e23771a493a92c267ae3b` | 19–26 | 投递约束 |
| `crates/orbit-shim/src/ledger.rs` | `cfdf804369c863c8c00e313a82323e13d2880d56` | 86–93、1979–1984、2086–2107 | 实时状态和快照分支 |
| `crates/orbit-shim/src/tests.rs` | `49c41dd5831d0cb1f705f18a1e7a7cf546f64a07` | 2242–2243、2376–2426 | 权限回执及混合版本测试 |
| `crates/orbit-providers/src/driver/attribution.rs` | `32a2ad9c1d0f7f5dd9a3f9158bd11dcf9386849c` | 2555–2560 | 写尾部窗口复用现有延迟归属 |
| `crates/orbit-providers/src/antigravity/tests.rs` | `b8b0bc01f4cc082b197ef7d532298ee37809354c` | 13998–14001 | 回执夹具 |
| `docs/README.md` | `ce5c1a562ffac17bacc6c50ac79e7a31f1f4161c` | 35 | 规范入口 |
| `docs/architecture/daemon-and-shim.md` | `7645a58eee7ec89f232208882c2a55df774d52ba` | 25 | 兼容说明 |

Provider 290 项和 Shim 44 项通过。Shim 回归测试覆盖写尾部前、进行中、确认后及退出快照。整仓严格 Clippy、格式、文档索引和 16 处版本检查通过。真实混合版本设备和发行产物仍待验收。

## 接手批次八 · Claude 模型名 UTF-8 边界

模型匹配尝试识别 `[1m]` 时从字节长度倒数四位切片。模型标签 `模型测试` 在旧实现中从字符内部切片，在仓库回归测试里触发 panic。用 `split_at_checked` 保留其他 UTF-8 名称，并继续识别大小写混用的 ASCII 后缀。运行时代码净减一行，测试加六行。

| 文件 | Blob | 实读行 | 边界 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/claude.rs` | `8522d239b509b37265c6d02d6172296a252285a6` | 3988–4139、9128–9235 | 根模型匹配、累计快照与用量夹具 |
| `crates/orbit-providers/src/antigravity/probes.rs` | `1dc08e89f48c6a1ad142101fc193468edc32624b` | 1037–1054 | 同层模型标签后缀处理 |
| `crates/orbit-providers/src/claude.rs` | `e0cc343db24ca1050bbd015d1f4d04704c63dcd9` | 4009–4015、9170–9175 | 使用 UTF-8 边界检查及回归用例 |

仓库复现用例在修复前 panic，修复后 Provider 全套 291 项通过。格式和 diff 检查通过。

## 接手批次九 · Claude 用量统计

Claude 主文件从 10,252 行缩到 8,929 行。独立模块负责模型累计快照、对话轮次增量、费用和上下文窗口。步骤去重继续复用四项计数。按总量找主模型时用现有解析器，比较 `(饱和总和, 模型名)`，每个候选只算一次。Actor 保留上下文和用量事件发送顺序。Codex 输入已有缓存量，保留其独立口径。

| 文件 | Blob | 实读行 | 边界 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/claude.rs` | `e0cc343db24ca1050bbd015d1f4d04704c63dcd9` | 1–84、1138–1170、2298–2332、2878–2920、3310–3407、3893–4471、6072–6105、6767–6840、9112–9255、9574–10178 | 消息和结果帧、冷重接基线、进程重启及用量测试 |
| `crates/orbit-providers/src/claude/step_usage.rs` | `f1dcad58f0c592b0f0aa226bd96b10656fa8b1fc` | 1–123 | 单步去重、四项总量和清空 |
| `crates/orbit-providers/src/codex/usage.rs` | `fc0d0296f45b4be6767864b5e3c3f35201e0dbcf` | 1–117 | 独立的 Codex 计量语义 |
| `crates/orbit-providers/src/claude.rs` | `684d046b44b5499584d584e4cac12e53c067c8e9` | 30–43、3910–3924、6215–6228、8514–8532、8844–8869 | 模块入口与迁出边界 |
| `crates/orbit-providers/src/claude/step_usage.rs` | `6d47f7cd81f34bb20bead27fcaeac6bd653a95ac` | 1–12 | 引入共用计数结构 |
| `crates/orbit-providers/src/claude/usage.rs` | `ee69fd926458534647be4f99c22b65942965ca77` | 1–480 | 累计值、增量、计费与模型选择 |
| `crates/orbit-providers/src/claude/usage/tests.rs` | `446b101b332f71a8885985435aeba80a91b8929d` | 1–792 | 保留 12 项测试及新增并列用例 |

- 删除仅在测试中存在的第二套费用选择逻辑和元组适配器。费用用例增加非零输入，覆盖真实主辅模型输出。补饱和加法、同分按模型名选择和字段拼写变体测试。
- 按带空行的迁移区间计算，旧实现 559 行中测试辅助代码 61 行，新实现 480 行中测试模块注册 3 行，主模块接线加 2 行。运行时净减 19 行，含辅助代码的测试净减 32 行，总计净减 51 行。无新增依赖和存储变更。
- 依据前后两次运行输出归一化 Claude 测试模块路径，原 291 项均保留并通过，新增一项通过。整仓严格 Clippy、格式和 diff 检查通过。主文件其余处理器与集成测试仍须续读。

## 第二个合入里程碑与接手批次十 · 可复算的对照

[PR #265](https://github.com/danielgaoyy/orbit/pull/265) 在 `24ef11bb` 上 10 项检查通过，含 6 项必需检查。两项 iOS 与一项 Android 按影响范围跳过。`main` 的 `1f05902e` 与被测版本共享树 `5e0a5853653ca9a7c17b338b34079aaac64bf064`。合入 Provider 工作分支的 `80feef85` 与合入前 `6680c168` 无文件差异。

| 文件 | Blob | 实读行 | 边界 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/server/mod.rs` | `0ab120c72de5b558ae79f13265b635e0e824ddb6` | 187–223 | 监听和健康检查 |
| `crates/orbit-cli/src/service.rs` | `f73ad47636a8e5cfba792f39bbbee0e9a74f2790` | 342–370 | 启动就绪探测 |
| `.github/workflows/nightly.yml` | `b9763106f3108400697c3e9a9f391778d0e19208` | 1–219 | Nightly 运行参数与缓存维护 |
| `crates/orbit-cli/tests/common/mod.rs` | `39db9c9ece5d19fd0d71ddc4c54313b01dc5b611` | 75–144 | 测试进程与就绪检查 |
| `crates/orbit-cli/tests/common/rpc.rs` | `6b3dd965479a22c34cad5ed6fbb99b73dd347ede` | 278–345 | 工具请求和错误 |
| `crates/orbit-cli/tests/e2e_stress_cross_env.rs` | `5da326b0583bd31e544bae86f3e2ccf33ce05617` | 1–1718 | 四进程夹具、主路由、跨主机分发、白板、权限与热重启 |
| `crates/orbit-client-core/src/app_core/fleet_mesh.rs` | `032a97206f3d0b5a8e8b986265d092d7e548e98a` | 720–873、1480–1593 | 自动同步和连接目标 |
| `crates/orbit-cli/src/cli/relay_cmd.rs` | `8042a46cce91006dc57a6be24824facca64b6c70` | 122–190 | Relay 配置 |
| `docs/architecture/security-architecture.md` | `43795cb6cfc59b03d8bf87336a81d097f89e2d72` | 23–33 | 受限会话边界 |
| `Cargo.toml` | `fd1fdb9f3930aabcb69faf864fb69b989c259925` | 100–117 | release 与模拟器配置 |
| `Cargo.toml` | `ab45519689ec9acc8bda9a32336774e5cf88c190` | 100–117 | release 与模拟器配置 |
| `crates/orbit-providers/src/claude.rs` | `2686d565d2e3fdd0e4cdbded1b505cfe478dbec1` | 3922–4046 | 步骤计数原实现与四项用量解析 |
| `crates/orbit-providers/src/claude.rs` | `8522d239b509b37265c6d02d6172296a252285a6` | 3913–3986 | 用量解析一致性对照 |
| `crates/orbit-providers/src/claude/step_usage.rs` | `f1dcad58f0c592b0f0aa226bd96b10656fa8b1fc` | 1–123 | 逐字段去重、饱和增量与重置 |
| `docs/README.md` | `e2749214d2b416480371edc3e6b446813ff1d1f3` | 60–68 | 台账与脚本入口 |
| `docs/engineering/refactor/coverage.py` | `a1009fa16562c27405a6967258889b8c4bffeb84` | 1–71 | 冻结清单与区间并集 |
| `docs/engineering/refactor/evidence/step-usage.sh` | `fb0823dc517af78d3c7c723ff15aea19431ca6a7` | 1–91 | 两版函数与相同输入 |
| `docs/engineering/refactor/evidence/daemon-start.py` | `3d140dafb22d063671d8d9c9bde22935f2e8d063` | 1–81 | 进程、健康检查及内存采样 |

### 审阅统计

在仓库根运行 `python3 docs/engineering/refactor/coverage.py`，可追加基线文件路径查看缺口。按文件路径和 blob 严格匹配并对实读行号取并集。此时覆盖基线文本 30,897 / 1,400,817 行，9 / 1,696 文件完整，82 部分。已验证带提交前缀、交叠区间、双列差异、空侧与非法区间。改版、迁移和上游新增的实读行另列，未经映射不抵扣基线。清单含非源码文本，55 个二进制另验。

### 第一里程碑 Linux 实测

对比 `d5fd60e9` 与 `92e9d30b`。同一台 8 vCPU Xeon E5-2686 v4，rustc 1.100.1，x86_64-unknown-linux-gnu。两版 release 都用 opt-level s、thin LTO、16 个 codegen units、strip symbols 和 panic abort。预热一对后交替顺序测 100 对，每列从小到大排序取第 50、95、99 个。每组都是独立的同输入对照。

| 场景 / 单位 | 基线 p50 / p95 / p99 | 第一里程碑 p50 / p95 / p99 |
| --- | ---: | ---: |
| Claude 8 条 / ns | 19524 / 20783 / 22908 | 18627 / 20289 / 21833 |
| Claude 128 条 / ns | 372885 / 393790 / 400959 | 308003 / 330154 / 335437 |
| Claude 1,024 条 / ns | 5948098 / 6221477 / 6320686 | 2733730 / 2904469 / 3022284 |
| Claude 4,096 条 / ns | 64870465 / 65839828 / 66927233 | 13620351 / 14551128 / 14681142 |
| daemon 就绪 / μs | 59179 / 60779 / 61721 | 59356 / 60967 / 62077 |
| RSS / KiB | 36028 / 36292 / 36372 | 35708 / 36076 / 36148 |
| PSS / KiB | 33966 / 34224 / 34304 | 33646 / 34009 / 34089 |
| VmHWM / KiB | 36028 / 36292 / 36372 | 35708 / 36076 / 36148 |

- 在仓库根设置 `dir=docs/engineering/refactor/evidence`，执行 `taskset -c 7 bash "$dir/step-usage.sh"`。脚本提取两版步骤计数源码并核对解析器。每条消息重放初始、增长、重复三帧，核对逐帧输出和最终总量，排除 JSON 构造。四种规模每次分别重复 256、16、2、1 遍取均值。[400 对计数样本](evidence/step-usage-linux-x86_64.csv)中最大规模中位数降低 79.0%。仅度量步骤计数，未测模型推理、整轮耗时或后续文件拆分。
- 在对应工作树用 `cargo build -j2 --locked --release -p orbit-cli --bin orbit`，将两个产物都保留为名为 orbit 的文件。运行 `python3 "$dir/daemon-start.py" /path/to/base/orbit /path/to/milestone/orbit`。每轮从创建进程到回环 /healthz 返回 200，拒连后等 1 ms。新 HOME 与空库，关闭 shell 快照，系统缓存已预热，无连接。就绪后等 250 ms 读取 smaps_rollup 和进程状态。[100 对启动样本](evidence/daemon-start-linux-x86_64.csv)中就绪中位数多 177 μs，RSS 和 PSS 中位数各少 320 KiB，未据此推断稳态、负载表现或能耗。当前环境无可读的功耗计数器或电池。
- 用 `stat -c %s` 和 `gzip -n -9 -c "$binary" | wc -c`。CLI 0.15.25 → 0.15.26 裸文件 53,799,360 → 53,805,344 字节（+5,984），gzip 18,498,268 → 18,499,314 字节（+1,046）。包括同期上游改动，未减重。原始 SHA-256 分别为 `2d88a29b8d43684bb2ed9828ded969a42f2c0b3d3e05d39326bedf01f54afdf4`、`990149a8677ade5ad32a2256c5c3d72c5ebd960b64bca54f36425fd82292a595`。尚待正式发布包和其他平台。
- 仅新增审阅和测量工具、说明与原始数据，产品代码、测试和依赖无变更。文档索引、版本同步与 diff 检查通过。

### 另行跟踪的 Nightly 失败

- Nightly 现有参数实际运行 0 项、忽略 1 项。显式 `--ignored --nocapture` 并用 `ORBIT_STRESS_BIN` 指向上述 release 产物后实际运行 1 项。基线停在第 506 行的双主机连接，第一里程碑一次停在第 367 行的 Relay 启动，重跑到第 6 阶段的远程工作区创建时受限 Mesh 拒绝操作。第 7–15 阶段未完成。先核对测试夹具与现有授权契约，保留断言和产品权限边界。
- 单独 compile 工作流内嵌 Python 的第 142–218 行，`nonlocal deleted, freed` 无外层绑定触发 SyntaxError。未执行任何远端缓存操作。分开跟进。

## 接手批次十一 · Codex 启动和请求组装

Actor 继续负责重接、RPC 编号预留、写入和异常回退。启动参数、线程请求和每轮请求归入 requests。新建和分叉共享 cwd、ephemeral 和模型值，恢复保留 excludeTurns 及空白过滤。审批策略共用一个判断，每轮读取当前模式。启动配置只构造本次需要的值，避免克隆整份 MCP 映射。线程沙箱字符串与每轮沙箱对象分别编码。

| 文件 | Blob | 实读行 | 边界 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/codex.rs` | `dbcdf2343c11bcb1799a290c962741f6503b9df0` | 1–1529、2592–2923、4787–4852、5210–5245、5417–5586、6014–6149、8330–8440 | 启动锁、握手、重接和队列、回退、控制和 prompt 回执、模型目录入口与测试 |
| `crates/orbit-providers/src/driver/types.rs` | `e1edbc7a1813b9009f04fcf658412d7c5d725428` | 1–150 | cfg、分叉、启动和持久化状态 |
| `crates/orbit-providers/src/driver/mod.rs` | `d12374cc0607aceb3028eef4bd462e343f084e22` | 1–28 | 公共导出 |
| `crates/orbit-providers/src/claude.rs` | `684d046b44b5499584d584e4cac12e53c067c8e9` | 331–398 | 平行启动路径 |
| `crates/orbit-protocol/src/agent.rs` | `dfdb7bb4044a7d15a63c37c2c8aca9d44a03ef0c` | 244–338 | 模式和推理强度 |
| `crates/orbit-daemon/src/manager/lifecycle.rs` | `dbae8df198c00cd5b132f23ee95241e3f15eb618` | 2281–2318、2919–2965 | 分叉入口和原生快照 |
| `crates/orbit-daemon/src/manager/tests/fast_mode_orchestrator_tests/part3.rs` | `899eee46c02e34447e8d4aef4c03b4a7f47a45d9` | 12640–12695 | 回退与编号测试夹具 |
| `crates/orbit-cli/tests/common/mocks.rs` | `a2478768aa55c8709d4a067705f2077dddc8f1d6` | 618–683 | 模拟启动与恢复 |
| `crates/orbit-providers/Cargo.toml` | `c804bf5da45d3c02eba4cb532a0d1d36b64cd5e0` | 1–25 | 依赖 |
| `crates/orbit-providers/src/codex.rs` | `5c517cc9423e85ec908702467180818855d795c3` | 1–1526、2589–2919、4997–5062、5420–5455、5627–5796、6329–6464、8730–8840 | 与上述实读区间逐行字节相同的基线映射，排除中间新增行 |
| `crates/orbit-providers/src/codex.rs` | `88173093cb3f4b462991675884e9788c70e44066` | 27–43、117–126、769–810、875–884、2399–2408、5178–5188、5609–5617 | 组装与回退调用、测试注册和迁出边界 |
| `crates/orbit-providers/src/codex/requests.rs` | `a3bb75825bcfa4a0eace6c9ed0074393fd1a4efb` | 1–202 | 启动、线程和每轮参数 |
| `crates/orbit-providers/src/codex/tests/launch.rs` | `10ebd81d4fe8d297cc346f05308d4fd318d0c31e` | 1–227 | 迁移两项测试，补齐分叉和恢复 |

- 临时测试探针在父版本和本批版本遍历 6 种模式 × 严格开关 × 快速开关 × 4 种模型值 × 有无模拟 MCP 与附加指令，逐组收集 start、resume、fork 及 serviceTier 两种控制状态的 turn。960 份 JSON 序列化后 cmp 一致，SHA-256 为 `ac2cd82203079701da24cc790f8012262688b696d817af399b246e7f2efd8a51`。未使用真实凭据。
- 原 292 项 Provider 单测归一模块路径后均通过，新增一项通过。daemon R36 和 R37 两项通过。严格 workspace Clippy、格式与 diff 检查通过。主文件 9,338 → 8,803 行，新增 requests 202 和 launch 测试 227 行，运行时净减 87、测试净减 19，共净减 106 行。依赖与公共接口不变。
- 目录探测与启动锁对空路径和非 UTF-8 路径的处理不同，保留现状待单独验证。其他 actor 命令与重接分支仍需续读。

## 接手批次十二 · 冷重接分派与历史回放

`b449a9d5` → 本批。逐键查询先于 AttachAck，保留首个同键记录。按消息查找复用去重表，按时间的借用列表维护回放与 512 项 FIFO 的顺序。移除记录深拷贝和二次边界排序，环形缓冲淘汰区间为 [after, earliest)，启动时取代区间为 (after, boot]。保留相同序号下持久化消息先于仅存于 shim 的记录。历史路由统一组装，已结算与已确认仍分开判断。协议、存储和依赖不变。

| 文件 | Blob | 实读行 | 边界 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/driver/reattach.rs` | `72d400010c83d6c1787c2c90d84738b54525582d` | 1–597 | 重接、片段、启动边界、已投递与历史队列 |
| `crates/orbit-providers/src/driver/types.rs` | `e1edbc7a1813b9009f04fcf658412d7c5d725428` | 151–315、525–563 | 延迟消息、分派、来源和队列 |
| `crates/orbit-providers/src/driver/actor_common.rs` | `439e94eb24609c9564c80c5d73b567fa51760e93` | 125–306 | 重接初始化和调用 |
| `crates/orbit-providers/src/driver/receipts.rs` | `1e400e6e9ea694664c0ff91a745338927d522588` | 123–204 | 消息去重、淘汰顺序和移除 |
| `crates/orbit-providers/src/driver/tests.rs` | `d5b7f7f0be14a25df071ad6f9cef99061568bddb` | 1–45、1275–1464 | 去重上界、已结束与尚有回放 |
| `crates/orbit-shim/src/ledger.rs` | `cfdf804369c863c8c00e313a82323e13d2880d56` | 1–55 | 持久化记录定义 |
| `crates/orbit-protocol/src/orchestration.rs` | `db506b86db4e2ac04dadf951d3a64df79cf8b59b` | 141–170 | 队列与请求 |
| `crates/orbit-daemon/src/manager/tests/fast_mode_orchestrator_tests/part2.rs` | `a26e2ebf745f28b979acf27cc0c203a89507125d` | 2465–2690 | 重接回归与快照边界 |
| `crates/orbit-shim/src/ledger.rs` | `e1074b13357c903c1458a5ec4bf8bdd1c8043a7a` | 1–55 | 与上述区间逐行一致 |
| `crates/orbit-providers/src/driver/reattach.rs` | `7be227174907b70d8d5754c61fa59fa5ce3cdd85` | 362–506 | 去重、边界与路由结果 |
| `crates/orbit-providers/src/driver/tests.rs` | `52226835e72b3605757966b7ca4e7d998d4c7291` | 1806–1849 | 逐键覆盖、同序号和原文保留 |
| `docs/engineering/refactor/evidence/replay.sh` | `a68859310076f2687e970076b78eeee31faf4e91` | 1–114 | 比较输入、断言与调度 |

- 新测试先在旧实现通过。Provider 单测 294 项、daemon R18–22、R24、R25 共 7 项通过，包含 4,100 条快照溢出、权限重放、混合代际及重接。严格 workspace Clippy、格式和 diff 通过。运行时 597 → 506 行，测试增加 45 行，合计净减 46 行。
- 在仓库根执行 `taskset -c 7 bash docs/engineering/refactor/evidence/replay.sh`。固定基线提交与候选 blob，复用 Rust 原函数和数据结构，去掉序列化标注，以 Queue 占位未读的行为字段。固定种子生成 10,000 组包含重复键、缺失或带空白的 turn、已结算、活动和游标缺口的组合，路由、三种队列和去重命中逐组相同。
- Linux x86_64 Xeon E5-2686 v4、rustc 1.100.1。各组舍弃首对，交替执行 100 对，按组中单次均值取最近秩 p50 / p95 / p99，单位 µs。原始纳秒记录见 [CSV](evidence/replay-linux-x86_64.csv)。样本为顺序分派，持久化键位于末尾，已结束且无新帧。仅测进程内重建和释放，未含磁盘、传输与真实会话重连。大量同 turn 的边界搜索仍可能线性扫描，实机耗电和发布体积待验。

| 分派数 / 持久化数 | 改前 | 改后 |
| --- | --- | --- |
| 8 / 1 | 3.242 / 6.034 / 7.157 | 1.851 / 4.569 / 4.984 |
| 128 / 8 | 70.631 / 105.274 / 107.607 | 30.717 / 72.327 / 77.661 |
| 4096 / 1 | 2046.865 / 2488.877 / 2564.553 | 733.055 / 1440.292 / 1482.325 |
| 4096 / 4096 | 25925.259 / 26936.569 / 27572.502 | 3159.401 / 3629.617 / 3860.708 |

冻结文本基线按路径与 blob 去重后已核 35,259 / 1,400,817 行，1,696 份中 12 份完整、87 份部分。后续继续逐个核对跨 Provider 的开放片段与平台链路。

## 第三个合入里程碑与接手批次十三 · 子代理完成状态

PR #266 的 10 项已运行检查通过，两项 iOS 和一项 Android 按变更范围跳过。合入点 `0bffb107` 与被测 `89d2226d` 共享代码树。该里程碑本机四线程 workspace 复跑 1,832 通过、1 失败、10 忽略。编排场景 17 首次失败，单测复跑六次后仍需解释第一次失败。

在同一模拟 Provider 上为首轮启动和远端读取之间加入可控延时。观察者在序号 2 读到启动 Idle，在后续时间线看到失败轮次已结束的回复和序号 5 的 Error，旧实现误发 finished。修复会在时间线出现更新的非 Idle 状态时推迟完成判断。原有队列门槛、历史补查范围及无基线同级订阅行为保留。

| 文件 | Blob | 实读行 | 边界 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/finish_subscriptions.rs` | `1dd0e81d3a1afdbd3b37273e8adff28cc799a0a9` | 1–1095、1611–1844、2709–2849 | 注册与恢复、本机和远端观察、通知和完成判断 |
| `crates/orbit-daemon/src/tools/wait_barrier.rs` | `694b108fb1fb70483df20a1ad18960d86d8147f7` | 1–25、163–519、523–711 | 等待观察路径、本机和远端数据读取 |
| `crates/orbit-daemon/src/manager/lifecycle.rs` | `dbae8df198c00cd5b132f23ee95241e3f15eb618` | 1937–1990 | 首轮发送与启动窗口 |
| `crates/orbit-cli/tests/e2e_orchestration.rs` | `956dfe7c15bec8838860cc21c69e2712366f82c0` | 2810–2917 | 本机内联等待、跨主机失败与恢复 |
| `crates/orbit-daemon/src/finish_subscriptions.rs` | `3aad214e085c04e0f088ab473f5e029889bd8df8` | 393–411、919–966、1687–1841、2709–2932 | Idle 快照与时间线状态顺序、回归 |
| `crates/orbit-daemon/src/tools/wait_barrier.rs` | `0a60cd9d2412ff5bd96e20f97bed8d5e5ef81a1e` | 588–665 | barrier 共用时间线判定 |

- 回归先在旧判定失败，修复后 32 项 daemon 定向测试通过。使用同一组临时延时重放场景 17，先收到一次 errored，重发后收到一次 finished。诊断延时和输出仅用于对照。本机四线程编排套件 19 项通过，Pitfall 23 项和 Workspace Sync 8 项通过。严格 workspace Clippy 通过。
- 涉及本机完成观察、Fleet 远端观察与等待工具。仍需核对剩余通知正文、重试与各平台展示。完整验证状态见本里程碑 PR。

## 接手批次十四 · 本机订阅观察

核对批次十三的最终记录。四线程 `cargo test --workspace --no-fail-fast -- --test-threads=4` 在 `b818e2c3` 的产品代码上 1,834 通过、0 失败、10 忽略。PR #266 的合入记录共 9 项成功、3 项跳过，修正上一批将平台检查多计一项的记录。

| 文件 | Blob | 实读行 | 边界 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/finish_subscriptions.rs` | `1dd0e81d3a1afdbd3b37273e8adff28cc799a0a9` | 1–2849 | 恢复与订阅、检查点、投递和测试。迁移段与改前逐行对照 |
| `crates/orbit-daemon/src/tools/wait_barrier.rs` | `694b108fb1fb70483df20a1ad18960d86d8147f7` | 1–997 | 同步等待、权限重试、终态与超时回退 |
| `crates/orbit-daemon/src/finish_subscriptions.rs` | `3aad214e085c04e0f088ab473f5e029889bd8df8` | 1–2932 | 按调用顺序核对三个入口，补齐通知正文与全部测试 |
| `crates/orbit-daemon/src/tools/wait_barrier.rs` | `0a60cd9d2412ff5bd96e20f97bed8d5e5ef81a1e` | 1–991 | 等待目标、消息回执、补查与通知抑制 |
| `crates/orbit-daemon/src/finish_subscriptions.rs` | `324bff7d52fe3895b2efb738041a950338ccaed3` | 29–48、481–626 | 统一观察，保留消息到达顺序 |

- `observe_local_child` 统一启动快照、广播和落后补查。先订阅后读库，继续在启动恢复时清理未投递的遗留订阅，补查只标记等待审批的活动状态。保留观察者自己的活动标记、接收通道和基线。投递确认与广播仍由同一个 select 接收。
- 文件 2,932 → 2,781 行，运行时净减 151 行。单测 9 项、编排 19 项、Pitfall 23 项、工作区同步 8 项通过，严格 workspace Clippy、格式、doctor、Desktop/Mobile guard 通过。无依赖、协议或存储变更。远端完成时重复查询和共享时间线条件留待下一批。

## 接手批次十五 · 远端完成通知

从 `d4ddc5dc` 沿接收者、权限检查点、通知入队、投递确认和订阅清理逐项核对。远端事件仍先匹配 Mesh、主机和子代理。活跃状态、审批和仍有待完成工作的 Idle 不取时间线。原先先取证再组装正文的分支在一次成功判定中请求两次相同的 200 条尾窗。现共用一份快照，避免正文读到下一轮。原来只需状态的分支在尾窗缺失时仍可发出无正文通知。订阅有基线且需要时间线证据时继续等待。

| 文件 | Blob | 实读行 | 边界 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/finish_subscriptions.rs` | `324bff7d52fe3895b2efb738041a950338ccaed3` | 1–2781 | 上批入口、远端观察、存储和通知的完整调用顺序 |
| `crates/orbit-daemon/src/messaging.rs` | `6117991a5b93ac65bf9101bea22fe4028afaa169` | 1–680 | 信封编解码、按接收者聚合计时、混合行为分批、回执与测试 |
| `crates/orbit-daemon/src/finish_subscriptions.rs` | `1efbb176a7ce79823934f7ed8b45e3064589f007` | 1–1559 | 本机与远端共用投递和清理，保留不同的来源、消息 ID 前缀和查询 |
| `crates/orbit-daemon/src/finish_subscriptions/tests.rs` | `cc9b87ff0adf3750f90d26c2497e0d2fecdc870e` | 1–1152 | 迁移旧测试并覆盖无尾窗、历史回复、归档优先与状态回退 |

- 生产段（不含测试声明）1,691 → 1,557 行。原 9 项内联测试去缩进并按同版 rustfmt 排版后与迁移段一致，另加 1 项。代码与测试合计 2,781 → 2,711 行。无协议、存储、依赖变化。日志共用投递文案，远端记录保留主机字段。
- 10 项订阅测试通过。四线程全量中的编排 19 项、Pitfall 23 项、Relay 11 项通过。严格 workspace Clippy、格式、文档、版本、Desktop 与 Mobile guard 通过。全量最终结果另记。无基线且已观察到运行的远端订阅仍沿用旧的 Idle 快照优先级，需独立复核。同步等待的终态正文只读 60 条并排除流式回复，暂不合并这两种查询。

## 前端构建与视觉对照 · Linux x86_64

比较 `d5fd60e9` 与 `d4ddc5dc` 两棵独立工作树，包含期间上游的版本、历史翻页与计划栏改动。Node 22.22.0、Vite 7.3.8、Chrome for Testing 159.0.8154.59。在各树的 `apps/desktop`、`apps/web` 依次执行 `npm ci` 和 `npm run build`，Web 使用独立的 `CARGO_TARGET_DIR`。配置 `CHROME_BIN` 后运行 `python3 docs/engineering/refactor/evidence/frontend.py <基线树> <候选树> <新输出目录>`。各文件独立 gzip -9 后求和。入口统计 index.html 引用的三个 JS 文件，实际首屏请求还取决于动态加载。

| 资产 | 原始字节（前 → 后） | gzip 字节（前 → 后） |
| --- | ---: | ---: |
| Desktop 入口与预加载 | 1,892,154 → 1,892,211 | 565,766 → 565,902 |
| Desktop 全部 JS（94 份） | 4,814,993 → 4,814,992 | 1,478,055 → 1,478,253 |
| Web 入口与预加载 | 2,081,748 → 2,081,805 | 628,906 → 629,124 |
| Web 全部 JS（含 SW，95 份） | 5,009,560 → 5,009,559 | 1,543,673 → 1,543,969 |
| Web WASM | 12,926,489 → 12,923,100 | 3,512,324 → 3,512,224 |

- WASM 减少 3,389 原始字节、100 压缩字节。Desktop / Web 的全量 JS 压缩后各增 198 / 296 字节。两树构建均报告 Vite 大块警告和 wasm-bindgen 缺少 target_features 的提示。尚未定位每项体积差异的独立贡献。
- Desktop 复用多主机 Personal Agent、Briefing 和计划栏场景，统一脚本中的版本标签和时钟。首次复拍一致，另一次的加载指示器在 22 × 22 范围内有 163–187 个变化像素。将循环动画停在第 0 帧，无区域遮罩。连续两组各自比较基线、候选、候选复拍，主题和内容检查通过，2880 × 1800 PNG 逐字节相同。深色 SHA-256 为 `2341d4f48f0a1219c612bb7d59663a17a3c1794a35089225f7f531cab12afe56`，浅色为 `3ba444b4f94c82f3f9deb4fed03ce4a5228b250ab311df8845710041d84f5543`。覆盖 Linux Chrome 的单一模拟场景，仍待真实连接、动效、原生窗口和移动端对照。

| 文件 | Blob | 实读行 | 边界 |
| --- | --- | --- | --- |
| `apps/web/scripts/build.mjs` | `d4305d079b5022fa6295eb1892b0255ba40cdcca` | 1–78 | 工具链版本、WASM release、TS 与 Vite |
| `apps/web/vite.config.ts` | `e50896318db1f66094e8b30bf154c50b64de79d8` | 1–69 | 与 Desktop 共用打包配置、预缓存资源和版本 |
| `apps/desktop/scripts/capture-showcase-screenshots.mjs` | `5fce74fb765d00c06cf1e0fa02e3b26de9c9850b` | 1–115、1599–1617、2196–2632 | 主题、时间、浏览器控制、场景校验、产物落点和清理 |
| `docs/engineering/refactor/evidence/frontend.py` | `183617eef6e5f8e4646e6b35f3a2488913fd6890` | 1–90 | 比较两个构建，固定相同输入和循环动画采样时间 |

## 接手批次十六 · 远端已活动订阅的过期 Idle

批次十五 `89f26282` 的四线程 workspace 全量结束，1,835 通过、0 失败、10 忽略。另用实际 SQLite 时间线构造无基线、已观察到 Running 的远端轮询，Idle 摘要后紧跟更新的 Error。旧判定返回 `Some("finished")`，应等待下一次摘要。投递后订阅就会清除，父代理会漏掉该次失败。

| 文件 | Blob | 实读行 | 边界 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/finish_subscriptions.rs` | `1efbb176a7ce79823934f7ed8b45e3064589f007` | 625–692、1358–1433 | 已活动远端订阅与最新状态的优先级 |
| `crates/orbit-daemon/src/finish_subscriptions/tests.rs` | `cc9b87ff0adf3750f90d26c2497e0d2fecdc870e` | 1086–1152 | 缺少时间线、单独状态与归档回退 |
| `crates/orbit-daemon/src/finish_subscriptions.rs` | `aa65227d2a967d8df5b2e403349f3a4e2c513856` | 625–692、1358–1432 | 新状态先于活动标志判断 |
| `crates/orbit-daemon/src/finish_subscriptions/tests.rs` | `d138fd991a5c14b2c7e9ebf05b31252b1baada3a` | 1086–1176 | 加入更新错误、下一次摘要和原有降级分支的对照 |

- 对照测试先失败，修复后 10 项订阅测试和 19 项编排 E2E 通过，含跨主机失败恢复场景 17。严格 workspace Clippy、doctor 通过。仅在有更新的非 Idle 状态时等待再次轮询，保留缺少时间线时按已观察活动完成的行为。生产代码净减 1 行，测试净增 24 行。未改变消息格式和查询次数。
- 本里程碑暂计基线 1,696 个文本文件中 17 个完整、88 个部分，40,665 / 1,400,817 行。同步等待重复条件、实际浏览器离线打开和平台验收待续。

## 接手批次十七 · 同步等待和完成通知的时间线判断

PR #267 的提交 `29c6e3b5` 四线程 Rust 全量 1,835 通过、0 失败、10 忽略。以该版本为对照，抽出纯判断函数。最后一条提示及排队状态只需一次反向查找，已完成回复的序号必须越过适用的基线和最后提示。等待端共用 Error 和 Closed 的投递检查，保留各自结果与错误文本。同步等待仍分别使用 200 条事件判断和 60 条事件取终态正文，保留流式过滤规则。

| 文件 | Blob | 实读行 | 边界 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/finish_subscriptions.rs` | `aa65227d2a967d8df5b2e403349f3a4e2c513856` | 1–1558 | 本机与远端订阅、投递回执、状态和时间线优先级 |
| `crates/orbit-daemon/src/finish_subscriptions/tests.rs` | `d138fd991a5c14b2c7e9ebf05b31252b1baada3a` | 1–1176 | 存储夹具、失败重试、回执和终态测试 |
| `crates/orbit-daemon/src/tools/wait_barrier.rs` | `0a60cd9d2412ff5bd96e20f97bed8d5e5ef81a1e` | 1–991 | 跨主机等待、超时、审批、异步工作与结果构造 |
| `crates/orbit-daemon/src/finish_subscriptions.rs` | `feca19cf9688d3d0d3ac64ba9c848c264dcd221d` | 1–44、1344–1365 | 模块入口与测试边界 |
| `crates/orbit-daemon/src/finish_subscriptions/settlement.rs` | `5a55b3f0ab57b6276cfcb141d2553b20847b37d9` | 1–189 | 共用提示、回复和状态查找，保留不同基线与归档分支 |
| `crates/orbit-daemon/src/finish_subscriptions/tests.rs` | `2ac316080f496ca04ab9a5c9ab242a6c2797c37d` | 1–10 | 测试所用投递类型改为直接导入 |
| `crates/orbit-daemon/src/tools/wait_barrier.rs` | `690e77a98df9310aa4a5b36c23c1f4ebac326efc` | 1–34、546–634 | 终态共用判断，返回值与中断条件不变 |

- 临时将旧版三个判定函数与新版并排运行。对用户提示、排队和已投递的代理消息、流式和最终回复、空闲、运行、失败、关闭共九种事件，枚举长度 0 到 4 的全部有序序列，序号从 1 开始。每条序列取 4 种基线（无、0、2、4）、3 种摘要序号（0、2、4）、两种活动标志，各比较 Idle 与终态的两种选项及远端三种终态和两种归档标志。7,381 组 × 240 次判断共 1,771,440 次，结果全部一致。临时旧实现与比较器已移除。
- 移除比较器后 10 项订阅、19 项编排、23 项 Pitfall 和 8 项工作区同步测试通过，严格 workspace Clippy、doctor 通过。运行时 2,549 → 2,526 行，测试 1,176 行不变。无依赖、协议、存储或生成物变化。对照只覆盖上述有限的事件组合，长时间运行和真机指标仍待验证。

## 接手批次十八 · Desktop 浏览器检查和展示截图

PR #267 经六项必需检查、Windows、HarmonyOS 和范围检测后合入 `40c9fc72`。合并树与 `29c6e3b5` 一致。工作分支在 `7f59b2a0` 同步，代码树与批次十七一致。该批已另发 PR #268。

Smoke 和展示脚本各有一份 Chrome 定位、静态服务、DevTools 连接、页面收尾与临时目录清理。取 Smoke 版本为共用实现，保留展示脚本启动 15 秒、单条命令 20 秒、隐藏滚动条，Smoke 仍为 45 秒、15 秒、保留滚动条。展示夹具继续供站点演示单独导入。测量脚本在临时目录复制展示脚本时解析共用模块的位置。

| 文件 | Blob | 实读行 | 边界 |
| --- | --- | --- | --- |
| `apps/desktop/scripts/smoke-render.mjs` | `196907701fd42edbe4b65d9ca8a8f8295c8523af` | 1–27、1254–1974 | 与现版 1–27、1280–1725、1813–2016、2035–2105 分段逐字相同 |
| `apps/desktop/scripts/smoke-render.mjs` | `fda7048b7162c65d757ea578b8c2edccb345deaf` | 1–27、1280–2105 | 服务器、浏览器、页面控制、七个场景及失败传播 |
| `apps/desktop/scripts/capture-showcase-screenshots.mjs` | `5fce74fb765d00c06cf1e0fa02e3b26de9c9850b` | 1–65、2196–2632 | 独立构建、启动参数、两个主题与像素尺寸 |
| `apps/desktop/scripts/build-docs-demo.mjs` | `fb975464277c10396c2722002996c30b420c980a` | 1–49 | 演示站构建与夹具引用 |
| `scripts/ci-detect-changes.py` | `fd17ce73a1284890004a21f48ff36ca5574ffe6f` | 1–382 | 路径分类、版本更新例外与平台范围 |
| `docs/engineering/refactor/evidence/frontend.py` | `183617eef6e5f8e4646e6b35f3a2488913fd6890` | 1–90 | 对照脚本的运行目录和输入、定帧和输出 |
| `apps/desktop/scripts/chrome.mjs` | `6b990928ad7b292e7a5a6b2a69af424a0b2af7a4` | 1–401 | 静态服务、页面和浏览器生命周期，保留场景参数 |
| `apps/desktop/scripts/smoke-render.mjs` | `9549f19ec080478427ccc7407e17c0cacfb00450` | 1–32、1260–1282、1378–1397、1591–1604、1704–1715 | 共享调用的首尾、检查汇总与退出 |
| `apps/desktop/scripts/capture-showcase-screenshots.mjs` | `3d1c6155bfc210328a43ead371ae074c29353f01` | 14–44、2174–2200、2305–2345 | 夹具导出、独立构建、页面及截图选项 |
| `docs/engineering/refactor/evidence/frontend.py` | `17e5e78fcf7a3aa7680a5577ba29673c892eeee5` | 43–78 | 临时脚本从候选树导入 Chrome 工具 |

- 首次只做同轮比较，两主题基线与候选均相同。和历史留存 PNG 比对发现展示启动参数漏了 `--hide-scrollbars`。用同一份产物重跑旧脚本复现差异。恢复展示专用选项后连续两轮基线、候选、复拍全部与旧脚本逐字节一致，哈希同前端构建与视觉对照段。模拟回调抛错时错误向上传递，静态服务已关闭。
- Node 22.22.0、Chrome 159.0.8154.59，Desktop 类型检查、599 项测试、生产构建、7 个场景（零控制台错误）、演示站桌面构建与脚本注入、两端 guard、版本与文档检查通过。Tauri 格式本地通过。本机缺 GTK 和 WebKitGTK 开发包，未本地编译 Tauri。主线 `40c9fc72` 的 macOS Tauri 格式、Clippy、测试通过（CI 49519997338），本批无原生源码修改。
- 两份脚本原共 4,737 行，拆出共用实现后三份共 4,461 行，减少 276 行。测量脚本增加 3 行。无产品代码、依赖、生成物、视觉资产或 CI 门槛改动。仍需验证 Web 断网重载。


## 接手批次十九 · Web PWA 断网启动

PR #268 已以 squash 合入 `main`，主线提交为 `7991ee3b`。浏览器生命周期抽取提交已重放到该合入点，当前为 `2584f4a8`。Desktop 与 Web 共用 Chrome/CDP 工具后，Web 仍缺少生产资源缓存和断网启动的浏览器检查。本批增加独立命令，并在 nightly WebAssembly 构建后执行它。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/web/scripts/offline-smoke.mjs` | `d2fa6df7481102f1cd166712d2edc1af17478881` | 1–114 | Online 与 Offline 页面快照、缓存 SHA-256、错误和服务清理 |
| `apps/web/package.json` | `4bde467b5e34a526092220e89d8134022114815f` | 1–19 | Web 本地命令入口 |
| `.github/workflows/nightly.yml` | `77b31144d30b4ae483d426ab17978150cc6a252c` | 61–81 | WebAssembly 构建与断网检查的顺序 |
| `.github/workflows/nightly.yml` | `77b31144d30b4ae483d426ab17978150cc6a252c` | 1–19 | 触发条件、并发、权限与构建环境 |
| `apps/web/scripts/build.mjs` | `d4305d079b5022fa6295eb1892b0255ba40cdcca` | 1–78 | 独立 WASM 构建、工具版本和 Web 产物路径 |
| `apps/web/vite.config.ts` | `e50896318db1f66094e8b30bf154c50b64de79d8` | 1–69 | 生产资源枚举、缓存清单和 Service Worker 内容生成 |
| `apps/desktop/scripts/chrome.mjs` | `6b990928ad7b292e7a5a6b2a69af424a0b2af7a4` | 334–401 | 临时服务、Chrome、页面和 DevTools 的关闭顺序 |
| `apps/web/public/sw.js` | `69ef150a561f52e870248abdfcc007ae265daa03` | 1–37 | 安装预缓存、版本清理、根导航和同源 GET 缓存命中 |
| `apps/web/src/main.tsx` | `c5743c841b396c7f155b93c838d102d8ae1847ab` | 1–117 | WASM 初始化、配对 UI、二维码输入与生产 Service Worker 注册 |
| `docs/engineering/testing-and-ci.md` | `1565768fa6add7e242afdd69297f8cb5680c6a1c` | 1–117 | 离线检查运行方法、nightly 任务与覆盖范围 |

- 运行 `node apps/web/scripts/build.mjs` 后，再以工作流使用的 `npm run test:offline --prefix apps/web` 验证。Chrome 在线启动并完成 Service Worker 预缓存后，脚本关闭静态服务器、确认该地址已不可达、启用浏览器离线网络并重新加载。配对页和二维码输入仍显示，单一版本缓存含 102 项，WASM 为 12,923,638 字节，在线与离线 SHA-256 相同（`c634c7399b7b…`），无页面异常或 `console.error`。
- Desktop `npm test` 为 600/600 通过，生产构建通过，7 个 Chrome Smoke 场景全部通过且 `consoleErrors=0`，展示站桌面构建通过。文档索引、版本同步、Desktop guard、JS 语法和 `git diff --check` 通过。
- 本地 Chrome 验证通过。PR 的必需检查仍需由 GitHub 执行，nightly Web 任务尚未在 GitHub 运行。构建输出包含当前已有的大型 bundle 提示和 `wasm-bindgen` 缺少 `target_features` 提示，构建及离线行为均成功。
- 新增 114 行测试脚本、一个 Web npm 命令和一个 nightly 步骤，无运行时依赖、协议或存储格式变化。

## 上游增量 · v0.15.27 与浏览器检查合入

审阅 `7991ee3b..7ee57659` 的版本及发布说明变更。版本同步检查通过，16 个受约束的文件均对应 v0.15.27（构建号 15027）。PR #271 的六项必需检查及变更范围检测通过，五项平台检查按范围跳过。该 PR 于 2026 年 12 月 15 日合入 `a92a960a`，本批从该提交创建独立工作树。Nightly 的 Web 断网步骤已有本地 Chrome 结果，GitHub 执行结果仍待确认。

| 文件 | 改前 blob 与实读行 | 改后 blob 与实读行 |
| --- | --- | --- |
| `CHANGELOG.md` | `b29cd7421ea20cf12eb5c947cd434614e4e02127` · — | `29a07ab71e35299724332617e1f337a1931f1a2d` · 13–24 |
| `Cargo.lock` | `5b935e96f1fab2953bf93836d82daa99a7551df9` · 2437、2470、2499、2512、2533、2584、2604、2619、2631、2652、2670、2687、2703、2722 | `24c832028a992a4800e4bf3c66057e15172bfb47` · 2437、2470、2499、2512、2533、2584、2604、2619、2631、2652、2670、2687、2703、2722 |
| `Cargo.toml` | `ab45519689ec9acc8bda9a32336774e5cf88c190` · 24 | `9f072b6360d9369f17414addaa8e03071192b113` · 24 |
| `apps/android/app/build.gradle.kts` | `f9ac46d4cc48e135e33b413dfbef07fa597cf4a6` · 49–50 | `6b90f61717876376ec308fa960487060fdfb75ee` · 49–50 |
| `apps/desktop/package-lock.json` | `3c62ef3267a26cda01f7ce9897d4a0f13f6bb9be` · 3、9 | `0730ee81fa16d331179346820cfb48fd8755e0ec` · 3、9 |
| `apps/desktop/package.json` | `885840c82ddd621c068108f75122740c3cf39fcd` · 4 | `8779fde8b8bf91e58d57173f9f20c725e60fa92b` · 4 |
| `apps/desktop/scripts/smoke-render.mjs` | `fda7048b7162c65d757ea578b8c2edccb345deaf` · 79、213、215 | `13e3062e2f991a2bfa74e7c714d93dbd6b6fffe3` · 79、213、215 |
| `apps/desktop/src-tauri/Cargo.lock` | `97c363a77d6e5a59757dd884010d455f7e79aef3` · 3250、3279、3300、3328、3340、3361、3378、3394 | `6f9c191ba382a049073df5f00501fe69b7e1df33` · 3250、3279、3300、3328、3340、3361、3378、3394 |
| `apps/desktop/src-tauri/Cargo.toml` | `8dda09d000880a9832577e60c42d027d70899260` · 3 | `7f01fad926ab27b582ed422d80e0765f057fa55c` · 3 |
| `apps/desktop/src-tauri/tauri.conf.json` | `8db2024362f004e53b23662fd72da4da112ba8a1` · 4 | `142aa3e85ce40388dcad40fe01672dbfeea6242d` · 4 |
| `apps/desktop/src/components/settings/general-section.tsx` | `01c327d73b060f2d16c0b7b031adb87381f9749d` · 49 | `a2bb3ef33659175d726c8f6710777b3085761a6f` · 49 |
| `apps/desktop/src/lib/ipc/client.ts` | `4ead211bd6ce3abaf6a9ffdf740cc993e2568381` · 783 | `aca06e01cbc4e195ca1c5b85b30f690ee9615258` · 783 |
| `apps/docs/package-lock.json` | `d347d26b5f6ce6556e48b812c9a6ae7fac20165f` · 3、9 | `2ba02a34f3bcbb98df44c416b4a8d42b9bf5ddb4` · 3、9 |
| `apps/docs/package.json` | `542a5c76273c5201fe3587a7e719fb6796794f2f` · 4 | `083555538242676d49b85037139b4065789466df` · 4 |
| `apps/docs/src/data/landing-copy.ts` | `2347bd5dc72bef944f6ead421a7ff25744801f2a` · 3 | `1cb49f5f9173d7776c0ac88b7bc42d2233498681` · 3 |
| `apps/harmony/AppScope/app.json5` | `726d0a05fe8f0941f2d29f423ef1e6b791f5d8cb` · 5–6 | `c31f2471119a8025589983a93009c0f814086c09` · 5–6 |
| `apps/ios/Sources/Store/OrbitIosStore.swift` | `da981274cacafcd6bc03a79bdea24f4efd50822b` · 10556 | `5a2262947abfcef5c869a3fc5e4eddcf0dcd4123` · 10556 |
| `apps/ios/project.yml` | `daa25b40db7dd6752e02ae7612b14d0155f7a41e` · 13–14 | `74458349ebd420c6c67d63540b7dfe9898904321` · 13–14 |

## 接手批次二十 · Daemon 事件处理和退出收尾

`driver_supervisor.rs` 同时负责启动、冷重接和运行中的事件处理。将同一代际的事件消费任务及其上下文移到 `driver_supervisor/ingest_loop.rs`，启动入口继续初始化游标和延迟提交状态。事件队列按原顺序写入，SQLite 游标继续受持久化结果和代际检查约束，退出时先清理活动状态再通知等待者。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/manager/driver_supervisor.rs` | `5d948e82dbbda4fb7349412fc75eb8ad01866741` | 1–1590、3436–3724 | 启动与重接入口、回执补查、初步日志校验、游标及退出收尾 |
| `crates/orbit-daemon/src/manager/driver_supervisor.rs` | `be7742126e65a3a4d40a333658baea7ca402b9ae` | 1–1389、3235–3253 | 模块入口及原调用位置对照 |
| `crates/orbit-daemon/src/manager/driver_supervisor/ingest_loop.rs` | `16f7e26c342343c5c15ee00818548eb0dbf45810` | 1–480 | 代际上下文、事件消费、游标推进、退出与通知 |
| `crates/orbit-daemon/src/manager/spill_journal.rs` | `c8e86fe0abec8b356dfb42df1e0f91dc55b03bba` | 2306–2499 | 流式合并、来源序号、帧边界与先后顺序 |

- 两处迁移的函数体和注释逐行一致。主文件 3,724 → 3,253 行，新增子模块 480 行，两文件合计增加 9 行。
- 四线程定向测试 13 项通过，涵盖自然退出排空、代际游标、重接、繁忙会话输入、流式合并和有积压时的回放。Daemon 严格 Clippy、格式、文档索引、版本和差异检查通过。
- 冷重接的缺口处理、SQLite 快照和恢复仍待审阅。本批的发布包体积与实机能耗未测。

## 接手批次二十一 · Daemon 启动快照

将启动所需的 SQLite 快照和提示投递核对移到 `driver_supervisor/boot_snapshot.rs`。启动入口先探查 shim 并持久化事件缺口，再读取已确认的游标、核对待投递记录，最后恢复活动轮次和流式片段。快照继续在 Tokio 的阻塞池内读取。生成标识和已持久化游标由 SQLite 在同一事务中读取。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/manager/driver_supervisor.rs` | `5d948e82dbbda4fb7349412fc75eb8ad01866741` | 1591–3435 | 缺口验证与原子写入、旧版流式快照、发送回执、启动快照、从已确认游标恢复 |
| `crates/orbit-daemon/src/manager/driver_supervisor.rs` | `be7742126e65a3a4d40a333658baea7ca402b9ae` | 77–114、477–585、2010–2592 | 快照结构、完整实现、调用与广播顺序 |
| `crates/orbit-daemon/src/manager/driver_supervisor.rs` | `c6ebd8416cb23ce94a499f47381b51af13787d38` | 72–88、452–535 | 模块导入、预检查和恢复的调用顺序 |
| `crates/orbit-daemon/src/manager/driver_supervisor/boot_snapshot.rs` | `9bbebe04bc7042a2703c562dc58f0671e870f656` | 1–585 | 迁移后快照类型与完整加载方法 |
| `crates/orbit-daemon/src/manager/mod.rs` | `53ed848025d72a9ae10fdd93383a9ce240154ab3` | 543–574、1460–1479 | SQLite 阻塞池与错误传播 |
| `crates/orbit-store/src/shim_recovery.rs` | `2e320a6a52262a9144540559281211e3d9aa68c0` | 636–750、1260–1338、1421–1448、2100–2187、2535–2617 | 缺口事务、游标代际、兼容修复、历史流式片段 |
| `crates/orbit-store/src/prompt_queue.rs` | `89005d82d4934d2b0ab3f4695803353da2482a73` | 492–532、864–903、1413–1450 | 待确认、已投递与延迟队列排序 |
| `crates/orbit-shim/src/ledger.rs` | `cfdf804369c863c8c00e313a82323e13d2880d56` | 24–70、1454–1498 | 回执快照、物理实例标识和保留容量 |
| `crates/orbit-shim/src/client.rs` | `8fb6212ac7eb54471c16f47d35381804ff2e1c94` | 607–675 | 快照截断后的定向补查和旧版回退 |
| `crates/orbit-daemon/src/manager/tests/fast_mode_orchestrator_tests/part2.rs` | `a26e2ebf745f28b979acf27cc0c203a89507125d` | 22–57、1175–1295、2505–2620 | 从截断快照之外恢复已投递和延迟提示的测试 |

- 原始 supervisor 审阅累计 3,724/3,724 行。本次主文件 3,253 → 2,677 行，新增快照模块 585 行，共增加 9 行。源码对照验证快照加载方法与调用代码一致，改动为模块导入、可见性和字段换行。
- 依赖提交 `7fd32f4e` 的 daemon 库四线程全套测试为 657 通过、1 项交互式登录跳过。快照拆分后的 8 个定向回归全部通过，覆盖已投递及延迟提示、流式片段恢复、权限记录、旧版快照、回执溢出与发送中断。Daemon 严格 Clippy、格式、文档索引、版本和差异检查通过。
- SQLite 恢复函数及迁移的整份源码尚待审阅。本批未测发布包体积、设备内存和能耗。

## 合入记录 · Driver 事件处理

PR #272 的六项必需检查于 2026 年 12 月 15 日通过，提交 `970e63c0` 的代码树与受测提交 `7fd32f4e` 一致。启动快照提交移到该合并点，移植前后代码树一致。

## Linux CLI 体积对照

使用 x86_64 Linux GNU 目标的 Cargo release 配置。候选 `aa51f318` 以 `cargo build --locked --release -p orbit-cli` 构建，用 `stat` 读取原始体积，压缩口径为 `gzip -n -9 -c`。临时 `ORBIT_HOME` 下运行候选 `orbit doctor`，退出码为 0。

| 提交 | 版本 | 原始字节 | gzip 字节 | SHA-256 |
| --- | --- | ---: | ---: | --- |
| `d5fd60e9` | 0.15.25 | 53,799,360 | 18,498,268 | `2d88a29b8d43684bb2ed9828ded969a42f2c0b3d3e05d39326bedf01f54afdf4` |
| `aa51f318` | 0.15.27 | 53,915,584 | 18,551,473 | `4fe8003f39b77ce2ce5a471c91a85803b8dc45645772e0938eff8745f6bd1954` |

这段提交区间包含 v0.15.26 和 v0.15.27 的上游变更。原始二进制增加 116,224 字节（0.216%），gzip 增加 53,205 字节（0.288%）。正式 Linux musl 包、其他平台发布包和设备能耗仍待对照。

## 接手批次二十二 · SQLite 帧缺口写入

将运行中发现的单条缺口和冷重接时发现的批量缺口交给同一个 SQLite 写入方法。两条路径共用摘要规范化、快照编码和重复记录的元数据补全。批量路径仍使用一个 IMMEDIATE 事务和同一个时间戳，只返回新增记录，写入错误向上传播。生产代码净减 30 行，SQLite 表、列和对外接口保持原样。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/shim_recovery.rs` | `2e320a6a52262a9144540559281211e3d9aa68c0` | 1–3423 | 累计审阅摘要和三态快照、代际游标、缺口记录及事务化修复、活动轮次判定、流式片段恢复与回放检查点 |
| `crates/orbit-store/src/shim_recovery.rs` | `a8ff88392bb8af4203f13857b1b143b6ba90e94d` | 571–673 | 共用写入方法、单条连接和批量事务调用 |
| `crates/orbit-store/src/migrations.rs` | `7f01310df4a4a241ad24235ec010382f7f8b3902` | 641–740 | 旧版摘要补全、筛除重复摘要、缺口快照列与相邻迁移 |
| `crates/orbit-daemon/src/manager/ingest.rs` | `d4c6c58dfcb35ffa1148528ddf683a805264df96` | 557–682 | 运行中设置轮次写入边界、编码证据、写入缺口后才推进检查点 |
| `crates/orbit-daemon/src/manager/driver_supervisor.rs` | `c6ebd8416cb23ce94a499f47381b51af13787d38` | 1840–1912 | 重接时先提交缺口，再进入后续恢复 |

- Store 库 122 项通过。Daemon 的 R28–R32 五组定向回归通过，覆盖缺口写入失败后的恢复、同实例摘要校验和旧版流式前缀保护。两个包的严格 Clippy、格式、文档索引、版本和差异检查通过。
- PR #273 保留为 daemon 恢复模块的草稿。新批次先在本地提交，汇总启动、重接、缺口及未完成轮次恢复的验证后一起更新 PR。

## 接手批次二十三 · SQLite 恢复模块

按事务职责拆出 shim 游标与进程标识、帧缺口与原子重建、回放检查点与未刷盘尾部三个模块。轮次与流式片段的查询保留在原文件。对外导出的类型和方法保留原入口。十段迁移前后的代码逐字节一致。主文件由 3,393 行减至 1,767 行，本次增加 41 行模块声明、导入及边界。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/shim_recovery.rs` | `a8ff88392bb8af4203f13857b1b143b6ba90e94d` | 1–3393 | 原实现与拆分前完整源块 |
| `crates/orbit-store/src/shim_recovery.rs` | `8643a0a2b52e54d87fecf96fc498bc627365b6da` | 1–1767 | 导出与保留的轮次及片段恢复实现 |
| `crates/orbit-store/src/shim_recovery/cursor.rs` | `bc98b84bf1c2a2eec769e9b02180d8393b41bc18` | 1–328 | 代际和进程绑定、连续游标及关联清理 |
| `crates/orbit-store/src/shim_recovery/frame_gaps.rs` | `744f5a6c7ad4e7159ebd778dcf179a8b6a609a98` | 1–1035 | 缺口证据、持久化和原子重建 |
| `crates/orbit-store/src/shim_recovery/replay.rs` | `b4540a65c8414611f382a0f1c101ddb113f4feef` | 1–304 | 回放检查点、清理标记、尾部补写 |
| `crates/orbit-daemon/src/manager/spill_journal.rs` | `c8e86fe0abec8b356dfb42df1e0f91dc55b03bba` | 3200–3395 | 缺口恢复事务提交后才广播、解除写入边界和清理已确认日志 |

- Store 库 122 项通过。Daemon 的 R14–R34 共 22 组回归通过，涵盖有积压时的退出排空、跨代际重接、发送回执缺失、旧版前缀保留、控制操作和崩溃恢复。格式、文档索引、版本和差异检查通过。

## 接手批次二十四 · Daemon 启动与重接恢复

将 shim 探测、回执核对、回放证据审核和驱动恢复状态组装移入 `driver_supervisor/reattach.rs`。启动入口依次调用 shim 探测、SQLite 快照加载和驱动状态恢复。重接阶段先持久化帧缺口，再核对待投递提示，最后合并流式片段并恢复游标。对照检查两个函数和三个数据类型的源码，只调整了模块可见性。启动入口的三个调用及其前后顺序逐字节一致。主文件由 2,677 行降至 896 行，本批增加 7 行模块边界。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/manager/driver_supervisor.rs` | `c6ebd8416cb23ce94a499f47381b51af13787d38` | 82–112、460–562、907–2658 | 原数据类型、启动调用和完整重接实现 |
| `crates/orbit-daemon/src/manager/driver_supervisor.rs` | `a9be1ada88c15e9b883ce712ba83445bc49f56b0` | 77–82、434–538 | 模块入口、启动阶段排序和状态传递 |
| `crates/orbit-daemon/src/manager/driver_supervisor/reattach.rs` | `8feb228a80ad888e556a1f8ae85abd64d29f4ae5` | 1–1788 | shim 实例校验、提示回执、帧证据、流式片段和控制状态恢复 |

- Daemon 库四线程全套 657 项通过，1 项交互式登录测试跳过。Store 库 122 项通过。严格 Clippy 覆盖两个包的全部目标。格式、文档索引、版本和差异检查通过。
- 同口径 Linux GNU CLI release 原始体积 53,913,792 字节，`gzip -n -9 -c` 为 18,552,364 字节，SHA-256 为 `f360a60935d9a019099d5caa996a36a1b25c2ff8b04ded4902141485be4d6a02`。临时 `ORBIT_HOME` 的 `orbit doctor` 退出码为 0。相对同版本启动快照候选 `aa51f318`，原始体积减少 1,792 字节，gzip 体积增加 891 字节。正式发布包、其他平台、跨版本升级和设备内存与能耗继续按计划验收。

## 接手批次二十五 · Claude 后台任务

把 Claude 的后台命令、定时器和子代理事件移入 `claude/background_tasks.rs`。系统帧入口按原有事件名调用启动、更新和完成处理。完成处理先更新工具缓存及任务映射，再发送结束事件，并根据当前轮次与剩余任务更新 Waiting 或 Idle。四个测试随对应实现迁移，mock shim 到 actor 的测试保留在原测试模块。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `d5fd60e9:crates/orbit-providers/src/claude.rs` | `2686d565d2e3fdd0e4cdbded1b505cfe478dbec1` | 744–772、829–855、874–1066、2435–2646、6112–6134、6661–6838、7723–7745、9447–9508、10286–10362 | 基线任务状态、重接恢复、等待统计和四项测试 |
| `crates/orbit-providers/src/claude.rs` | `8f684031857418b85de714c9c69dde21406ee3b4` | 749–777、834–860、879–1071、2435–2646、3310–3334、3604–3630、5498–5520、6047–6224、7067–7089、8612–8673、8856–8932 | 当前事件处理、失败轮次收尾、重接时状态恢复及迁移前测试 |
| `crates/orbit-providers/src/claude.rs` | `a7c0d33af12dcd44889d583c51759c859a678411` | 35–45、2188–2190 | 模块导入和系统帧转发 |
| `crates/orbit-providers/src/claude/background_tasks.rs` | `9d14d2ca821d18ac0a5da96edff4fc8554c98483` | 1–508 | 分类、状态恢复、更新、完成和等待汇总 |
| `crates/orbit-providers/src/claude/background_tasks/tests.rs` | `ed6f4c69b9727c9112f576ae7b7d56b56b195a7b` | 1–345 | 重启后后台命令与子代理完成、分类、缓存上限、等待统计 |

主文件从 8,933 行降至 8,109 行，模块声明、方法签名及相关接线增加 29 行。五个辅助函数的主体逐字节一致，三组事件分支与四个测试对照了迁移前后的缩进及格式。Provider 库 300 项全部通过，含四项迁移测试和 mock shim 后台任务唤醒回归。Provider 严格 Clippy、格式、文档索引、版本和差异检查通过。本批纳入 Claude 驱动功能模块继续验收。

## 接手批次二十六 · Claude 会话启动

在 `claude/launch.rs` 集中构建启动参数、管理会话的 MCP 配置文件、选择新建或恢复或分叉路径，以及启动独立 shim 和完成初始化握手。Actor 继续负责会话运行和失败后的恢复决策。Daemon 在尝试重接之前采集 MCP 配置快照，待恢复完成后只回收无活跃会话持有的配置。四段生产代码对照后仅有两项声明的模块可见性调整。六个测试随配置和启动逻辑迁移，其中一处调用参数由格式化工具重新换行。主文件由 8,109 行降至 7,140 行，模块接线和测试导入共增加 29 行。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `d5fd60e9:crates/orbit-providers/src/claude.rs` | `2686d565d2e3fdd0e4cdbded1b505cfe478dbec1` | 35–257、321–424、469–707、4533–4578、6227–6238、6343–6363、6365–6390、6419–6439、6882–6996、6998–7156 | 基线配置生命周期、启动参数、会话启动及测试 |
| `crates/orbit-providers/src/claude.rs` | `a7c0d33af12dcd44889d583c51759c859a678411` | 46–268、332–435、480–718、2042–2149、3463–3508、5049–5144、5249–5269、5271–5296、5325–5345、5567–5681、5683–5841 | 原实现、Actor 的分叉失败处理和迁移前测试 |
| `crates/orbit-providers/src/claude.rs` | `361509d01b81999cd6e60cdafd54ce3f8f021bc1` | 24–49 | 模块导入与原入口导出 |
| `crates/orbit-providers/src/claude/launch.rs` | `445c99389ea0da4dac7a53f1467a2cc0ff2e4457` | 1–637 | 配置生成及清理、启动参数、shim 和初始化握手 |
| `crates/orbit-providers/src/claude/launch/tests.rs` | `7c78e15a728966e21df66ca7cfda9ce2eeae7651` | 1–361 | 启动分支、参数、MCP 文件内容及回收 |
| `crates/orbit-daemon/src/manager/mod.rs` | `53ed848025d72a9ae10fdd93383a9ce240154ab3` | 1638–1674 | Daemon 启动时保护重接会话的 MCP 配置 |

Provider 库四线程全套 300 项通过，严格 Clippy 覆盖全部目标。格式、文档索引、版本和差异检查通过。Claude 模型目录、运行期帧处理及跨平台验收留在本功能模块内继续推进。

## 接手批次二十七 · Claude 模型发现

将模型清单、CLI 初始化响应解析、版本筛选和快速模式能力判断集中到 `claude/catalog.rs`。发现顺序仍是 CLI 初始化、版本探测、内置清单。快速模式优先使用缓存的实时能力，再查内置清单。对照基线和拆分前代码，生产逻辑只有解析函数的模块可见性调整。原快速模式测试中的控制帧断言和模型能力断言各自归入对应实现。主文件由 7,140 行降至 6,496 行，模块和测试边界共增加 19 行。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `d5fd60e9:crates/orbit-providers/src/claude.rs` | `2686d565d2e3fdd0e4cdbded1b505cfe478dbec1` | 295–319、5605–6110、6393–6417、7748–7840 | 基线模型发现及测试 |
| `crates/orbit-providers/src/claude.rs` | `361509d01b81999cd6e60cdafd54ce3f8f021bc1` | 86–110、3923–4428、4627–4652、5439–5532 | 拆分前的模型实现及测试 |
| `crates/orbit-providers/src/claude.rs` | `c914d575622e6dc0f7adfae05e79aa39aaa75c96` | 35–49、4096–4103 | 模型目录导出与控制帧测试 |
| `crates/orbit-providers/src/claude/catalog.rs` | `1b30eec3f15e555d416d191df1b4fd4f9bad857c` | 1–546 | 模型清单、探测顺序、默认模型与推理强度 |
| `crates/orbit-providers/src/claude/catalog/tests.rs` | `8ebd15f0ac82039f692804e9e3b30c2cd3eaa78c` | 1–117 | 快速模式、重复模型合并和默认配置 |
| `crates/orbit-providers/src/lib.rs` | `403a198dd33f82d0e48a03cab56db31f3983a281` | 750–764、775–800、828–841、960–984 | 跨 Provider 模型发现和快速模式能力选择 |

Provider 库四线程全套 301 项通过。严格 Clippy、格式、文档索引、版本和差异检查通过。继续在 Claude 驱动模块内审阅会话迁移、账号探测和运行期帧处理。

## 接手批次二十八 · Claude 账号槽位会话迁移

将 Claude 会话记录的 JSONL 迁移集中到 `claude/transfer.rs`。迁移校验记录中的工作目录、移除思考块、重接父记录，并报告是否存在未结束的工具调用。Daemon 据此决定沿用会话还是交接上下文，回退时清理目标槽位中新导入的会话记录。生产代码逐字节匹配基线和拆分前版本，既有测试只调整模块导入和缩进。主文件由 6,496 行降至 6,200 行，模块边界和导入共增加 14 行。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `d5fd60e9:crates/orbit-providers/src/claude.rs` | `2686d565d2e3fdd0e4cdbded1b505cfe478dbec1` | 5272–5484、9363–9445 | 基线会话迁移和跨槽位测试 |
| `crates/orbit-providers/src/claude.rs` | `c914d575622e6dc0f7adfae05e79aa39aaa75c96` | 3566–3778、6232–6314 | 原迁移实现和测试 |
| `crates/orbit-providers/src/claude.rs` | `7f205ce9f34992885c3ed12a8221318344faf6c5` | 35–52 | 模块接线与公开导出 |
| `crates/orbit-providers/src/claude/transfer.rs` | `4c0fc95890d5cbbd8ed26dc64e89baaca8b8f66b` | 1–223 | 工作目录校验、记录转换、临时文件写入与改名 |
| `crates/orbit-providers/src/claude/transfer/tests.rs` | `caff5562511075a56a63a7ce4bb72e8a43c7ef1d` | 1–87 | 目录编码冲突、思考块过滤、父记录和工具循环 |
| `crates/orbit-daemon/src/manager/lifecycle.rs` | `dbae8df198c00cd5b132f23ee95241e3f15eb618` | 4159–4230 | 槽位迁移决策、回退与存储更新 |

Provider 库四线程全套 301 项通过，含迁移回归。严格 Clippy、格式、文档索引、版本和差异检查通过。

## 接手批次二十九 · Claude 账号与配额

将只读账号识别、凭证读取、配额探测和钥匙串回退缓存集中到 `claude/account.rs`。账号识别复用配额和凭证监听已有的默认配置目录解析函数。对照两个旧目录解析分支，环境变量、用户目录和当前目录的回退顺序一致。生产代码其余部分逐字节匹配，原测试的两处调用在移动后由格式化工具重新换行。主文件由 6,200 行降至 5,619 行，模块与导入共增加 5 行。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `d5fd60e9:crates/orbit-providers/src/claude.rs` | `2686d565d2e3fdd0e4cdbded1b505cfe478dbec1` | 4945–5270、5486–5593、8857–9005 | 基线账号和配额实现、凭证测试 |
| `crates/orbit-providers/src/claude.rs` | `7f205ce9f34992885c3ed12a8221318344faf6c5` | 3241–3675、5693–5841 | 原账号识别、配置目录解析、配额探测、钥匙串策略和测试 |
| `crates/orbit-providers/src/claude.rs` | `90aed75dcbacb83fb8f484670d1d53d5ec5929a8` | 31–43、3254–3261 | 模块接线、原入口和测试导入 |
| `crates/orbit-providers/src/claude/account.rs` | `6fd2b86eaa49a5eff0f702c3fb64a88095e0dc78` | 1–436 | 账号身份和只读配额探测 |
| `crates/orbit-providers/src/claude/account/tests.rs` | `3d86377d9df1e759bef0a5d69f46b915404217d6` | 1–150 | 本地凭证优先、钥匙串启用条件、失败退避及失效 |
| `crates/orbit-providers/src/auth_fingerprint.rs` | `04a5d650c830bc8cadd05be27c1e65c165ebd028` | 412–437 | 默认凭证身份指纹和监听目录 |
| `crates/orbit-daemon/src/server/runtime.rs` | `8b064e24db00703fcbdb1abdb694d8151ff828c2` | 1038–1062 | 默认身份变化后清理配额和模型缓存 |

Provider 库四线程全套 301 项通过。严格 Clippy、格式、文档索引、版本和差异检查通过。真实账号、macOS 钥匙串及电量对照留给整体验收。

## 接手批次三十 · Claude 流式输出与工具结果

将文本和思考片段、助手消息及工具结果的解析放入 `claude/streaming.rs`。Actor 入口先确认帧归属及重接轮次，再调用相应处理方法。流式片段读取已有前缀并按帧序号去重。助手消息分别处理主轮次用量和子代理时间线。工具结果更新工具缓存，再发出完成或后台运行事件。与拆分前比较，三个方法只调整可见性，两个辅助函数逐字节一致。与原始基线的差异集中在前序批次已更新的用量字段。主文件由 5,619 行降至 5,215 行，本批增加 14 行模块边界和导入。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `d5fd60e9:crates/orbit-providers/src/claude.rs` | `2686d565d2e3fdd0e4cdbded1b505cfe478dbec1` | 2702–3083、4922–4943 | 基线帧处理和输出提取 |
| `crates/orbit-providers/src/claude.rs` | `90aed75dcbacb83fb8f484670d1d53d5ec5929a8` | 1348–1462、1662–2042、3221–3242 | Actor 帧归属、原解析实现和输出辅助函数 |
| `crates/orbit-providers/src/claude.rs` | `67a09d3c26937153c656a4bf6696d3a139974f66` | 30–55、1348–1462 | 模块接线和调用顺序 |
| `crates/orbit-providers/src/claude/streaming.rs` | `6199d1d704b85eb728cc9319a295aa66e62423f1` | 1–418 | 流块、主轮次、子代理输出、工具完成与后台状态 |

Provider 库四线程全套 301 项通过。严格 Clippy、格式、文档索引、版本和差异检查通过。控制回执与轮次结果的审阅另记台账。

## 接手批次三十一 · Claude 轮次结果

将最终结果帧的轮次收尾移入 `claude/result.rs`。流式输出仍由 Actor 的帧入口确定归属。最终结果处理先归集用量和投递回执，再决定恢复历史轮次、恢复挂起的活动轮次或继续队列，最后发出等待或结束状态。相对拆分前的方法只调整了可见性，相对原始基线的实现差异来自已经记录的分步用量累计和回报。主文件由 5,215 行降至 5,023 行，总计增加 10 行模块边界和导入。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `d5fd60e9:crates/orbit-providers/src/claude.rs` | `2686d565d2e3fdd0e4cdbded1b505cfe478dbec1` | 3297–3484 | 基线轮次结果 |
| `crates/orbit-providers/src/claude.rs` | `67a09d3c26937153c656a4bf6696d3a139974f66` | 1875–2061 | 拆分前的结果处理 |
| `crates/orbit-providers/src/claude.rs` | `de0a2eaee8d0f68395c0b55ebba01d323f3add6c` | 2150–2304 | 重接等待、活动轮次恢复、帧归属、退出和回执重试 |
| `crates/orbit-providers/src/claude/result.rs` | `e4e3e2e3990633a8f6cf0946c738cdd2d704c78b` | 1–202 | 用量、历史帧、轮次完成和队列交接 |

Provider 库四线程全套 301 项通过，严格 Clippy、格式、文档索引、版本和差异检查通过。

## 接手批次三十二 · Claude 运行时设置与回执

集中运行时设置的请求构造、批次投递及回执处理。模式、模型、推理力度、Fast Mode 按原顺序提交。回执按待完成的计划审批、在线设置批次、早期 Fast Mode 请求、重接后的控制请求依次匹配。模式映射同时服务启动和运行时设置。自动对照确认移动的九个生产定义和两个测试仅有可见性变化。入口文件由 5,023 行降至 4,554 行，本批增加 18 行模块边界和导入。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/claude.rs` | `de0a2eaee8d0f68395c0b55ebba01d323f3add6c` | 54–131、263–297、618–726、1083–1105、1659–1869、2136–2150、2286–2317、2857–2865、3651–3661 | 原设置请求、模式映射和回执 |
| `crates/orbit-providers/src/claude/control.rs` | `d362f998c79503033894b7af34d4be0774998208` | 1–487 | 设置批次、计划审批回执、兼容路径和请求格式测试 |

Provider 库四线程全套 301 项通过。严格 Clippy、格式、文档索引、版本和差异检查通过。

## 接手批次三十三 · Claude 工具权限与提问

将权限请求解析、授权决定、计划审批和提问回填集中到 `claude/permissions.rs`。保留控制请求的帧序号判重。普通权限决定仍在 shim 写入成功后登记解决状态，计划批准仍等待权限模式回执。中断清理和审批后的状态选择沿用原顺序。自动对照验证请求内容与状态更新一致，三处提前结束计划审批的返回由命令入口的 `true` 移至子方法的 `return`，命令循环继续运行。入口文件由 4,554 行降至 4,093 行。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/claude.rs` | `1ef6954900cc7d8a19b7e1fb79093f45c1dbe0dc` | 54–74、261–326、882–1072、1209–1234、1583–1630、1870–2105 | 拆分前的权限状态、命令、帧接线和重接恢复 |
| `crates/orbit-providers/src/claude.rs` | `dc67aa98989d9165344d6316f3bdad9e8c7b83c8` | 817–848、985–1011 | 权限命令和相关帧的分发 |
| `crates/orbit-providers/src/claude/permissions.rs` | `15d8961e4fe2b236b35012e03b00b84061d4fbfe` | 1–513 | 请求解析、计划确认、回复和状态更新 |

Provider 库四线程全套 301 项通过。严格 Clippy、格式、文档索引、版本和差异检查通过。

## Daemon 与 SQLite 恢复里程碑合入

PR #273 的 13 项检查均通过，包括 Rust 全套、四组 E2E、桌面前端、macOS Tauri、Windows、Android、HarmonyOS 及两项 iOS 检查。初次运行未分配到 iOS runner，两项检查于 GitHub Actions 运行 `49541562575` 的重试通过。2026 年 12 月 15 日以 `d91f491e` 合入 `main`，合入文件树与通过 CI 的 `df063e42` 一致，均为 `ab7489ab69014288c68464d600091785b95e931f`。Claude 驱动的独立提交从该合入点继续。

## 接手批次三十四 · Claude 驱动回归测试

将十项现有测试移至独立文件。启动与输入帧测试使用共用启动配置，控制场景覆盖模型、推理力度、Fast Mode 和权限，轮次场景覆盖排队、连续插话、中断、后台唤醒和重接。六份相同的 shim 标准输出帧写入合为一份。对照验证测试输入、断言与平台条件一致。格式化工具在一处匹配分支为 `break` 补上了代码块。入口文件由 4,093 行降至 1,749 行，总源代码减少 60 行。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/claude.rs` | `dc67aa98989d9165344d6316f3bdad9e8c7b83c8` | 1749–2167 | 两套启动配置、启动测试及 Fast Mode 回执场景 |
| `crates/orbit-providers/src/claude/tests.rs` | `401ef4c778065c7c26f8a3c135c3e1af5f25c73a` | 1–212 | 共享配置、shim 帧写入和启动断言 |
| `crates/orbit-providers/src/claude/tests/control.rs` | `716054afe32460f32d2eb2914cf169867c51c7a8` | 671–688 | 复核格式化后的权限等待断言 |

Provider 库四线程全套 301 项通过。严格 Clippy、格式、文档索引、版本和差异检查通过。迁移测试的完整逐行审阅继续记入驱动台账。

## Claude 驱动模块复核

当前驱动入口保留 Actor 状态、命令和帧路由，以及 shim 启动后的恢复和事件循环。读完入口及迁移后的回归场景。排队回执和实际写入回执分别触发。重接时根据帧边界恢复已有轮次后再归属帧。历史回放期间暂存仍在运行的前台轮次，并在回放结束后恢复。启动回退会清理进程级用量追踪，并在新会话重送首次提示。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/claude.rs` | `b9a610c9eb897c1d72737b2462807252c7e42035` | 1–1749 | 驱动入口、投递与回执顺序、恢复和重放、退出及工具详情 |
| `crates/orbit-providers/src/claude/tests/control.rs` | `716054afe32460f32d2eb2914cf169867c51c7a8` | 1–968 | 设置兼容、提示排队、审批顺序、中断及 FullAccess 的提问和计划审批 |
| `crates/orbit-providers/src/claude/tests/turns.rs` | `c7f0bc35d3721ed08ebcdf3586aed75b14a8c883` | 1–1104 | 轮次队列、用户连续插话、后台唤醒、重接帧去重与旧数据隔离 |

相对 `d91f491e`，驱动入口由 8,933 行降至 1,749 行。将入口和新增模块的非测试部分合计，生产源码由 5,521 行增至 5,682 行，含导入、注释和空行。目录划分增加了 161 行生产源码，测试去除了五份重复的帧写入实现。

模块验收中，Provider 库 301 项和 CLI `e2e_pitfall_regressions` 23 项通过，Provider 全目标严格 Clippy 通过。CLI 回归使用隔离的 `ORBIT_HOME` 和四个测试线程，测试程序用时 34.41 秒。

在 x86_64 Linux GNU 上使用 Rust 1.100.1 和 `cargo build --release --locked -p orbit-cli --bin orbit` 构建 `e7e65105`。CLI 原始体积 53,934,400 字节，`gzip -n -9 -c` 为 18,561,457 字节，SHA-256 为 `3053fd03eedea2e97b69570fab7f718556614bc7a1e0d708c980283da99e9d32`。相对同版本 daemon 恢复里程碑的测量，分别增加 20,608 字节和 9,093 字节。全新 `ORBIT_HOME` 下的 `orbit doctor` 退出码为 0。设备内存、能耗和正式发布包留待相应平台验收。

## 接手批次三十五 · Codex shim 启动与握手

将账号目录启动锁、shim 启动、初始化握手及 RPC 响应读取集中到 `codex/launch.rs`。同一个 `CODEX_HOME` 在目录首次创建前后共用启动锁，独立槽位各用一把锁。新进程在写入 `initialize` 前预留 RPC 编号，并在 `initialized` 写入后释放启动锁。已有 shim 走重接路径。核对了会话启动、模型探测和 actor 打开线程的调用点。迁移后的函数体逐字一致，调整了两个内部函数的可见性和测试导入。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/codex.rs` | `88173093cb3f4b462991675884e9788c70e44066` | 1–245、733–1070、2335–2406、4921–4985、5133–5182、7795–7872 | 启动串行化、握手、打开线程、重接引导、模型探测启动与账号槽位锁测试 |
| `crates/orbit-providers/src/codex/launch.rs` | `8e30ebf0e2873b17297dfeba4a7c72be8efbd115` | 1–259 | 对照迁移后的启动与初始响应处理 |
| `crates/orbit-providers/src/codex/requests.rs` | `a3bb75825bcfa4a0eace6c9ed0074393fd1a4efb` | 1–202 | 参数生成、权限模式、模型、Fast Mode 与 Plan |
| `crates/orbit-providers/src/codex/tests/launch.rs` | `20e933fd67cd2138a093a2110548653c166eb1d8` | 1–228 | 启动参数、Fast Mode、分叉与恢复、Plan 退出 |

驱动入口由 8,803 行降至 8,560 行，生产源码合计增加 16 行。Provider 库四线程 301 项、全目标严格 Clippy 和差异检查通过。线程打开的回退与 actor 的持久化状态恢复留在后续批次。

## 接手批次三十六 · Codex 线程打开与回退

把启动、恢复与分叉线程的 RPC 和结果处理移入 `codex/launch.rs`。已有 shim 优先使用持久化线程 ID。请求前按原顺序持久化 RPC 编号。恢复失败时启动新线程，并把会话上下文留给下一条提示。启动器在仅允许原生分叉的路径上结束旧尝试，由首次提示触发后续启动。核对了七个失败出口、shim 终止条件、模型选择优先级和回退通知。对照迁移前后的分支，除参数借用、返回值和格式化外一致。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/codex.rs` | `61fd0282fb0458207a85024345be8cbcf2d5d07d` | 550–821 | actor 的 ID 初始化、线程打开和重接段落 |
| `crates/orbit-providers/src/codex.rs` | `f94e1aacd5192b03f3cf63f8637943d9ef9c0702` | 566–601 | 新线程结果与 actor 初始化的衔接 |
| `crates/orbit-providers/src/codex/launch.rs` | `dbf029d8cc00ed7437460fff1c3aee7ce22fcc50` | 264–495 | 比对迁移后的返回值、回退顺序及模型映射 |

驱动入口由 8,560 行降至 8,361 行，生产源码合计增加 37 行。Provider 库四线程 301 项和全目标严格 Clippy 通过，涵盖恢复时的显式模型、RPC 编号持久化失败和重接时的片段隔离。

## 接手批次三十七 · Codex 账号身份与配额

将只读账号识别和配额探测迁至 `codex/account.rs`。账号身份读取沿用 API key 和登录令牌的判定，配额探测沿用现有请求、槽位标签和时间窗口解析。默认目录仍由启动模块解析，Daemon 调用继续通过原公开入口。迁移后的定义逐字一致。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/codex.rs` | `f94e1aacd5192b03f3cf63f8637943d9ef9c0702` | 3551–3822、4047–4051 | 账号文件、登录状态与配额窗口的各分支 |
| `crates/orbit-providers/src/codex/account.rs` | `f6336975f534db59e74a1e6ffdd5d44628420d12` | 1–288 | 迁移对照与依赖范围 |

驱动入口由 8,361 行降至 8,086 行，生产源码合计增加 13 行。Provider 库四线程 301 项和全目标严格 Clippy 通过。现场配额接口本批未调用。

## 接手批次三十八 · Codex 账号槽位会话迁移

将槽位间的 Codex 会话迁移集中到 `codex/transfer.rs`。迁移依次查找源记录、移除推理及账号相关字段、补足会话事件、重排已有序号，再将临时文件重命名到目的目录。Daemon 在迁移成功时保留线程引用，失败时用近期会话上下文交接。迁移后的定义逐字一致。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/codex.rs` | `672fe8032cbeb2d1397a8d3055df272671fbab68` | 3555–3776、7078–7153 | 源文件定位、JSONL 清理、补足事件、写入与原有迁移断言 |
| `crates/orbit-providers/src/codex/transfer.rs` | `e967391b76a19e30a1f77d155ee0bdc2163e7e11` | 1–228 | 对照迁移后的公开入口、辅助函数和报告字段 |
| `crates/orbit-daemon/src/manager/lifecycle.rs` | `dbae8df198c00cd5b132f23ee95241e3f15eb618` | 4125–4227 | 账号目录选择、迁移回退与持久化线程引用 |

驱动入口由 8,086 行降至 7,865 行，生产源码合计增加 7 行。Provider 库四线程 301 项和全目标严格 Clippy 通过，包含迁移字段清理、合成会话事件和序号连续性断言。

## 接手批次三十九 · Codex 模型目录

将实时查询、`models_cache.json`、内置回退及模型和推理选项映射迁到 `codex/catalog.rs`。对照了配置默认模型的优先级、目录过滤、Fast Mode 能力字段和启动锁释放时机。生产定义逐字一致，两项既有测试随目录迁移，测试断言一致。第一次编译发现三处测试仍依赖入口中的异步读取导入，已把导入放到测试作用域。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/codex.rs` | `688335f864bb0cf3e1eedd202dedabda9ccbd1bf` | 3567–4192、4245–4272、5324–5348 | 实时目录、缓存、内置模型、配置和能力判断 |
| `crates/orbit-providers/src/codex/catalog.rs` | `02fbfdf83f35fc3949c0940397971b971a76cacf` | 1–640 | 对照目录迁移后的实现与依赖范围 |
| `crates/orbit-providers/src/codex/catalog/tests.rs` | `8ab9cb8d32bed458cb370e66d9739eb968509281` | 1–56 | Fast Mode 能力和推理等级回退 |

驱动入口由 7,865 行降至 7,188 行。Provider 库四线程 301 项和全目标严格 Clippy 通过。

## 接手批次四十 · Codex 工具明细与状态映射

将命令展示、文件改动明细、输出预览截断和工具状态映射集中到 `codex/tools.rs`。对照了事件分发中明细缓存的写入和读取，以及文件审批对具体路径的要求。多文件、路径不明或截断的明细仍只提供本次审批选项。迁移的函数体与既有断言逐字一致。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/codex.rs` | `b4d058da0f1ec540a94244016fc90818b2f0757a` | 2509–2613、2624–2660、2904–3055、3190–3567、4635–4674 | 明细缓存、审批映射、展示函数及多文件断言 |
| `crates/orbit-providers/src/codex/tools.rs` | `7e312d1146ef054abd4eef732758a4a92912b3af` | 1–207 | 迁移后的辅助函数和测试 |

驱动入口由 7,188 行降至 6,996 行，本批源码及测试合计增加 15 行。Provider 库四线程 301 项和全目标严格 Clippy 通过。

## 接手批次四十一 · Codex 审批与用户问答

将 app-server 的审批请求、问答和取消响应集中到 `codex/permissions.rs`。审阅覆盖已有决定的重放检查、数字和字符串 RPC ID、审批队列顺序，以及文件、沙盒、计划与旧版审核的不同响应。确认取消仍先清空顺序，再回复待处理审批与问答。迁移前后的定义和断言逐字一致，只有父模块所需的可见性调整。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/codex.rs` | `0ab94e66f97dc4f05d892f86298f9bd4c2c3c04e` | 46–141、193–214、1332–1570、2198–2284、2901–3426、5706–5776 | 待审批结构、请求解析、回复、队列状态与序列化断言 |
| `crates/orbit-providers/src/codex/permissions.rs` | `210d8d08518be2edfe7136e144bef11ddb156d6d` | 1–704 | 逐字对照迁移定义和测试 |

驱动入口由 6,996 行降至 6,312 行。Provider 库四线程 301 项和全目标严格 Clippy 通过。一次文本迁移把模块声明也加到了测试导入处，格式检查发现后已移除重复声明。

Claude Code 驱动的 PR #276 于 2026-12-15 13:45 UTC 合入 `main` 的 `11381060`。九项适用 CI 检查通过，iOS 两项和 Android 一项按变更范围跳过。合入树与 CI 验证的 `9346f2e1` 一致，Codex 分支迁至合入点后的树与迁移前一致。

## 接手批次四十二 · Codex 通知与回合状态

将 app-server 通知分发迁至 `codex/notifications.rs`。沿调用链核对了线程过滤、重放时的片段拼接、回合结束后的队列激活、用量事件、计划审批和回合兜底。保持 actor 侧的回放判断和事件顺序，迁移定义仅调整必要可见性。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/codex.rs` | `d0bc109dfefb2e44994024fa82105c28aaebbdc4` | 61–72、135–160、690–846、1630–1915、2119–2783 | 通知入口、回放、片段、工具、计划与结算 |
| `crates/orbit-providers/src/codex/notifications.rs` | `502b5ef5004dd4c71f97aa1255a1d3b11c8cf6d6` | 1–696 | 迁移定义对照及依赖 |

驱动入口由 6,312 行降至 5,639 行。Provider 库四线程 301 项和全目标严格 Clippy 通过，包含重接片段去重、审批取消、回合兜底和子线程结算。

## 接手批次四十三 · Codex 子线程状态与回填

将子线程状态、旧版协作工具事件和历史补读归入现有的 `codex/subagents.rs`。核对显式父子关系、占位项结算、同名消息隔离、历史回复晚于实时输出时的优先级，以及可选历史 RPC 与主回合响应的分流。既有事件字段和顺序保持一致。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/codex.rs` | `2c9999af8bbff5ecbecb47882e027925535efd2e` | 62–151、1765–1789 | 状态所有者、占位项、终态和历史响应入口 |
| `crates/orbit-providers/src/codex/notifications.rs` | `502b5ef5004dd4c71f97aa1255a1d3b11c8cf6d6` | 409–560 | 旧版协作工具的关联、消息和状态映射 |
| `crates/orbit-providers/src/codex/subagents.rs` | `168acaf147f56d633727392f69a712ecdd49aca7` | 1–529 | 子线程识别、转发、补读和两项回归测试 |
| `crates/orbit-providers/src/codex/subagents.rs` | `379c50297d4449dc77d5aabf1bc08d6f5207d737` | 21–145、224–383 | 核对迁移后的状态、分流和旧版工具处理 |

驱动入口由 5,639 行降至 5,554 行。首次严格 Clippy 报告入口残留的未使用导入，移除后复跑 Provider 库四线程 301 项和全目标严格 Clippy，均通过。

## 接手批次四十四 · Codex 回合投递

将即时发送、队列发送与中断请求的 shim 投递集中到 `codex/dispatch.rs`。即时与队列发送共用 actor 的投递方法，直接读取同一个会话状态。核对 RPC 绑定在写入前持久化，写入确认前不发投递回执，确认超时保留待判定的 RPC，确认失败回滚。即时发送仍保留失败分类，队列发送仍按调用方指定的策略决定是否退出 actor。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/codex.rs` | `cdaec08c927cf74f14d86366a55b7dd23e34a200` | 64–145、234–365、732–967、1006–1142、1780–2016 | 回放状态、即时和队列投递、RPC 托管与回执 |
| `crates/orbit-providers/src/codex/dispatch.rs` | `c24123dbb18436949c89c13118b61a53adc49ef8` | 1–254 | 对照调用参数、请求、回退和事件顺序 |

驱动入口由 5,554 行降至 5,241 行。Provider 库四线程 301 项和全目标严格 Clippy 通过。

## 接手批次四十五 · Codex 测试布局和共享 shim 夹具

将入口中的测试按启动、回合、审批和子线程分文件。六处逐字一致的 stdout 写入复用现有夹具，两处没有 flush 的写入时序保持原状。比较前后两次测试日志，25 个 Codex 测试函数全部对应且通过。首次 Clippy 找到两处夹具迁出后未使用的导入，移除后复跑 301 项库测试和全目标严格 Clippy，均通过。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/codex.rs` | `738333a43e88576bd27148d83d2f7fd442f23a7e` | 1775–1799、1997–2021、2184–2205、2448–2473、2793–2814、2989–3010、3435–3456、4035–4056、4310–4323 | 比较原始八处写入夹具与公用写法 |

入口由 5,241 行降至 1,702 行。此批核对夹具和测试集合，测试断言逐行审阅另行记录。

## 接手批次四十六 · Codex 命令处理

将客户端发来的发送、中断、设置、审批回复和投递查询归入 `codex/commands.rs`。对照了原生回合已就绪、启动中、审批挂起和投递未确认时的分支。核对权限写入失败时恢复待处理请求、计划驳回后继续队列，以及关停时 actor 退出。验证迁移的命令和设置处理函数体逐字一致。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/codex.rs` | `39beb1ebe7a4edb743a291492888b6a0b75d71a1` | 147–548、660–1499 | 启动状态、命令边界、写入和 shim 帧顺序 |
| `crates/orbit-providers/src/codex/commands.rs` | `58541bf71d2a0dd3c058d7654eb3221c847f5bcf` | 1–668 | 对照迁移定义及依赖 |

驱动入口由 1,702 行降至 1,052 行。Provider 库四线程 301 项和全目标严格 Clippy 通过。

## Codex 驱动验收

这组改动将启动和线程恢复、模型与账号、回合投递、审批、事件处理和原生子线程迁入各自模块。即时和排队的提示共用同一投递方法。审批和投递按原有顺序持久化与确认，子线程按会话 ID 分发。驱动入口由 8,803 行降至 1,052 行。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/codex/requests.rs` | `a3bb75825bcfa4a0eace6c9ed0074393fd1a4efb` | 1–202 | app-server 参数、线程启动与恢复、计划模式和审批请求 |
| `crates/orbit-providers/src/codex/usage.rs` | `bbb3a418b09b1a43f8132edb83a99d1f4d867606` | 1–431 | 用量累计、上下文压缩、回放去重和缓存输入 |
| `crates/orbit-providers/src/codex/tests/launch.rs` | `8a33285e7a027a6965633abe17fdc9010719cce6` | 1–230 | 启动握手、模型和账号请求的测试 |

`fe01e3f8` 四线程 Provider 库测试 301 项与 CLI pitfall 端到端测试 23 项通过。Provider 全目标严格 Clippy、全仓格式、文档索引和版本同步检查通过。发布版 CLI 使用新建数据目录执行 `doctor` 成功。

以 `11381060` 为对照，两个版本均使用 Linux x86_64 和 Rust 1.100.1，执行 `cargo build --release --locked -p orbit-cli --bin orbit`。压缩使用 `gzip -n -9`。

| 指标 | `11381060` | `fe01e3f8` | 差值 |
| --- | ---: | ---: | ---: |
| CLI 字节数 | 53,934,400 | 53,933,856 | −544 |
| gzip 字节数 | 18,561,457 | 18,562,783 | +1,326 |

基线二进制的 SHA-256 为 `3053fd03eedea2e97b69570fab7f718556614bc7a1e0d708c980283da99e9d32`。重构版本的 SHA-256 为 `49809efe0a7d99bbffe34b07ed0b23c323d6830f356905f1017af0571270154e`。迁移后的启动、审批、回合和子线程测试仍有逐行审阅待补。各端 CI、实机耗电与视觉对照继续在整仓验收中跟踪。

## 上游同步 · `74f637bc`

同步 Harmony 模型选择修复（#278）、媒体预览（#275）和异步编排通知更新（#277），合入无冲突。这些更新未触及 Provider crate。检查了全仓、CLI 和 daemon 的新增媒体依赖，以及 `HostInfo.supports_media_preview` 在旧对端缺失时的默认值和 Core 入站消费路径。Codex 体积对照的两个构建均早于此次依赖更新。上游其他源码的逐行区间仍待登记。

## 接手批次四十七 · Pi 模型列表和思考档位

把备用列表、实时列表解析与探测移入 `pi/catalog.rs`，保留原有公开函数。备用列表和实时列表复用默认模型与思考档位定义。为既有表格测试补充断言，核对默认模型一致，支持思考的模型使用同一档位列表。保留表格中的模型顺序、同名标签区分和八秒失败回退。启动参数与运行时设置共用既有的思考级别映射。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/pi.rs` | `8677c5fb19c701226be0dee35a265af925a0707d` | 220–540、3509–3609、4921–4937 | 实时与备用列表、启动参数、设置确认与测试 |
| `crates/orbit-providers/src/lib.rs` | `403a198dd33f82d0e48a03cab56db31f3983a281` | 750–811 | Provider 发现与 Pi 模型探测入口 |
| `crates/orbit-providers/src/pi/catalog.rs` | `f19e7b190766871bb58428536fa867aa2cb9dd87` | 1–252 | 核对迁移和定义复用 |

Pi 入口由 4,937 行降至 4,682 行。全套 Provider 库四线程 301 项及全目标严格 Clippy 通过，包括曾出现启动超时的 Pi 自动压缩测试。下一批审阅用量、启动与恢复等 actor 路径。

## 接手批次四十八 · Pi 回合用量

将消息用量解析、逐步累计和回合内外的用量事件移到 `pi/usage.rs`。保留兼容字段、最后一次调用的上下文占用、完整成本覆盖的判定，以及历史回放跳过重新计量的条件。核对回合完成时用量先于投递结算发送，挂起的实时回合恢复原累计值。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/pi.rs` | `8677c5fb19c701226be0dee35a265af925a0707d` | 616–906、2976–3019、3085–3138、4829–4919 | 流式片段恢复、消息用量、计量顺序与费用断言 |
| `crates/orbit-providers/src/pi/usage.rs` | `ca8c7344484d4594ae7378eb5e68b65e526fbcca` | 1–266 | 模块迁移、消息入口和既有断言 |

Pi 入口由 4,682 行降至 4,435 行。Provider 库四线程 301 项及全目标严格 Clippy 通过。

## 接手批次四十九 · Pi 启动与握手

将 Pi 的启动参数、shim 连接、MCP 配置生命周期、`get_state` 握手移入 `pi/launch.rs`。对照恢复失败的调用路径，确认旧 shim 退出、序号复位、新会话准备和交接上下文注入保持原顺序。对照启动清理调用，确认只清理由快照选出的失效配置。移入文件的生产逻辑经逐字比较，差异限于模块边界和可见性。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/pi.rs` | `8677c5fb19c701226be0dee35a265af925a0707d` | 1–220、464–615、913–1055、1585–1750、3748–3787、4555–4706 | 配置和回收、启动参数、握手、恢复及测试 |
| `crates/orbit-daemon/src/manager/mod.rs` | `f084fede80096f2199de47eddb663432968f8ce5` | 1641–1677 | 启动快照、存活会话保护及回收 |
| `crates/orbit-providers/src/pi/launch.rs` | `6fa402d3bb91cc5136ea534d652e6db243cce189` | 1–503 | 核对迁移内容 |

Pi 入口由 4,435 行降至 3,955 行。Provider 库四线程 301 项和全目标严格 Clippy 通过。

## 接手批次五十 · Pi 工具详情

将工具结果预览和时间线详情映射移入 `pi/tools.rs`，并迁移文件行范围和整数溢出的现有测试。核对工具开始、更新和结束帧沿用同一映射及缓存，受管任务和文件差异仍调用共享实现。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/pi.rs` | `8677c5fb19c701226be0dee35a265af925a0707d` | 1080–1300、3020–3084 | 结果预览、工具详情、事件顺序及缓存 |
| `crates/orbit-providers/src/pi.rs` | `02089e6a727a1b4d935a0fbdf095a0790d7bb513` | 2828–2873 | 文件行范围和整数溢出测试 |
| `crates/orbit-providers/src/pi/tools.rs` | `7b6797acc1890544409375c5cf1c79eb276a8b08` | 1–277 | 核对迁移后的映射和测试 |

Pi 入口由 3,955 行降至 3,690 行。映射函数经逐字比较，改动限于可见性。Provider 库四线程 301 项和全目标严格 Clippy 通过。

## 接手批次五十一 · Pi 运行时设置

将模型、思考档位的请求和 RPC 确认移到 `pi/settings.rs`。提交路径直接使用 actor 中的命令编号、当前 Provider 和待确认批次，省去逐一传递这些状态的包装函数。保留设置请求的回执门控、无请求 ID 的兼容响应和重连后的确认重试。提示词与压缩失败的处理仍由原调用点执行。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/pi.rs` | `f5103dbd94879506002961e050d887f87183302d` | 268–298、462–485、792–801、882–889、1264–1282、1700–1810、2412–2510、2718–2723、2920–2929 | 派发门控、设置请求、在线与重连确认、现有测试 |
| `crates/orbit-providers/src/pi/settings.rs` | `70defb38e178d98555ef9cf8eddc8ad89ed35317` | 1–230 | 请求和响应拆分及状态归属 |

Pi 入口由 3,690 行降至 3,452 行。Provider 库四线程 301 项和全目标严格 Clippy 通过。测试覆盖配置回包缺少 ID 以及模型、Provider 和思考档位的实际 RPC 参数。

## Codex 驱动合入与 v0.15.28 同步

PR #280 的九项适用检查通过，Android 和两项 iOS 检查按改动范围跳过。首次编排 E2E 的空闲清理场景失败，同一提交 `41c6aae1` 的单任务重跑通过。PR 已合入 `f8f04bf9`，主线文件树与合并前预演的 `a569d78d99a66effc26463d9bc33eab5fc8c4945` 一致。Pi 分支从此合入点继续。

逐行检查 `74f637bc..b2dd2455` 的差异，确认该发行提交新增 13 行发行说明，其余 17 个文件仅调整 0.15.28 的版本和构建号。

| 文件 | 旧 Blob 与实读删除行 | 新 Blob 与实读新增行 |
| --- | --- | --- |
| `CHANGELOG.md` | `29a07ab71e35299724332617e1f337a1931f1a2d` · — | `556922fc60f3131b7b4de130c044ab7b47aaa6e2` · 13–25 |
| `Cargo.lock` | `59f5537f4fb9c2093265fdf8d9e84b7ece7b2f8d` · 2528、2562、2591、2604、2625、2677、2697、2712、2724、2745、2763、2780、2796、2815 | `c846232fd1aa1dd6b56f0c879c8e3fb15f480fa9` · 2528、2562、2591、2604、2625、2677、2697、2712、2724、2745、2763、2780、2796、2815 |
| `Cargo.toml` | `837dbeb09465051cfbfec81a5bfa84c29a3b5334` · 24 | `c927a2ce38c2dec1e4a640b9809096efd3aa9b83` · 24 |
| `apps/android/app/build.gradle.kts` | `6b90f61717876376ec308fa960487060fdfb75ee` · 49–50 | `d6b6fe6722e7d4b0dab9b224c214716f6df449c8` · 49–50 |
| `apps/desktop/package-lock.json` | `0730ee81fa16d331179346820cfb48fd8755e0ec` · 3、9 | `130549dd3e5705970c5ede5f3d94b21c0f863919` · 3、9 |
| `apps/desktop/package.json` | `8779fde8b8bf91e58d57173f9f20c725e60fa92b` · 4 | `11d0813aa12adf8e7ec109b462f1680e670a366d` · 4 |
| `apps/desktop/scripts/smoke-render.mjs` | `19910bcbf5757f419cf2133a7263aadf78886900` · 60、194、196 | `79a0a91d0c546202f4d647e1be33f2bf25cfd857` · 60、194、196 |
| `apps/desktop/src-tauri/Cargo.lock` | `6f9c191ba382a049073df5f00501fe69b7e1df33` · 3250、3279、3300、3328、3340、3361、3378、3394 | `ca1346bfec40e43db3fdb0c1b2e842a7cd13f08c` · 3250、3279、3300、3328、3340、3361、3378、3394 |
| `apps/desktop/src-tauri/Cargo.toml` | `7f01fad926ab27b582ed422d80e0765f057fa55c` · 3 | `701872679d537d49054a4e4b34a333b4d20d70fa` · 3 |
| `apps/desktop/src-tauri/tauri.conf.json` | `142aa3e85ce40388dcad40fe01672dbfeea6242d` · 4 | `a95b60fa50fb2851f90e4708450d183bd82ef83c` · 4 |
| `apps/desktop/src/components/settings/general-section.tsx` | `a2bb3ef33659175d726c8f6710777b3085761a6f` · 49 | `0630782c54dc851797902f0cfcffa33e6e79ee38` · 49 |
| `apps/desktop/src/lib/ipc/client.ts` | `aca06e01cbc4e195ca1c5b85b30f690ee9615258` · 783 | `631d9ebd6ee2033c1fe43a560489855452cab0c1` · 783 |
| `apps/docs/package-lock.json` | `2ba02a34f3bcbb98df44c416b4a8d42b9bf5ddb4` · 3、9 | `2de7628acbff51859396f9c74a7e038029b65487` · 3、9 |
| `apps/docs/package.json` | `083555538242676d49b85037139b4065789466df` · 4 | `f2ff023faf653380e6642ecc3a4aab6719249496` · 4 |
| `apps/docs/src/data/landing-copy.ts` | `1cb49f5f9173d7776c0ac88b7bc42d2233498681` · 3 | `ab0336cec01327ace8d466b4b84f7cec9b94fee0` · 3 |
| `apps/harmony/AppScope/app.json5` | `c31f2471119a8025589983a93009c0f814086c09` · 5–6 | `525cf9a96856c523a772f5d1e28459cb41a83a58` · 5–6 |
| `apps/ios/Sources/Store/OrbitIosStore.swift` | `183b49284a20fa29b27005dcc596d3988c44e2fd` · 10562 | `36924bdcf98041e91c25747a7a29e012f9981e38` · 10562 |
| `apps/ios/project.yml` | `74458349ebd420c6c67d63540b7dfe9898904321` · 13–14 | `bb1974df05e6f74f5c27de178bb1b654c9ffb4f3` · 13–14 |

## 接手批次五十二 · Pi 流式消息与重连片段

将文本、思考片段和持久化片段恢复放入 `pi/stream.rs`。片段 ID 由同一函数分配，每个增量帧省去一次预先复制回合标识。恢复时保留起始帧之后的延迟装载，以及来源不明确的片段的协调路径。最终消息仍先于用量事件发出。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/pi.rs` | `760dcc22683be71ba4910a3c92fe6c4166452015` | 46–155、205–221、614–661、1732–1779、1983–2105、2816–2857 | 流式状态、恢复、文本回退、增量解析及重连续接断言 |
| `crates/orbit-providers/src/pi/stream.rs` | `f7cf04ae377a43dbdd465158c86d357efff63e80` | 1–305 | 迁移后的流式片段处理与 ID 分配 |

Pi 入口由 3,452 行降至 3,159 行。在 v0.15.28 上 Provider 库四线程 301 项和全目标严格 Clippy 通过。重连续接测试检查旧片段未重复输出、后续片段 ID 和文本准确以及游标向前推进。

## 接手批次五十三 · Pi 扩展交互

将扩展通知、确认对话框、提问及恢复逻辑集中到 `pi/extension_ui.rs`。确认请求仍先登记持久化路由再通知客户端。写入失败时保留待处理请求以便重试，成功后用原始帧序号记录确认，再发出交付回执与状态更新。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/pi.rs` | `ab698d9d94d9d0b04c2f4dc694e0501d44a20736` | 49–63、97–134、527–559、1025–1058、1095–1220、1692–1709、1796–1980 | 挂起请求、启动恢复、取消、决策、通知与交付 |
| `crates/orbit-providers/src/driver/types.rs` | `88e4492ff72c95901093988348b69727528d6310` | 276–290、617–639 | 持久化路由与回执类型 |
| `crates/orbit-providers/src/driver/receipts.rs` | `1e400e6e9ea694664c0ff91a745338927d522588` | 10–91 | 已确认请求的序号匹配及 shim 写入回执 |
| `crates/orbit-providers/src/pi/extension_ui.rs` | `9962e27103039b0343b75dc2d7930f16387687e0` | 1–374 | 请求、决策、恢复与状态更新的迁移 |

Pi 入口由 3,159 行降至 2,819 行。Provider 库四线程 301 项和全目标严格 Clippy 通过。

## 接手批次五十四 · Pi 驱动测试

将七项驱动测试与夹具迁至 `pi/tests.rs`。对照迁移前后的断言和脚本内容，差异限于导入、平台条件与格式。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/pi.rs` | `b273a2d2e06ee4e69cc5329c3367ada91f63ea56` | 1641–1790、2183–2224、2546–2698 | 测试夹具、启动配置、重连断言和 MCP 清理 |
| `crates/orbit-providers/src/pi/tests.rs` | `783b71ee482e79c8f8c7d606d77a6609f765a604` | 1–25 | 测试导入、平台条件和脚本夹具 |

Pi 入口由 2,819 行降至 1,642 行。四线程 Pi 模块 10 项与 Provider 全目标严格 Clippy 通过。

## 接手批次五十五 · Pi 命令与排队优先级

将 RPC 命令处理迁入 `pi/commands.rs`。普通排队、被扩展请求阻塞的插话、中断替换共用一次入队，排队回执和实际入队都采用 `deferred_priority_for`。保留未确认写入的独立排队路径、即时插话的原回合归属、取消对话和中断失败的先后顺序。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/pi.rs` | `b273a2d2e06ee4e69cc5329c3367ada91f63ea56` | 59–279、639–1102 | 交接上下文、命令构造、队列、控制回执 |
| `crates/orbit-providers/src/driver/actor_common.rs` | `439e94eb24609c9564c80c5d73b567fa51760e93` | 42–70、424–526 | 优先级、去重、即时插话、队列和回执 |
| `crates/orbit-providers/src/driver/runtime.rs` | `3bb2142f5e7078b13fbefd973ef38ccc79a9e056` | 290–328 | 先激活、再运行、最后通知交付 |
| `crates/orbit-providers/src/driver/types.rs` | `88e4492ff72c95901093988348b69727528d6310` | 860–895 | 激活事件与帧边界 |
| `crates/orbit-providers/src/pi/commands.rs` | `85320b986de55e4cdab16a7189f41d597c79d81d` | 1–462 | 迁移与合并后的命令处理 |
| `crates/orbit-providers/src/pi/tests.rs` | `7386f999c7965170be499adce8e3607013f27413` | 1–22 | 命令夹具和导入 |

入口由 1,642 行降至 1,141 行。以是否有活动回合、是否有待处理扩展请求、三种发送行为和两类来源枚举 24 种组合，新旧分支的调度结果一致。迁移和合并分支后分别通过 Provider 四线程 301 项和全目标严格 Clippy。

## 接手批次五十六 · Pi 入站事件与重连回放

将帧归属、历史回合切换和 Pi 事件路由迁入 `pi/frames.rs`。共用压缩成功后的通知和上下文清零。工具启动、进度、收尾在 `pi/tools.rs` 共用解析和事件发送，仍在启动时结束上一个文本片段，完成时从缓存取走详情。保留回放期的用量隔离、前台回合恢复、队列等待和退出时冲刷帧边界的顺序。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/pi.rs` | `145b21541d258879c4aa9e54401e4512ac08f7c9` | 1–604 | 状态、恢复、启动失败回退、优先处理回放与重试定时器 |
| `crates/orbit-providers/src/pi.rs` | `e3128939086a7bc9f52d255b9983c7dad5da6b57` | 1106–1642 | 迁移前的入站处理 |
| `crates/orbit-providers/src/driver/actor_common.rs` | `439e94eb24609c9564c80c5d73b567fa51760e93` | 896–950 | 未确认写入的帧归属，回放队列持有原始行 |
| `crates/orbit-providers/src/pi/frames.rs` | `d5bd933e79d3a8c7ecafa263e1e09dc941093a4b` | 1–475 | 回放、控制回执、流式事件、结算和压缩 |
| `crates/orbit-providers/src/pi/tools.rs` | `51f5f56ddf7f4acfb1d04e2bec0e23d419391d38` | 1–70 | 工具缓存更新与终态发送 |

入口由 1,141 行降至 596 行。Provider 库四线程 301 项和全目标严格 Clippy 通过。

## Pi 驱动模块复核

核对 `f8f04bf9` 的 `pi.rs`。批次四十七至五十六在原始文件直接读过 2,000 行。用 Python `difflib.SequenceMatcher(autojunk=False)` 去掉行首缩进后，按连续至少 4 行的相同块，将各批实读区间和下表的完整测试文件映射回原文件。另有 2,918 行已在迁移前后的对应代码中读过。余下 19 行逐行补读，重点核对中断前的扩展请求取消和压缩通知计数。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/pi/tests.rs` | `05bae1d78da989dc6960a70ece47f61ccfe01f32` | 1–1179 | 启动参数、流式思考与工具、配置确认、重连游标、投递顺序、MCP 配置清理与压缩通知 |
| `crates/orbit-providers/src/pi.rs` | `8677c5fb19c701226be0dee35a265af925a0707d` | 1317、1362–1363、1557、1989–1990、2188、3341、3610–3616、3699、4796–4798 | 补齐所有未映射行 |
| `crates/orbit-providers/src/pi.rs` | `26300071f39ef94bcfe02cc5dc3fbdc8f50eadaa` | 1–53、84–85、240–257 | 核对最终导入和模块声明，确认异常退出前先结束消息，复查测试用入口 |
| `crates/orbit-providers/src/pi/tools.rs` | `51f5f56ddf7f4acfb1d04e2bec0e23d419391d38` | 94 | 工具详情映射仅在模块内使用 |

对照整份差异，`d5fd60e9` 的 `crates/orbit-providers/src/pi.rs`（`2eeaccad5e135fc9a4fac301fb683cff447904cb`）到 `f8f04bf9` 只新增第 809–810、826、4866–4867、4875–4876 行的用量字段与断言。结合上述映射，原始基线中 Pi 驱动覆盖 1/1 文件、4,930/4,930 行，模块起点覆盖 4,937/4,937 行。最终入口相对批次五十六已读的前 604 行仅调整导入、模块声明和退出函数内联。工具文件后半段相对批次五十的已读实现只缩小了函数可见性。

按 `wc -l` 统计 `pi.rs` 和 `pi/*.rs`，入口由 4,937 行变为 596 行，模块合计 4,970 行（+33）。两侧均将 Unix 专用的 18 行测试入口、测试模块声明和测试正文计入测试，测试由 1,347 行变为 1,372 行（+25），其余代码由 3,590 行变为 3,598 行（+8）。共用队列优先级判断、工具事件组装和压缩成功后的通知路径，未增加运行时依赖。原有十项 Pi 测试全部保留，含之前出现过启动超时的自动压缩测试。

### Linux CLI 对照

同一 Linux x86_64 主机、Rust 1.100.1、v0.15.28，分别在 `f8f04bf9` 和 `968d7818` 执行 `cargo build --locked --release -p orbit-cli`。以 `wc -c`、`gzip -n -9 -c` 和 `sha256sum` 统计。临时文件系统空间不足中断了首次候选构建和整仓测试编译。迁移缓存并限制构建并发后候选构建通过，独立数据目录下的候选版 `orbit doctor` 正常退出。

| 提交 | 二进制字节 | gzip 字节 | 二进制 SHA-256 |
| --- | ---: | ---: | --- |
| `f8f04bf9` | 54,981,664 | 18,931,839 | `da1b6a5700d14f3d5064a770b0d8fe60b6c414e73e49ad18a5db30f33571431d` |
| `968d7818` | 54,981,440 | 18,929,506 | `c1fc7f565951f743d29a2facb1e029138e1a9a097e6a62ec1c7dac809965f879` |

可执行文件减少 224 字节，压缩后减少 2,333 字节。这次测量仅涵盖 Linux CLI，实际会话的内存、延迟和实机能耗待测。

## 上游同步 · v0.15.29

`02f7d0da` 合入 `7ddc77b3`。逐行复核 `f8f04bf9..7ddc77b3` 的差异。发行说明补入子代理异步唤醒和 Codex 驱动调整，另 17 个文件仅同步版本和构建号。

| 文件 | 旧 Blob 与实读删除行 | 新 Blob 与实读新增行 |
| --- | --- | --- |
| `CHANGELOG.md` | `556922fc60f3131b7b4de130c044ab7b47aaa6e2` · — | `1608998bd7936940fef429e5a2136b653b4da4d2` · 13–22 |
| `Cargo.lock` | `c846232fd1aa1dd6b56f0c879c8e3fb15f480fa9` · 2528、2562、2591、2604、2625、2677、2697、2712、2724、2745、2763、2780、2796、2815 | `94f8dfe0e081c44a413faae031ef4fb3618d4973` · 2528、2562、2591、2604、2625、2677、2697、2712、2724、2745、2763、2780、2796、2815 |
| `Cargo.toml` | `c927a2ce38c2dec1e4a640b9809096efd3aa9b83` · 24 | `81369571c1a00930874822c38b23320af23b604d` · 24 |
| `apps/android/app/build.gradle.kts` | `d6b6fe6722e7d4b0dab9b224c214716f6df449c8` · 49–50 | `5484584de86f913a0c29476746145b40c9238519` · 49–50 |
| `apps/desktop/package-lock.json` | `130549dd3e5705970c5ede5f3d94b21c0f863919` · 3、9 | `233fbfe49415ee8e79600e7cffd9cfad92a64e42` · 3、9 |
| `apps/desktop/package.json` | `11d0813aa12adf8e7ec109b462f1680e670a366d` · 4 | `c32d98efb0e28cb9afbb1612771e6ca69c76fb0f` · 4 |
| `apps/desktop/scripts/smoke-render.mjs` | `79a0a91d0c546202f4d647e1be33f2bf25cfd857` · 60、194、196 | `bfc107fd0fc45d6193834d73951a967df9259085` · 60、194、196 |
| `apps/desktop/src-tauri/Cargo.lock` | `ca1346bfec40e43db3fdb0c1b2e842a7cd13f08c` · 3250、3279、3300、3328、3340、3361、3378、3394 | `9bf2bfb1465399fe0b2e78adaaca187a1d4b9e7c` · 3250、3279、3300、3328、3340、3361、3378、3394 |
| `apps/desktop/src-tauri/Cargo.toml` | `701872679d537d49054a4e4b34a333b4d20d70fa` · 3 | `f07cd032b12e931e87aa190ac0028d2616b8977b` · 3 |
| `apps/desktop/src-tauri/tauri.conf.json` | `a95b60fa50fb2851f90e4708450d183bd82ef83c` · 4 | `bcce8d712d33f1b5b6514cd2886609d62bc2dd84` · 4 |
| `apps/desktop/src/components/settings/general-section.tsx` | `0630782c54dc851797902f0cfcffa33e6e79ee38` · 49 | `596163ffb43ec7ef186134bea082d7e1007468c5` · 49 |
| `apps/desktop/src/lib/ipc/client.ts` | `631d9ebd6ee2033c1fe43a560489855452cab0c1` · 783 | `e56caf5ba71913e41b42497a9ef97b4523841b3b` · 783 |
| `apps/docs/package-lock.json` | `2de7628acbff51859396f9c74a7e038029b65487` · 3、9 | `995a86463275320c8da0354e821e95b01561178e` · 3、9 |
| `apps/docs/package.json` | `f2ff023faf653380e6642ecc3a4aab6719249496` · 4 | `76ff151d25c4eca7c8d7383444186b1ddb78bc44` · 4 |
| `apps/docs/src/data/landing-copy.ts` | `ab0336cec01327ace8d466b4b84f7cec9b94fee0` · 3 | `74af7c0c964d5f0c4a6e4827636b5e4ea2f2615e` · 3 |
| `apps/harmony/AppScope/app.json5` | `525cf9a96856c523a772f5d1e28459cb41a83a58` · 5–6 | `da901f37732201850d8968118a66914bef8eb5b4` · 5–6 |
| `apps/ios/Sources/Store/OrbitIosStore.swift` | `36924bdcf98041e91c25747a7a29e012f9981e38` · 10562 | `8156b3c113b15a14531159fac1513e9acdaf74f9` · 10562 |
| `apps/ios/project.yml` | `bb1974df05e6f74f5c27de178bb1b654c9ffb4f3` · 13–14 | `7b232bd243b9aa1e778d7b35c86f3096dc9a29f0` · 13–14 |

## 接手批次五十七 · 侧会话计时与取消

将 `/btw` 的空闲期限、总时长和取消宽限期归到 `side_session/clock.rs`。Claude、Codex、ACP、Pi 各自的循环都从取消截止时间读取取消状态，去掉四个局部布尔值。保留各自的中断指令、先发中断再开始计时和原有事件优先顺序。Codex 通知任务仍用独立的回合状态处理异步回包。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/side_session.rs` | `a9fb18155c6daf0d1f7042a89935c6a5e98b354b` | 1–881、1238–1271、1484–1524、1885–1910、2010–2034、2214–2264、2704–2760、3188–3216、3276–3310、3567–3616 | 基线和 7ddc77b3 一致。启动入口、句柄、进程、事件与四类循环的取消和超时 |
| `crates/orbit-daemon/src/side_session.rs` | `eec4a433bb6f1a91ce1229dc1d7c88b17f5b76a2` | 1–125、1292–1410 | 复用键、事件汇总、请求超时与池内水位线 |
| `crates/orbit-providers/src/side_session/clock.rs` | `d0d0945fcd22cdd30d31b09f7e7290e8966ce48d` | 1–201 | 默认值、时钟、测试及可见性 |

原有 12 项侧会话测试先通过。增加一项测试，覆盖取消后活动不能推迟到期、空闲截止比宽限期早时保留原截止时间。四线程侧会话测试 13 项和 Provider 全目标严格 Clippy 通过。步骤缓存和各协议事件处理待续。

## 接手批次五十八 · 侧会话工具步骤

Codex 和 ACP 仅用历史步骤判断是否已出现及统计超时步数。发送完整事件后仅保留唯一 ID，避免在驱动内额外保留命令、路径、标签和详情。Claude 的工具结果和拒绝回包需要按 ID 找回原步骤，继续保留详情，把两处工具解析合并。Pi 只计数，沿用原路径。Daemon 仍汇总完整事件供 UI 展示和持久化。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/side_session.rs` | `a9fb18155c6daf0d1f7042a89935c6a5e98b354b` | 441–535、820–836、1303–1398、1452–1484、1544–1559、1965–2001、2153–2173、2851–2881、3238–3278 | 分类、四类事件、超时统计和回包对历史详情的依赖 |
| `crates/orbit-providers/src/side_session.rs` | `2fe73a39e8e81b5113407d9906dc7fdbe3e78fbc` | 413–507、711–726、1195–1256、1433–1447、1841–1885、2731–2761 | 确认迁移前事件与缓存读写 |
| `crates/orbit-protocol/src/side_question.rs` | `f18430dd41445cf444905c8dca0dfd07adc305c3` | 1–76 | 步骤标识、完整详情和序列化默认值 |
| `crates/orbit-providers/src/side_session/steps.rs` | `1a6602afc67d1fcb07ac8e412723a499d005e59d` | 1–158 | 分类、首次与重复事件、无开始事件的完成通知和断言 |
| `crates/orbit-providers/src/side_session.rs` | `77aa0c03ed9f3124be5a915fd256c0cdfaf39bdf` | 993–1016、3075–3096 | Claude 工具步骤和摘要回填测试 |

新增两项测试后，四线程侧会话 15 项和 Provider 全目标严格 Clippy 通过。完整 Provider 套件和多协议串联待模块复验。

### 步骤缓存对照

Linux x86_64、Rust 1.100.1。提取 `7ddc77b3` 与本批的 `upsert_side_step`，使用同一份未优化的测试依赖和 `rustc -O` 编译同一程序。固定 CPU 7，每档两种实现交替顺序各启动 100 个独立进程。每个唯一 ID 连发开始、更新、完成三个事件，命令为 1,024 个 ASCII 字符，最后一次强制更新。逐条通过 Tokio 无界通道发送和取走，断言种类、内容和最终唯一 ID 数。耗时按整组循环排序，取第 50、95、99 个值。内存取循环结束仍持有缓存时的 VmRSS 减去循环开始前 VmRSS 的中位数。

| 唯一步骤 | 原耗时 p50 / p95 / p99（ns） | 改后耗时 p50 / p95 / p99（ns） | 原 RSS 增量（KiB） | 改后 RSS 增量（KiB） |
| ---: | ---: | ---: | ---: | ---: |
| 32 | 66,710 / 447,342 / 557,725 | 37,328 / 63,258 / 351,807 | 92 | 40 |
| 512 | 943,212 / 1,614,766 / 2,107,865 | 480,589 / 1,064,562 / 1,222,736 | 778 | 94 |
| 4,096 | 10,079,660 / 10,881,882 / 11,115,369 | 4,672,722 / 5,157,566 / 5,666,074 | 5,812 | 456 |

本机保留 600 行原始样本，CSV SHA-256 为 `e5bd6f930f3d064b9c5716c8323d4d34b6698328664e115ae8cfc74f624c157d`。微基准只测步骤记录与通知，包含分配器开销。真实侧会话、Daemon 总内存、UI 延迟和能耗另行验收。

## 接手批次五十九 · 侧会话进程与管道

将子进程、管道处理、错误输出收集和沙箱包装集中到 `side_session/process.rs`。四种 Provider 共用进程配置。明确删除四项继承的 Orbit 凭据，保持先加载缓存环境、后应用沙箱环境的顺序。去掉命令构造函数中三个调用者都丢弃的沙箱等级返回值。保留 stderr 收集上限、各协议启动握手和清理顺序。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/side_session.rs` | `a9fb18155c6daf0d1f7042a89935c6a5e98b354b` | 882–2047 | Claude 启动和单轮收尾，Codex 共享进程、分发与退出 |
| `crates/orbit-providers/src/side_session.rs` | `77aa0c03ed9f3124be5a915fd256c0cdfaf39bdf` | 228–412、573–722、752–776、871–991、1424–1454、2083–2107、2264–2286、2842–2939 | 共用管道、不同启动者及进程所有权 |
| `crates/orbit-providers/src/side_session/process.rs` | `33d1af8853f1522b170b8245c09e33e2c6c07cd1` | 1–206 | 拆分后环境处理、错误边界、管道读写和清理 |

原有 15 项侧会话测试通过。Provider 全目标严格 Clippy 通过。各 Provider 按协议归档后复验完整套件。

## 接手批次六十 · Pi 侧会话

将 Pi RPC 的配置、运行循环和流式事件移入 `side_session/pi.rs`，由原 Provider 分发入口调用。保留工具列表、模型校验、空闲与硬截止以及取消后的返回路径。同步 `main` 的 Pi 主驱动合入提交 `506c115c`，合并只需拼接双方的台账追加内容。主驱动原始行和拆分项已在批次四十七至五十六登记。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/side_session.rs` | `a9fb18155c6daf0d1f7042a89935c6a5e98b354b` | 2048–2255、3038–3584 | Codex 轮次及等待，ACP 权限响应结尾，Pi 启动到结束，部分测试 |
| `crates/orbit-providers/src/side_session/pi.rs` | `698b2c9ff8e9620bc828d4c7e46163093142440b` | 23–265 | 移入的 Pi RPC 实现 |
| `crates/orbit-providers/src/side_session.rs` | `ea8e28460168a8cec222664535f48044911221e2` | 345–355、2611–2679、2900–2928、3010–3030、3080–3109 | Provider 分发与后续迁移的测试边界 |

四线程侧会话测试 15 项和 Provider 全目标严格 Clippy 通过。Pi 主驱动 PR #283 九项适用 CI 通过，合入文件树与预期 `58c5557e` 一致。Pi 侧会话的独立运行路径和 ACP 串联验证待模块复验。

## 接手批次六十一 · Claude 侧会话

把 Claude stream-json 进程启动、原生 fork、上下文回退、流式事件和对应测试移入 `side_session/claude.rs`。保留调用方使用的两个公开函数路径。参数构造的注释现在紧邻所描述的函数。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/side_session.rs` | `a9fb18155c6daf0d1f7042a89935c6a5e98b354b` | 2256–3037、3585–3930 | Codex 收尾、ACP 握手、回调、权限、更新，以及剩余的时钟和协议用例 |
| `crates/orbit-providers/src/side_session.rs` | `ea8e28460168a8cec222664535f48044911221e2` | 371–494、518–555 | Claude 附件、参数和启动配置 |
| `crates/orbit-providers/src/side_session/claude.rs` | `0c0bfa79cc1d57300d358385d1005d62a0442fbb` | 1–30 | 拆分后的模块依赖与可见性 |

原始 `side_session.rs` 全 3,930 行已逐段读完。四线程侧会话测试 15 项和 Provider 全目标严格 Clippy 通过，含原有 Claude 进度与静默超时的子进程测试。

## 接手批次六十二 · ACP 侧会话

把 ACP 启动、能力探测、fork 与新建会话、NDJSON 回包和权限逻辑归到 `side_session/acp.rs`。Antigravity 启动锁随 ACP 握手移入，覆盖同一段启动流程。保留权限映射和不支持的 RPC 的公开路径。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/side_session.rs` | `a9fb18155c6daf0d1f7042a89935c6a5e98b354b` | 2286–3050、3446–3482 | ACP 从能力探测到回包，以及权限映射断言 |
| `crates/orbit-providers/src/side_session/acp.rs` | `255700de708aa981c49e79c37b79d6ada22c104b` | 1–32、806–851 | 迁移后依赖、回包末尾和测试 |

四线程侧会话测试 15 项和 Provider 全目标严格 Clippy 通过。

## 接手批次六十三 · Codex 侧会话共享服务

将 Codex 进程启动、RPC 请求与通知、每个线程的转发、超时和取消，以及对应测试集中到 `side_session/codex.rs`。父模块继续导出原有服务类型和参数构造函数，处理 Provider 选择和通用会话句柄。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/side_session.rs` | `a9fb18155c6daf0d1f7042a89935c6a5e98b354b` | 1546–2285、3501–3568、3818–3930 | 共享进程、协议帧路由、线程生命周期和测试 |
| `crates/orbit-providers/src/side_session/codex.rs` | `5b225d59a49942a851c1db3016c48a56d1f96a55` | 1–53、837–862 | 拆分后的依赖、共享服务状态和清理断言 |

四线程侧会话测试 15 项和 Provider 全目标严格 Clippy 通过。子进程测试确认超时请求携带线程和轮次标识，另一会话仍可使用共享进程，并覆盖丢弃句柄时的线程退订。

## 接手批次六十四 · Pi 和 ACP 侧会话回归

补上两条通过公共入口启动子进程的回归测试。Pi 收到首段文本后触发取消，返回已输出内容，随后在同一个 worker 上完成第二问。ACP 宣告支持 fork 后返回失败，接着建立干净会话，返回新会话的流式输出和最终结果。两条用例均使用临时目录中的协议模拟进程。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-providers/src/side_session/pi.rs` | `5b837b6cae58448218cf41df9ced213162a4294b` | 267–342 | 进程接收顺序、取消结果、再次运行 |
| `crates/orbit-providers/src/side_session/acp.rs` | `6154a59ee3e57187f823ed7d8a23441c3f1c98b9` | 853–934 | fork 失败后的握手顺序、上下文策略和流式输出 |

侧会话 17 项及 Provider 全目标严格 Clippy 通过。八批达到 Provider 侧会话完整模块的合入范围。待在同步后的代码运行完整 Rust 工作区验证，并核对发布体积。

## 接手批次六十五 · Daemon 侧会话历史

把跨设备加载、重置和转正式会话集中在 `side_session/history.rs`。保留 RPC 路径、SQLite 线程查询和删除调用。先释放会话池和启动锁，再执行停止 worker 或 SQLite 操作。转正式会话沿用有父会话时 fork 和草稿时新建的两条路径。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/side_session.rs` | `eec4a433bb6f1a91ce1229dc1d7c88b17f5b76a2` | 126–423、525–1096、1489–1568 | 失效条件、池锁与回收、上下文解析、会话复用、历史与转正式会话 |
| `crates/orbit-daemon/src/side_session/history.rs` | `29faccbdbd2ac75feea092d75f0e1b77f475eff3` | 1–14 | 依赖和模块路径，方法实现逐段与原文件 857–1017 对照后迁移 |
| `crates/orbit-daemon/src/server/rpc_fleet.rs` | `1d2130e876b90be027412d6156206386c24ad60a` | 207–209 | 加载、重置、转正式会话的 RPC |
| `crates/orbit-store/src/side_question.rs` | `78587e927f9b9fb6550ce99416edbe9aaa1f4998` | 146–237、412–441、571–606 | 历史顺序、删除范围和按线程隔离的断言 |
| `crates/orbit-daemon/src/side_context.rs` | `2ca782e7da5a4c00605ebef1c0b4c02fb9d080af` | 283–379、565–708 | 首问、增量和交接提示，最近条目与字符上限 |

Daemon 相关测试 11 项、Store 相关测试 2 项和 Daemon 全目标严格 Clippy 通过。接下来继续检查侧会话的流式汇总和游标更新。

## 接手批次六十六 · 限制侧会话历史选取

恢复已有历史的 worker 时，从后向前找到最近六条已完成的问答。转正式会话时保留最近八条非空问题。两条路径都将选中的条目按时间顺序写入提示，临时集合最多分别保存六条和八条引用。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/side_context.rs` | `2ca782e7da5a4c00605ebef1c0b4c02fb9d080af` | 1–282、380–564、709–1010 | Git 摘要、活跃进度、时间线渲染与上下文快照测试 |
| `crates/orbit-daemon/src/side_context.rs` | `43040fcbc7d8cf37a4dba85823428a64b7d49237` | 597–609、655–668、724–809 | 有界历史选取与混合状态、空白问题、输出顺序的回归用例 |

四线程上下文测试 3 项通过，格式、差异检查通过。

Provider 侧会话已通过 [PR #284](https://github.com/danielgaoyy/orbit/pull/284) 合入 `main` 的 `a206c7df`。九项适用 CI 通过，三项移动端按变更范围跳过。工作区全目标严格 Clippy 通过。本地全量测试为 1,866 通过、1 失败、10 忽略，唯一失败的 Daemon 重连用例在相同提交单独复跑通过。512 个工具步骤的 Linux 回放中，100 次测量的进程 RSS 增量中位数由 778 KiB 降至 94 KiB，耗时中位数由 0.943 ms 降至 0.481 ms。发布体积复测正在进行。

## 接手批次六十七 · Daemon 侧会话工作进程池

将预热、按会话复用、共享 Codex 进程的初始化、过期回收和关闭迁入 `side_session/worker_pool.rs`。保留池容量、回收间隔、进程启动配置与权限检查。全局池锁只用于检查或替换条目，启动与等待退出在释放池锁后进行。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/side_session.rs` | `eec4a433bb6f1a91ce1229dc1d7c88b17f5b76a2` | 424–524、1097–1291、1411–1488 | 共享进程与启动配置、流式汇总、SQLite 收尾和终止事件前的顺序 |
| `crates/orbit-daemon/src/side_session/worker_pool.rs` | `bc33eb41327b9571d0af79a0ebbeb750b4701822` | 1–614 | 将工作进程池实现及回收测试与原文件逐段对应迁移 |
| `crates/orbit-daemon/src/server/rpc_fleet.rs` | `1d2130e876b90be027412d6156206386c24ad60a` | 941–1046 | RPC 取消、转发、旧客户端文本和终止事件 |

通过 Daemon 相关测试 12 项和全目标严格 Clippy。批次六十六的全目标严格 Clippy 也通过。分支已叠到 `70903798`，上游 HarmonyOS 改动未触及 Daemon、Provider 或 Store。HarmonyOS 改动的审阅和回归随客户端验证批次记录。

## 接手批次六十八 · 修复长会话最新上下文丢失

跨过 2,000 条事件后，侧会话原来读取最早一页，同时把同步游标推进到最新位置。SQLite 回归用例在旧版首次构建快照时就漏掉最后一条提问。将 Store 的尾页查询增加游标下界，倒序取最近 2,000 条符合条件的事件后恢复时间顺序。常规历史补拉继续走原有升序分页 API。无存储迁移或协议变化。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/timeline.rs` | `956ac925ed9d7a09d22ea76b87c5ef9280d82669` | 79–104、1025–1060、1419–1526、1579–1648 | 事件写入、最新游标、正反向分页和字节预算 |
| `crates/orbit-store/src/timeline.rs` | `423d0e241601ab4614c8140720bf752ca79ca59d` | 1585–1616 | 尾页的游标下界和查询参数 |
| `crates/orbit-store/src/tests.rs` | `87f9bb2f875cc697887601586277795c0edd3d17` | 3489–3560 | 尾页和更早一页的边界 |
| `crates/orbit-store/src/tests.rs` | `4190a703cb6dabe1df9006b0fabd574e2c0b246a` | 3539–3554 | 排除游标位置、字节预算和有无更早条目 |
| `crates/orbit-daemon/src/side_context.rs` | `8cd5591dc9266d252c0cf806ecb58e58f8e1f7e2` | 339–343、946–994 | 长窗口快照与增量、最新事件之后的空增量 |

回归在修复前失败于 `after 0`，修复后通过。四线程 Daemon 相关测试 12 项和 Store 全部 122 项通过。两包全目标严格 Clippy、文档索引和版本同步通过。

补充 PR #284 体积对照。相同 Linux x86_64 主机、Rust 1.100.1、v0.15.29，`cargo build --locked --release -p orbit-cli`。确认重新编译 Provider、Daemon 和 CLI 后，`506c115c` 至 `737a9e38` 可执行文件 54,955,104 → 54,951,712 B，`gzip -n -9 -c` 为 18,919,058 → 18,920,106 B。可执行文件 SHA-256 分别为 `a50147983f3e41e53e7b6e0d090664c841b7b200051603c73e0ec9fd9ffccc37` 与 `0efbf0ac0014cee9c126e54803110f566ad020e98fdfd0e71bc8f993d986bb68`。独立目录运行 doctor 通过。

## 接手批次六十九 · 侧会话流式事件与收尾

将事件收集和未完成步骤结算放在同一模块。工作进程已有独立任务，Daemon 在单轮内并发等候结果和排空事件，收到结果后先撤销取消登记，事件全部收齐后再写历史。向客户端发送前先预留通道容量，失败时仍累积文本、思考、步骤和写入提示。移除转发任务及其终止句柄。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/side_session.rs` | `070ba316be80df49ac045f6e5f22d47d41c3af74` | 102–115、529–765、797–819 | 原先的转发、局部结果、落库和测试 |
| `crates/orbit-daemon/src/side_session.rs` | `706d72a15ae27c8c6a6fb0b0946bf1e1f40712ae` | 526–676 | 元数据、运行和排空、收尾顺序 |
| `crates/orbit-daemon/src/side_session/stream.rs` | `f8806ed90e3df9e7c1dc565fb955347f72a2edfd` | 1–193 | 有界发送、事件收集、局部结果与回归测试 |
| `crates/orbit-providers/src/side_session.rs` | `a45ff4f6f602e1623c04407bea74db65491be992` | 190–308 | 工作进程通道和返回路径 |
| `crates/orbit-protocol/src/side_question.rs` | `f18430dd41445cf444905c8dca0dfd07adc305c3` | 36–86、88–97、183–228 | 步骤、记录、流式事件 |
| `crates/orbit-daemon/src/server/rpc_fleet.rs` | `1d2130e876b90be027412d6156206386c24ad60a` | 1042–1071 | 终止消息和错误响应 |

Daemon 的 `side_` 筛选 13 项通过，全目标严格 Clippy 通过。新增测试关闭接收端后仍能收齐其余事件，未覆盖整个 RPC 被取消后的 SQLite 结果。

## 接手批次七十 · 清理任务释放侧会话管理器

在单线程 Tokio 测试中销毁最后一个外部持有者，旧实现仍能通过弱引用取得管理器，定时任务使管理器与 Store 常驻。现在仅在清理过程中升级弱引用，等待下一次调度前释放，管理器已销毁时退出。保留原来的 30 秒周期和忙碌进程保护。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/side_session.rs` | `706d72a15ae27c8c6a6fb0b0946bf1e1f40712ae` | 119–161 | 初始化与生命周期 |
| `crates/orbit-daemon/src/side_session.rs` | `4d6f85deb9dfcf9f5781c4bc450d79fd070d3f54` | 156–161 | 传递弱引用 |
| `crates/orbit-daemon/src/side_session/worker_pool.rs` | `bc33eb41327b9571d0af79a0ebbeb750b4701822` | 70–119、571–614 | 定时回收、销毁和忙碌判定 |
| `crates/orbit-daemon/src/side_session/worker_pool.rs` | `374ad0f34aec079419725d005a7b5a0f4b44959c` | 81–97、594–629 | 定时任务和销毁回归 |
| `crates/orbit-daemon/src/finish_subscriptions/tests.rs` | `2ac316080f496ca04ab9a5c9ab242a6c2797c37d` | 1–42 | 测试夹具 |
| `crates/orbit-daemon/src/server/runtime.rs` | `d3789e60279e4fc2ac3c5489babbfc3b36cd9241` | 666–690 | 运行时的持有关系 |

新增测试在旧实现失败，修复后四线程 `side_` 筛选 14 项通过，Daemon 全目标严格 Clippy 通过。该测试验证对象释放，实机空闲唤醒与功耗仍待测。

## 接手批次七十一 · 追问只读取线程 ID

工作进程已保存对话，后续追问直接按原来的作用域查 ID。冷启动继续恢复历史，通过移动取出条目，省去一次完整克隆。复用写入后读取规范 ID 的 SQL，保持事务连接和 ID 回退方式。跨设备加载与提升会话仍读取完整快照。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/side_question.rs` | `78587e927f9b9fb6550ce99416edbe9aaa1f4998` | 1–614 | 模式、读取、写入、裁剪、线程隔离和级联删除 |
| `crates/orbit-store/src/lib.rs` | `19bf7ec07445931b379b70f40bb2df43f25083f6` | 316–347 | 文件和内存数据库读取连接 |
| `crates/orbit-store/src/side_question.rs` | `35c7ce89be1c0a9947c70a493db5bbb5b21ceb21` | 144–161、297、530–535、627–635 | 规范 ID 查询、删除后查询和同一父会话下多线程回归 |
| `crates/orbit-daemon/src/side_session/history.rs` | `29faccbdbd2ac75feea092d75f0e1b77f475eff3` | 1–100 | 跨设备读取、重置与提升 |
| `crates/orbit-daemon/src/side_session/history.rs` | `8eec9b9b9559f74b7f6d9b127d3a45f002d0f459` | 6–8、47–74 | 仅新工作进程恢复完整记录 |
| `crates/orbit-daemon/src/side_session.rs` | `4d6f85deb9dfcf9f5781c4bc450d79fd070d3f54` | 174–238、353–380 | 父会话查找和原来的历史读取 |
| `crates/orbit-daemon/src/side_session.rs` | `340ce3e0be74cdf15048e2add579ce21041058a0` | 361–367 | 作用域和恢复条件 |
| `crates/orbit-daemon/src/side_context.rs` | `8cd5591dc9266d252c0cf806ecb58e58f8e1f7e2` | 563–644 | 仅新工作进程使用历史问答 |

Store 122 项、Daemon 的 `side_` 14 项、两包全目标严格 Clippy 通过。Linux x86_64 Rust 1.100.1 release 单核内存 SQLite 对照，采用 Store 读写测试夹具，每条包含 4,096 字节回答、1,024 字节思考和一条读取步骤。各预热 10 次，交替先后顺序各 100 次，按升序第 50、95、99 个样本报告纳秒。完整读取加克隆与只读 ID 在 1 条时为 30,035 / 34,569 / 222,910 → 3,807 / 4,051 / 11,454。8 条时为 64,314 / 114,089 / 689,643 → 3,903 / 6,301 / 8,316。64 条时为 346,450 / 940,943 / 1,108,360 → 5,788 / 10,065 / 15,920。只测 Store 读取和取得结果，不含进程、模型响应和网络。原始数据与复算程序保存在本机 `/tmp/slim-orbit-evidence/daemon-side-metrics/`。

## 接手批次七十二 · 断开连接时注销进行中的追问

用隔离的模拟 Pi 子进程收到部分文本后销毁请求，旧实现仍能通过同一 ID 取消工作进程。取消登记现在由运行中的请求持有，在完成、出错或被丢弃时同步清理。显式取消消费同一登记，重复取消不会再次向进程发信号。移除 RPC 退出后异步发送取消的任务。登记表的同步锁只保护短操作，不跨等待点。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/side_session.rs` | `340ce3e0be74cdf15048e2add579ce21041058a0` | 127、157、283–292、552–580 | 原先只在正常等到结果后移除登记 |
| `crates/orbit-daemon/src/side_session.rs` | `c7a4c9742023b7d075535482baa8d15860bd3c20` | 121–161、185–191、313–323、584–611 | 登记、身份校验、显式取消与退出清理 |
| `crates/orbit-daemon/src/server/rpc_fleet.rs` | `1d2130e876b90be027412d6156206386c24ad60a` | 941–1027 | 原先独立的断线取消任务 |
| `crates/orbit-daemon/src/server/rpc_fleet.rs` | `f2ccc5b38bb801802688d2cfb66ffea5857dd511` | 941–995、997–1048 | 保活、事件和终止消息 |
| `crates/orbit-daemon/src/manager/mod.rs` | `f084fede80096f2199de47eddb663432968f8ce5` | 1110–1143、1539–1588 | 编排器初始化和可执行文件选择 |
| `crates/orbit-daemon/src/manager/permissions.rs` | `cf42926c2d4b821212f8da94ef81ccbda8136f11` | 42–83 | 同步退出清理模式 |
| `crates/orbit-daemon/src/hooks.rs` | `c897c62cf9c2b9914926909f19220851e01bdda9` | 54–101 | 登记表清理模式 |
| `crates/orbit-daemon/src/goals.rs` | `c39776e73e32bab8e9c651095bd440b2267d4ff9` | 618–670 | 任务退出的清理顺序 |
| `crates/orbit-providers/src/side_session/pi.rs` | `5b837b6cae58448218cf41df9ced213162a4294b` | 1–66、77–117、124–162、266–342 | Pi 收发、取消与复用夹具 |
| `crates/orbit-providers/src/lib.rs` | `403a198dd33f82d0e48a03cab56db31f3983a281` | 435–466 | 测试进程内可执行文件覆盖 |
| `crates/orbit-daemon/tests/side_turns.rs` | `4e68282a2e6114c27ddb90e0c574614c1a4ff08c` | 1–148 | 首段文本后丢弃请求、显式取消、重复取消和同线程复用 |

Linux 上修复前失败于 `dropped turn is still registered`。修复后 `cargo test --locked -p orbit-daemon --test side_turns` 和严格 Clippy 通过。测试验证服务端请求、事件及子进程交互，未模拟整条网络连接或真机断网。

## 接手批次七十三 · 随 RPC 释放侧提问事件转发器

旧转发路径在每次完成时遗忘带有任务引用的取消句柄，等待任务结束后仍保留分配。改为在同一个受追踪的 RPC 中并发运行问答和转发，排空富事件或旧版文本事件后发送最终回复。断线会一并丢弃两个 future。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/server/rpc_fleet.rs` | `f2ccc5b38bb801802688d2cfb66ffea5857dd511` | 15–22、941–1048 | 旧转发任务及取消句柄 |
| `crates/orbit-daemon/src/server/rpc_fleet.rs` | `598620129b8960e1d2127b936112191c8e97da28` | 15–22、951–1004 | 并发接收与排空 |
| `crates/orbit-daemon/src/server/session.rs` | `4080eb9814fadb47590c207440e44f44b6f225fe` | 197–237、549–652、1610–1627 | 连接生命周期和 RPC 追踪 |
| `crates/orbit-daemon/src/server/tests.rs` | `cf865cda977d35edc75c2787b415ff14c04687ce` | 3870–3940 | 已完成任务释放、撤销时中断 |

四线程侧会话与任务追踪 15 项、Daemon 全目标严格 Clippy 通过。Linux x86_64 上单独复现遗忘取消句柄引起的 RSS 增长。以 release Tokio 单线程执行器、容量 256 的通道回放每次一条整数事件并校验接收结果与通道关闭，两个版本各独立运行三次。按每万次记录相对初始 VmRSS 的中位数，旧路径为 4,612 / 9,212 / 13,780 / 18,344 / 22,956 KiB，改后为 12 / 64 / 124 / 124 / 124 KiB。只覆盖转发机制，未测完整守护进程或真机耗电。程序和采样见本机 `daemon-side-metrics/{abort,forward}.{rs,csv}`。

## 接手批次七十四 · 按需采集侧会话父上下文

把启动配置继承、原生分叉与快照的选择移至 context。复用同一个时间线入口，只有起始序号为零、会包含工作区标题时才执行 Git 探测。未推进的追问跳过阻塞任务，保留原生分叉首轮的实时进度和忙碌窗口。时间线从末尾逐条格式化，去掉暂存所有渲染文本的数组，保留展示顺序和省略计数。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/side_session.rs` | `c7a4c9742023b7d075535482baa8d15860bd3c20` | 194–312、365–485、718–728 | 原配置、四处分支调用及游标 |
| `crates/orbit-daemon/src/side_session.rs` | `00261db47c4666acd6d8dafc49dfe7cf4eed0452` | 25–79、239–282、350–434 | 调用、元数据与成功后更新 |
| `crates/orbit-daemon/src/side_session/context.rs` | `110454e16d46763f2aab9e4f81c08e2e24fcbcb1` | 1–232 | 配置、上下文与三种策略测试 |
| `crates/orbit-daemon/src/side_context.rs` | `8cd5591dc9266d252c0cf806ecb58e58f8e1f7e2` | 18–94、278–556、563–644、683–736 | Git 工作区头部、时间线、提示词与测试 |
| `crates/orbit-daemon/src/side_context.rs` | `c7a28ba000d460a64d63085535632fc49d4886bf` | 383–418、554–632 | 逆序预算与首轮条件 |
| `crates/orbit-protocol/src/side_question.rs` | `f18430dd41445cf444905c8dca0dfd07adc305c3` | 1–19 | 三种上下文策略 |

Daemon 的 `side_` 筛选 15 项与全目标严格 Clippy 通过。覆盖首轮、增量、无更新、原生分叉和忙碌窗口。未用省掉的进程数推断设备耗电。同一工作进程排队时读取游标的时序正在独立核查。

## 接手批次七十五 · 排队追问按上一轮完成后的进度同步

在模拟 Pi 输出部分文本后，令同线程另一条追问排队，再取消前一轮。原先选取工作进程时就复制了首轮标志和游标，排队结束后仍向已用过的进程重复发送首轮说明。现在拿到轮次锁后才从池中读取进度，校验仍是原进程。池锁在读取后释放，不跨历史查询、模型执行和流式发送。预热查询继续直接返回当前进度。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/side_session.rs` | `00261db47c4666acd6d8dafc49dfe7cf4eed0452` | 52–79、128–226、239–282、350–434、483–529 | 登记、等待、进度更新与完成顺序 |
| `crates/orbit-daemon/src/side_session.rs` | `81653da7530bad2fd163b2c09ef969a83ac5b325` | 249–286 | 轮次锁后的身份与进度检查 |
| `crates/orbit-daemon/src/side_session/worker_pool.rs` | `374ad0f34aec079419725d005a7b5a0f4b44959c` | 55–150、257–294、317–371、490–649 | 复用、替换、回收、预热与锁 |
| `crates/orbit-daemon/src/side_session/worker_pool.rs` | `5fb55116e4e064b8b7e7668e49aa6512c5304b3a` | 265–274、316–339、526–534、552–566 | 选取进程时不再决定首轮 |
| `crates/orbit-providers/src/side_session.rs` | `a45ff4f6f602e1623c04407bea74db65491be992` | 217–322 | 子进程存活、串行请求与取消 |
| `crates/orbit-daemon/tests/side_turns.rs` | `4e68282a2e6114c27ddb90e0c574614c1a4ff08c` | 1–148 | 原串行场景 |
| `crates/orbit-daemon/tests/side_turns.rs` | `df44394727cc4273f3cd3ea427839319542cc673` | 17–35、100–154 | 追问排队与首次提示词去重 |

修复前用例在第 130 行收到 `duplicate initial context`，修复后 `cargo test --locked -p orbit-daemon --test side_turns` 通过，同一二进制连续复跑 5 次均通过。模拟进程检查发送内容、部分回复、重复取消与复用。350 ms 用于发起等待，未测真实模型时延。整仓四线程与发布构建另行记录。

## 接手批次七十六 · 统一侧会话历史读写作用域

当请求携带父会话 ID 但本机查不到父摘要时，工作进程和写入已采用会话作用域，读取却重新计算为同目录草稿。用模拟 Pi 在该目录已有草稿回答的条件下复现了错误回放。读取现在复用已解析的规范键，保留原来的父摘要缺失回退、存储结构和消息格式。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-protocol/src/side_question.rs` | `f18430dd41445cf444905c8dca0dfd07adc305c3` | 1–310 | 恢复、流事件、默认值与会话和草稿键测试 |
| `crates/orbit-daemon/src/side_session/context.rs` | `110454e16d46763f2aab9e4f81c08e2e24fcbcb1` | 110–132 | 请求 ID 与参数形成规范键 |
| `crates/orbit-daemon/src/side_session/history.rs` | `8eec9b9b9559f74b7f6d9b127d3a45f002d0f459` | 1–132 | 读取、恢复、重置与提升按相同键查询 |
| `crates/orbit-daemon/src/side_session.rs` | `81653da7530bad2fd163b2c09ef969a83ac5b325` | 276–364 | 重复计算历史键、创建线程和写入 |
| `crates/orbit-daemon/src/side_session.rs` | `963766d55e1662fa62b0b554899ae49002a6b945` | 276–287、301–315、336–359 | 与线程写入共用键 |
| `crates/orbit-store/src/side_question.rs` | `35c7ce89be1c0a9947c70a493db5bbb5b21ceb21` | 26–91、237–303 | 主键、作用域唯一约束与冲突更新 |
| `crates/orbit-daemon/tests/side_turns.rs` | `8b8bb3719089ed3584b31274ac70bc3020668752` | 25–40、140–193 | 同目录同线程键下比较实际提示词及两个独立快照 |

原逻辑第 176 行收到 `draft replayed`，修改后 `cargo test --locked -p orbit-daemon --test side_turns` 和 Daemon 全目标严格 Clippy 通过。覆盖新请求的隔离，既有历史内容不做推测性迁移。

## 上游增量 · HarmonyOS 通知、自动化与前后台切换

批次六十五至七十六以 `70903798` 为基点。对照 `a206c7df..70903798` 逐段核对通知偏好、自动化命令与参数、文件面板、前后台切换以及桥接类型和测试的变化。表中仅记录实际对照的增删行。文档索引、版本同步、移动端守卫、HarmonyOS 三语 1,654 项、318 个 N-API 导出和 29 组 DTO 夹具通过。四线程初跑覆盖前台恢复与后台副本刷盘、保留带引号的参数、指定可执行文件和参数以及 8 项真实守护进程路径。HarmonyOS 真机通知和生命周期仍待验。

| 文件 | 旧 Blob · 删除行 | 新 Blob · 新增行 |
| --- | --- | --- |
| `Cargo.lock` | `94f8dfe0e081c44a413faae031ef4fb3618d4973` · — | `2a78d714d8fa8604b105cf14ecd0cb75bb643a5a` · 2691 |
| `apps/harmony/entry/src/main/cpp/types/liborbit_ohos/index.d.ts` | `3552693767246dfb0961ad96906287a580fd2645` · — | `1cc863f0370d5c64fe2a7e37e6c546697455b76f` · 320 |
| `apps/harmony/entry/src/main/ets/components/automations/OrbitAutomationsPage.ets` | `01a9479c28efdc87c701deee4bee44eaa196a839` · 1134、1151–1152、1155、1368、3361 | `295ccb8d4c1a38818486f7e99e0e4c9ca94570fc` · 1134、1151–1160、1163–1167、1380、3373–3378 |
| `apps/harmony/entry/src/main/ets/components/panel/OrbitScopedFileViewerTab.ets` | `b932be3f7b9c29cd593bbee7df51c064ee673170` · 493–498、508 | `e2db161aa3072e79ddd714902c99721634cf2cd0` · 502–505 |
| `apps/harmony/entry/src/main/ets/components/panel/OrbitScopedFilesTab.ets` | `bc0118481e8e5e1070a40dea8c88e9f87c6b0e27` · 287–289、291–301、321 | `b18a93a572b0283ccdd8ce3498cb46282f9df9c9` · 286–297、299–300、321 |
| `apps/harmony/entry/src/main/ets/components/panel/OrbitScopedPeerTab.ets` | `2d9dc09ee51f8a517f3ef4332926e1fd16dedda4` · 349–350、353、358–359、536、548、551 | `08b322762affd9f9fa5d05cfb831532bfb979632` · 92、350–352、355、358、361–377、554、566、569 |
| `apps/harmony/entry/src/main/ets/components/settings/OrbitSettingsCloudSyncPage.ets` | `32a137c4ce3a98cbf2b91dbc58e4358298be805c` · 345、348、355、750–841 | `13794cb7ee3b559c6f62b6d475b997d397d2bb3d` · 64、123、232–339、455、458–459、466–470、489–503、880、1095–1096 |
| `apps/harmony/entry/src/main/ets/components/settings/OrbitSettingsPreferencesPages.ets` | `a2d9e1873b0cf39f879d58acb64bccca1d6c2f80` · 8、808、817、821–834、836、857–858、864–865、874–875、880–881、890–891、896–897、906–907、912–913、922–923、928–929、938–939、944–945、954–955、960–961、1005 | `fef2630043740fdcc9907fa596cc8d5e2b33c382` · 8、771–773、811、820–851、855–877、892–899、907–908、914–915、924–925、930–931、940–941、946–947、956–957、962–963、972–973、978–979、988–989、994–995、1004–1005、1010–1011、1055 |
| `apps/harmony/entry/src/main/ets/entryability/EntryAbility.ets` | `42b9a7ad728f4613b82cc531b22516fc8ebe9f15` · 542、594 | `a33bd1adc51eaa7fefe213af074e227d5a32f678` · 541、543–545、597–598 |
| `apps/harmony/entry/src/main/ets/model/OrbitAutoRevalidate.ets` | `d5c85ee905e8befe909871ecc31cb1e1ba23fcc6` · 182、232、261、272、281 | `56ebefec6583ae3b5b9e5bf20dca661942ff55d6` · 182、232、261、272、281–283 |
| `apps/harmony/entry/src/main/ets/model/OrbitCoreBridge.ets` | `c7df4761bcdd58e64ce306766d98ed154233f732` · — | `df87ca1b412231cf54052ebd673836d452740c24` · 1059–1064、1559–1564、1588–1593 |
| `apps/harmony/entry/src/main/ets/model/OrbitHarmonyStore.ets` | `4c4f56609b8d08ad53aa31fa56e150a8b3268b9a` · 1539、12614–12615、14178–14179、14315、14380、15694–15695、15723、15730–15731 | `76f3549ccf9a862963fb06ccc745598bc0314c7d` · 114、1540、3108–3113、12621–12630、12663–12666、14197–14198、14334–14338、14366、14404、15718–15721、15749、15756–15757 |
| `apps/harmony/entry/src/main/ets/model/OrbitVoiceInput.ets` | `b9add11a47f5f9d39ef3bb91acac32c304c447df` · 135 | `68409cd2eec23a145f114252088f0aebd21a1c10` · 135 |
| `apps/harmony/entry/src/main/ets/model/dto/OrbitAutomationsDto.ets` | `ffe70aab742663b90d657c08d32602042121b49d` · 201 | `6aeaf9d04986346d14bf54490e2a842b0cdac104` · 191、202 |
| `apps/harmony/entry/src/main/ets/model/dto/OrbitSettingsDto.ets` | `e5b6992d07334769a2cace556d590de557146c4c` · — | `d3984a348c4825c51a81f62d5842e4bb90d5c8ee` · 180–204 |
| `apps/harmony/entry/src/main/ets/model/helpers/OrbitWorkspaceLogic.ets` | `42caa5077cb6f9c8d7e3ab245b9175a481bac0dc` · 382 | `855740c2b00cc60a6ab6abfb3627f8cd196d10bb` · 382 |
| `apps/harmony/entry/src/main/ets/model/stores/OrbitAutomationsStore.ets` | `544b2f316b47cbb9cfd1f445ff81245b30af4229` · 165、172、179–180、198–203、206–207、460、545 | `f1891298b2b5d42ade6fc1765f3d98d3369a2bc1` · 20、166、173、180、198、201、203–205、457–461、487、547 |
| `apps/harmony/entry/src/main/ets/model/stores/OrbitCloudSyncAndPushStore.ets` | `df115c465bfa9856a4e3511b5222a4584735f724` · 327、330、334、337、342、507–511、515–516、519–521、523–524、538–539 | `95c039d92ada6cc7ece51c09f72300928ddd98fd` · 31–34、331、334、338–340、343、347、349、351、515–517、520–525、527–528、531–534、536–581、595–598、613–616 |
| `apps/harmony/entry/src/main/ets/model/stores/OrbitSubagentCrewStore.ets` | `44d2fec2ef2d04aca336f9df2589833855de8458` · 1299、1305、1308–1318、1320–1322 | `6eb3ed66e55638020ae49b18f68dd3d50cbc92b7` · 20、1300–1302、1308、1311、1313–1320、1322 |
| `apps/harmony/entry/src/main/ets/model/stores/OrbitVoiceDictationController.ets` | `992e1ea3843c3b57444ded2142509ebd929bc742` · 200 | `fbb5927408d5c55583317d6833d71f902f34023b` · 77–79、203 |
| `apps/harmony/entry/src/main/resources/base/element/string.json` | `85bfb40c8f18e6b9aa264313cd9dc30fd51a1461` · — | `a4f7fdb9bf70bc303fca90ae9717ffc8d923c6a7` · 835–838、3523–3526、3531–3534、4439–4442 |
| `apps/harmony/entry/src/main/resources/ja_JP/element/string.json` | `4bf5292e82199a85f8cf9fd7be4b589100a12d56` · — | `3d2cdc4cf959f8c3dc1f83d0d1159f9f04183d2a` · 835–838、3523–3526、3531–3534、4439–4442 |
| `apps/harmony/entry/src/main/resources/zh_CN/element/string.json` | `0a8df06296c84b703c0ea8f190d54c35a867c8dc` · — | `15441027c0ef58f83ea41fd7ac4faa17851cf331` · 835–838、3523–3526、3531–3534、4439–4442 |
| `apps/harmony/entry/src/ohosTest/ets/test/OrbitPr5.test.ets` | `0633706ed02d134e7876c66edc18c20dabe1bcca` · — | `a560e942982d7381179273178b116cd80df5c928` · 1030–1046 |
| `apps/harmony/entry/src/ohosTest/ets/test/OrbitPr6.test.ets` | `a3cd6636a0faf1b4fc57dedeac694ee22a624020` · 445、450、985、2855 | `35e641c43525ef06bce14c28a4a3e0234d3e5948` · 90–92、176–184、457–506、511、543–632、1136–1140、1143–1148、3016 |
| `apps/harmony/i18n-harmony-only.json` | `3b85378d870135efb349d9ddb734c3470daad259` · — | `2ef6c03dada4eda8f665b86e48a64c8014b78f24` · 762–766、3827–3831、4922–4931 |
| `crates/orbit-client-core/src/app_core/automation_ops.rs` | `eea6bc0369c24a5ccbc087afab600ee3b90296de` · 35、38–39、46–49 | `7aa6999e0a91c1d748708a4e055072a9f65c57e9` · 37–38、45、49–91 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `f6028c05748abfe1251583ca29de3922b1a0e16e` · — | `c856dc95183ca95a7f70bd0de8ddfd0c896cbbf6` · 24828–24837 |
| `crates/orbit-client-core/src/app_core/transport.rs` | `4c90013510d7191146c856220d7743d1bb79f34d` · — | `2f86564f6b388a9a17d3b0babbe99202e751c911` · 2331–2335、2337–2339 |
| `crates/orbit-ffi-ohos/Cargo.toml` | `e91f043f542fbac72267e0ecdc80854a22e04a1e` · — | `9f905ae9885d90c332d8eaa168737a271c736035` · 29 |
| `crates/orbit-ffi-ohos/src/facade/automation.rs` | `ac3d03e2495d770d1c121902e534eb7d7e15fba9` · 10、16、18–40、111–112 | `48420f59fa89adcf075f5c1c4f6eaa4298810627` · 10、16、18、31–45、108–112、130–230 |
| `crates/orbit-ffi-ohos/src/facade/mod.rs` | `4cb14abe1ffa7c557144061fcad35449441df4af` · — | `ce063865378a11ba0150ddf25ae3d3ad2497781d` · 289–290 |
| `crates/orbit-ffi-ohos/src/napi/core.rs` | `8338621fb9481fc3b2a2dccc8408be4a597fe27f` · 79 | `9b76da46cdfb5fd889f1e79aa4b2660330b3aa16` · 78、80 |
| `crates/orbit-ffi-ohos/src/napi/workspace_auto.rs` | `c7e0aa972a7745f0cba2c4874d24814be5167720` · — | `9c8f5e6960711d774d0867a13ed6320cac7f8d3b` · 99–109 |
| `crates/orbit-ffi-ohos/tests/pr6_real_daemon_paths.rs` | `636ef71141fead65430f16b026a7904c4c93d97e` · — | `83ca246fb9caa1423ebaee104ebae4716b166362` · 868–933 |
| `docs/README.md` | `495c323fcb7e007ccd3cbb3db962272e1ec9c30e` · 37 | `c55d6aa5718ea1ce2c2df497b5a78f1f2228b977` · 37 |
| `docs/architecture/client-bridge.md` | `7d65acf7995a166e97397bf4a76b083b2adeac57` · 114 | `d6976a7c1d470104b86ec24bb45d4a2693bb4ecb` · 114–116 |
| `docs/engineering/testing-and-ci.md` | `1565768fa6add7e242afdd69297f8cb5680c6a1c` · 103 | `3428a6a8b3653d0a9c4578dd1a508e8e28d4363e` · 103 |

## Daemon 侧会话模块 · 验收对照

`70903798..21d4a2e0` 的 11 个 Rust 文件按物理行计，含注释与空行。将 tests 目录、tests.rs 及文件尾由 `#[cfg(test)]` 引出的测试模块归入测试。运行时 6,336 → 6,457 行（+121），测试 11,055 → 11,533 行（+478）。主入口 side_session.rs 从 1,568 行缩到 538 行，历史、进程池、上下文和流事件各自独立。历史读写复用一次作用域解析，RPC 与轮次各少一个独立转发任务。未改依赖、生成物、存储结构、协议和 UI。

Linux x86_64、rustc 1.100.1、v0.15.29，分别执行 `cargo build --locked --release -p orbit-cli`。以 `stat -c %s` 和 `gzip -n -9 -c orbit | wc -c` 计字节，两次均运行 `orbit --version` 确认。此批修复改善了历史查询和转发内存，CLI 体积增加，仍需纳入整仓对照。

| 版本 | 二进制字节 | gzip 字节 | 二进制 SHA-256 |
| --- | ---: | ---: | --- |
| `70903798` | 54,951,712 | 18,920,106 | `0efbf0ac0014cee9c126e54803110f566ad020e98fdfd0e71bc8f993d986bb68` |
| `21d4a2e0` | 55,031,488 | 18,969,693 | `9c37d1234e407727a81868ae63179cc94494858646cf3a68847ec0ed8d35c0eb` |
| 增量 | +79,776 | +49,587 | |

四线程初跑期间变更了测试夹具，结果仅作排查线索。1,875 通过、2 失败、10 忽略。场景 06 的空闲清理未观察到预期回收，单跑再次失败后连续 5 次通过。旧版默认 Mesh 的兼容用例未在 12 秒内看到三台主机上线，单跑通过。保留原断言和等待时间，最终代码另跑完整工作区。测试诊断补读如下。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/idle_cleanup.rs` | `d546e8af53acd78ebbc167625e183795daa6f0bb` | 1–157 | 空闲回收任务 |
| `crates/orbit-daemon/src/manager/mod.rs` | `f084fede80096f2199de47eddb663432968f8ce5` | 1797–1893 | 回收判定 |
| `crates/orbit-cli/tests/e2e_orchestration.rs` | `dee82edd23c5be776f8af6e7e9e582d1c5f093eb` | 474–579 | 场景 06 |
| `crates/orbit-cli/tests/e2e_scoped_mesh.rs` | `be223b8c918fd5f2b054a53c36485925cdd5caaa` | 1870–1932 | 三主机就绪 |
| `crates/orbit-cli/tests/e2e_stress_cross_env.rs` | `5da326b0583bd31e544bae86f3e2ccf33ce05617` | 1–205 | 压测二进制、进程与参数准备 |

## 同步上游 Windows 支持 · Daemon 侧会话

`70903798..175422c7` 共 264 个文件，增 31,107 行、删 4,041 行。完整待审文件清单由 `git diff --name-status 70903798 175422c7` 重建，本表仅计已逐行核对的变更。上游按账号和可执行文件区分 Codex 服务，按账号及环境区分热进程，切换账号或故障转移时使缓存失效。将唯一冲突处的目标解析归入 context，进程池、账号监听、Windows 临时文件路径处理和上游新增测试归入 worker_pool。保留已拆出的历史、流事件和在途请求清理。

| 文件 | 原 Blob 和实读行 | 新 Blob 和实读行 |
| --- | --- | --- |
| `crates/orbit-daemon/src/side_session.rs` | `eec4a433bb6f1a91ce1229dc1d7c88b17f5b76a2` · 197、227、267–268、271、273–277、279、281、432、442、448–449、490、675、1498 | `92b6d9c8cb173b8f204ee2f98cca08de4ec5f0c7` · 68–81、86–90、101–103、219–221、251、256、260–339、372–374、377–379、381–390、392–396、525–551、560–561、571、574、576–579、583、593、599–604、645–646、678–680、744–745、836–841、915、1665、1679–1680、1737–1775 |
| `crates/orbit-daemon/src/server/rpc_fleet.rs` | `1d2130e876b90be027412d6156206386c24ad60a` · — | `cdab46ad78a45d84dbfd158ca7cafafa80338f15` · 76–78 |
| `crates/orbit-providers/src/side_question.rs` | `0b4cff0a46ba53b0e1963012a55e66987109f0d4` · 495–497 | `fb0231ee42c370d0c6c7defa82360cf325aeed4c` · 495–497 |
| `crates/orbit-providers/src/side_session.rs` | `a45ff4f6f602e1623c04407bea74db65491be992` · 327 | `3091c5820a43ee98a751f00ae6c5a5989d4ff18b` · 22、181–184、332–335、409 |
| `crates/orbit-providers/src/side_session/acp.rs` | `6154a59ee3e57187f823ed7d8a23441c3f1c98b9` · — | `97109446a06351a111261ab69fa3c66a2bdebf8d` · 92 |
| `crates/orbit-providers/src/side_session/claude.rs` | `0c0bfa79cc1d57300d358385d1005d62a0442fbb` · — | `005a146bca4a7c20d9b16f24a7484dbb73fbfa97` · 190 |
| `crates/orbit-providers/src/side_session/codex.rs` | `5b225d59a49942a851c1db3016c48a56d1f96a55` · 141–142 | `b9c533e76ba7400678d387a9853cfa8c7fd96a5a` · 141–151、153–155 |
| `crates/orbit-providers/src/side_session/pi.rs` | `5b837b6cae58448218cf41df9ced213162a4294b` · — | `e67aebcf17496ad94b2efd25bb49f3118261a900` · 56 |
| `crates/orbit-providers/src/side_session/process.rs` | `33d1af8853f1522b170b8245c09e33e2c6c07cd1` · 180、183、189、201–202 | `1dde82df51a0db9351f87412805b6bca51ceadd5` · 3、177、181–182、184、187、193、202–204、208–209、211–213 |
| `docs/README.md` | `c55d6aa5718ea1ce2c2df497b5a78f1f2228b977` · 61–62 | `144e98e41f0526f33b9815e9aeeced909dbfff36` · 61–62 |

合并后对照原分支的改动行。

| 文件 | 原 Blob 和实读行 | 新 Blob 和实读行 |
| --- | --- | --- |
| `crates/orbit-daemon/src/side_session.rs` | `963766d55e1662fa62b0b554899ae49002a6b945` · 123、184 | `cc29a36649774a3a8c57d5133c3976e2dfc3d8bf` · 38–51、56–60、71–73、145–147、208、213、559–560 |
| `crates/orbit-daemon/src/side_session/context.rs` | `110454e16d46763f2aab9e4f81c08e2e24fcbcb1` · 11 | `3d79c7b4a2b18de707ca54576da161436fd54847` · 3、12、122–148、157–158 |
| `crates/orbit-daemon/src/side_session/worker_pool.rs` | `5fb55116e4e064b8b7e7668e49aa6512c5304b3a` · 1、19、118–119、122、124–128、130、132、164、174、180–181、222、396、577 | `ad866f5d3e50404dc720f1ebf47b066a24010ba3` · 1、19–22、86–165、201–203、206–208、210–219、221–225、252、255、257–260、264、274、280–285、326–327、359–361、416–417、506–511、585、693、754–792 |
| `crates/orbit-daemon/src/server/rpc_fleet.rs` | `598620129b8960e1d2127b936112191c8e97da28` · — | `85c994af6486b8e6b634398f9f2bd93821880e9c` · 76–78 |

格式、文档索引、版本、Windows 和移动端守卫通过。合并后运行 `cargo test -p orbit-daemon --lib side_session -- --test-threads=4`，5 项通过，释放管理器用例失败。新增监听任务等待广播时持有管理器，管理器又间接拥有发送端。下一提交独立修复，随后复验整套工作区。

## 审阅统计复验

`coverage.py` 解析旧表格时在第 629 行报错。把累计说明移到审阅范围列，将两处空区间改用统一的破折号。另有 15 行仅新增的上游变更因旧列缺失 Blob 被跳过，已用 `a206c7df..70903798` 逐项验证旧 Blob、新 Blob 与删除数为零，补齐空区间。未修改统计逻辑和原有实读数字。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `docs/engineering/refactor/coverage.py` | `a1009fa16562c27405a6967258889b8c4bffeb84` | 1–71 | 区间校验、按路径与 Blob 去重、冻结清单计数 |

修订时原表 498 组有记录的路径和 Blob 在本地均可读取，所有区间都在对应文件行数内。冻结清单的 1,696 个文本文件共 1,400,817 行，已去重计入 62,208 行，30 个全读、113 个部分阅读。后续变更按各自 Blob 单独记录。

## 侧会话上游回归 · 释放账号监听持有的管理器

`71521241` 已复现释放失败。订阅仍在构造时同步完成，等待广播时只保留弱引用，在账号更新、消息积压或指定 Provider 故障转移时才升级并执行清理。后台任务在广播关闭或发现管理器已释放后退出。原释放断言保留，测试名覆盖两个后台任务。Pi 子进程回归新增热进程收到账号更新后被移除、历史和线程 ID 均保留的断言。

| 文件 | 原 Blob 和实读行 | 新 Blob 和实读行 |
| --- | --- | --- |
| `crates/orbit-daemon/src/side_session.rs` | `cc29a36649774a3a8c57d5133c3976e2dfc3d8bf` · 213 | `3012a80ca20149ae6d255c7b6b072a4837e0df0e` · 213 |
| `crates/orbit-daemon/src/side_session/worker_pool.rs` | `ad866f5d3e50404dc720f1ebf47b066a24010ba3` · 88–89、92–105、704、732 | `06780fdfe7cf274261758a158b10c74a4d5d2a4c` · 88–95、98–107、706、734–737 |
| `crates/orbit-daemon/tests/side_turns.rs` | `8b8bb3719089ed3584b31274ac70bc3020668752` · 10 | `2b578ce4332562f9009218856b5e39ddc72edd77` · 10、60、156–177 |

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/side_session/history.rs` | `8eec9b9b9559f74b7f6d9b127d3a45f002d0f459` | 1–44 | 快照的热状态 |
| `crates/orbit-daemon/src/push.rs` | `405df717223fc5f0e111baadb7e005a20e0a3a80` | 552–590 | 现有广播监听模式 |
| `crates/orbit-protocol/src/side_question.rs` | `f18430dd41445cf444905c8dca0dfd07adc305c3` | 157–181 | 快照与持久化字段 |

格式及差异检查通过，侧会话单元测试 6 项通过。工作区构建出的 side_turns 集成测试二进制核对包含新增断言后直接运行，1 项通过。完整工作区与平台 CI 待回收。

## 接手批次七十七 · Desktop 与 Web 的侧提问状态入口

Daemon 模块最终代码 `21d4a2e0` 的四线程整仓复验 1,877 通过、0 失败、10 忽略，严格 Clippy 与 doctor 通过。此前两项 E2E 本次也通过。客户端沿用既有 Store 分片，将工作区文件与侧提问分离，保留外部动作、状态键、订阅与进程间接口。workspace-slice.ts 从 3,980 行降至 2,789 行。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/slices/workspace-slice.ts` | `fe88c029255cf3b7287ee1490a0655285b98df5f` | 1–267、2065–3150 | 侧提问目标、预热、提交、恢复、取消、重置与提升 |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `fce7c548671ae8f2d4cd8e24aa43156895ce0c1a` | 1–1189 | 沿用原函数，逐段比对迁移内容和新入口 |
| `apps/desktop/src/state/orbit-store.ts` | `310f28a15b09051679fd96c161fb265b9daad65c` | 30–49、1110–1177 | 动作组装 |
| `apps/desktop/src/state/orbit-store.ts` | `fa1916fc705a99c09c1317bf13da2965b7d17499` | 39–46、1134–1140、1149–1155 | 注册分片 |
| `apps/desktop/src/state/store-runtime.ts` | `1d20c23d9a31ae7ea3f9f0a59f5d11ee74f03835` | 265–379、422–460 | 跨分片签名及上下文 |
| `apps/desktop/src/state/store-slices.test.ts` | `88ff95e78bd425a7bbc77f90c3949b1c3a67bb99` | 320–384 | 原切分与导出约束 |
| `apps/desktop/src/state/store-slices.test.ts` | `619ebf1a7c896e6709e03402972530c90f1005f8` | 321–327、356–362 | 新增分片检查 |
| `apps/desktop/src/state/side-panel-scope.ts` | `3ce335cf0e5e2440eb20bf32932b03470cb12778` | 1–302 | 作用域、线程标识与迁移 |
| `apps/desktop/src/state/store-helpers.ts` | `30d5836890f55235b7385dd1a2b4d5f8afff525f` | 136–156 | 主输入框和草稿键 |
| `apps/desktop/src/state/slices/stage-stream-slice.ts` | `d3fcb180c3d16651c4cf82b4d25352df22feb2b4` | 1119–1153、1823–1869、2399–2433 | 两种命令提交路径 |
| `apps/desktop/src/components/composer/omni-composer.tsx` | `f9e9861fa0ae5a164fd27c68858eaacd058bb183` | 1007–1046 | 快捷提交和新线程 |
| `apps/desktop/src/components/side-panel/side-panel-launchpad.tsx` | `b1010c747e7a5f0da259da3dec4ba9e0d4aa8439` | 416–451 | 面板快捷入口 |
| `apps/desktop/src/components/side-panel/side-question-tab.tsx` | `cce9fd33fc6452e082b8d397576834e98971a77c` | 298–569 | 选择器、预热、刷新、清除与提交 |
| `apps/desktop/src/lib/ipc/client.ts` | `e56caf5ba71913e41b42497a9ef97b4523841b3b` | 704–775 | 请求 ID 与回调通道 |
| `apps/desktop/src/lib/ipc/types.ts` | `46e836b26bb53ea2dc766acd3a8f3b1b84203b16` | 2945–3062 | 条目、快照和事件类型 |
| `apps/desktop/src-tauri/src/commands/stage.rs` | `c3418aaa2c699dfca981d4c39c64b9a6ab9f07b3` | 320–442 | Rust 侧返回 ID 和独立事件循环 |
| `apps/web/scripts/build.mjs` | `d4305d079b5022fa6295eb1892b0255ba40cdcca` | 1–78 | 共享代码构建 |

两端已构建基准版本。忽略多余空行后，移出函数与原文一致。Desktop TypeScript 和 Store、侧栏 38 项测试通过。取消与终态、缺失父摘要、过期异步回包待独立复现。

## 接手批次七十八 · 主机摘要未就绪时保留侧提问的父会话

已有目标会话的标签可以比主机摘要和 Stage 缓存更早打开。原先从摘要反取请求 ID，摘要缺失时向服务端发出草稿请求。现在明确沿用目标会话，只有草稿发送空父 ID。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `fce7c548671ae8f2d4cd8e24aa43156895ce0c1a` | 790–817、831–859、1033–1053 | 目标与摘要 |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `9c8b48193e822648dc480a963b9fdae593e065ae` | 1033–1053 | 提交载荷 |
| `apps/desktop/src/state/side-question.test.ts` | `0dd8023bcd6d82322219a2216f8d36fa804bd21c` | 1–77 | 独立 Store、模拟 IPC 与缺失摘要对照 |
| `apps/desktop/src/state/side-panel-scope.test.ts` | `b658d7fcea703c6439bdaf9b9bc447bcf827e1e4` | 1–100、114–154 | 既有 Vite 测试模式 |
| `crates/orbit-client-core/src/app_core/composer_ops.rs` | `1fbd5e64505c8111c2ae463582fc743a92ef7149` | 3334–3414 | 转发指定的会话 ID |
| `apps/ios/Sources/Store/OrbitIosStore.swift` | `8156b3c113b15a14531159fac1513e9acdaf74f9` | 10198–10260 | 直接使用已选 ID，取消与注册顺序 |
| `apps/android/app/src/main/java/dev/orbit/android/store/OrbitAndroidStore.kt` | `c39e6f847d3df7919485a861496226815de67f56` | 6281–6334 | 会话 ID、终态与取消 |
| `apps/harmony/entry/src/main/ets/model/stores/OrbitSideQuestionStore.ets` | `a6bb45fcab8a81adfd284fa1e4c2c3eec75f3a6e` | 1611–1669 | 异步 ID 与所属作用域 |

修复前用例收到 null，期望 a1。修复后 TypeScript 与新用例通过，包括尾部空格目录、线程键和真正的草稿。未改移动端和协议。

## 接手批次七十九 · 侧提问取消与结束顺序

确认请求 ID 与流式回调相互独立。此前在确认前取消，确认后到达的内容仍把已取消回复改成完成。若先结束再确认，已完成条目又会注册。现在每个请求只登记一次取消动作。结束、取消、异常移除登记并使旧预览失效。刷新和手动取消复用中断逻辑，保留已经显示的部分回答。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `9c8b48193e822648dc480a963b9fdae593e065ae` | 29–36、550–603、621–699、963–1066、1135–1189 | 重置与取消重复，确认后删除标记过早 |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `cc72f644fa385280dc750a45d63a68b7cfcca008` | 29–36、96–119、583–611、656–669、978–1048、1106–1158 | 统一释放与预览版本 |
| `apps/desktop/src/state/side-question.test.ts` | `e45e7634ce9b4033cf1aa8cf31e50b3ad41967da` | 1–140 | 晚确认、晚事件、刷新与部分回答 |
| `apps/desktop/src/components/side-panel/side-question-tab.tsx` | `cce9fd33fc6452e082b8d397576834e98971a77c` | 263–301、911–949 | 标签目标和中断按钮 |

原实现分别收到 done 与 req，期望 cancelled 与 null。修改后 Desktop TypeScript、侧提问 4 项通过。服务端历史回填和本地提交并发另验。

## 接手批次八十 · 侧提问历史与前台回答并发

历史查询按线程追踪当前读取，同目录重复请求共用一次查询。重置使旧请求失效，旧请求退出时无法删除新请求登记。合并历史时以服务端顺序为基础，保留读取期间新增或更新的回答、活跃流和已更新的会话进度。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `cc72f644fa385280dc750a45d63a68b7cfcca008` | 292–390、583–611 | 旧读取集合与无条件回填 |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `88e6172ec46009734b5b6b38fa0ea2c54a225b5b` | 303–398、596–608 | 读取身份、合并规则与清空边界 |
| `apps/desktop/src/state/side-question.test.ts` | `c6d6d6c69fb3f4bcf3058b850f3053799e17fa65` | 142–190 | 先清空再重开及先完成再回填 |
| `apps/desktop/src/state/store-types.ts` | `1b751553fe068c0532fd4d5a3ac057b031ed5203` | 410–470 | 回答和元数据的可选字段 |
| `apps/desktop/src/lib/ipc/types.ts` | `46e836b26bb53ea2dc766acd3a8f3b1b84203b16` | 42–60、2158–2188 | Provider 与富文本片段 |

修改前重新打开看到 cleared，另一用例丢失 current answer。修改后侧提问 6 项通过，保留旧 daemon 忽略线程键的兼容处理。独立预热的回包顺序仍需验证。

## 接手批次八十一 · 侧栏模型选择跟随标签所在主机

模型设置只传递标签作用域，旧预热解析器却取主窗口当前主机和目录。改为复用面板作用域解析，先处理调用方明确指定的目标，再从对应标签和会话补全。提交、预热、恢复和重置使用同一解析器。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `88e6172ec46009734b5b6b38fa0ea2c54a225b5b` | 25–99、774–859、1033–1053 | 作用域与独立提交解析 |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `ac1e09dfddf2ee3766215b58d470a407fe4dfbd4` | 35–94、773–838、1013–1027 | 统一目标与草稿路径 |
| `apps/desktop/src/state/side-question.test.ts` | `820d6b792d8e4bde33f18dc1d0efea9f253e0e8f` | 192–205 | 标签 h1 与选中 h2 |
| `apps/desktop/src/state/side-panel-scope.ts` | `3ce335cf0e5e2440eb20bf32932b03470cb12778` | 303–416、515–577、1234–1282 | 草稿切换、根会话、标签绑定 |
| `apps/desktop/src/components/side-panel/side-question-tab.tsx` | `cce9fd33fc6452e082b8d397576834e98971a77c` | 1014–1117 | 模型选择与继承 |

修改前测到发往 h2 的预热。修改后 7 项通过，确认实际 IPC 发往 h1/a1、线程 t1 并保留目录末尾空格。后续核对不同模型的异步返回顺序。

## 接手批次八十二 · 侧提问预热只接受当前配置的回复

同一讨论中快速切换模型时，较慢的旧预热会覆盖新模型，清空后也可能恢复旧状态。每个作用域保留最近一次请求，按目录和全部模型参数去重，限制为面板既有的 100 个作用域。收到实际会话信息或重置时撤销旧预热。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `ac1e09dfddf2ee3766215b58d470a407fe4dfbd4` | 35–37、399–484、599–664、1035–1040 | 按模型拼接键节流与无条件回填 |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `f019f47f37bfd4d53f3f0f6925dfb431187d0c76` | 12–37、399–493、599–670、1041–1046 | 同一作用域的请求身份与失效点 |
| `apps/desktop/src/state/side-panel-scope.ts` | `3ce335cf0e5e2440eb20bf32932b03470cb12778` | 13–16 | 沿用现有面板作用域上限 |
| `apps/desktop/src/state/side-question.test.ts` | `43f9de274c320fdedebb049445cddc2541bf6fdd` | 207–244 | 旧模型晚到、配置变化、相同配置去重、清空后旧回复 |

先复现旧模型 slow 覆盖 current 和清空后元数据复活，修复后 Desktop TypeScript、侧提问 9 项通过。仍需检查重置回执与新提问交错。

## 接手批次八十三 · 隔离同一讨论的清空与后续操作

旧重置回执可能删掉点击清空后新发的问题，并将其他主机同名标签重置。点击时同步更新对应作用域，远端重置按讨论串行。后续发送、恢复和预热等待同线程重置完成，再核对各自是否已取消。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `f019f47f37bfd4d53f3f0f6925dfb431187d0c76` | 599–671、806–810、1021–1039 | 先等待再清空与首轮判断 |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `42dedc0eb065ae9e6c3808e75484a9e94d047d29` | 35–38、311–321、466–472、614–683、1033–1044 | 按作用域排序、取消和首轮发送 |
| `apps/desktop/src/state/side-question.test.ts` | `d9c0b70c8d4736f54496c76f1d6cff5f37a02f19` | 246–288 | 连续清空、等待中的新问题与另一主机的同键标签 |
| `apps/desktop/src/components/side-panel/side-question-tab.tsx` | `cce9fd33fc6452e082b8d397576834e98971a77c` | 390–410、469–563 | 打开、发送、自动刷新和清空入口 |
| `crates/orbit-daemon/src/side_session/history.rs` | `8eec9b9b9559f74b7f6d9b127d3a45f002d0f459` | 76–102 | 远端取消与删除顺序 |
| `apps/desktop/src/lib/ipc/client.ts` | `e56caf5ba71913e41b42497a9ef97b4523841b3b` | 756–757 | 重置调用签名 |

修改前新问题为 undefined，另一个标签标题变为 Side Question。修复后 TypeScript、侧提问 12 项通过，含第二次重置取消排队问题的用例。远端失败沿用原有本地清理策略。

## 接手批次八十四 · 后台创建会话保留新的主窗口选择

侧提问转为新会话时，创建和重载主机列表都可能晚于用户切换主机。仍刷新原主机、返回创建结果并反馈成败，只在主窗口选择未改变时自动打开。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `42dedc0eb065ae9e6c3808e75484a9e94d047d29` | 727–774 | 异步操作后无条件选中原主机 |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `c7ce42a1a84dc0aeccc6c23cc555f7e49429c962` | 727–776 | 创建和刷新后对比主窗口目标 |
| `apps/desktop/src/state/side-question.test.ts` | `24fb2bdd58c89453fd0df2d2297c9735afe32880` | 290–306 | 切换主机及未切换两条路径 |
| `apps/desktop/src/state/store-helpers.ts` | `30d5836890f55235b7385dd1a2b4d5f8afff525f` | 136–147 | 主窗口草稿与会话键 |
| `apps/desktop/src/state/slices/fleet-slice.ts` | `a732530773f92d53cb04a583f5888cbc039dff07` | 1130–1158 | 指定主机详情重载及全局概览 |

复现切换后仍调用一次 selectAgent。修复后 TypeScript 和 13 项侧提问测试通过。旧版上下文等待期间的用户输入仍待核对。

## 接手批次八十五 · 旧主机的上下文等待与新输入隔离

旧主机需要客户端异步生成上下文。提交时先取走本轮输入并登记可取消的回答，再用提交快照中的最近四轮生成上下文。等待期间的清空可阻止发送，下一条草稿、附件和引用留在输入区。按完整讨论键更新标题。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `c7ce42a1a84dc0aeccc6c23cc555f7e49429c962` | 810–931、1021–1041 | 旧版等待与延后清理输入 |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `b3b5344a7502dd7de28c1cc0a8d2eaaabd9af66b` | 93–122、817–832、907–937、1031–1047 | 旧版上下文快照、清空与标题范围 |
| `apps/desktop/src/state/side-question.test.ts` | `99cfbe1e2866202da50b3d9fe5fe1560197b8de4` | 308–355 | 保存新输入、等待时清空与跨主机标题 |
| `apps/desktop/src/lib/ipc/types.ts` | `46e836b26bb53ea2dc766acd3a8f3b1b84203b16` | 2928–2944 | 附件、引用和拦截原因的数据形状 |

原实现出现空草稿、取消后仍发送一次、其他主机标题变为 question。修改后 TypeScript、16 项侧提问测试通过。旧版上下文仍沿用 3,000 字符请求和原有问答截取上限。

## 接手批次八十六 · 侧栏作用域保留完整 IPv6 主机名

用已有的 IPv6 主机格式验证标签所属主机时，按首个双冒号切分会截断主机名，导致已存在会话跳过预热。普通会话在末端分隔生成的会话 ID，草稿继续按固定前缀解析，保持持久化格式。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/side-panel-scope.ts` | `3ce335cf0e5e2440eb20bf32932b03470cb12778` | 123–175、351–392、913–933、1447–1463 | 原分隔位置、标签校验、乐观 ID、重开 |
| `apps/desktop/src/state/side-panel-scope.ts` | `3fa87864bcd30aa00e2b0d0515f46fd71220e63a` | 123–137 | 分离草稿前缀和会话后缀 |
| `apps/desktop/src/state/side-question.test.ts` | `abc26069894ff7789b05d64ad9e35d44c50eb022` | 357–369 | IPv6 主机上已有会话和草稿的 IPC 目标 |
| `apps/desktop/src/components/settings/settings-routes.ts` | `4edc2020a2a6429039419de535a548c6160b148d` | 92–102 | 设置页同类主机名处理 |
| `crates/orbit-daemon/src/manager/lifecycle.rs` | `dbae8df198c00cd5b132f23ee95241e3f15eb618` | 1540–1547、2544–2548 | 创建与派生会话 ID 形状 |

原实现仅草稿命中，修复后两个请求均保留完整主机和线程。侧提问、侧栏与状态模块 55 项通过。持久化实机升级验证待办。

## 接手批次八十七 · 合并提问和预热的模型解析

将模型设置的优先顺序集中到同一函数，沿用预热显式参数、线程配置、父会话和草稿的次序。跨模块声明和实现复用目标类型，区分省略参数、显式 null 与 false。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `b3b5344a7502dd7de28c1cc0a8d2eaaabd9af66b` | 35–88、434–482、809–884 | 原预热与发送参数 |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `3dbf6a45a772918ba9591fd5c7795ff040248ff1` | 25–116、350–355、453–465、620–622、784–788、819–828 | 统一模型解析与调用 |
| `apps/desktop/src/state/store-runtime.ts` | `1d20c23d9a31ae7ea3f9f0a59f5d11ee74f03835` | 1–51、287–368 | 重复定义的跨模块入参 |
| `apps/desktop/src/state/store-runtime.ts` | `b0bfe77438584f2db7e4b760bf30079a669f386a` | 47–68、318–330、356–359 | 共享目标及发送参数类型 |
| `apps/desktop/src/state/slices/stage-stream-slice.ts` | `d3fcb180c3d16651c4cf82b4d25352df22feb2b4` | 1839–1857、2407–2428 | 两条 /btw 入口的草稿快照 |
| `apps/desktop/src/state/store-types.ts` | `1b751553fe068c0532fd4d5a3ac057b031ed5203` | 434–455 | 可选模型和缓存字段 |
| `apps/desktop/src/state/side-question.test.ts` | `45afdb3e09b7547da1b5503c2ce586f35b171a13` | 371–403 | 显式默认值、预热覆盖与草稿快照 |

重构前后侧提问 18 项通过，Desktop TypeScript 通过。生产代码净少 66 行。模型菜单仍可显示服务端实际使用的模型。

## 接手批次八十八 · 回答流跟随本地条目并减少历史扫描

原来每次增量先扫描 ID 定位讨论，再扫描同一列表定位回答。草稿迁移时同 ID 的其他主机可能先匹配。改为校验最近索引对应的对象，位置变化才按引用重新查找。恢复历史和作用域迁移保留流式条目引用。会话元数据和回答一次发布，重复写入提示保持状态引用。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `3dbf6a45a772918ba9591fd5c7795ff040248ff1` | 885–944、1003–1120 | 两次扫描、双更新与事件结束 |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `046998ad4a32747be53fd35136b5fccbd2c11bf4` | 885–940、1008–1036 | 定位、不可变列表与原子更新 |
| `apps/desktop/src/state/side-question.test.ts` | `928d0f01e92693e08fa9d1658706ec689ad8ca16` | 5–7、33–62、410–454 | 真实草稿迁移、插入历史、同 ID 与无效通知 |
| `apps/desktop/src/state/side-panel-scope.ts` | `3fa87864bcd30aa00e2b0d0515f46fd71220e63a` | 191–283、720–786 | 迁移保持对象引用 |
| `apps/desktop/src/state/orbit-store.ts` | `fa1916fc705a99c09c1317bf13da2965b7d17499` | 472–491 | 相同状态跳过通知 |
| `docs/engineering/refactor/evidence/side-question-stream.mjs` | `98464ad881446c2565cd9874f241ca73d731666d` | 1–92 | 两版真实状态模块、同一输入、计数与计时分开 |

原用例向另一台主机回填会话信息且重复提示改变状态。修复后 TypeScript 和 20 项通过。Linux x86_64、Node 26.14.0，根目录执行 `taskset -c 6 node docs/engineering/refactor/evidence/side-question-stream.mjs > stream.csv`。对比 70903798，预热 10 组后交替 100 组，每组 1,000 个片段，历史 8、128、512 条时 p50 从 0.537、2.725、8.840 ms 变为 0.582、0.704、1.178 ms，512 条 p95 从 9.629 变为 1.861 ms。短历史中位数有回退。历史 ID 读取 1,024,000 次降为 0 次，仍有一次按引用重定位和每次列表浅拷贝。计时仅含状态回调，无渲染、IPC 及功耗。

## 接手批次八十九 · 取消只作用于当前回答

另一台主机返回相同条目 ID 的未完成历史时，停止该条目会误取消本机正在进行的请求。按本地回答对象登记取消操作，每次不可变更新转移登记，完成、报错、取消均清除。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `046998ad4a32747be53fd35136b5fccbd2c11bf4` | 39–42、157–171、394–398、965–988、1095–1113 | 原字符串索引的误命中 |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `c1e473029448cdce07d9cb2e4cb59ec35c78cf87` | 36–42、158–164、394–400、892–1119 | 保存中、事件更新和结束都检查活动对象 |
| `apps/desktop/src/state/side-question.test.ts` | `7275b3857fed296ea9401cf98d0509adecd23808` | 456–476 | 从另一主机恢复相同 ID 后依次取消 |
| `apps/desktop/src/lib/ipc/types.ts` | `46e836b26bb53ea2dc766acd3a8f3b1b84203b16` | 2954、2967 | 历史记录允许 streaming |

原实现对无关主机调用了一次取消。修复后 TypeScript、21 项通过，含另一主机取消后本机继续接收并可自行取消。最终状态流性能需重测。

## 接手批次九十 · 将单次回答的事件流从侧栏操作中分离

把一次请求拥有的确认、取消、增量合并、工具步骤和 Markdown 预览移至独立文件。作用域、选择、输入、历史与本地重置仍由同一个状态模块持有。通过原有 IPC 类型约束请求和事件。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `c1e473029448cdce07d9cb2e4cb59ec35c78cf87` | 199–212、892–1119 | 原单次请求生命周期和步骤合并 |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `dddd85736b0d9820acf56fe2764eb5306746956f` | 36–43、877–906 | 向事件流传入已确定的目标与模型 |
| `apps/desktop/src/state/side-question-stream.ts` | `97388d0dbc3ddd0e3d997dea03bf8567360419e2` | 1–248 | 条目位置、取消、预览、事件和确认 |
| `apps/desktop/src/state/side-question.test.ts` | `f9ccfb03a738d9f3500db59953b0a608bf10823e` | 478–501 | 思考增量、步骤覆盖、原生块与用量 |
| `apps/desktop/src/lib/ipc/types.ts` | `46e836b26bb53ea2dc766acd3a8f3b1b84203b16` | 2901–2926、3004–3059 | 步骤和流事件字段 |

提取前后 22 项通过，TypeScript、Tauri 格式、IPC 守卫、文档索引与版本一致性通过。侧栏操作降至 906 行，事件处理 248 行。全量构建、视觉比较和最终回放另记。

## 接手批次九十一 · Windows 上游与侧栏动作整合

`70903798..175422c7` 的四个重叠文件包含跨主机开文件的归属、路径与列定位、平台样式、输入代际和终端接口。逐行检查这些改动后，将客户端提交移到含上游的 `71521241`，核对四个文件相对 `99f8575b` 增删行内容与上游完全相同。其余 Windows 改动仍按同步记录待审。

| 文件 | 原 Blob 和实读行 | 新 Blob 和实读行 |
| --- | --- | --- |
| `apps/desktop/src/state/orbit-store.ts` | `310f28a15b09051679fd96c161fb265b9daad65c` · 22–24、43、201、207–215、1086–1088、1471 | `98298a5e03b2b5c5c7d997f1fb8b3860e23cd4ba` · 22、41、199、205、461–466、472–476、1084–1085、1089、1147–1148、1474 |
| `apps/desktop/src/state/side-panel-scope.ts` | `3ce335cf0e5e2440eb20bf32932b03470cb12778` · 1253–1254 | `3a5cd06911bfb3d4ed6cc542629c468866fa58ac` · 1253–1255 |
| `apps/desktop/src/state/slices/workspace-slice.ts` | `fe88c029255cf3b7287ee1490a0655285b98df5f` · 921、1140 | `9ce3f2c27d64b2805df8e1d1ec2901d5d4d95f1a` · 1、902、923、943、946、958、988、1146 |
| `apps/desktop/src/state/store-runtime.ts` | `1d20c23d9a31ae7ea3f9f0a59f5d11ee74f03835` · 281 | `04dc9e2b0466bc1eb1d770b59ce54948e3c2decd` · 281、423–424 |

同一组变更在客户端拆分后的位置。

| 文件 | 原 Blob 和实读行 | 新 Blob 和实读行 |
| --- | --- | --- |
| `apps/desktop/src/state/orbit-store.ts` | `fa1916fc705a99c09c1317bf13da2965b7d17499` · 22–24、44、202、208–216、1087–1089、1474 | `156573fb01865f9b1a56007c779f05dad3420a24` · 22、42、200、206、462–467、473–477、1085–1086、1090、1149–1150、1477 |
| `apps/desktop/src/state/side-panel-scope.ts` | `3fa87864bcd30aa00e2b0d0515f46fd71220e63a` · 1254–1255 | `59da403b45e5ffa4178c8fc1394f0dcd134ccbe4` · 1254–1256 |
| `apps/desktop/src/state/slices/workspace-slice.ts` | `7ceb39dcb33907f65c4808cc7515a4f73cbbf61c` · 796、1015 | `523cf12191ae192f420d931fa0ae5b40acbadbd7` · 1、777、798、818、821、833、863、1021 |
| `apps/desktop/src/state/store-runtime.ts` | `b0bfe77438584f2db7e4b760bf30079a669f386a` · 303 | `8f7d3f885c12ebc185ffab94ab135ab77ed05ccf` · 303、414–415 |

合并后 676 项 Desktop 测试有 1 项失败，Store 入口按原测试口径为 1,502 行，超过 1,500 行限制。侧栏作用域的 11 个纯转发符号改为从来源模块直接导出，仅本地读写快照保留导入。TypeScript 语法树比对全部 72 个具名转导出，集合不变。入口按相同口径降至 1,493 行（物理行 1,492）。未调整守卫阈值。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/orbit-store.ts` | `156573fb01865f9b1a56007c779f05dad3420a24` | 1–142、1075–1158、1420–1501 | 整合前的导入、导出、分片注册与外部订阅 |
| `apps/desktop/src/state/orbit-store.ts` | `2019821ee8b6f59d5815a33981e65314ee842263` | 43–51、98–122 | 快照导入与公开重导出 |
| `apps/desktop/src/state/store-slices.test.ts` | `619ebf1a7c896e6709e03402972530c90f1005f8` | 319–391 | 公共导出、分片和行数约束 |

复验通过 TypeScript、676 项 Desktop 测试、生产构建、8 个 Chrome 冒烟场景（含模拟 Windows 外壳，控制台错误为零）、Web PWA 生产构建与在线及离线配对入口（缓存 102 项）、Desktop 和 Windows 守卫、移动端守卫、版本与文档索引、Tauri 格式。Linux 本机缺 GTK 与 WebKitGTK 开发包，原生 Tauri 构建、Clippy 与测试由平台 CI 另验。

## 接手批次九十二 · 回答结束后停止工具步骤动画

恢复含未收到最终步骤更新的历史记录时，展开已取消回答仍显示转圈。沿用回答本身的流式状态控制步骤高亮与图标，保留原始步骤、错误和受限提示。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/components/side-panel/side-question-tab.tsx` | `cce9fd33fc6452e082b8d397576834e98971a77c` | 1–1117 | 累计通读，核对折叠与展开行、发送、附件、历史、菜单和提示 |
| `apps/desktop/src/components/side-panel/side-question-tab.tsx` | `59a1fe862a6b38d9090d4d35841de61fb97d77e0` | 175–257 | 摘要与工具行共用回答状态 |
| `apps/desktop/scripts/smoke-render.mjs` | `67cd1b168ae7453c6f6ddd0decf74fb548e2ed65` | 48–73、991–1012、1179–1187、1279–1428、1747–1789 | 启动脚本、页面驱动和场景注册 |
| `apps/desktop/scripts/smoke-render.mjs` | `5c7ecb6aaa4cbc05e178f3c30376753375bc3927` | 991–1022、1331–1410、1453–1460、1798–1821 | 恢复四类回答并逐行检查展开内容 |
| `apps/desktop/src/components/ui/trace.tsx` | `de62ddce276d51146505bf4c1607d0de7cbc93e4` | 20–45、103–153 | 状态样式与折叠组件 |
| `apps/desktop/src/components/ui/orbit-spinner.tsx` | `2d0c7072bed32f1959c954d791b316b98c825585` | 1–45 | 图标与减弱动效 |
| `apps/desktop/src/state/slices/side-question-slice.ts` | `dddd85736b0d9820acf56fe2764eb5306746956f` | 174–208、310–385 | 历史记录与现有回答合并 |
| `apps/desktop/src/lib/ipc/types.ts` | `7bd3864b52102c41ee4329a132f10994e14157d6` | 2903–2933、2954–2989 | 回答状态和工具步骤字段 |
| `docs/README.md` | `e78fc635831eaacf52c0ee7cb2ff72997904a8b5` | 62 | 冒烟场景索引 |
| `docs/engineering/testing-and-ci.md` | `d717e26c1c084e771570b3355ee9c4534a4a0fcf` | 86–102 | 补录模拟 Windows 外壳及历史恢复检查 |

Chrome 修复前只有新增场景失败，报 `Unexpected step activity for cancelled answer`。修改后通过 9 项冒烟检查，控制台零错误。另以浅色及深色确认取消、完成、失败都没有运行标识，流式回答仍显示动画。TypeScript、676 项 Desktop 测试、生产构建、Web 在线离线启动、文档演示与 21 页站点构建通过。真实宿主原生渲染仍待验。

## 侧边提问模块 · Linux 上的流式更新、体积和画面对照

以下数据对应 `175422c7` 与 `370fc452` 的前端，两侧均为 v0.15.29。对照目录的 Daemon 改动不涉及前端。保留样本用于检查短历史的额外开销。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `docs/engineering/refactor/evidence/side-question-stream.mjs` | `f94badfb921e048a4658311eedf549580f8b5aad` | 1–92 | 旧版与候选共享 Vite 运行环境及 IPC 替身，交替回放并校验文本、数量 |
| `docs/engineering/refactor/evidence/frontend.py` | `17e5e78fcf7a3aa7680a5577ba29673c892eeee5` | 1–93 | 本次只调用 measure 统计两个 dist，侧栏画面另用 Chrome 冒烟夹具 |
| `apps/desktop/scripts/build-docs-demo.mjs` | `fb975464277c10396c2722002996c30b420c980a` | 1–49 | 同一前端产出演示站点和模拟 IPC |
| `apps/desktop/src/state/side-panel-scope.test.ts` | `a133caabf54dd4d6086dd252584622ff9d1518a5` | 678–776 | 产物和提问标签按所属主机与会话渲染的用例 |
| `apps/desktop/src/state/orbit-store.ts` | `2019821ee8b6f59d5815a33981e65314ee842263` | 447–511 | 状态发布、输入代际、主题通知与缓存更新 |
| `apps/desktop/src/state/store-topics.ts` | `64ade29ddbbc7d2b877d873bf90f78498f782447` | 420–522 | 主题分发与同步订阅接口 |
| `apps/desktop/src/lib/ipc/client.ts` | `1192d0bc0e272d1f3d5c71cb02ed98d84512d136` | 750–824 | 侧边问答的流式订阅、预热、历史、重置及提升 |
| `apps/desktop/src/state/store-types.ts` | `f7ccaa0830bbf4882ac12cc763a036c536544005` | 413–455 | 单条回答、作用域元数据与模型选项 |

统计 `git diff --numstat 71521241..370fc452 -- apps/desktop/src` 的物理行，含注释和空行。排除 *.test.ts 后 7 个运行时文件 +1,198 / −1,252，净减 54 行。工作区操作 3,986 → 2,795 行，提问操作 906 行、流处理 248 行。合并目标与模型解析，取消的归属由本次回答对象确定。2 个测试文件净增 502 行，浏览器冒烟脚本增 57 行。无依赖、协议或生成物变动。

在根目录运行 `taskset -c 6 node docs/engineering/refactor/evidence/side-question-stream.mjs`，Linux x86_64、Node 26.14.0，每组预热 10 次再交替采样 100 对，每次插入历史后追加 1,000 个字符增量。下表为整次回放的 p50 / p95 / p99（ns，升序取第 50、95、99 项）。[原始样本](evidence/side-question-stream-linux-x86_64.csv) 结构校验通过，共 300 对，另行统计 ID 属性读取次数。

| 历史条数 | 旧版 | 候选 | 历史 ID 读取 |
| ---: | ---: | ---: | ---: |
| 8 | 508392 / 1364027 / 2099333 | 663508 / 1487918 / 6454242 | 16000 → 0 |
| 128 | 2764802 / 4311975 / 4891192 | 791621 / 1555205 / 1971368 | 256000 → 0 |
| 512 | 8804678 / 9426787 / 9939093 | 1342083 / 1912419 / 2107312 | 1024000 → 0 |

8 条历史的中位时间增加约 0.155 ms，尾部波动更大。128 与 512 条分别下降约 71% 与 85%。插入历史后按引用重新定位一次，仍需复制数组并维护弱引用映射。测量覆盖状态更新，未覆盖生产订阅者、界面渲染、模型、网络、设备内存及功耗。

生产构建逐文件按 gzip 9 级压缩，mtime 固定为 0。Desktop 入口及预加载 1,932,813 → 1,932,755 字节，gzip 577,016 → 577,068。全部 94 个 JS 文件 4,858,943 → 4,858,873，gzip 1,492,100 → 1,492,298。Web 入口及预加载 2,120,634 → 2,120,563，gzip 639,988 → 640,159。全部 95 个 JS 文件 5,051,736 → 5,051,653，gzip 1,557,631 → 1,557,886。WASM 均为 12,952,178 字节，SHA-256 均为 `3f2b7a519d304acee889ad09c9cdd4818a4d991c96aba214a90f34369dc24993`。

Chrome 的 runPass 以 1512×850、倍率 1、UTC、固定 Date.now 为 1797336000000，在 host_smoke_1 的 ag_smoke_1 恢复 t1。字体就绪并失焦 650 ms 后，将循环动画固定到 0 再等两帧。空白提问面板在浅色和深色主题都为 0 差异像素。展开四条带未结束工具的历史，浅色差 1,842、深色差 1,827 像素，检查差异裁图仅三个已结束回答的工具图标和文字高亮发生预期变化。原生桌面及移动端实机仍待验收。

## 接手批次九十三 · 恢复缓存中最久未用的侧栏

已有 100 个会话快照时，离开第 101 个会话会先写回并淘汰最老的快照。此时切回该会话会丢失侧边提问标签。先取得要恢复的快照，再保存当前状态并按原规则裁剪。同一会话显式丢弃时保持清空。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/side-panel-scope.ts` | `3ce335cf0e5e2440eb20bf32932b03470cb12778` | 417–514、578–912、934–1233、1283–1446、1464–1761 | 原始基线剩余的持久化、切换、映射、移除、关闭与恢复逻辑 |
| `apps/desktop/src/state/side-panel-scope.ts` | `59da403b45e5ffa4178c8fc1394f0dcd134ccbe4` | 125–170、339–390、570–653 | 作用域归属、快照有效性与写入顺序 |
| `apps/desktop/src/state/side-panel-scope.ts` | `346adb6ad20a1e2ce58c71d37f55ef626a640d15` | 625–652、1236–1275 | 先取得会话快照，复核持久化与标签处理 |
| `apps/desktop/src/state/side-panel-scope.test.ts` | `a133caabf54dd4d6086dd252584622ff9d1518a5` | 1–227、276–337、448–525、778–821 | 切换、恢复、缓存上限与真实 store 操作 |
| `apps/desktop/src/state/side-panel-scope.test.ts` | `23fde8da8b56f91bac8d5b65f9e53a23d68e4b1c` | 2323–2345 | 101 个会话回切，校验活动标签与序列化结果 |
| `apps/desktop/src/state/slices/fleet-slice.ts` | `43e7334ac803cc5a4a69349aec48ec7e8944d25a` | 1602–1620、1711–1737、3520–3550 | 选择主机和会话时切换侧栏的调用位置 |

侧栏与提问测试首次运行同时遇到 Vite 文件监听资源不足。重跑 64/65，旧逻辑下目标标签为 null。修改后 65/65，快照上限仍为 100。跨主机临时 ID 映射另查，整套验证随模块执行。

## 接手批次九十四 · 跨主机子会话的临时 ID

两台主机可以使用相同的临时 ID。子会话所在主机确认 ID 时，原逻辑同时修改父会话 ID，恢复时标签被归属校验丢弃。分开判断父会话主机与目标主机，保留旧数据缺少主机字段时的处理。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/side-panel-scope.ts` | `346adb6ad20a1e2ce58c71d37f55ef626a640d15` | 145–166、352–390、790–967 | 恢复校验、临时 ID 替换与缓存键、活动项、未读项联动 |
| `apps/desktop/src/state/side-panel-scope.ts` | `bfff25cbe318f6318b07d3a5189c927a4697fd5a` | 810–843、945–969 | 按归属分别更新父子与同伴字段 |
| `apps/desktop/src/state/slices/workspace-slice.ts` | `523cf12191ae192f420d931fa0ae5b40acbadbd7` | 1955–2036、2395–2432 | 核对子会话和同伴标签构造时的主机及 ID 来源 |
| `apps/desktop/src/state/side-panel-scope.test.ts` | `1888c686bdf5e83e79f2311b353ff8ca7c3dacc7` | 2347–2374 | 同 ID 两地确认，切回父会话并复核已关闭标签 |

旧版 65/66，远端确认后切回父会话的活动标签为 null。修改后 66/66，Desktop TypeScript 和 git diff --check 通过。无协议或持久化格式调整，实际多机窗口交互仍待对照。

## 接手批次九十五 · 统一归档和删除后的侧栏清理

归档子会话和删除线程共用标签、分屏、已关闭及未读项的清理逻辑。存储快照与当前面板分别只有一个写回处。单个父会话继续直接查找，遍历删除仅在快照有变时复制缓存。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/side-panel-scope.ts` | `bfff25cbe318f6318b07d3a5189c927a4697fd5a` | 401–514、654–716、971–1231 | 活动项、侧栏让位、缓存与两个移除路径 |
| `apps/desktop/src/state/side-panel-scope.ts` | `3842bc38ceded04ae91122e67831bce16088d7c0` | 971–1160 | 无变化返回原状态，共享存储与当前面板的清理步骤 |
| `apps/desktop/src/state/side-panel-scope.test.ts` | `806ecbba6b1ae00847ebebc4eecc3ac8d88f24ff` | 16、2377–2407 | 已缓存分屏的活动项、未读、已关闭、重复清理及不同主机 |
| `apps/desktop/src/state/store-types.ts` | `f7ccaa0830bbf4882ac12cc763a036c536544005` | 338–378 | 标签及快照字段的可选性 |
| `apps/desktop/src/state/slices/fleet-slice.ts` | `43e7334ac803cc5a4a69349aec48ec7e8944d25a` | 432–468、1024–1044、2760–2795、3182–3247 | 本地及远端归档、批量删除、窄窗口恢复入口 |

增加分屏回归后，重构前后均 67/67 通过。运行时 +67 / −138，测试 +33，无依赖变更。窗口缩小时移除最后一个标签的恢复标记留给独立复现。

## 接手批次九十六 · 窄窗口归档最后一个标签后的恢复

窄窗口自动折叠后，序列化与重新放宽窗口都会读取折叠标记。移除最后一个标签时一并清除此标记，仍有标签时保留。同步更正上批测试 import 的行号。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/side-panel-scope.ts` | `3842bc38ceded04ae91122e67831bce16088d7c0` | 448–481、1041–1073、1548–1617 | 当前面板状态、写入快照及空快照判定 |
| `apps/desktop/src/state/side-panel-scope.ts` | `9fdf58a7b379816b7bc2992648c60f76b174fda5` | 1062–1067 | 移除最后一个标签才清除折叠标记 |
| `apps/desktop/src/state/slices/fleet-slice.ts` | `43e7334ac803cc5a4a69349aec48ec7e8944d25a` | 3196–3247 | 从紧凑布局恢复时依赖折叠标记和用户主动关闭状态 |
| `apps/desktop/src/state/slices/workspace-slice.ts` | `523cf12191ae192f420d931fa0ae5b40acbadbd7` | 515–541 | 对照手动关闭最后一个标签时的行为 |
| `apps/desktop/src/state/side-panel-scope.test.ts` | `71ed13d7e4d6dc5b37abc1b53ebcc7317811fa47` | 2409–2432 | 空标签集合和保留提问标签两种状态 |

旧实现保存了 open 为 true、tabs 为空的快照，测试 67/68。修改后 68/68，TypeScript 通过，用户主动关闭标记保持原值。待验证生产构建与浏览器场景。

## 接手批次九十七 · 侧栏会话与提问的合并验证

`111e24ce` 合入 `e40622fe` 的 v0.15.30，无冲突。逐项核对发布说明及版本变动。与本分支重合的浏览器脚本仅更新三个模拟版本值。下表为合入前后实际读取的增删行。

| 文件 | 原 Blob 和实读行 | 新 Blob 和实读行 |
| --- | --- | --- |
| `CHANGELOG.md` | `1608998bd7936940fef429e5a2136b653b4da4d2` · — | `c7e1686647366596768968e08eb2231db834f72d` · 13–28 |
| `Cargo.lock` | `109e4a5b684c0af05d17555665fe8852354e8e73` · 3040、3077、3109、3122、3143、3200、3221、3236、3248、3269、3287、3304、3322、3342 | `30ad1194db0b0607e7bfb666ef183dede8188d5e` · 3040、3077、3109、3122、3143、3200、3221、3236、3248、3269、3287、3304、3322、3342 |
| `Cargo.toml` | `f99c07baacb6517199e3f5e0407a4d90922f913c` · 24 | `7f72656eb4fed4f153028185eee29136e42762a7` · 24 |
| `apps/android/app/build.gradle.kts` | `5484584de86f913a0c29476746145b40c9238519` · 49–50 | `9febde68028ce9a3119ec1c0670a887dcfd0129c` · 49–50 |
| `apps/desktop/package-lock.json` | `233fbfe49415ee8e79600e7cffd9cfad92a64e42` · 3、9 | `0ebd20c7a6918068fc3e35fd0ada206f3ace8326` · 3、9 |
| `apps/desktop/package.json` | `c32d98efb0e28cb9afbb1612771e6ca69c76fb0f` · 4 | `9e51f4dc4620e980b5b1812679f00c439057e884` · 4 |
| `apps/desktop/scripts/smoke-render.mjs` | `5c7ecb6aaa4cbc05e178f3c30376753375bc3927` · 60、223、225 | `08d9747c00fb9624bf441f19364ea512f6469674` · 60、223、225 |
| `apps/desktop/src-tauri/Cargo.lock` | `cbab5b5d48d8b5fa84f0322241bd72d04e4637ab` · 3890、3922、3943、3979、3991、4012、4029、4047 | `37bbebda9e68bd3aca0e3b832df5e768bfddad81` · 3890、3922、3943、3979、3991、4012、4029、4047 |
| `apps/desktop/src-tauri/Cargo.toml` | `c36cb3dfe1082ec4efa82aa3c03752e188ee89fb` · 3 | `af082595871f4aae1dd94a169e5ef40d96860715` · 3 |
| `apps/desktop/src-tauri/tauri.conf.json` | `394091549e318da331c019ce8b285874ae46dc97` · 4 | `79af7e2f479327abf9294865744723f4ad31fc7b` · 4 |
| `apps/desktop/src/components/settings/general-section.tsx` | `b29602b8186bac32ccef7f77b64823b314cc0911` · 51 | `daf473995fcdf8287d8e4753b1993d9b6b885f4d` · 51 |
| `apps/desktop/src/lib/ipc/client.ts` | `1192d0bc0e272d1f3d5c71cb02ed98d84512d136` · 840 | `43a6cc52a1611a3803e94e13b41edeedcc804f00` · 840 |
| `apps/docs/package-lock.json` | `995a86463275320c8da0354e821e95b01561178e` · 3、9 | `876326bd3ff8313e6a36b9efbe4b5b98a1316e1b` · 3、9 |
| `apps/docs/package.json` | `76ff151d25c4eca7c8d7383444186b1ddb78bc44` · 4 | `a232a5a5afda433007c514be22df7d622f96e380` · 4 |
| `apps/docs/src/data/landing-copy.ts` | `74af7c0c964d5f0c4a6e4827636b5e4ea2f2615e` · 3 | `1d5b2924aa8b16bdbfab35b22bd18292f69c4965` · 3 |
| `apps/harmony/AppScope/app.json5` | `da901f37732201850d8968118a66914bef8eb5b4` · 5–6 | `8c4ec7a2a752564c5b57c2dca5dd1c85da74f401` · 5–6 |
| `apps/ios/Sources/Store/OrbitIosStore.swift` | `8156b3c113b15a14531159fac1513e9acdaf74f9` · 10562 | `d2e9c6d528bdce1c2a93b2997ad1dbbf16583bde` · 10562 |
| `apps/ios/project.yml` | `7b232bd243b9aa1e778d7b35c86f3096dc9a29f0` · 13–14 | `e9ffcf10869dfdeb9943479917a78411ff6436c0` · 13–14 |

回看固定基线的侧栏测试。以 git show 的原始字节核实 `e40622fe` 的前 1,685 行与 `d5fd60e9` 完全相同，合并前两批在 `a133caab` 已读的相同区间。新增的 636 行不计入原始覆盖。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/state/side-panel-scope.test.ts` | `b658d7fcea703c6439bdaf9b9bc447bcf827e1e4` | 101–113、155–1685 | 回切、缓存、折叠、草稿、未保存文件、跨主机链接及同一父会话下多提问隔离 |

同为 v0.15.30，在独立目录构建 `e40622fe` 和 `111e24ce`。按批次九十二的口径复核。Desktop 运行时 7 文件 +1,276 / −1,397，净减 121 行。3 个测试文件 +614 / −1，冒烟脚本 +57。版本同步以外的依赖、协议、存储格式无变化。批次九十二中的 `370fc452` 为重放提交前的本地引用，性能脚本通过上游 `175422c7` 读取旧版工作区操作。

| 构建输出 | 原始字节 | 逐文件 gzip 9 级合计字节 |
| --- | ---: | ---: |
| Desktop 入口和预加载 3 项 | 1,932,813 → 1,931,550 | 577,001 → 576,900 |
| Desktop 全部 94 个 JS | 4,858,943 → 4,857,668 | 1,492,218 → 1,492,097 |
| Web 入口和预加载 3 项 | 2,120,634 → 2,119,360 | 639,988 → 639,957 |
| Web 全部 95 个 JS | 5,051,736 → 5,050,450 | 1,557,614 → 1,557,499 |

WASM 都为 12,955,321 字节，SHA-256 `99975116ff713afac88ddeb5174f742acb3f883d4f8546249d2671d98398f3a7`。两个主题的空提问面板截图各 0 像素差。展开历史后浅色差 1,842 像素、深色差 1,832 像素，检查差异区域为结束后工具状态图标和文字高亮，深色另有少量标题边缘差异。4 条记录中仅流式记录的工具仍显示进行中。

Desktop TypeScript、680 项测试、生产构建、9 个 Chrome 场景（零控制台错误）、Web 构建与在线离线配对界面（102 个缓存资源）、真实 Desktop demo 与 docs 21 页构建通过。文档索引、16 文件版本、Desktop / Windows / Mobile guard、Tauri fmt 通过。Vite 仍报告大分块，wasm-bindgen 提示缺少 target_features。Linux 缺少 GTK3 和 WebKitGTK，原生 Tauri Clippy 和测试由 CI 验证。模拟 IPC 不涵盖实机多机交互和能耗。

## 接手批次九十八 · 跨主机 RPC 的等待项随调用释放

本地对端上线超时的排查中，另用在线主机和容量 1 的发送通道复现两个请求登记问题。旧版发出后丢弃调用会残留等待项，同一连接同时使用相同请求 ID 时还会替换原来的接收者。改为在注册时取得等待项，调用结束或取消时同步清理。取出发送端后再交付回复，旧调用析构时保留同 ID 的新等待项。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/connected_hosts.rs` | `361023851b8e707eabd62dbe12e809e8f5544627` | 1–1705、1876–1896、2197–2199 | 注册、同步、状态广播、连接与请求生命周期，直连和中继收发及测试入口。与原始基线同 blob |
| `crates/orbit-daemon/src/connected_hosts.rs` | `0a7c197ded5df5cbcf8c64d55d36fcc175e221c2` | 19–40、70–75、858–874、893–907、926–932、994–1000、1035–1040、1871–1879 | 接入登记表，保留其余链路中的异步锁 |
| `crates/orbit-daemon/src/connected_hosts/rpc.rs` | `c585d71551b59d9d2f4457eb37b1b1bec32ff090` | 1–68 | 每个连接单独登记，锁内仅修改映射，回复和批量释放在锁外 |
| `crates/orbit-daemon/src/connected_hosts/rpc_tests.rs` | `e99eab11f05611478a0f5c194f21a4cef99e1c2e` | 1–96 | 取消、并发重复 ID、旧请求结束后 ID 复用 |
| `crates/orbit-daemon/src/tools/mod.rs` | `b59ac1a7edd3472565771977613a49f548cedb0e` | 920–1008 | 跨主机调用者 |
| `crates/orbit-daemon/src/side_session.rs` | `3012a80ca20149ae6d255c7b6b072a4837e0df0e` | 135–185 | 对照取消时的同步清理 |
| `crates/orbit-client-core/src/native.rs` | `1aa6685606322564f5efc31a817a0a18a9fa2e23` | 163–238 | 客户端请求与清理路径 |
| `crates/orbit-client-core/src/app_core/rpc_mux.rs` | `934f56f50b473369471248c830bd9b682d4e5009` | 42–133 | 客户端请求复用与等待 |
| `crates/orbit-protocol/src/wire.rs` | `fd8459076b2cfd2cfb67c35c6b7f3702a6054c3b` | 548–560、682–706 | 测试消息类型 |
| `crates/orbit-cli/tests/common/daemon.rs` | `bc12ba4595de2bed37b1e7ebbd6c2aa3015e1e1a` | 1–120、185–226、281–348 | 嵌入式守护进程、建链与等待上线 |
| `crates/orbit-cli/tests/e2e_orchestration.rs` | `dee82edd23c5be776f8af6e7e9e582d1c5f093eb` | 1996–2024、2411–2433、2534–2591 | 场景 15、16 建链位置 |
| `crates/orbit-daemon/src/server/mod.rs` | `13325f288602c35480487c5580bfea71412b6c90` | 635–739 | 启动顺序 |
| `crates/orbit-daemon/src/server/runtime.rs` | `69fa7581859a448920ee71c6cd7f3d146d1658c2` | 866–911 | 运行时初始化 |
| `crates/orbit-daemon/src/server/rpc_workspace.rs` | `1859a5a9c528a824ca94e800d4a38b70ce938206` | 261–328 | 对端握手路径 |

`cargo test --locked -p orbit-daemon --lib connected_hosts:: -- --test-threads=4` 通过 14 项（含 3 个新用例），`git diff --check` 通过。队列满时发送阶段可超时滞留，已单独复现，下一批处理。

此前 `c4751b99` 的四线程 Rust 整仓三次依次为 1,965/1/10、1,965/1/10、1,966/0/10（通过、失败、忽略）。前两次分别为场景 16 和 15 等待对端上线 10 秒超时，独立复验 3/3、1/1，编排整组 20/20。上线失败发生在 RPC 之前，根因仍未确认。

## 接手批次九十九 · 将跨主机 RPC 入队纳入超时

在 `5b1b078e` 用容量 1 的队列保留第一条消息，第二条调用预算为 20 ms，旧版 1 秒后仍未返回。沿用初始建链等待窗口，连接就绪后的剩余预算同时约束排队和收取回复。队列等待被取消时，消息不会在腾出容量后补发。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/connected_hosts.rs` | `0a7c197ded5df5cbcf8c64d55d36fcc175e221c2` | 846–874 | 原超时从发送完成后才开始 |
| `crates/orbit-daemon/src/connected_hosts.rs` | `79e40b772bb31ea739fa9051839b129dbd6acb29` | 859–874 | 发送和回复共享剩余预算，分别报告写端关闭和断链 |
| `crates/orbit-daemon/src/connected_hosts/rpc_tests.rs` | `84248c941abdcab8e9c0446d023a344ec7ed087e` | 95–147 | 验证第一条请求仍能完成、超时请求没有补发、写端关闭及无回复清理 |
| `crates/orbit-daemon/src/server/runtime.rs` | `69fa7581859a448920ee71c6cd7f3d146d1658c2` | 1427–1511 | 检查 Welcome 的主机信息来源和中继地址读写 |

`cargo test --locked -p orbit-daemon --lib connected_hosts:: -- --test-threads=4` 16 项通过，`git diff --check` 通过。生产路径 +12 / −12 行，测试 +51 行，无新增依赖或协议变更。下一批验证连接被替换时已经发出和等待入队的请求。

## 接手批次一百 · 停用或替换对端时释放请求

旧版在移除链接时只取消后台任务，跳过普通断线清理。用持久化记录和在线测试通道调用 update_registration 停用主机，已经发出的请求仍处于等待态。由链接统一承担任务和等待项的清理，在同一把写锁内发布替代链接。请求在读取链接时登记，等候发送时也响应关闭信号。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/connected_hosts.rs` | `79e40b772bb31ea739fa9051839b129dbd6acb29` | 142–150、345–440、516–525、791–815、856–925 | 检查启动、用户停用、显式移除、同步删除、重连与发送 |
| `crates/orbit-daemon/src/connected_hosts.rs` | `8f2b5c3a55d1a471fb55982dc0c0d2165d116130` | 77–87、146–163、431–445、516–529、793–812、864–879、883–904 | 移除三处重复的任务取消，合并启停初始化 |
| `crates/orbit-daemon/src/connected_hosts/rpc.rs` | `d174359d27deeaf105c76abb6b1fa9a457c47782` | 2–6、19–23、27–31、48–58 | 等待对象仅持有登记表，离开链接读锁后等待 |
| `crates/orbit-daemon/src/connected_hosts/rpc_tests.rs` | `8def72fbaf49d71bde40c7172aa5239a4c81cc02` | 80、146–200 | 保留写端接收器，断言已发送和待入队的两个请求立即失败，未补发 |
| `crates/orbit-store/src/orchestration.rs` | `be77da60a64e55570929a54092f9c272d9d4d7e0` | 47–72、1466–1525 | 核对启用状态及主机元数据写入 |

旧版新用例在停用后第一次轮询失败。修改后 `connected_hosts::` 四线程 17 项通过，`git diff --check` 通过。生产路径 +52 / −71 行，测试净增 53 行。普通断线与旧任务状态回写的交错仍待验证。

## 接手批次一百零一 · 分离对端升级和连接测试

按需升级自行建立短连接，订阅和请求复用常驻连接。升级报告、版本比较、并发调用和版本用例放在 upgrade.rs，从原模块重新导出四个公开符号。其他内联测试移入 tests.rs，保持外部调用和测试断言。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/connected_hosts.rs` | `361023851b8e707eabd62dbe12e809e8f5544627` | 1706–1875、1897–2196、2200–2413 | 接续基线审阅至文件结尾，核对升级响应、RPC 提取、同名主机、删除重放和旧版默认网格 |
| `crates/orbit-daemon/src/connected_hosts.rs` | `8f2b5c3a55d1a471fb55982dc0c0d2165d116130` | 1665–1675、1850–1880 | 确认拆分边界与测试模块声明 |
| `crates/orbit-daemon/src/connected_hosts.rs` | `9989e103d3d6b7a355608056b717dee407852d95` | 36–52 | 原路径重新导出升级接口 |
| `crates/orbit-daemon/src/connected_hosts/upgrade.rs` | `ef73e91ac0f847312b37b93f39f96fc0b344e4e1` | 1–211 | 按原始 blob 逐行核对 9–210 与基线 1693–1894 完全相同，另核对导入和末尾花括号 |
| `crates/orbit-daemon/src/connected_hosts/tests.rs` | `74f64578791e9a6e4944a13931bda56e4bcb6c86` | 1–518 | 基线 1896–2412 去除模块缩进，核对 rustfmt 的闭包换行并比较全部非空白字符 |
| `crates/orbit-cli/src/service.rs` | `e4952e4e09cbf4752b9283847067dfd667ec7e08` | 1355–1433 | 命令行按网格调用升级并展示四种结果 |

`connected_hosts::` 四线程 17 项、`cargo check --locked -p orbit-cli`、`git diff --check` 通过。连接主文件 2,395 → 1,679 行，含子模块净增 13 行，无依赖变化。未对真实对端触发升级。

Daemon #285 和 Desktop/Web #288 已分别经必需检查合入 `a4dafafc` 与 `87a2cdbc`。`87a2cdbc` 与本分支起点 `96462b75` 的 Git 树均为 `8ece2d1ad3e62407e9d672dd11c69ad604d39523`。#285 两次 iOS 设备任务因运行器容量取消，另查合入后 CI。

## 接手批次一百零二 · 不完整的新成员不能撤销删除

删除时刻为 200，缺少必要字段的新成员时间为 300，随后重放时间为 150 的完整旧记录。修复前分别用已保存删除和同次同步删除复现旧主机重新出现。先保留删除记录，等新成员校验并写入成功后才清理。已有成员仍可沿用已保存的字段。合并创建与更新的写入、按需重连和通知路径。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/connected_hosts.rs` | `9989e103d3d6b7a355608056b717dee407852d95` | 488–559、616–692 | 查明同时收到移除和新增、已有删除标记时的两处先后顺序 |
| `crates/orbit-daemon/src/connected_hosts.rs` | `a82b27f910dd126dad539a54b1abf50791618087` | 515–528、546–555、569–575、638–645、667–688 | 删除优先级、完成写入后清理和复用主机通知 |
| `crates/orbit-daemon/src/connected_hosts/tests.rs` | `b8e51d13c4bc865d7a2556867fdfa78777a0aecb` | 519–584 | 分两个网格检查旧记录重放、保存删除时间和合法重新加入 |
| `crates/orbit-store/src/orchestration.rs` | `be77da60a64e55570929a54092f9c272d9d4d7e0` | 1625–1699 | 按主机与网格读取、单调写入和删除标记 |
| `crates/orbit-protocol/src/orchestration.rs` | `db506b86db4e2ac04dadf951d3a64df79cf8b59b` | 652–679 | 同步成员字段与默认值 |
| `crates/orbit-daemon/src/server/rpc_fleet.rs` | `85c994af6486b8e6b634398f9f2bd93821880e9c` | 309–353 | 同步结果与移除通知 |

按两种排列验证旧版在新用例的重放断言失败。修复后 `connected_hosts::` 四线程 18 项通过，`git diff --check` 通过。运行时 +27 / −24 行、测试 +66 行。没有改动数据库模式或线上协议。尚未覆盖多个同步调用并发写入。

## 接手批次一百零三 · 单独维护主机连接循环

将启动、重试、在线处理、通知和状态变更移入 link.rs。把在线收发与重连分开，保持原有 15 秒心跳与 50 秒无入站消息的断开设置。协议事件已经用 Box 包装，转发时直接移交所有权，移除两处重新装箱。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/connected_hosts.rs` | `a82b27f910dd126dad539a54b1abf50791618087` | 893–1103 | 启动到状态回写，核对首次上线、断开和退避 |
| `crates/orbit-daemon/src/connected_hosts.rs` | `6b8ecabb6edebbb88cce80056eeda5cfea88520e` | 29–45、885–901 | 声明连接模块，保留主机摘要映射 |
| `crates/orbit-daemon/src/connected_hosts/link.rs` | `c4efa8492af410ce1ba523c7155e503d327c19e8` | 1–245 | 常驻连接循环、事件类型、RPC 交付与心跳等待 |
| `crates/orbit-protocol/src/wire.rs` | `fd8459076b2cfd2cfb67c35c6b7f3702a6054c3b` | 1129–1138、1389–1398 | 确认两种事件的 Box 类型 |

`connected_hosts::` 四线程 18 项通过，`git diff --check` 通过。主文件 1,682 → 1,475 行，含子模块净增 38 行，无测试和依赖变动。下一步用填满的写队列核对心跳、入站回复和断开通知。

## 接手批次一百零四 · 心跳拥塞时继续接收回复

容量 1 的发送通道被业务消息占满时，第一次心跳会让旧版停止读取。即使已收到回复并关闭入站通道，1 秒后仍未退出。心跳改为尝试发送，队列忙时跳过本次心跳，写端关闭则断线。保留正常发送频率和无入站消息的超时设置。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/connected_hosts/link.rs` | `c4efa8492af410ce1ba523c7155e503d327c19e8` | 186–245 | 心跳发送在 select 分支内等待，其他分支无法继续执行 |
| `crates/orbit-daemon/src/connected_hosts/link.rs` | `aa538eb39d245bfde4c3534b4bc25ed73e2fcfc4` | 229–237、248–307 | 队列占满下的回复和断开、正常心跳与写端关闭回归 |

新用例修复前 1 秒超时，修复后 `connected_hosts::` 四线程 20 项通过，`git diff --check` 通过。生产路径净增 2 行，测试 +60 行。未在实机测量弱网下的心跳和重连。

## 接手批次一百零五 · 关闭管理器后停止后台重连

以无可用端点的主机进入重试退避，丢弃最后一个外部管理器引用。旧版弱引用仍能升级，连接任务一直保留管理器及存储。后台任务改用 Weak 引用，在更新状态或首次确认主机时临时取得所有者。拨号、在线等待及退避期间只持有任务需要的数据。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/connected_hosts/link.rs` | `aa538eb39d245bfde4c3534b4bc25ed73e2fcfc4` | 18–57、78–85、106–119、154–185 | 连接循环和状态更新的引用期限 |
| `crates/orbit-daemon/src/connected_hosts/link.rs` | `16a8f29f8a74b2f223af193ff038e45b3ab34d4a` | 3、29–58、90–100、121–134、169–205 | 连接任务弱引用及短时访问 |
| `crates/orbit-daemon/src/connected_hosts/rpc_tests.rs` | `7390d54b72a4e13414f7a86e1db6f18f5a11f16a` | 148–205 | 共用主机记录，在第一次连接失败进入退避时检查管理器释放 |

新用例原先在弱引用升级断言失败，修改后 `connected_hosts::` 四线程 21 项通过，`git diff --check` 通过。运行时净增 20 行，测试净增 29 行。管理器释放不等价于进程驻留内存测量。

## 接手批次一百零六 · 拒绝已替换任务的迟到状态

停用后手动交付原连接的迟到错误。旧版只按注册 ID 找到新链接，Disabled 被改成 Error。新任务复用本代独有的 RPC 表作为身份标识，状态更新与广播前各自核实归属，首次确认主机也在第一道检查后执行。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/connected_hosts/link.rs` | `16a8f29f8a74b2f223af193ff038e45b3ab34d4a` | 31–46、57–101、154–204 | 旧任务写回状态和通知的边界 |
| `crates/orbit-daemon/src/connected_hosts/link.rs` | `9f7256d34fc0e41067ff2a467301a2e03d47b3bf` | 30–67、92–105、168–222、289–323 | 核对登记表身份、状态发布和旧任务单元测试 |
| `crates/orbit-daemon/src/connected_hosts/rpc_tests.rs` | `8a451a45f050241f8057429d7ba40f1ee2e63be7` | 3、149 | 供同模块测试复用主机样本 |

新用例修复前实际为 Error，期望 Disabled。修复后 `connected_hosts::` 四线程 22 项通过，`git diff --check` 通过。生产路径净增 17 行，测试净增 32 行。另已复现普通断线等待写锁期间仍能登记 RPC 的问题。

## 接手批次一百零七 · 断线交接时清理最后登记的请求

复现了先清等待表、后撤下写端的空隙。此时进入的请求仍能登记，断线后却等不到答复。现将清表和撤下写端置于同一个连接表写锁内，离锁后只在确实撤下写端时通知一次，再广播状态。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/connected_hosts/link.rs` | `9f7256d34fc0e41067ff2a467301a2e03d47b3bf` | 130–142、176–180、191–197 | 旧版断线清理与换代检查 |
| `crates/orbit-daemon/src/connected_hosts/link.rs` | `e02e0154803e52a1ca6f9e306a4dbffd952552bb` | 167–171、182–205、329–369 | 写端交接、事件顺序和最后登记的请求 |

旧实现定向测试在接收端仍未关闭处失败。修复后 `cargo test --locked -p orbit-daemon --lib connected_hosts:: -- --test-threads=4` 23 项通过，覆盖一次断线通知、主机和网格归属及重进连接中状态。跨主机编排和整仓验证待汇总。

## 接手批次一百零八 · 分离对端传输和登记管理

把拨号、SSH 转发资源、直连和中继收发集中到 `transport.rs`。保留会话使用的桥接入口和升级共用的对端连接函数。原文件 936–1475 行与迁移后 25–564 行逐行差异仅限三处内部可见性。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/connected_hosts.rs` | `6b8ecabb6edebbb88cce80056eeda5cfea88520e` | 8–49、936–943、996–1019、1112–1129、1256–1289、1313–1329、1397–1412 | 模块依赖、连接入口与两条传输的握手 |
| `crates/orbit-daemon/src/connected_hosts.rs` | `bad4f2288dc34dc8564ce20fce1bfd6817ed27a8` | 1–42 | 保留公开路径，内部按职责分发 |
| `crates/orbit-daemon/src/connected_hosts/transport.rs` | `959a00078fe69c79594c290b06f86066e8ee663e` | 1–32、83–117、201–223、315–432、484–503 | 资源归属、两类连接入口和帧收发 |
| `crates/orbit-daemon/src/server/session.rs` | `4080eb9814fadb47590c207440e44f44b6f225fe` | 1704–1743 | PeerBridgeOpened 发送和 SSH 守卫保活 |

定向 23 项通过。对端选择、超时参数与认证过程保持原样。后续核对两份 Hello 和直连解码逻辑，真实公网和 SSH 链路尚未作对照。

## 接手批次一百零九 · 统一对端握手和直连收帧

直连和中继复用同一份 Hello 构造逻辑，网格空值和首尾空格规则一致。直连在等待 Welcome 和在线收帧时均只接受文本 JSON 或带直连标识的 Zstd，并复用服务端标识。保留在线 Close 退出分支和中继独立的封装。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/connected_hosts/transport.rs` | `959a00078fe69c79594c290b06f86066e8ee663e` | 23、337–380、399–425、484–503 | 原两处握手及直连解码 |
| `crates/orbit-daemon/src/connected_hosts/transport.rs` | `1bea46b119fb4316465d3d2111516edbcf89d36d` | 21–25、315–338、368–391、404–434、484–493、556–608 | 共用构造与两个接收点，验证两种格式和不支持的输入 |
| `crates/orbit-daemon/src/server/mod.rs` | `13325f288602c35480487c5580bfea71412b6c90` | 55–68、1082–1107 | 服务端直连帧头 |
| `crates/orbit-daemon/src/server/session.rs` | `4080eb9814fadb47590c207440e44f44b6f225fe` | 109–149 | 直连和中继分开编码 |
| `crates/orbit-protocol/src/wire.rs` | `fd8459076b2cfd2cfb67c35c6b7f3702a6054c3b` | 3997–4067 | JSON、Zstd 和中继编解码契约 |

连接模块 25 项通过，新增 2 项检查缺省、空白、具名网格的两种编码往返及直连解码范围。跨主机与中继端到端复验待汇总。

## 接手批次一百一十 · 请求登记、握手等待和超时归入 RPC 模块

调用入口与等待表放在一起。用显式的在线、仍在连接和失败路径替换嵌套 Result，保留先订阅、再持读锁查找和登记、离锁后等待的次序。握手仍最多占用总时限一半且不超过三秒，通知落后和到期后都重新查表。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/connected_hosts.rs` | `bad4f2288dc34dc8564ce20fce1bfd6817ed27a8` | 769–849、851–886 | 原请求路径、计时及失败文案 |
| `crates/orbit-daemon/src/connected_hosts.rs` | `123453476fc141a13c765c1dd380bd4fda92dbe4` | 763–776 | 登记和摘要边界 |
| `crates/orbit-daemon/src/connected_hosts/rpc.rs` | `d174359d27deeaf105c76abb6b1fa9a457c47782` | 1–68 | 原等待表的清理和复用 |
| `crates/orbit-daemon/src/connected_hosts/rpc.rs` | `370159507c4b6dd3de38802ec05bc11beb64dcce` | 1–14、73–171 | 统一请求入口与时间预算 |
| `crates/orbit-daemon/src/connected_hosts/rpc_tests.rs` | `73437e125c60d3a026077e1998e434f9c362e713` | 233–283 | 同名主机在另一网格上线和同网格其他主机上线均不抢发 |

26 项定向通过。新用例在发布通知前先将连接表置为就绪，逐次检查无关通知未导致入队，匹配的通知只发出目标请求。`origin/main` 仍为 `87a2cdbc`。整仓和端到端复验待汇总。

## 上游增量 · Windows 无界面终端启动

`aebb6493` 无冲突合入 `f313043f`（#287）。按 `87a2cdbc..f313043f` 对照了三份文件的新增和删除行。检查首次光标询问跨读拆分、512 字节起点边界、优先写入和普通写入的等待与关闭，以及旧版升级回退只用于旧终端。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-shim/src/pty.rs` | `e8f9c02e6190dd2bac71f3d7170922737993e218` | 8–9、14、200–205、208–210、215、228–237、262–264、272、274、277 | 原输出和写入队列 |
| `crates/orbit-shim/src/pty.rs` | `11bc728d4263d5c2d4a5cda26d6c893947decffc` | 8–9、14、37–286、439–457、460–461、465–482、489–495、497、499–500、505–509、523–526、528、551–560、568、570、573 | 首次响应、普通队列背压和启动握手 |
| `crates/orbit-shim/src/tests.rs` | `43cb962df467cede4ad27e4763609b6bd1b55615` | 724–998 | 拆帧、队列关闭、延迟释放和无前端终端输出 |
| `scripts/windows-release-smoke.ps1` | `15a39da7dfee2c07482b54ff9e581185368a4c1e` | 784–785、918–919、991–992 | 旧版终端捕获断言 |
| `scripts/windows-release-smoke.ps1` | `cde20ba40c161b1f6954e4f5f9b1c19b02e414f6` | 781–820、824–825、831–861、928–931、993、1065、1302–1309 | 按 JSON 文本判断输出、冷启动重试及新旧版升级 |

`node scripts/check-windows-guards.mjs` 已通过。Linux 整仓复验中，Windows 原生终端与真实安装升级仍需对应运行器。前一轮后端 #285 的合入点 `a4dafafc` 主线 CI 49637465784 已全部成功，包含 iOS 设备 Release 构建和模拟器启动。

## 接手批次一百一十一 · 连续取消对端请求的等待表占用

复算用 `bash docs/engineering/refactor/evidence/peer-cancellation.sh f8020b33`，以 `87a2cdbc` 的工作区和依赖为共同输入，只替换 `connected_hosts` 代码。两版各复用一个内存通道和临时数据库，按固定 ID 依次调用实际的 `send_rpc_in_mesh`。每次确认请求已经从发送队列取出，再丢弃调用方，不回包也不重连。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `docs/engineering/refactor/evidence/peer-cancellation.sh` | `4d55453605fda1f67bf2713a2275a178dd6afac5` | 1–45 | 临时源码副本、相同夹具与四个计数点 |
| `docs/engineering/refactor/evidence/peer-cancellation-linux-x86_64.csv` | `bee3f72a5cc7010eb87c783959e52b2df5a54a2f` | 1–9 | 两个提交各四行原始数据 |
| `crates/orbit-daemon/src/connected_hosts/rpc_tests.rs` | `73437e125c60d3a026077e1998e434f9c362e713` | 1–46 | 共用连接和 ListModels 请求夹具 |
| `crates/orbit-daemon/src/connected_hosts.rs` | `361023851b8e707eabd62dbe12e809e8f5544627` | 62–79、846–878 | 旧版等待表插入和清除时机 |

Linux x86_64 的 1、16、128、1024 次取消后，旧版分别留有 1、16、128、1024 个等待项，候选均为 0。仅量化存活条目，不据此推算 RSS 或实机能耗。脚本语法、CSV 八条断言和文档检查通过。对照构建与整仓共用构建目录时，首轮整仓 1981 项通过、10 忽略，但四个文档目标找不到 rlib。对照已结束，后续单独复验。

## 接手批次一百一十二 · 防止旧连接的缓存写入恢复已删除主机

用原表和原 UPSERT 语句在内存 SQLite 依次执行读取、用户改名和停用、旧快照回写。标签、更新时间、启用位由 `Edited/200/0` 退回 `Original/100/1`。删除后再回写还会新增一行。现在仅对登记 ID、主机 ID 都匹配且启用的行更新缓存两列，空值沿用上次的主机名和提供方。数据库结构及登记的更新时间不变。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/orchestration.rs` | `be77da60a64e55570929a54092f9c272d9d4d7e0` | 1–76、210–241、296–343、1445–1720、2803–2839、3261–3360 | 表、迁移、读写字段次序、删除与网格测试 |
| `crates/orbit-store/src/orchestration.rs` | `382b1c40e031b7a47d91c525083210a7c1f37198` | 1625–1647、3291–3378 | 定向 UPDATE 以及改名、空值、其他主机、停用和删除测试 |
| `crates/orbit-store/src/lib.rs` | `ea9cebbdb3b37d2d623eba49aee32d7fd71d9ded` | 319–351 | 内存库回退和独立读写锁 |
| `crates/orbit-daemon/src/connected_hosts/link.rs` | `e02e0154803e52a1ca6f9e306a4dbffd952552bb` | 166–229 | 原缓存用完整登记行回写 |
| `crates/orbit-daemon/src/connected_hosts/link.rs` | `95c69eb2386af4db2974390cdc0b8fc81c0cc28b` | 204–231 | 仅更新有效且变化的字段，保留状态摘要查表次序 |
| `docs/engineering/refactor/evidence/peer-cancellation.sh` | `fa150eca62e67a488d4f64b561908bdd73ec2afe` | 15–21 | 复算时一并取候选版本依赖的 Store 实现，批次一百一十一两版所用的该文件相同 |

同一组 SQL 重新执行，改名、停用和版本保留，删除后为零行。合入 `f313043f` 后，四线程整仓编出的 Store `connected_host` 3 项、Daemon `connected_hosts::` 26 项单独通过。脚本语法通过。整仓与平台检查待汇总。

## 接手批次一百一十三 · 连接管理模块复验和复算脚本

连接管理基线 `connected_hosts.rs` 2413/2413 行已读。登记入口现为 808 行。以首个文件级内联 `#[cfg(test)] mod tests {` 为分界，单独测试文件整份计入测试，入口处的测试导入和小型夹具方法留在实现侧。七份文件合计 3089 行，实现侧 1875 → 2021，测试侧 538 → 1068。Store 另增 21 行实现和净增 49 行测试。这次减少了单文件职责和取消后残留的等待项，源码总量有增加。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `docs/architecture/daemon-and-shim.md` | `b49435718dfa5e7fd20666fd6da2c5af9cffbf4e` | 87–92 | 说明连接等待、排队、取消、掉线、心跳和缓存写回约束 |
| `docs/README.md` | `c3f260d5bafe60b4065e93f6fbb94e0d1eeffa2f` | 35、65 | 架构索引与复算入口 |
| `docs/engineering/refactor/evidence/peer-cancellation.sh` | `fa150eca62e67a488d4f64b561908bdd73ec2afe` | 1–45 | 复现候选加载旧库构建产物 |
| `docs/engineering/refactor/evidence/peer-cancellation.sh` | `25fbf7bb057323dbf87118d7d92bc661f1a8f423` | 1–47 | 解包用当前时间，保证 Store 随候选重新编译 |
| `docs/engineering/refactor/evidence/peer-cancellation-linux-x86_64.csv` | `bb5e7b7cf47feefb45ea2b3d09959e6cc6c1c132` | 1–9 | 同输入复算两版各四组取消后的等待项 |
| `crates/orbit-daemon/src/connected_hosts/rpc.rs` | `370159507c4b6dd3de38802ec05bc11beb64dcce` | 1–171 | 核对登记、重复 ID、重连通知及剩余预算 |

`bfd4afff` 对 `87a2cdbc` 复算时，首次因归档保留旧时间戳导致 Cargo 沿用旧 Store。修正后，独立构建目录内两次编译和测试成功，八行 CSV 校验通过，取消 1024 次后旧版保留 1024 项，候选 0 项。`TMPDIR=/tmp cargo test --locked --workspace -- --test-threads=4` 1987 通过、0 失败、10 忽略，含编排 20、网格 7、Relay 与 PTY 12、回归 23、工作区 8。独立复跑所有文档测试成功。全仓格式、Clippy 全目标拒绝警告、doctor、文档索引、版本同步、Windows guard 和差异检查通过。平台 CI、实机峰值内存和能耗另验。

## 接手批次一百一十四 · 分离编排表升级步骤

把表创建、兼容补列、索引安装和 v3 版本推进放到同一份 schema.rs 中。保留原入口和调用顺序，仍在旧副本修复之后、协作表升级之前执行。没有改动字段、事务或缺省值。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/orchestration.rs` | `be77da60a64e55570929a54092f9c272d9d4d7e0` | 1–350 | 核对编排类型、旧库补列顺序及版本边界 |
| `crates/orbit-store/src/orchestration.rs` | `382b1c40e031b7a47d91c525083210a7c1f37198` | 129–348 | 移动前的整段迁移入口 |
| `crates/orbit-store/src/orchestration.rs` | `805ffacb7a297efe56ecf2f7cc4a720839d291b8` | 1–28 | 声明子模块并保留迁移入口 |
| `crates/orbit-store/src/orchestration/schema.rs` | `f03679cfc7bd92d8a82c813beb7a2f300331feb8` | 1–224 | 表、索引、补列及版本检查，函数体与旧版逐字节一致 |
| `crates/orbit-store/src/migrations.rs` | `64e69fc6c5af1f320176829d93dab11712e80a1c` | 1–78、731–808 | ColumnCache、v2 至 v5 的顺序和多主机迁移调用点 |
| `crates/orbit-store/src/lib.rs` | `ea9cebbdb3b37d2d623eba49aee32d7fd71d9ded` | 1–68 | 原模块与公开类型的导出范围 |

`cmp` 核对移动前后 220 行一致。`cargo test --locked -p orbit-store --lib -- --test-threads=4` 的 124 项全部通过，含旧表冷升级、重复打开和主机登记保存。编排其他读写和上层 E2E 待续。

## 接手批次一百一十五 · 网格登记与删除记录归到同一模块

主机登记、删除时间和网格令牌共用网格作用域，连同各自行映射移入 mesh.rs。现有调用继续从 crate 根或 orchestration 使用相同公开类型。保留按注册 ID 更新、按网格隔离和删除时间取最大值的查询，原跨表流程测试整体移入 mesh/tests.rs。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/orchestration.rs` | `be77da60a64e55570929a54092f9c272d9d4d7e0` | 38–114、1464–1910、2803–2854、3270–3486 | 基线表记录、主机和网格操作、解析及生命周期用例 |
| `crates/orbit-store/src/orchestration.rs` | `805ffacb7a297efe56ecf2f7cc4a720839d291b8` | 42–118、1247–1713、2607–2657、3074–3338 | 含新增缓存更新和回归的迁移前区段 |
| `crates/orbit-store/src/orchestration.rs` | `36eace31eec9e6e494afcdff7ebcb26fef8c282f` | 1–30 | 模块入口和类型再导出 |
| `crates/orbit-store/src/orchestration/mesh.rs` | `59ac664a0711ab6137dca6bd4ef43c36d15afe8c` | 1–613 | 类型、方法、行映射和模块连接 |
| `crates/orbit-store/src/orchestration/mesh/tests.rs` | `5916103a33ab06542bc9d6b260fc24dc6d2997d3` | 1–268 | 缓存竞争和作用域、删除时间及计划作用域往返 |

Python 逐行比对了 77 行类型、467 行操作和 51 行映射，265 行测试仅去掉一层缩进。Store 124 项全部通过。五条主机查询和四条令牌查询中的重复列清单待收敛。

## 接手批次一百一十六 · 统一网格查询的列顺序

五处读取登记、四处读取网格令牌，按各自的行映射共享一份查询前缀。使用 Store 里的常量与 format! 写法。条件和排序保持在调用点，仍由 SQLite 参数传入标识，过期清理仍仅读取所需两列。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/orchestration/mesh.rs` | `59ac664a0711ab6137dca6bd4ef43c36d15afe8c` | 154–253、387–423、455–468、563–613 | 核对九处完整行查询和按列号读取的映射 |
| `crates/orbit-store/src/orchestration/mesh.rs` | `bf62b31e6619905f29f5d9ca1999a1bb28299f71` | 92–104、165–168、176–180、206–208、220–222、235–237、381–391、399–403、443–445 | 两个共享前缀和原筛选条件、排序及 LIMIT |
| `crates/orbit-store/src/orchestration/mesh/tests.rs` | `b939219bd2c54e2d41e04330b6b49757a6d2df21` | 44–65、230–236 | 不同主机入口比对全部字段，网格和全量列表分别断言 |
| `crates/orbit-store/src/workspaces.rs` | `0cd3497d197311052f74119b3fd23d69fdb070ed` | 1–30 | 现有列常量和行映射模式 |
| `crates/orbit-store/src/workflows.rs` | `68e12f660cbef2c7230087c421a0e34105a24a53` | 75–94 | 工作流的共享字段定义 |

展开九个查询的常量并归一化空白，逐个与旧版 SQL 比对一致。Store 四线程 124 项及全目标 Clippy 通过。这里减少可漂移的列定义，运行时组装 SQL 可能多一次字符串分配，未作速度或内存收益推断。

## 接手批次一百一十七 · 旧订阅的本机标识在恢复和取消时保持一致

恢复时把显式写有本机 ID 的单条旧订阅归为本地监听，数据库却仍保留原始 ID。取消时内存按本地键删除成功，SQLite 按空值删除未命中，旧订阅会在下次启动时重新出现。先用真实临时库复现取消后 `has_pending_for_caller` 仍为真。现在只在合并重复订阅或主机标识发生变化时保存规范化结果，保留原有归属要求、已通知记录和进度。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/finish_subscriptions.rs` | `9560ee4ce7579d7d51403d6c165e99c08c654242` | 87–225、232–251、331–432 | 恢复归组、注册、按目标取消、任务清理 |
| `crates/orbit-daemon/src/finish_subscriptions.rs` | `c676d01f554b601ae7dda8debacf3c9dcd02dc1e` | 111–165 | 保留原字段用于比对，恢复时将监听键同步到 SQLite |
| `crates/orbit-daemon/src/finish_subscriptions/tests.rs` | `2ac316080f496ca04ab9a5c9ab242a6c2797c37d` | 1–159、188–206、324–359 | 本机夹具与已有旧记录用例 |
| `crates/orbit-daemon/src/finish_subscriptions/tests.rs` | `1cdb36f64a21a7862c7dd0ff137ce63ad6a313e5` | 324–371 | 单条本地记录恢复、取消、再恢复 |
| `crates/orbit-daemon/src/server/runtime.rs` | `69fa7581859a448920ee71c6cd7f3d146d1658c2` | 891–900 | 重接、建立网格和恢复顺序 |
| `crates/orbit-daemon/src/manager/async_work.rs` | `fe034a04ffedc5d8d220dea59a9080040cf3a567` | 516–561 | 订阅参与调用方活动状态计算的条件 |
| `crates/orbit-store/src/orchestration.rs` | `be77da60a64e55570929a54092f9c272d9d4d7e0` | 922–1150、3741–3834 | 订阅持久化、删除、读取和本地远端共存测试 |

新用例修复前 0 通过、1 失败，修复后 Daemon `finish_subscriptions::` 11 项通过。新增断言核对整行只变更目标标识。上游 `83462308` 为 v0.15.31 版本同步，已读增量，待合入复验。

## 接手批次一百一十八 · 登记和取消订阅时使用一致的主机标识

同一对调用方和子任务可在多台主机上有独立订阅。登记时会去掉主机名首尾空白，原取消路径只检查了是否为空，导致用相同带空格的主机名取消时删除 0 行。第二次单独复现了旧数据用空格表示本机时传入 `None` 也删除 0 行。现在两条路径共用输入规整，取消本机订阅使用与登记相同的 NULL 和空格条件。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/orchestration.rs` | `36eace31eec9e6e494afcdff7ebcb26fef8c282f` | 653–685、823–843 | 原登记与取消条件 |
| `crates/orbit-store/src/orchestration.rs` | `d5654aa18ec9f2338c6dc9d8ad863e993fe11b7e` | 57–60、663、830–843、2734–2772 | 规整、删除条件及三主机回归 |
| `crates/orbit-store/src/lib.rs` | `ea9cebbdb3b37d2d623eba49aee32d7fd71d9ded` | 330–350 | 测试注入旧记录及连接访问 |

修改前两次独立断言均为预期 1、实际 0。修改后 `cargo test --locked -p orbit-store --lib -- --test-threads=4` 125 项全过，Store 全目标 Clippy 严格检查通过。重复取消返回 0，其他远端记录保留。未改表结构，旧库端到端验收待续。

## 接手批次一百一十九 · 集中完成通知的持久化与解码

把本机和远端的订阅、通知摘要、已送达权限标识与测试移入同一模块。全量恢复和按调用方读取共用八列查询和行映射，序列界限、时间和损坏 JSON 的回退行为一致。仍由原路径导出 `StoredFinishSubscription`，五个写入口沿用 Store 的写锁方法。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/orchestration.rs` | `d5654aa18ec9f2338c6dc9d8ad863e993fe11b7e` | 30–43、57–59、634–858、2734–2865 | 拆分前的声明、订阅操作和用例 |
| `crates/orbit-store/src/orchestration.rs` | `b400a2e535ac74bd777eeb0dd7b56593586263c7` | 1–30 | 模块入口和类型导出 |
| `crates/orbit-store/src/orchestration/finish_subscriptions.rs` | `cb4e4856ffd7d135a5475cfceae1e68abb44152f` | 1–377 | 共同映射、查询、写锁和迁入的两项测试 |
| `crates/orbit-store/src/lib.rs` | `ea9cebbdb3b37d2d623eba49aee32d7fd71d9ded` | 329–341 | 核对读池和写锁委托 |

将两处 SELECT 展开并折叠空白后逐条对照旧 SQL，筛选和排序相同。列表查询各多一次短字符串格式化。Store 125 项全过，全目标 Clippy 严格检查通过。调用方存在性检查仍遍历全部匹配项，下一步对照 SQLite 指令数。

## 接手批次一百二十 · 空闲回收时只查询首个匹配的完成订阅

空闲回收沿代理树逐个判断是否有未完订阅。用 `idx_finsub_pair` 的调用方前缀取一条，交给 `Statement::exists` 判断，避免统计该代理的全部子任务。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/orchestration/finish_subscriptions.rs` | `cb4e4856ffd7d135a5475cfceae1e68abb44152f` | 228–240 | COUNT 后取布尔值 |
| `crates/orbit-store/src/orchestration/finish_subscriptions.rs` | `65535f154ee0fb722993347ef5a6a2dbfc645630` | 28–30、231–278 | 首行查询和同库新旧指令数对照 |
| `crates/orbit-store/src/orchestration/schema.rs` | `f03679cfc7bd92d8a82c813beb7a2f300331feb8` | 30–44 | 订阅表和已有索引 |
| `crates/orbit-daemon/src/finish_subscriptions.rs` | `c676d01f554b601ae7dda8debacf3c9dcd02dc1e` | 220–251 | 查询调用方及错误返回 |
| `crates/orbit-daemon/src/idle_cleanup.rs` | `d546e8af53acd78ebbc167625e183795daa6f0bb` | 105–157 | 家族遍历与回收前条件 |

复算 `cargo test --locked -p orbit-store --lib caller_watch_exists -- --nocapture`。同一内存库保留另一父代理的记录，匹配 0、1、16、128、1024、4096 项时布尔结果相同，SQLite VM 步数依次从 12、14、59、395、3083、12299 降至 10、11、11、11、11。也试过外层 SELECT EXISTS，零命中 15 步、有命中 17 步。Store 126 项及全目标 Clippy 严格检查通过。此处仅衡量 SQL 执行步数，延迟、耗电仍待实测。

## 接手批次一百二十一 · 主机内的代理配置读写

按 ID、按名称和列表读取统一使用一份 13 列投影，保留大小写处理、ACP 标识、快速模式与旧字段缺失时的回退。写入和删除沿用写锁方法。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/orchestration.rs` | `be77da60a64e55570929a54092f9c272d9d4d7e0` | 1151–1251、2724–2755 | 原配置存取和反序列化 |
| `crates/orbit-protocol/src/orchestration.rs` | `db506b86db4e2ac04dadf951d3a64df79cf8b59b` | 393–425 | 配置结构与缺省字段 |
| `crates/orbit-store/src/orchestration.rs` | `53a0a8c7427cdbd60a6ad581684efd0633bdc5a2` | 9–23 | 模块声明和依赖 |
| `crates/orbit-store/src/orchestration/profiles.rs` | `92b4402b48edfd08b79db34b820c528f128f6baf` | 1–130 | 配置读写与列顺序 |
| `crates/orbit-store/src/tests.rs` | `87f9bb2f875cc697887601586277795c0edd3d17` | 279–335 | 已有跨域测试和配置样本 |
| `crates/orbit-store/src/tests.rs` | `867a6ec3e0b4b91a174e1cb38db4be3f20944703` | 279–387 | 完整对象回读及后续收据、子任务测试 |

逐条展开新 SQL 与旧版比对，三个查询仅空白不同。给原例补 ID 和列表的完整字段比较，保留名称忽略大小写断言。Clippy 首次指出测试中可省去一次 clone，移除后 Store 126 项及全目标 Clippy 严格检查通过。单次查询多一次短字符串格式化，未测配置加载延迟。

## 接手批次一百二十二 · 定时任务、心跳和运行日志

将计划生命周期与历史记录集中到 schedules。按 ID 与两类列表共用 17 列查询，保留完成状态过滤、运行状态兼容值和更新时已有 Mesh 范围。补充无范围更新、关联代理和工作区保留、级联删除的持久化验证。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/orchestration.rs` | `be77da60a64e55570929a54092f9c272d9d4d7e0` | 1249–1463、2755–2802、3023–3040 | 原计划读写、字段回退和运行状态编解码 |
| `crates/orbit-protocol/src/orchestration.rs` | `db506b86db4e2ac04dadf951d3a64df79cf8b59b` | 1–46、490–627 | Mesh 范围、计划目标与运行记录 |
| `crates/orbit-store/src/orchestration.rs` | `48988bcd776b4acdb5f8c8591749192e58b560e2` | 9–23 | 入口及导入 |
| `crates/orbit-store/src/orchestration/schedules.rs` | `dbcd46b9b7c5720833210cad4dece65b55ea8714` | 1–291 | 计划存取、运行历史和共用字段 |
| `crates/orbit-store/src/orchestration/schedules/tests.rs` | `ff6dbd809b609d4507b29fafcda63ecbd35f7b11` | 1–75 | 保留范围、完成过滤和运行日志测试 |

三处 SELECT 展开后逐条核对仅空白不同，增加一次查询字符串构造。Store 128 项通过，全目标 Clippy 严格检查通过。心跳判断和清理仍会取回所有计划，下批继续核对。

## 接手批次一百二十三 · 清理心跳失败时回滚整组删除

归档和删除代理都按存储层返回的 ID 广播计划删除。注入第二条删除失败时，原实现已提交第一条，调用方只得到错误，无法广播先前的删除。现在在一次立即事务内筛选心跳、确认目标、按原时间顺序删除，提交成功后才返回 ID。保留现有目标 JSON 回退。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/orchestration/schedules.rs` | `dbcd46b9b7c5720833210cad4dece65b55ea8714` | 21–49、180–201 | 原始目标解析和逐条提交 |
| `crates/orbit-store/src/orchestration/schedules.rs` | `ad8170eca96d27ffc9a0ea4123b8f4649a0a90af` | 21–45、187–214 | 事务内筛选、重用删除语句和统一提交 |
| `crates/orbit-store/src/orchestration/schedules/tests.rs` | `e0e05e104f364d70b42793e41688ad95aeda81e2` | 76–97 | 触发器中断第二次删除、回滚及重试顺序 |
| `crates/orbit-daemon/src/manager/lifecycle.rs` | `dbae8df198c00cd5b132f23ee95241e3f15eb618` | 4309–4369、4562–4603 | 归档与删除完成后的通知调用 |

旧实现下 `heartbeat_cleanup_rolls_back_all_deletes_on_error` 预期余下 2 行，实际 1 行。修改后该例与其余 Store 测试共 129 项通过，全目标 Clippy 严格检查通过。一次清理占用写锁直到事务提交，避免并发修改目标后误删。原有上层尽力清理策略未动，整次归档与心跳清理仍是不同事务。

## 接手批次一百二十四 · 空闲回收时按需读取心跳目标

原实现为每个代理回读、排序并构造所有未完成的计划及其提示词。改为 SQLite 筛出可能活跃的心跳，逐行解码目标并在首次匹配时返回。沿用按类型解析，保留旧状态默认活跃的规则。未新增索引或列。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/orchestration/schedules.rs` | `ad8170eca96d27ffc9a0ea4123b8f4649a0a90af` | 214–221 | 原列表查询及判断 |
| `crates/orbit-store/src/orchestration/schedules.rs` | `42a09594db96feb39e7ea84ff439c2c882617e5c` | 21–29、214–229 | 复用目标匹配和只读查询 |
| `crates/orbit-store/src/orchestration/schedules/tests.rs` | `eb00b6da0e26266180fecb9f8cef921679e4a0af` | 98–130 | 普通计划、其他代理、暂停、完成、旧状态和重排后的 JSON |
| `crates/orbit-store/src/orchestration/schema.rs` | `f03679cfc7bd92d8a82c813beb7a2f300331feb8` | 60–85 | 心跳类型与状态非空约束 |

固定样本先在旧实现通过，再在候选通过，Store 共 130 项和全目标 Clippy 严格检查通过。查询不再读取无关列，因此损坏的无关字段不会阻止本次判断。无匹配时仍需扫描计划表，性能收益另行测量。

## 接手批次一百二十五 · 分离创建操作的幂等收据

保留 `(scope, key)` 判重和立即事务，将收据结果与预留、提交、失败释放放在同一文件。新增同一键跨工作区和代理创建域的验证。修正批次一百二十中 idle_cleanup.rs 文件末行记录为 157。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/orchestration.rs` | `be77da60a64e55570929a54092f9c272d9d4d7e0` | 116–127、1911–1974 | 旧枚举及三类写操作 |
| `crates/orbit-store/src/orchestration.rs` | `400f7c5ae2b4ef3faaa1925f99ed2e7959d92876` | 9–34 | 声明与导出 |
| `crates/orbit-store/src/lib.rs` | `ea9cebbdb3b37d2d623eba49aee32d7fd71d9ded` | 24–51 | 包级转导出 |
| `crates/orbit-store/src/orchestration/receipts.rs` | `b894a5643d75e2744d565aeeedda9cd69ff9916c` | 1–106 | 迁入的收据实现和按域重试测试 |
| `crates/orbit-daemon/src/server/session.rs` | `4080eb9814fadb47590c207440e44f44b6f225fe` | 362–411 | 收据状态映射 |
| `crates/orbit-daemon/src/server/rpc_workspace.rs` | `1859a5a9c528a824ca94e800d4a38b70ce938206` | 397–480 | 工作区缓存回读和失败释放 |
| `crates/orbit-daemon/src/server/rpc_agents.rs` | `ddd02cd2f241cc985b0887a9d5535e73ba9d05a1` | 145–213、307–342 | 代理缓存回读与提交、失败释放 |

Store 131 项及全目标 Clippy 严格检查通过，coverage.py 可完整解析台账。两种创建 RPC 读到已提交但无法解码的结果时仍可能继续创建，待单独复现。

## 接手批次一百二十六 · 心跳读取的时间和进程内存对照

在 Linux x86_64、rustc 1.100.1、仓库 release 配置下分别编译 `f313043f` 与 `d7ba9062`。每档共用一个临时文件库，每个计划含 4 KiB 提示词，另有一个指向其他代理的活跃心跳。对每个版本启动 100 个独立进程，按样本交替次序，绑定 CPU 7。每次先断言命中，再计时 8 次未命中。VmHWM 含启动、打开库和预热。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `docs/engineering/refactor/evidence/heartbeat-lookup.py` | `c304caa197980a94621d447b04de3759ce6f7b0d` | 1–87 | 隔离构建、固定数据、调用 Store 及采样 |
| `docs/engineering/refactor/evidence/heartbeat-lookup-linux-x86_64.csv` | `181c3ddf6185eca1d9f3a503a616fbff5833152e` | 1–3、600–601 | 人工核对头尾，程序校验 600 行数据的分组与样本编号 |

复算 `python3 docs/engineering/refactor/evidence/heartbeat-lookup.py d7ba9062`，候选也可传当前提交。每组分别升序取第 50、95、99 个值。下表从原版到候选，耗时单位毫秒。

| 普通计划数 | 8 次未命中 p50 / p95 / p99 | 进程峰值 RSS 中位数（KiB） |
| --- | --- | --- |
| 0 | 0.157 / 0.364 / 0.932 → 0.066 / 0.080 / 0.663 | 5868 → 5824 |
| 128 | 4.970 / 5.508 / 5.729 → 0.165 / 0.825 / 0.979 | 7080 → 5864 |
| 1024 | 41.252 / 45.677 / 52.828 → 1.065 / 1.640 / 1.901 | 15544 → 6380 |

初测未固定 CPU，0 档 p95 从 0.209 升至 0.278 ms，p99 从 0.602 升至 0.733 ms，固定后未复现。小样本尾延迟受调度影响。只据此判断普通计划较多时该查询的用时与峰值变化，未覆盖多心跳密集匹配、整轮回收及能耗。

## 接手批次一百二十七 · 无法读取已提交结果时防止重复创建

创建工作区和代理的两个 RPC 在缓存结果无法解码时回到了新建分支。统一在收据检查时按响应类型反序列化，失败返回带原请求 ID 的 `store_error`，不暴露原始结果。正常代理回放保留可见性检查和订阅。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/server/session.rs` | `4080eb9814fadb47590c207440e44f44b6f225fe` | 1–94、366–401、2291–2297 | 原回执处理和错误包装 |
| `crates/orbit-daemon/src/server/session.rs` | `b6f592a4b7c6a02c2e6877e04e4e42abb6091e96` | 366–409 | 统一解码已提交结果 |
| `crates/orbit-daemon/src/server/rpc_workspace.rs` | `7fba3ed151544501baeaff174b6a3bdef7aaaa8a` | 1–7、409–431 | 成功回放和失败返回 |
| `crates/orbit-daemon/src/server/rpc_agents.rs` | `738ddb5ba1a1a85056d131f81cf2bb95d724aedc` | 1–18、165–195 | 权限检查和订阅 |
| `crates/orbit-cli/tests/e2e_orchestration.rs` | `dee82edd23c5be776f8af6e7e9e582d1c5f093eb` | 1–59、865–961 | 原正常回放和冲突断言 |
| `crates/orbit-cli/tests/e2e_orchestration.rs` | `e98ff28f5116d49fbf538ed100c1234b778cb725` | 955–1022 | 向两个作用域写入不兼容结果再走创建 RPC |
| `crates/orbit-cli/tests/common/rpc.rs` | `6b3dd965479a22c34cad5ed6fbb99b73dd347ede` | 1–134 | 请求默认值和回复关联 |
| `docs/architecture/daemon-and-shim.md` | `0b03284872f4f615703b35a8d89f001ecab07f5d` | 98–100 | 重试行为说明 |
| `docs/README.md` | `c67a389b872513d07d7be154edd225fdb4120cff` | 35 | 索引 |

修改前 `unreadable_committed_receipts_never_repeat_create_requests` 工作区和代理均从 1 变 2，修改后数量不变、错误码符合预期。两轮编排 E2E 各 21 项全过，Daemon 与 CLI 全目标 Clippy、文档索引及版本检查通过。未改变请求哈希和存储格式，仍需整仓与平台验证。

## 接手批次一百二十八 · 重试归档和恢复时保留提示

重复归档仍需清理队列和运行状态，只在第一次归档时暂存原提示。恢复只更新尚在归档的行，避免重试覆盖刚出现的提示。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/orchestration.rs` | `400f7c5ae2b4ef3faaa1925f99ed2e7959d92876` | 236–320 | 归档清理和恢复 |
| `crates/orbit-store/src/orchestration.rs` | `4f5fd20127dcdad2e37ffa9ae1924819240c8f97` | 273–282、317–322 | 按归档状态保存和恢复 |
| `crates/orbit-store/src/orchestration.rs` | `be77da60a64e55570929a54092f9c272d9d4d7e0` | 553–637 | 原有归档行为 |
| `crates/orbit-store/src/tests.rs` | `87f9bb2f875cc697887601586277795c0edd3d17` | 163–279、3332–3405 | 归档行为及代理夹具 |
| `crates/orbit-store/src/tests.rs` | `2130a2e2361c0f703a695a4812c6732b1f1acb24` | 3340–3438 | 夹具和两条重试路径 |
| `crates/orbit-store/src/workspace_sync.rs` | `b54d89e44528639204653d8ac3b9338dff4764ce` | 1874–1914 | 同步路径 |
| `crates/orbit-protocol/src/orchestration.rs` | `db506b86db4e2ac04dadf951d3a64df79cf8b59b` | 125–151 | 状态类型 |
| `crates/orbit-daemon/src/manager/lifecycle.rs` | `dbae8df198c00cd5b132f23ee95241e3f15eb618` | 4462–4505 | 生命周期调用 |

修复前两条回归分别得到 None，预期为 Finished 和 Permission。修复后 Store 133 项通过，全目标 Clippy 无警告。仍待整仓复验。

## 接手批次一百二十九 · 统一代理本地配置的版本写入

同步到 e3eabb0e 后逐个比对 15 份本地补丁，内容一致。代理编辑在构建更新语句时收集受影响的配置项。时间戳和版本共用这个列表，审批和直接改模式在调用者的事务里复用同一写法。保留 Shim 回执的独立操作序号和来源。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/orchestration.rs` | `be77da60a64e55570929a54092f9c272d9d4d7e0` | 351–552、638–921 | 工作区和代理的查询、状态、编辑和别名 |
| `crates/orbit-store/src/orchestration.rs` | `4f5fd20127dcdad2e37ffa9ae1924819240c8f97` | 435–608 | 原字段判定与写入 |
| `crates/orbit-store/src/orchestration.rs` | `0b87a5faf2cce85f04d9aa9262647b3c4b26cbf9` | 439–575 | 配置列表及更新顺序 |
| `crates/orbit-store/src/workspaces.rs` | `0cd3497d197311052f74119b3fd23d69fdb070ed` | 1–97、276–577 | 工作区、单调时间戳、相邻写路径 |
| `crates/orbit-store/src/workspaces.rs` | `026956290325a2adbdbeeb649871aa0f0ef9fafc` | 443–585 | 配置事务与模式写入 |
| `crates/orbit-store/src/permissions.rs` | `08a2f6da9f440fb622067cfbd142dbc342124cac` | 217–251 | 已处理及新审批 |
| `crates/orbit-store/src/permissions.rs` | `73200b25fcbc9a2959055436a3633c2dc0d716c0` | 234–236 | 复用事务内模式写入 |
| `crates/orbit-store/src/control_ops.rs` | `4ca01acb22af90a9f77a374cd359dd3cf82d76f7` | 996–1042 | 独立处理 Shim 操作 |
| `crates/orbit-store/src/tests.rs` | `87f9bb2f875cc697887601586277795c0edd3d17` | 2135–2262 | 控制操作测试 |
| `crates/orbit-store/src/tests.rs` | `a692f972c3a597ac3c028e096bfcf699f23f7c9f` | 2143–2270、3414–3468 | 校验清空字段、显式关闭、只改名及仅更新模型 |
| `crates/orbit-store/src/lib.rs` | `ea9cebbdb3b37d2d623eba49aee32d7fd71d9ded` | 330–334 | 写锁封装 |

Store 134 项通过，全目标 Clippy 通过。版本与 Windows 守卫检查通过。上游 Windows 增量另记，整仓和平台验证待续。

## 接手批次一百三十 · 工作区和代理操作按记录归位

将工作区过滤和归档归入 workspaces，代理记录与配置分别置于其子模块。代理列表用借用的字符串按条件顺序绑定，去掉两次字符串复制和参数引用列表。保留队列及前台运行时间的批量回填。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/orchestration.rs` | `0b87a5faf2cce85f04d9aa9262647b3c4b26cbf9` | 1–437 | 工作区与代理操作、归档及状态更新 |
| `crates/orbit-store/src/workspaces.rs` | `026956290325a2adbdbeeb649871aa0f0ef9fafc` | 1–755 | 代理记录、设置和交接 |
| `crates/orbit-store/src/workspaces.rs` | `fb11dbcc18c2ac676c4863dd4969a9ac904075f1` | 1–24 | 模块入口与投影 |
| `crates/orbit-store/src/workspaces/agents.rs` | `c94b0a12fda8fdd5526b412b81de8d01e660b9a6` | 147–148、174–178、198–277、476–527 | 过滤、回填与相邻状态更新 |
| `crates/orbit-store/src/workspaces/config.rs` | `cae489655ebb2874479abe8dbab11733c565318c` | 1–32 | 配置模块和版本来源 |
| `crates/orbit-store/src/orchestration.rs` | `17b85e9b70023daf9d0037166e5267871e958757` | 1–36 | 保留对外导出 |
| `crates/orbit-store/src/tests.rs` | `13673ad3af5e6302b901d8a2664b1589b6258a13` | 3414–3440 | 工作区、父代理、后台和归档组合过滤 |
| `crates/orbit-store/src/workspaces.rs` | `0cd3497d197311052f74119b3fd23d69fdb070ed` | 98–275、577–745 | 原代理记录、交接和清理 |

规范化锁调用、限定名、空白与尾逗号后比对 65 个方法，只有 list_agents_filtered 发生其他变化。Store 全部 135 项及全目标 Clippy 通过。两个状态写入口仍有相同 SQL，待核对调用者后合并。

## 接手批次一百三十一 · 主线同步后复测心跳查询

本地提交在 #290 合入后重放，原 d7ba9062 对应 9adf9dc8。更新随库原始样本，复算使用 `python3 docs/engineering/refactor/evidence/heartbeat-lookup.py 9adf9dc8`，也可使用含本次修改的 HEAD。测试步骤及统计口径同批次一百二十六。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `docs/engineering/refactor/evidence/heartbeat-lookup.py` | `c304caa197980a94621d447b04de3759ce6f7b0d` | 1–87 | 编译固定版本、轮换采样和峰值读取 |
| `docs/engineering/refactor/evidence/heartbeat-lookup-linux-x86_64.csv` | `fe19fb8fe0a19ede32d336b7917f5663218eb2eb` | 1–3、600–601 | 核对首尾及脚本校验各档样本号 |

两版各三组，每组 100 个样本。8 次未命中的 p50 / p95 / p99（毫秒）及进程峰值 RSS 中位（KiB）如下，差异只代表这个 Linux 文件库场景，未测设备能耗。

| 普通计划 | f313043f | 9adf9dc8 | 峰值 RSS |
| --- | --- | --- | --- |
| 0 | 0.158 / 0.447 / 0.882 | 0.066 / 0.076 / 0.250 | 5852 → 5828 |
| 128 | 5.076 / 7.590 / 8.216 | 0.164 / 0.389 / 0.559 | 7068 → 5896 |
| 1024 | 40.785 / 44.348 / 45.746 | 1.097 / 1.603 / 1.663 | 15556 → 6368 |

## 接手批次一百三十二 · 合并不追加时间线的状态写入

冲突隔离后的收尾与普通状态更新执行相同事务。复用写入方法，提交并释放写锁后再读取摘要。Running 和 AutonomousWakeup 两段 SQL 比对一致，合并匹配分支。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/workspaces.rs` | `fb11dbcc18c2ac676c4863dd4969a9ac904075f1` | 366–493 | 两种启动、等待授权和终止处理 |
| `crates/orbit-store/src/workspaces.rs` | `38559c29f096aa5e9fdc023310411357fa7805dc` | 366–380、397–412 | 共用前台启动分支 |
| `crates/orbit-store/src/workspaces.rs` | `0cd3497d197311052f74119b3fd23d69fdb070ed` | 914–1041 | 基线生命周期同步 |
| `crates/orbit-store/src/workspaces/agents.rs` | `c94b0a12fda8fdd5526b412b81de8d01e660b9a6` | 481–525 | 两个状态写入口 |
| `crates/orbit-store/src/workspaces/agents.rs` | `54ebdeacbeafa0951e6ee8d0a9dfd9b8825b6a45` | 497–512 | 提交之后读取 |
| `crates/orbit-store/src/timeline.rs` | `423d0e241601ab4614c8140720bf752ca79ca59d` | 1466–1501 | 事件读取检查 |
| `crates/orbit-daemon/src/manager/ingest.rs` | `d4c6c58dfcb35ffa1148528ddf683a805264df96` | 2805–2833 | 冲突时跳过时间线 |
| `crates/orbit-daemon/src/manager/prompt_recovery.rs` | `667cb5e92f3b230018b41633c072f1a00abb4ed4` | 786–805 | 离线恢复关闭 |
| `crates/orbit-protocol/src/agent.rs` | `dd1bbc1f027510a06061b163618c5c8c9ef5b73f` | 614–630、648–662 | 前台与唤醒语义 |
| `crates/orbit-store/src/tests.rs` | `f49619466bf707423244d7cb205d67af4e0945ab` | 3414–3450 | 唤醒取代前一轮、空闲结束和时间线无新增 |

Store 136 项、全目标 Clippy 和 Daemon 的 r30_01_02_03_comprehensive_regressions 通过。未更改前台计时和结束原因规则。

## 接手批次一百三十三 · 删除父代理时清理其原生子代理事件

子代理描述符有级联外键，事件表允许先于描述符写入。永久删除父代理时按父 ID 在现有事务里清理事件，避免时间线及临时文件引用残留。软归档保留记录，不批量追溯历史孤立行。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/workspaces/agents.rs` | `54ebdeacbeafa0951e6ee8d0a9dfd9b8825b6a45` | 602–658 | 原删除事务 |
| `crates/orbit-store/src/workspaces/agents.rs` | `ddf6368893349cbb8b6551eda5bd78190c5b6e03` | 646–661 | 清理顺序 |
| `crates/orbit-store/src/orchestration/schema.rs` | `f03679cfc7bd92d8a82c813beb7a2f300331feb8` | 140–167、199–211 | 外键和按父 ID 的索引 |
| `crates/orbit-store/src/temp_refs.rs` | `fe4732fa658f75b80b716680e8eaffedc6550ec5` | 646–686 | 临时文件引用查询 |
| `crates/orbit-store/src/tests.rs` | `4202c5836bc2cbe130b2f3a5a61f4c2d6eb95186` | 3414–3441 | 两个父代理下各两条子代理时间线 |
| `crates/orbit-daemon/src/manager/lifecycle.rs` | `dbae8df198c00cd5b132f23ee95241e3f15eb618` | 4534–4617 | 区分删除和子代理归档 |
| `crates/orbit-daemon/src/manager/tests/fast_mode_orchestrator_tests/part4.rs` | `aa6ac96b75f04363f4f1a3543876c5209b5ec0ef` | 7514–7591 | 删除父代理和本地子代理归档 |
| `docs/architecture/daemon-and-shim.md` | `249bc4e0b6260704175236e4361f9c6cffdbe720` | 67–73 | 事件保留说明 |
| `docs/README.md` | `10c6bb20696989c7b75b6f8cc0aa8978e28a3720` | 35 | 索引 |

修复前删除后仍有 1 条事件，预期 0。修复后 Store 137 项、Clippy、Daemon 启动恢复与级联归档回归、文档索引和版本检查通过。

## 接手批次一百三十四 · 原生子代理记录与时间线分离

将子代理描述符、事件和测试从编排入口分出。列表和终态结算共用同一读取函数，结算沿用当前写事务，不重复加锁。保留未知状态按运行中处理、按创建时间排序及终态保护。存在性用 EXISTS，数量接口仍精确计数。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/orchestration.rs` | `be77da60a64e55570929a54092f9c272d9d4d7e0` | 1975–2723、2855–3022、3041–3268、3487–3740 | 子代理写入、检查点、升级兼容、补拉与测试 |
| `crates/orbit-store/src/orchestration.rs` | `17b85e9b70023daf9d0037166e5267871e958757` | 1–22、125–202、330–354、462–512、774–789、800–825、944–961 | 拆分边界及重复查询 |
| `crates/orbit-store/src/orchestration.rs` | `012dba5ceb0dd9d2cdc52971b50b76ce5bc9418a` | 1–20 | 导出和子模块 |
| `crates/orbit-store/src/orchestration/provider_subagents.rs` | `a808a9933f400f812e0f294321b77ae289ea96c7` | 1–24、111–170 | 描述符映射与终态过滤 |
| `crates/orbit-store/src/orchestration/provider_subagents/events.rs` | `5ef964db3105c671f276f9d8ffb55c1d48700c9e` | 1–33、66–97、122–174 | 存在性、计数和回放入口 |
| `crates/orbit-store/src/orchestration/provider_subagents/tests.rs` | `f759a454d89590bd84868ee1eab8deeab5062be9` | 1–12 | 独立测试模块 |
| `crates/orbit-store/src/tests.rs` | `87f9bb2f875cc697887601586277795c0edd3d17` | 2442–2547、2658–2697 | 更新与顺序断言 |
| `crates/orbit-daemon/src/server/rpc_fleet.rs` | `85c994af6486b8e6b634398f9f2bd93821880e9c` | 736–759 | 订阅和分页上限 |
| `crates/orbit-protocol/src/wire.rs` | `fd8459076b2cfd2cfb67c35c6b7f3702a6054c3b` | 1777–1802 | 订阅回复字段 |
| `crates/orbit-client-core/src/app_core/inbound.rs` | `d91d8edcabf054c3f921db0b272e589df00378f1` | 1046–1125、2942–2969 | 按主机合并与下一页请求 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `017df7182533c840bfc6fc00042e5a1742463ed2` | 7538–7558、7581–7628、7674–7729 | 翻页防空转和实时事件穿插 |

Store 137 项及全目标 Clippy 通过。基线 orchestration.rs 已读完。更新游标与原始行号不同，密集原位更新时的跨页行为仍需单独验证。

## 接手批次一百三十五 · 合并原生子代理事件的重放与提交路径

九处重复的检查点写入和提交收敛到同一事务出口。只在新增或实际更新事件时查询下一序号。保留可见事件原序号和时间戳、更新序号单调性、旧格式通知和已结束尝试的重放规则。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/orchestration/provider_subagents/events.rs` | `5ef964db3105c671f276f9d8ffb55c1d48700c9e` | 66–97、122–174、198–202、247–262、274–282、296–301、310–320、327–332、378–418 | 原重复路径，完整逻辑见基线批次一百三十四 |
| `crates/orbit-store/src/orchestration/provider_subagents/events.rs` | `94953e53cfc37b86c1a480adadb1806a5a294246` | 69–93、120–322、368–389 | 重放判定、写入与统一提交 |
| `crates/orbit-store/src/orchestration/provider_subagents/tests.rs` | `645bf4a27dfc4414a49a7fc32901f0e30c1ca694` | 485–533 | 重复回放仅推进检查点，独立重试段保持原样 |
| `crates/orbit-store/src/shim_recovery/replay.rs` | `b4540a65c8414611f382a0f1c101ddb113f4feef` | 42–111 | 检查点接口 |
| `crates/orbit-daemon/src/manager/ingest.rs` | `d4c6c58dfcb35ffa1148528ddf683a805264df96` | 1410–1482 | 真实变化才推送 |
| `crates/orbit-daemon/src/manager/tests/fast_mode_orchestrator_tests/part1.rs` | `e700f3642175870c28d476e3507db268b6ec117a` | 7523–7592 | 注入检查点失败及重试 |

验证通过 Store 138 项单测、全部目标 Clippy 和 Daemon R11 原子重放集成测试，覆盖检查点失败回滚、重试及广播去重。密集原位更新下的跨页补拉仍需对照客户端游标验证。

## 接手批次一百三十六 · 永久删除代理时清理字段版本

代理字段版本按代理和字段建主键，没有级联外键。永久删除时与控制操作在同一事务清理，保留主机级序号。归档和已有库升级均沿用原行为，不批量清理历史记录。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/migrations.rs` | `64e69fc6c5af1f320176829d93dab11712e80a1c` | 516–550 | 控制操作和字段版本主键 |
| `crates/orbit-store/src/workspaces/config.rs` | `cae489655ebb2874479abe8dbab11733c565318c` | 11–52、257–285 | 序号分配、模型和快速模式的本地更新 |
| `crates/orbit-store/src/workspaces/agents.rs` | `ddf6368893349cbb8b6551eda5bd78190c5b6e03` | 602–663 | 原删除事务 |
| `crates/orbit-store/src/workspaces/agents.rs` | `1553f13e7801214d31ec820015cdb5316978332d` | 638–649 | 清理该代理的字段版本 |
| `crates/orbit-store/src/tests.rs` | `75d0eb3c24e0be186a3a32af874aea8149dc3e59` | 3414–3441 | 两个代理的归档、删除和后续写入顺序 |

修复前回归用例在删除后读到 Some(2)，预期 None。修复后 Store 单测 139 项、Store 与整仓全目标 Clippy、格式、文档索引、版本和 Windows 守卫全部通过。整仓运行态测试正在进行。

## 上游增量 · 编排存储模块同步至 `e3eabb0e`

逐项对照 #289 和 #292 的版本更新与变更说明、#291 的 Windows PowerShell 5.1 模块目录隔离和更新器环境恢复、#293 的升级后可执行文件名匹配与测试。表中仅计入实际读过的增删行。#290 合并后的 Store 及重构文档与 `fc75d1be` 一致。前 15 个本地提交移至合入点后，`git range-diff fc75d1be..d80e01f0 e3eabb0e..903f9b2f` 逐项等价。

### `f313043f` → `83462308`

| 文件 | 原 Blob · 实读行 | 新 Blob · 实读行 |
| --- | --- | --- |
| `CHANGELOG.md` | `c7e1686647366596768968e08eb2231db834f72d` · — | `0cba295af9e5c357f1298798e0bcad4c2f8e10ca` · 13–22 |
| `Cargo.lock` | `30ad1194db0b0607e7bfb666ef183dede8188d5e` · 3040、3077、3109、3122、3143、3200、3221、3236、3248、3269、3287、3304、3322、3342 | `e055d883bebc1d54cb2f5f5411cddda372657455` · 3040、3077、3109、3122、3143、3200、3221、3236、3248、3269、3287、3304、3322、3342 |
| `Cargo.toml` | `7f72656eb4fed4f153028185eee29136e42762a7` · 24 | `11e289ef65580e8cbdf947656bea888eee41472c` · 24 |
| `apps/android/app/build.gradle.kts` | `9febde68028ce9a3119ec1c0670a887dcfd0129c` · 49–50 | `153d65895405828847ea3f404876e8ad60405e72` · 49–50 |
| `apps/desktop/package-lock.json` | `0ebd20c7a6918068fc3e35fd0ada206f3ace8326` · 3、9 | `99b5299cd13f467f4cb9a55785486726ab9d85e6` · 3、9 |
| `apps/desktop/package.json` | `9e51f4dc4620e980b5b1812679f00c439057e884` · 4 | `5bd46f85b668ac2aad58333224a3fa141c45528c` · 4 |
| `apps/desktop/scripts/smoke-render.mjs` | `08d9747c00fb9624bf441f19364ea512f6469674` · 60、223、225 | `52bab1488e18138afbf875bd4b3a6f848efe4b58` · 60、223、225 |
| `apps/desktop/src-tauri/Cargo.lock` | `37bbebda9e68bd3aca0e3b832df5e768bfddad81` · 3890、3922、3943、3979、3991、4012、4029、4047 | `4e0198a9b12aa44ed5db33f41d84e0fd408cee53` · 3890、3922、3943、3979、3991、4012、4029、4047 |
| `apps/desktop/src-tauri/Cargo.toml` | `af082595871f4aae1dd94a169e5ef40d96860715` · 3 | `653405b159ff67383c84687ce693b2d50f75445b` · 3 |
| `apps/desktop/src-tauri/tauri.conf.json` | `79af7e2f479327abf9294865744723f4ad31fc7b` · 4 | `30b5d629858ba00fad8cd2bb5c44e8b3d6cccac2` · 4 |
| `apps/desktop/src/components/settings/general-section.tsx` | `daf473995fcdf8287d8e4753b1993d9b6b885f4d` · 51 | `209e9f312ecc0713d5c6e78da8a4bd44e43daec8` · 51 |
| `apps/desktop/src/lib/ipc/client.ts` | `43a6cc52a1611a3803e94e13b41edeedcc804f00` · 840 | `14f07563ce0e88138ebc04a893ff45d273e616e8` · 840 |
| `apps/docs/package-lock.json` | `876326bd3ff8313e6a36b9efbe4b5b98a1316e1b` · 3、9 | `c3ad65fb2a37217d1c82e51dc95e98b6a74901d2` · 3、9 |
| `apps/docs/package.json` | `a232a5a5afda433007c514be22df7d622f96e380` · 4 | `6368d3f27725ba9daf47259e5bd9e1458ea178d4` · 4 |
| `apps/docs/src/data/landing-copy.ts` | `1d5b2924aa8b16bdbfab35b22bd18292f69c4965` · 3 | `a794ad78092eb5a45517371899a761eab352a00b` · 3 |
| `apps/harmony/AppScope/app.json5` | `8c4ec7a2a752564c5b57c2dca5dd1c85da74f401` · 5–6 | `cf70d3c8a8b7c29563aad1f14bc57a0ddf9bcd25` · 5–6 |
| `apps/ios/Sources/Store/OrbitIosStore.swift` | `d2e9c6d528bdce1c2a93b2997ad1dbbf16583bde` · 10562 | `a12bfa0e64227648aef42a8912a6614686788df8` · 10562 |
| `apps/ios/project.yml` | `e9ffcf10869dfdeb9943479917a78411ff6436c0` · 13–14 | `27fb4fe53ffef996063142a2a796800a25a369ab` · 13–14 |

### `83462308` → `23db660d`

| 文件 | 原 Blob · 实读行 | 新 Blob · 实读行 |
| --- | --- | --- |
| `apps/desktop/src-tauri/src/shell_prefs.rs` | `4a24e9cc413a1ed69ee36144ea8528cccf46b3c5` · 260–261、307–308、320 | `d51f4c9ca01e4b985a7299d840e9f32d7341d599` · 260、306 |
| `apps/desktop/src-tauri/src/updater.rs` | `1e200825a202d82dedd820cbb82327125f51b123` · 2098、2361–2367、2588–2593、5265、5306、5606、5770 | `e3bdb9a426ebb0f9a9d92294c17584eafc33e48e` · 2089–2114、2124–2127、2390–2400、2402–2403、2509–2529、2630–2642、5328、5369、5669、5681–5823、5976 |
| `crates/orbit-cli/src/service/windows.rs` | `c9067c54a101445a5d4a377ddc79a466e3ce174f` · 649–653、685、921–928、973–980、996、1032、1218、1251、1281–1288 | `628dda53126fc843385e1279932ac2285fffaed5` · 648–653、655、663–667、692、928、973、989、1025、1031–1111、1292、1325、1355–1360 |
| `crates/orbit-client-core/src/desktop_ops.rs` | `553559c8bd9d41c5f25a94dc7ace927c0fb66805` · — | `7fb79a3d53b8655796167cf08a1bab4afe47beb5` · 2433 |
| `crates/orbit-client-core/src/windows_acl.rs` | `4695b7ebf1ad76da613d31117d2cf4a526ddfebc` · 10–11、13–14、75、151、172、177 | `eb3710d632c6acd9f7101a9420fff0dfd6962416` · 10–11、13–18、23–35、92、168、189、194、206–310 |
| `crates/orbit-daemon/src/hooks.rs` | `ab92347f11c16a2ee5057a932ceb5e0da289b848` · 2106–2107 | `dafc55f2fef8316d4675755184d2a14a0eb63d89` · 2103–2106、2110–2114、2116 |
| `crates/orbit-daemon/src/server/upgrade.rs` | `54ddcb73e1bcda0e1f37e40ef1b6b4de1b1ab8a0` · — | `064687bac990397b9c66099ef9e30e088c90ce4b` · 517、520–522 |
| `crates/orbit-daemon/src/voice/local.rs` | `3d0fb27ce9112641ec2a47bc60a0e47a4a90c612` · 24–33、43–51、263、311–314 | `968801c1e372af606224ddff4d067004d1269ff8` · 24–60、70–75、269–276、295–296、344–379 |
| `crates/orbit-providers/src/acp_callbacks.rs` | `3079f57127fbfca3a855861b888e9b80b3376b4d` · 440–454 | `590643e4a97012494f5a8265a74312b06f8d1b7a` · 400、441、883–908、2320–2398 |
| `crates/orbit-providers/src/lib.rs` | `521ca955250fbcf39cc0cc88d0e3a61fa6c94710` · — | `f479bc7297ac1761e3164d7663cbe335fa35641c` · 628、642、648–661、3727–3769 |
| `crates/orbit-providers/src/side_session/process.rs` | `1dde82df51a0db9351f87412805b6bca51ceadd5` · — | `76ce9f338a2d443d5620ee47d27a305ab8f4bfa6` · 180–199、222、232、239–346 |
| `crates/orbit-relay/src/lib.rs` | `1eaafcf41c3bce9904998720cb47cd5ddc0db84d` · 1165–1179 | `0e27325adc1e9d34ad968cecea69a37043272778` · 1165–1184、1209–1297 |
| `crates/orbit-shim/src/lib.rs` | `1e11d4e378b5c4072cdbae8c6d37625db2787d7f` · 47–48 | `8ad951e686c5418a6ba93a2a02c88453f39db465` · 47–48 |
| `crates/orbit-shim/src/private.rs` | `a37d38f0046165aa6925c7fce930754744285535` · — | `05aaf9fb427b1f33227a38f922283e2c61bf96bb` · 126–148、159、208–237、251–335 |
| `crates/orbit-shim/src/pty.rs` | `11bc728d4263d5c2d4a5cda26d6c893947decffc` · — | `fa5411eea58dc6166d305b423a785c45480c3d21` · 349–369、403–404 |
| `crates/orbit-shim/src/stdio.rs` | `7b31f5305165a752f60143390d16768ec1105c31` · — | `18b344a29e30035a86477a05cf5dd861ecb3c85c` · 520–523 |
| `crates/orbit-shim/src/tests.rs` | `43cb962df467cede4ad27e4763609b6bd1b55615` · — | `8740beed50ac1520d05a589d5d814902e2f731b8` · 5026–5064 |
| `scripts/check-windows-guards.mjs` | `8ea949a186f3159668acb93cee85f63d33544166` · — | `a1a5d6ff8d794431d99e15053b449d3ab5ec9c6a` · 11–12、492–893 |

### `23db660d` → `d4a7baad`

| 文件 | 原 Blob · 实读行 | 新 Blob · 实读行 |
| --- | --- | --- |
| `CHANGELOG.md` | `0cba295af9e5c357f1298798e0bcad4c2f8e10ca` · — | `d6262156f24919fa7442c0eb3b88a26de9597fa8` · 13–21 |
| `Cargo.lock` | `e055d883bebc1d54cb2f5f5411cddda372657455` · 3040、3077、3109、3122、3143、3200、3221、3236、3248、3269、3287、3304、3322、3342 | `9ee4395b41c31ae3a353ad73c0b851e2d28e86c4` · 3040、3077、3109、3122、3143、3200、3221、3236、3248、3269、3287、3304、3322、3342 |
| `Cargo.toml` | `11e289ef65580e8cbdf947656bea888eee41472c` · 24 | `9513de9f5d1908c0678b9efcb98b44a79b2ea22b` · 24 |
| `apps/android/app/build.gradle.kts` | `153d65895405828847ea3f404876e8ad60405e72` · 49–50 | `9185a3562cc842d2597768228d7c9ab51c10a835` · 49–50 |
| `apps/desktop/package-lock.json` | `99b5299cd13f467f4cb9a55785486726ab9d85e6` · 3、9 | `725033e5e33467c973b56b1b4c52a70b3d1dae23` · 3、9 |
| `apps/desktop/package.json` | `5bd46f85b668ac2aad58333224a3fa141c45528c` · 4 | `2365905e8e70febdd6f6fdb5609ea8474f67cbb4` · 4 |
| `apps/desktop/scripts/smoke-render.mjs` | `52bab1488e18138afbf875bd4b3a6f848efe4b58` · 60、223、225 | `506f290d9cd8489a287142393ba65c8d54843519` · 60、223、225 |
| `apps/desktop/src-tauri/Cargo.lock` | `4e0198a9b12aa44ed5db33f41d84e0fd408cee53` · 3890、3922、3943、3979、3991、4012、4029、4047 | `c7c13b5d9a58e281df83da274333458a5ef288a3` · 3890、3922、3943、3979、3991、4012、4029、4047 |
| `apps/desktop/src-tauri/Cargo.toml` | `653405b159ff67383c84687ce693b2d50f75445b` · 3 | `44a8ab4193a4be059d39a073bd2067eeae779149` · 3 |
| `apps/desktop/src-tauri/tauri.conf.json` | `30b5d629858ba00fad8cd2bb5c44e8b3d6cccac2` · 4 | `4dddc08cc62098b691be974c3b98ae62dfe082ee` · 4 |
| `apps/desktop/src/components/settings/general-section.tsx` | `209e9f312ecc0713d5c6e78da8a4bd44e43daec8` · 51 | `24a94d1982e0fcd1887387faa1e5dd855b393504` · 51 |
| `apps/desktop/src/lib/ipc/client.ts` | `14f07563ce0e88138ebc04a893ff45d273e616e8` · 840 | `e5a277ffbcfc2ed8654042348909acdf512bf36b` · 840 |
| `apps/docs/package-lock.json` | `c3ad65fb2a37217d1c82e51dc95e98b6a74901d2` · 3、9 | `59b9ed9044b54c4df5bab34124dcacf55f07f7f4` · 3、9 |
| `apps/docs/package.json` | `6368d3f27725ba9daf47259e5bd9e1458ea178d4` · 4 | `442bdac8f6693ae11727b1a2d1774cef6c0a7d79` · 4 |
| `apps/docs/src/data/landing-copy.ts` | `a794ad78092eb5a45517371899a761eab352a00b` · 3 | `18020722ebc56a2c3271d35383ade7e917265e86` · 3 |
| `apps/harmony/AppScope/app.json5` | `cf70d3c8a8b7c29563aad1f14bc57a0ddf9bcd25` · 5–6 | `c5478321f0e9920603635d1c0fd25f7476457def` · 5–6 |
| `apps/ios/Sources/Store/OrbitIosStore.swift` | `a12bfa0e64227648aef42a8912a6614686788df8` · 10562 | `c37d232b76d63a4ccafb73e4d67840ddcf585f73` · 10562 |
| `apps/ios/project.yml` | `27fb4fe53ffef996063142a2a796800a25a369ab` · 13–14 | `9132a69440dab67dff95335276b4fd1a8153276c` · 13–14 |

### `d4a7baad` → `111415d0`

| 文件 | 原 Blob · 实读行 | 新 Blob · 实读行 |
| --- | --- | --- |
| `crates/orbit-cli/src/service/windows.rs` | `628dda53126fc843385e1279932ac2285fffaed5` · 257、1153 | `1a5e1e5cb5af85ee28043424edeffbd7f23aa91f` · 257、1153–1154、2033–2057 |
| `crates/orbit-shim/src/lib.rs` | `8ad951e686c5418a6ba93a2a02c88453f39db465` · 50 | `a909142dd0dcf4500398e4ae946dda90f451904e` · 50–52 |
| `crates/orbit-shim/src/process.rs` | `d20cbd9a6acf55b1a7f457aaab49eada56bcacf4` · 342、366 | `b752664b60ca1f0b30708728f12e5c1d12df8587` · 336–416、423–424、448–451、1378–1539 |

主线 CI 49686343300 的六项必需检查、Android、macOS Tauri、iOS 设备 Release 与模拟器检查已通过，Windows 当时仍在运行。本地版本检查、Windows 守卫和整仓 Clippy 通过。Linux 运行结果另记。

## 编排存储模块 · 代码规模

按 `git diff --name-only e3eabb0e f253be8f -- crates` 的 23 个 Rust 文件统计，保留注释和空行。测试目录、tests.rs、文件末尾的内联测试模块和两行测试模块声明计入测试。运行时代码 10,478 → 10,419 行（−59），测试 15,706 → 16,345 行（+639）。原编排文件冻结基线 3,834 行，合入点 3,904 行，拆分后入口 20 行。其余实现计入各子模块，移动不计为删减。额外证据为 87 行复算脚本和 600 条原始样本加表头，依赖与生成绑定未变。

## 编排存储模块复验 · R36 模拟进程原子发布 RPC 编号

PR #295 首轮 CI 在读取 interrupt_seen 时得到空串，预期为 1001。在模拟进程打开文件后、写入前同步观察路径，原实现已能读到空串。沿用相邻测试的同目录临时文件替换方式，六处编号文件都在关闭后才可见，保留原有断言、超时和等待顺序。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/manager/tests/fast_mode_orchestrator_tests/part3.rs` | `899eee46c02e34447e8d4aef4c03b4a7f47a45d9` | 12597–12706、12896–12985、13036–13055 | 旧模拟器与精确 ID、水位断言 |
| `crates/orbit-daemon/src/manager/tests/fast_mode_orchestrator_tests/part3.rs` | `5263c1e73f1ff150c210bdcbe441705c263e79e1` | 12621–12628、12641、12648、12675、12679、12690、12701 | 同目录关闭后替换六个 RPC 文件 |
| `crates/orbit-daemon/src/manager/tests/fast_mode_orchestrator_tests/part4.rs` | `aa6ac96b75f04363f4f1a3543876c5209b5ec0ef` | 1437–1447 | 既有保存模式 |

05d06eab 的 Linux 四线程整仓测试 2,004 通过、10 忽略（排除嵌套进程重复统计），临时目录 doctor 通过。CI 49690865938 中 Daemon 725 通过、1 失败、1 忽略。修复后同一时序下目标从不存在变为完整的 1001，R36 连续四次通过，Daemon Clippy 和整仓格式检查通过。新增第 24 个 Rust 文件变更，测试净增改为 641 行，运行时仍减少 59 行。待复验远端 CI。

## 编排存储模块复验 · R19 模拟进程读取缓冲行

CI 49694232106 第二次执行中，R19-02 在重启前未观察到等待权限。把初始化帧和权限场景的提示帧放进同一次管道写入，旧夹具只回复了初始化帧。Python 的文本缓冲区可以预读下一行，文件描述符此时没有新数据。读取线程改用标准输入迭代器，仍按原队列顺序交付，并保留 EOF 信号。远端日志没有记录原始输入分组，不能确认是完全相同的时序。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/manager/tests/fast_mode_orchestrator_tests/part2.rs` | `26fb66fe418336549291e7669dcd6617e74bfb3c` | 1350–1810、2050–2255 | 会话夹具、等待权限、重启与恢复断言 |
| `crates/orbit-daemon/src/manager/tests/fast_mode_orchestrator_tests/part2.rs` | `48ad47ffd826c7a262a34751968db668771c6d96` | 1393–1420 | 读取缓冲行及 EOF 信号 |
| `crates/orbit-daemon/src/manager/ingest.rs` | `d4c6c58dfcb35ffa1148528ddf683a805264df96` | 268–302、377–392 | 权限事件分发与落库入口 |

同一管道复现连续 5 次收到初始化回复和编号 9001 的权限请求。原 R19 完整用例连续两次通过，Daemon 全目标 Clippy 及整仓格式检查通过。运行时代码、超时和断言均未改，等待新一轮 CI。

## 上游增量 · `8b1aec1d` 版本同步

子代理时间线独立工作树以 `05d06eab` 为起点，在 `ee66ddc9` 无冲突合入 #294。已对照 v0.15.33 的版本声明、锁文件、各端回退值、Smoke 夹具和变更说明，版本同步检查通过。没有改动 #295 分支。

### `e3eabb0e` → `8b1aec1d`

| 文件 | 原 Blob · 实读行 | 新 Blob · 实读行 |
| --- | --- | --- |
| `CHANGELOG.md` | `d6262156f24919fa7442c0eb3b88a26de9597fa8` · — | `377377b285447697dcea422ba6142bb1eaac3543` · 13–21 |
| `Cargo.lock` | `9ee4395b41c31ae3a353ad73c0b851e2d28e86c4` · 3040、3077、3109、3122、3143、3200、3221、3236、3248、3269、3287、3304、3322、3342 | `46e7ecfa4dac3aa5577091721c7c0eb763744c3e` · 3040、3077、3109、3122、3143、3200、3221、3236、3248、3269、3287、3304、3322、3342 |
| `Cargo.toml` | `9513de9f5d1908c0678b9efcb98b44a79b2ea22b` · 24 | `862f750cec14fd288ee8d1adeabb98fb99bf3b23` · 24 |
| `apps/android/app/build.gradle.kts` | `9185a3562cc842d2597768228d7c9ab51c10a835` · 49–50 | `4b670e288ee3e04f47583ce642ac57285c21df64` · 49–50 |
| `apps/desktop/package-lock.json` | `725033e5e33467c973b56b1b4c52a70b3d1dae23` · 3、9 | `05629a12b603af1acb6f685e914a4b96d1688b37` · 3、9 |
| `apps/desktop/package.json` | `2365905e8e70febdd6f6fdb5609ea8474f67cbb4` · 4 | `e1a1e1cd26e3ab876d1c37e94eb9c48686e0e41b` · 4 |
| `apps/desktop/scripts/smoke-render.mjs` | `506f290d9cd8489a287142393ba65c8d54843519` · 60、223、225 | `93e2c5457fea7d62cb15cd6863e69690e05da4ab` · 60、223、225 |
| `apps/desktop/src-tauri/Cargo.lock` | `c7c13b5d9a58e281df83da274333458a5ef288a3` · 3890、3922、3943、3979、3991、4012、4029、4047 | `5d2978c848beab177cddb63e2a2250e701076d23` · 3890、3922、3943、3979、3991、4012、4029、4047 |
| `apps/desktop/src-tauri/Cargo.toml` | `44a8ab4193a4be059d39a073bd2067eeae779149` · 3 | `3af46d4e5c7f4c7452ace5b9cd5fed73def7f67b` · 3 |
| `apps/desktop/src-tauri/tauri.conf.json` | `4dddc08cc62098b691be974c3b98ae62dfe082ee` · 4 | `d7f2cd8ddf4a16dc60da01d26114cebc50334c6d` · 4 |
| `apps/desktop/src/components/settings/general-section.tsx` | `24a94d1982e0fcd1887387faa1e5dd855b393504` · 51 | `e33fa7e44c23eb046125432c1b494cfd02090f9d` · 51 |
| `apps/desktop/src/lib/ipc/client.ts` | `e5a277ffbcfc2ed8654042348909acdf512bf36b` · 840 | `454e540d5116f6101eda22ae33188894aa6df3cf` · 840 |
| `apps/docs/package-lock.json` | `59b9ed9044b54c4df5bab34124dcacf55f07f7f4` · 3、9 | `e97466d2a67d31e7b0017e0e4aa34436e776e956` · 3、9 |
| `apps/docs/package.json` | `442bdac8f6693ae11727b1a2d1774cef6c0a7d79` · 4 | `92916edca65be9ca89990232c0f584583eb9aed7` · 4 |
| `apps/docs/src/data/landing-copy.ts` | `18020722ebc56a2c3271d35383ade7e917265e86` · 3 | `594be9217019afc5f52dc028dfcc675aebf5b907` · 3 |
| `apps/harmony/AppScope/app.json5` | `c5478321f0e9920603635d1c0fd25f7476457def` · 5–6 | `637e151309daae4efc7c73e4388aaf224d4ba843` · 5–6 |
| `apps/ios/Sources/Store/OrbitIosStore.swift` | `c37d232b76d63a4ccafb73e4d67840ddcf585f73` · 10562 | `888c444698b3655310e4604d9facd81bfb3dd9cd` · 10562 |
| `apps/ios/project.yml` | `9132a69440dab67dff95335276b4fd1a8153276c` · 13–14 | `1fb3dd29dd2f2ca0308035dadfa33eff76109efc` · 13–14 |

## 接手批次一百三十七 · 子代理历史中跳过无法读取的记录

旧查询在解码之前做 SQL LIMIT，遇到多个较新版本才认识的载荷时会误报末页。改用原有按父代理、子代理和序号排序的索引逐行读，获得一页加一条可解码事件即停止，继续跳过不兼容 JSON，沿用 SQL 错误传播。返回记录共用请求的父子标识。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/orchestration/provider_subagents/events.rs` | `94953e53cfc37b86c1a480adadb1806a5a294246` | 320–380 | 原查询、序号分配和解码顺序 |
| `crates/orbit-store/src/orchestration/provider_subagents/events.rs` | `f477988fc847be821fcca57900f9bc5ad3176ad9` | 320–357 | 读取可解码事件和下一页标记 |
| `crates/orbit-store/src/orchestration/provider_subagents/tests.rs` | `637047705af19ffe01fc04e7fd224ff08909a2d2` | 534–558 | 两行不可解码后两条有效事件逐页返回 |
| `crates/orbit-store/src/orchestration/schema.rs` | `f03679cfc7bd92d8a82c813beb7a2f300331feb8` | 155–173 | 事件表、顺序索引和旧库兼容列 |

首轮单测第一页得到 []，预期 [3]。修复后第二页返回 [4]，Store 140 项通过，全部目标 Clippy 无警告。连续无效记录会延长扫描，缓存仅保留当前页。另已提取旧 SQL 复现更新后重读第一页问题，后续独立处理。上一模块 05d06eab 的 Linux 整仓四线程测试 2,004 项通过、10 忽略，排除五个已计入父测试的子进程结果，临时目录 doctor 通过。

## 接手批次一百三十八 · 让子代理时间线读过整页原位更新

用旧查询构造 1,001 条事件，前 1,000 条随后更新。首次读到 1–1,000，再传 1,000 仍读到 1–1,000，客户端发现没有新增即停止。现将初始更新过滤值与顺序翻页位置分开，复用现有索引。新服务端在还有下一页时回显本页边界。客户端在主机锁内判断本页是否前进，锁外按同一主机、父代理、子代理请求下一页。无分页字段时沿用旧版防重复逻辑。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-store/src/orchestration/provider_subagents/events.rs` | `f477988fc847be821fcca57900f9bc5ad3176ad9` | 320–357 | 原单游标读取 |
| `crates/orbit-store/src/orchestration/provider_subagents/events.rs` | `ec2fd386dc56cb6e5ab74bf9fd18c4efe255cf96` | 1–5、320–381 | 旧接口和顺序翻页 |
| `crates/orbit-store/src/orchestration/provider_subagents/tests.rs` | `1dd93d07b7222b1731b94522e657aa8443a93eda` | 559–591 | 逆序原位更新、跳过未修改行、尾部新增 |
| `crates/orbit-protocol/src/wire.rs` | `fd8459076b2cfd2cfb67c35c6b7f3702a6054c3b` | 1768–1796 | 原订阅和回复 |
| `crates/orbit-protocol/src/wire.rs` | `785d6a24aae690f5b78ff00adcafd485da47acba` | 1781–1802 | 默认省略的续页字段 |
| `crates/orbit-protocol/src/orchestration.rs` | `0e44a5ae5fad942cc83336e086ddf62b10e82651` | 282–297 | 边界和事件 |
| `crates/orbit-protocol/src/tests.rs` | `a3ff11e90223aff74d6ead1b6e68adb45cedf2aa` | 4210–4225 | 原版 JSON 往返 |
| `crates/orbit-daemon/src/server/policy.rs` | `fdb39c487a19b5ee646197440248ae19ec365706` | 88–102 | 订阅父代理范围 |
| `crates/orbit-daemon/src/server/rpc_fleet.rs` | `85c994af6486b8e6b634398f9f2bd93821880e9c` | 736–758 | 原 RPC |
| `crates/orbit-daemon/src/server/rpc_fleet.rs` | `0aebbd81d2de5283c82055e9d5c6b9f73717371a` | 736–764 | 按页查询与响应 |
| `crates/orbit-cli/tests/e2e_orchestration.rs` | `fcf105261c5535ff4f7b04c5060ec63f02b57999` | 31–47、3215–3280 | 实际 RPC 的 1,001 行用例 |
| `crates/orbit-client-core/src/app_core/inbound.rs` | `d91d8edcabf054c3f921db0b272e589df00378f1` | 132、1046–1150、2950–2960 | 原入站逻辑和补拉 |
| `crates/orbit-client-core/src/app_core/inbound.rs` | `51863944d581780319ebea5012fcf919969a3d45` | 132、1051、1106–1123、2960–2973 | 新旧分页判定与锁外请求 |
| `crates/orbit-client-core/src/app_core/stage_cache.rs` | `ef799e2f47aaeb6275ebcc2ec332c060f09048d3` | 267–287、1640–1735 | 打开、预热和重连起点 |
| `crates/orbit-client-core/src/app_core/transport.rs` | `c11c5fcacf5b43a30404d20bd7c0b4ce424b3e38` | 877–890 | 首次订阅不带位置 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `37ba4ff3f5be87138882f3b45367843e47b50e36` | 7545–7665、7671、7746 | 旧版、缓存全命中及不前进页 |
| `docs/architecture/daemon-and-shim.md` | `b4d47bf48e4fab3ec7d5f2b12002d16be5827d4b` | 71–73 | 服务端翻页 |
| `docs/architecture/client-bridge.md` | `2144af756556a224dbf83ac6a64784be01ca77ee` | 13–15 | 客户端回退 |
| `docs/README.md` | `54e18d80ca9a427d3f6245f22c17d8f4743db7af` | 35–37 | 索引 |

Protocol 116 项、Store 141 项、Client Core 子代理相关 11 项、嵌入式守护进程千行更新 RPC 用例均通过。用 git archive e30b743f 的原协议编译解码器，确认新请求和响应均可解码。整仓 Clippy、WASM 目标、Desktop / Mobile / Windows 守卫、文档和版本检查通过。双游标需要两端都更新，混用旧端仍受旧分页限制。跨掉线与实时事件交错的连续性继续审阅。

## 接手批次一百三十九 · 重连时保留未读完的子代理事件

回归用例先接收第 1 条、再收到实时第 3 条，旧客户端从 3 继续，遗漏第 2 条。把未完成页的重启位置放入原有按主机隔离的订阅表。双游标保留初始过滤值，旧协议沿用已推进的页尾。打开、预热和重连共用同一读取路径，末页释放位置，LRU 或父代理删除同步移除订阅，严重内存压力时清零。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/state.rs` | `65e3f4f2b5b1418902622ac5d8fa34d25f9d01da` | 905–932、1742–1876 | 旧订阅与内存回收 |
| `crates/orbit-client-core/src/app_core/state.rs` | `290cf055772b36dd6b0303dac5cca7b30de3fe82` | 920–921、1272、1753–1766、1878–1882 | 订阅表与恢复起点 |
| `crates/orbit-client-core/src/app_core/stage_cache.rs` | `ef799e2f47aaeb6275ebcc2ec332c060f09048d3` | 267–287、1630–1754 | 原打开、预热、重连与读取 |
| `crates/orbit-client-core/src/app_core/stage_cache.rs` | `b2eb275027e3e5e9bb635389687def32ae9add83` | 267–283、1649–1657、1689–1714 | 复用恢复起点 |
| `crates/orbit-client-core/src/app_core/inbound.rs` | `51863944d581780319ebea5012fcf919969a3d45` | 89–103、160–181、414–445、747–778、1046–1160、2960–2973 | 代际、删除与锁外发送 |
| `crates/orbit-client-core/src/app_core/inbound.rs` | `a2f25ffca323c39df7fbdd29c724a482258b2024` | 435、771、1120–1135、1164 | 更新和释放位置 |
| `crates/orbit-client-core/src/app_core/transport.rs` | `c11c5fcacf5b43a30404d20bd7c0b4ce424b3e38` | 538–540、545–616、877–890、900–905、1867–1940 | 换代重订与暂存 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `2717bfcb1ed1a3c6e7ff83dfe60958c652a390b8` | 7473–7792、7807–7842、8529–8583、25751–25835 | 新旧分页、过期代际、非零起点与内存回收 |
| `docs/architecture/client-bridge.md` | `2a785273ae99f85cc0f502f6f17910360d240cf8` | 14 | 断线语义 |
| `docs/README.md` | `cfbaa1ccd4515428960022e88edaa411143541f3` | 37 | 索引 |

旧值 3、新值 0，收到末页后恢复为 3，补齐顺序 1、2、3。客户端相关 13 项、Clippy、文档与版本检查通过。未改序列化协议。后续检查锁持有范围和重复分配。

## 接手批次一百四十 · 子代理订阅、投影与回归用例归位

将订阅、重连和逐主机 LRU 从 Stage 与通用状态实现移至同一模块，重试归并和共享 Stage 渲染独立成文件。七个测试一起迁移，六份主机配置合并为同一个构造器，保留原主机名、端口和断言。比对移动前后六个函数区段及未移动测试，除缩小重试函数可见性外内容一致。基线复用逐行相同区间并单读差异。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/stage_cache.rs` | `a0172de0b65de8439c06efcedc8c9dd94e54a0c1` | 108–285、3595–3861 | 基线订阅与投影 |
| `crates/orbit-client-core/src/app_core/state.rs` | `5bc9ef51d6acf7df8c564f2d7845fef1ce59a8dc` | 1724–1814 | 基线缓存管理 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `f250265a1465305443b5b99bea8eac785d85b74b` | 4929–5368、7668–7983 | 基线展示、淘汰与分页 |
| `crates/orbit-client-core/src/app_core/stage_cache.rs` | `b2eb275027e3e5e9bb635389687def32ae9add83` | 1–5、110–284、1626–1889 | 原函数 |
| `crates/orbit-client-core/src/app_core/stage_cache.rs` | `0ff2ca81c0af612003cb0bbbf8e8518143daf1cd` | 1–5 | 更新职责说明 |
| `crates/orbit-client-core/src/app_core/state.rs` | `290cf055772b36dd6b0303dac5cca7b30de3fe82` | 1742–1847 | 迁移的主机方法 |
| `crates/orbit-client-core/src/app_core/state.rs` | `42f96d4ae4c03f9f6b3400adc0efa39fe2682012` | 1–3 | 主机状态入口 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `2717bfcb1ed1a3c6e7ff83dfe60958c652a390b8` | 1–9、4713–5152、7473–7844、25750–25835 | 迁移的七个场景 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `464205c2bd03be7478fd22d9676ab3ad31a21249` | 8–10 | 测试入口 |
| `crates/orbit-client-core/src/app_core/mod.rs` | `3ac6f77da5eca68a4b973cdd8856828798975d58` | 138、158 | 模块接线 |
| `crates/orbit-client-core/src/app_core/provider_subagents.rs` | `2410d8ee20e66bab880e28389452dc6a15efdda1` | 1–271 | 订阅和 LRU |
| `crates/orbit-client-core/src/app_core/provider_subagents/projection.rs` | `1169f07f0546a26bf620601f69530d726703e035` | 1–288 | 重试和 Stage |
| `crates/orbit-client-core/src/app_core/tests/provider_subagents.rs` | `7c140462b85249e4b9c5d96ac4eaa11952aa292b` | 1–828 | 等价搬移、共用配置 |

相关 13 项测试和 Client Core 全目标 Clippy 通过。继续检查按逻辑 ID 匹配时的分配和主机锁。

## 接手批次一百四十一 · 统一子代理事件标识

存储层和客户端各自匹配思考、消息、工具和用户输入。将同一组键前缀与非空判断放回 TimelinePayload。实时比较借用字符串，按序号已命中时跳过逻辑键；只在批量修改期间存活的索引和 SQLite 键上构造所有权。通知仍按步骤或尾行处理。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/provider_subagents.rs` | `2410d8ee20e66bab880e28389452dc6a15efdda1` | 7–26 | 原客户端键 |
| `crates/orbit-client-core/src/app_core/provider_subagents.rs` | `8e3a619c4645c07a2dae975e5df8faf6a7a78d5c` | 1–6 | 移除重复定义 |
| `crates/orbit-client-core/src/app_core/inbound.rs` | `a2f25ffca323c39df7fbdd29c724a482258b2024` | 1063–1080、1143–1155 | 原匹配 |
| `crates/orbit-client-core/src/app_core/inbound.rs` | `d024699e980226c4edde1bef8b567a6a6d464683` | 1063–1083、1147–1158 | 批量索引与实时借用 |
| `crates/orbit-store/src/orchestration/provider_subagents/events.rs` | `ec2fd386dc56cb6e5ab74bf9fd18c4efe255cf96` | 183–210、395–415 | 原持久化键和覆盖优先级 |
| `crates/orbit-store/src/orchestration/provider_subagents/events.rs` | `c9074ed7179d6a02c51c43b71c2076dfd13e1492` | 196–207 | 原字符串格式 |
| `crates/orbit-protocol/src/orchestration.rs` | `2b6d64a56fb6bb75d6c1319bf24d815dd0f87586` | 266–313 | 共享标识与类型 |
| `crates/orbit-protocol/src/tests.rs` | `3bb2841cb7b82bfd8c8ab74fc276d8a303542f2f` | 4227–4274 | 四种前缀、冒号、多字节、空值与通知 |

四线程单元测试 Client Core 400 通过、1 忽略，Protocol 117 通过、Store 141 通过。三包 Clippy 全目标通过。未变更线上消息或数据库格式，耗时尚待实测。

## 接手批次一百四十二 · 子代理等待 Markdown 时允许其他主机继续更新

在渲染前锁住 Markdown 缓存，旧实现五秒内始终不能同时观察到 LRU 已更新和主机表可写。采用主会话的顺序，在同一把写锁下取得目录、事件、描述与该主机的缓存句柄，更新 LRU 后释放写锁，锁外生成回合。无回写。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/stage_cache.rs` | `0ff2ca81c0af612003cb0bbbf8e8518143daf1cd` | 1349–1365 | 主时间线已有的缓存锁顺序 |
| `crates/orbit-client-core/src/app_core/provider_subagents/projection.rs` | `1169f07f0546a26bf620601f69530d726703e035` | 149–185、241–288 | 跨渲染持有主机锁 |
| `crates/orbit-client-core/src/app_core/provider_subagents/projection.rs` | `5a4cce569fe197d52a2dcf71dd6ce561bd878046` | 180–189、251–256 | 提前释放锁 |
| `crates/orbit-client-core/src/app_core/tests/provider_subagents.rs` | `f2dbc59a7fbbb2ba2d3f380834bc915562b1f7d1` | 830–880 | 阻塞缓存时可写，最终保留回复 |

原代码测试在 5.08 秒时失败。修复后 15 项主会话与子代理用例共 0.71 秒通过，Client Core Clippy 通过。测试中的五秒是竞争检测上限，不代表实际页面延时。

## 接手批次一百四十三 · 复用子代理历史的读取快照

保留主机读锁内生成的独立快照，在锁外原地压缩相邻重试。只在出现合并空位后移动后续事件，保留首条序号、最后时间戳、最高尝试次数与恢复判据。原始缓存不变。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/provider_subagents/projection.rs` | `5a4cce569fe197d52a2dcf71dd6ce561bd878046` | 1–145 | 快照后再次逐条复制 |
| `crates/orbit-client-core/src/app_core/provider_subagents/projection.rs` | `2860cc33002915451e816cb36b9aea13d30188b7` | 1–111 | 原地压缩与恢复分界 |
| `crates/orbit-client-core/src/app_core/tests/provider_subagents.rs` | `1964c1d9e39a79d63f44bb5469e061988e115236` | 882–956 | 普通通知、重试、用户输入、错误、原始顺序与时间戳 |
| `crates/orbit-protocol/src/runtime_notice.rs` | `b704833dd244abca03b1863873282337f829010a` | 1–105、285–314 | 既有通知语法与格式化 |

新增对照用例在原实现和候选上均通过，主会话重试与子代理相关 16 项和 Client Core Clippy 通过。下一步单独测量快照与查找开销。

## 接手批次一百四十四 · 阻止迟到的历史和实时消息重建已淘汰的子代理缓存

模拟守护进程在客户端 LRU 淘汰后继续投递，原实现立即重建了 sub_evict_0。现在先检查该主机的当前标签和订阅，再插入事件或继续翻页。删除父代理时同时清理尚未发送的列表及历史请求，其他主机与其他父代理不受影响。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/inbound.rs` | `d024699e980226c4edde1bef8b567a6a6d464683` | 728–778、1046–1170 | 删除和插入时序 |
| `crates/orbit-client-core/src/app_core/inbound.rs` | `4e3a7b794f4e0e5d2c8af9a4d0ffd77c36a1300a` | 755、1030–1046、1117–1153 | 先判断订阅再修改缓存 |
| `crates/orbit-client-core/src/app_core/provider_subagents.rs` | `5a1212429b97f92b1b7f6e4472c8a1a360e12a92` | 42–72 | 父代理清理及订阅判定 |
| `crates/orbit-client-core/src/app_core/tests/provider_subagents.rs` | `ab3f5fe67c30fce4e8f480b87c764145cec4295c` | 676–770 | 淘汰后迟到、父代理删除后再投递 |
| `crates/orbit-daemon/src/server/session.rs` | `b6f592a4b7c6a02c2e6877e04e4e42abb6091e96` | 1326–1333 | 会话仍会向已订阅方广播事件 |

原测试加迟到帧后在 739 行失败。修复后 15 项相关测试与 Client Core Clippy 通过。继续核对主机快照先于子代理描述到达的情况。

## 接手批次一百四十五 · 父代理列表刷新保留尚未收到描述的子代理订阅

现存父代理先打开子代理历史，另一父代理随后从列表消失。旧实现按子代理描述表裁剪所有订阅，连现存父代理的未完成历史也一起移除。以同一主机的父代理列表为准，分别裁剪描述和订阅。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/inbound.rs` | `4e3a7b794f4e0e5d2c8af9a4d0ffd77c36a1300a` | 355–444 | 主机快照与旧裁剪 |
| `crates/orbit-client-core/src/app_core/inbound.rs` | `f06e199b482aabdb8523ca15d0582e07c3d27b48` | 426 | 裁剪入口 |
| `crates/orbit-client-core/src/app_core/provider_subagents.rs` | `2552bccccc8aa76e68b92686ec2bc12e618bec9e` | 48–59 | 使用父代理生命周期 |
| `crates/orbit-client-core/src/app_core/tests/provider_subagents.rs` | `619b6ada023dc5b7478e347ecb8cb2a1b9374859` | 443–467 | 保留有效游标并移除失效订阅 |

旧用例返回空订阅列表，修复后保留 ag_p1 的起点 1。相关 15 项和 Client Core 全目标 Clippy 通过。

## 子代理时间线 · Linux 快照与查找测量

从冻结基线 d5fd60e9 与候选 2465b413 提取真实快照归并和逻辑键函数，使用各自 Protocol 和锁文件、相同 release 配置编译。Linux x86-64、Xeon E5-2686 v4、Rust 1.100.1，采样进程固定到同一 CPU。每场景每规模交替 100 对进程，计时从已有原始缓存开始，JSON 逐字节一致。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `docs/engineering/refactor/evidence/subagent-projection.py` | `0b37ba8eb6810b78184f8420ecb9f237415b35ab` | 1–95 | 复算脚本 |
| `docs/engineering/refactor/evidence/subagent-projection-linux-x86_64.csv` | `d77257309d847c63f03b4f7dbe0e75d1d5a42f8a` | 1–1201 | 原始样本 |

4,096 行场景 p50/p95/p99（毫秒，最近秩）：普通快照 8.5467/9.5901/9.8281 → 4.0300/4.6870/5.1238，含重试 8.0109/9.1339/9.5437 → 4.0653/4.8294/4.9930，32 次逻辑键未命中 2.6927/3.1874/3.4127 → 0.1766/0.4208/0.8688。VmHWM 中位数（KiB）依次 22,352 → 15,696、20,720 → 14,724、8,880 → 8,876。包含初始缓存和进程开销。与磁盘、网络、Markdown、UI 帧和实机耗电分开验收。

## 接手批次一百四十六 · 连接恢复时重建子代理订阅

新连接已根据本机缓存重建订阅。清理发送队列中旧连接留下的同类订阅和分页请求，避免重复补页，同时保留其他临时请求。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/transport.rs` | `c11c5fcacf5b43a30404d20bd7c0b4ce424b3e38` | 525–631、690–818、866–937、1340–1383、1858–1941 | 连接代际、会话队列、重订阅及离线发送 |
| `crates/orbit-client-core/src/app_core/transport.rs` | `40bb497c316cb3f0b749d5fb0c415205f9c1b5f5` | 1–12、567–632、880–913 | 重建订阅时清理遗留请求 |
| `crates/orbit-client-core/src/app_core/tests/provider_subagents.rs` | `619b6ada023dc5b7478e347ecb8cb2a1b9374859` | 730–877 | 淘汰、删除、断线期间的旧页和实时消息 |
| `crates/orbit-client-core/src/app_core/tests/provider_subagents.rs` | `c3006ad745aeb9d72077912a06bad5d38a37beb0` | 1014–1052 | 验证独立列表请求与两条旧分页请求 |
| `docs/architecture/client-bridge.md` | `00e142795e3800e948c31653ba7ff5c8664cf22d` | 14 | 重连行为 |

原行为在测试中送出两条重复订阅，其中一条带有断线前的分页位置。修复后 Client Core 16 项定向测试及全目标 Clippy 通过。前一提交 `4b2ae414` 的 Linux 整仓测试 2,012 通过、10 忽略（排除 5 次嵌套子进程），整仓 Clippy 和 doctor 通过。

## 接手批次一百四十七 · 归拢子代理历史与实时消息合并

将原生子代理分页、实时更新、订阅状态和缓存放在同一模块。入站分发保留连接代际过滤、通知和锁外续页发送。审阅相邻的跨主机托管子代理谱系、SQLite 迁移和 Daemon 提交路径。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/inbound.rs` | `f06e199b482aabdb8523ca15d0582e07c3d27b48` | 960–1142、2942–2955 | 描述更新、分页、实时合并、锁外续页 |
| `crates/orbit-client-core/src/app_core/inbound.rs` | `4ec1ba72e3ec4de956ac0350e5b592771ce3912c` | 1019–1041、2841–2854 | 按主机进入合并并发送续页 |
| `crates/orbit-client-core/src/app_core/provider_subagents.rs` | `7936bc83df25a74bd0c20b2b9d78d666e1a7640e` | 41–165 | 合并、去重、游标和 LRU |
| `crates/orbit-client-core/src/subagents.rs` | `d6856f65c8ef703a66edeb9106c0cf655a16eaf3` | 1–657 | 谱系、排序、环和深度限制、跨端头像一致性 |
| `crates/orbit-client-core/src/stage/mod.rs` | `cafa5b1e6688f4d1a179d10f752688fb80ae2536` | 496–768 | 匹配派发工具调用与托管子代理投影 |
| `crates/orbit-client-wasm/src/host.rs` | `483c98b2b2bb37c3c08684281a364112dba8b2c8` | 297–317、630–662、744–792 | 描述缓存、Stage 谱系、待办状态投影 |
| `crates/orbit-store/src/orchestration/provider_subagents.rs` | `a808a9933f400f812e0f294321b77ae289ea96c7` | 1–295 | 描述录入、回放检查点、失败启动和运行结束 |
| `crates/orbit-store/src/orchestration/provider_subagents/events.rs` | `c9074ed7179d6a02c51c43b71c2076dfd13e1492` | 1–543 | 写入、原位合并、旧库和分页查询 |
| `crates/orbit-store/src/orchestration/provider_subagents/tests.rs` | `1dd93d07b7222b1731b94522e657aa8443a93eda` | 1–591 | 失败启动、父代理隔离、重试和补页 |
| `crates/orbit-store/src/orchestration/schema.rs` | `f03679cfc7bd92d8a82c813beb7a2f300331feb8` | 142–210 | 表、索引和旧库迁移 |
| `crates/orbit-daemon/src/manager/ingest.rs` | `d4c6c58dfcb35ffa1148528ddf683a805264df96` | 1388–1483 | 事务提交后才发送实时事件，严格回放路径传播错误 |
| `crates/orbit-daemon/src/server/rpc_fleet.rs` | `0aebbd81d2de5283c82055e9d5c6b9f73717371a` | 735–765 | 按父代理与子代理订阅并读一页 |

Client Core 全套 403 通过、1 忽略，Client Core Clippy 及 WASM 编译通过。记录待复验的相邻边界为跨主机同名代理投影，以及推送排队期间收到同序号的更新。

## 接手批次一百四十八 · 按所属主机匹配托管子代理

两条回归先在 6ffc35ee 失败。同 ID 的远端任务排到前面后抢走本地调用预览，另一主机还可把已结束的历史项标成 Running。祖先与子项共用主机和代理的联合索引，去掉重复的已领取集合。无主机的初始记录优先匹配本机直接子项，否则只接受唯一 ID。同级排序在其他条件相同时以主机 ID 收尾。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/stage/mod.rs` | `cafa5b1e6688f4d1a179d10f752688fb80ae2536` | 1–18、391–419、496–768 | 原匹配、未领取行状态与头像 |
| `crates/orbit-client-core/src/stage/mod.rs` | `1a7d082d4ddf154007c5d7fcf964e00ecad347f2` | 5、530–740 | 保留历史行和本地主机的调用身份 |
| `crates/orbit-client-core/src/subagents.rs` | `d6856f65c8ef703a66edeb9106c0cf655a16eaf3` | 1–657 | DFS、祖先和原有夹具 |
| `crates/orbit-client-core/src/subagents.rs` | `6b8a62c0067da693cf76dc277805c0ebd9b6e5ba` | 164–182、251–265、556–622 | 祖先索引复用、同级顺序和跨主机回归 |
| `crates/orbit-client-core/src/stage/tests.rs` | `db686470dbd1ff639caef82ffc10a7bbdcfe3f9e` | 4244–4317、4370–4478、4581–4654 | 状态、头像与归档用例 |
| `crates/orbit-client-core/src/stage/insights.rs` | `bff3af70df871f7190433fb951ca5a3ab7957dcd` | 1–42、1631–1666、1827–1876、2052–2208 | 未标主机的派发条目与本机卡片、原生描述 |
| `crates/orbit-client-core/src/app_core/stage_cache.rs` | `0ff2ca81c0af612003cb0bbbf8e8518143daf1cd` | 446–504、845–856、1063–1075、1099–1111 | 主机与全局卡片来源、三条投影路径 |
| `crates/orbit-client-wasm/src/host.rs` | `483c98b2b2bb37c3c08684281a364112dba8b2c8` | 601–669 | 单主机 Stage 调用 |

Client Core 全套 405 通过、1 忽略，所有目标 Clippy 通过。公开接口和序列化不变。平台行为仍需对照。

## 接手批次一百四十九 · 在发出订阅前保存起点

在 8b1b758e 将实时序号 3 放在第一页之前，断开时得到 3，预期 0。打开、预热和重连现在共用同一处写锁内起点记录，收到末页才解锁。保留旧守护进程单游标路径和预热命中时的零请求。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/provider_subagents.rs` | `7936bc83df25a74bd0c20b2b9d78d666e1a7640e` | 23–39、41–165、214–226、310–402 | 订阅和分页切换时机 |
| `crates/orbit-client-core/src/app_core/provider_subagents.rs` | `ea34921d4ff4d2a0ce9c7b9aa658dc2f3581971d` | 23–39、214–226、327–338、375–388 | 三处起点调用和统一保存 |
| `crates/orbit-client-core/src/app_core/tests/provider_subagents.rs` | `c3006ad745aeb9d72077912a06bad5d38a37beb0` | 430–657、802–887、1016–1051 | 已有回放、重连与淘汰用例 |
| `crates/orbit-client-core/src/app_core/tests/provider_subagents.rs` | `a0899bb3acf41d946c4b74f17132d58e154a951d` | 459–467、823–901 | 首帧抢先、非零起点与内存压力 |
| `crates/orbit-client-core/src/app_core/state.rs` | `42f96d4ae4c03f9f6b3400adc0efa39fe2682012` | 907–925、1762–1782 | 挂起游标和清理 |
| `crates/orbit-client-core/src/app_core/transport.rs` | `40bb497c316cb3f0b749d5fb0c415205f9c1b5f5` | 545–628、865–912 | 重连期加锁与发送顺序 |
| `docs/architecture/client-bridge.md` | `da6a1e06d77844f17d60fc02788984cdf9b2c8ac` | 14 | 补充首个回复前断连的恢复语义 |

16 项定向测试与 Client Core 全目标 Clippy 通过。无新字段和依赖。待核对通道丢帧后的原地恢复。

## 接手批次一百五十 · 补齐接收通道丢帧后的时间线同步

复用原丢帧分支，在同一出站测试通道复现两处缺口。旧连接会清掉新连接的追赶标记，当前连接只补主时间线和子代理描述。重连与丢帧共用订阅收集和发送，检查连接代际后在锁内准备，释放锁再经所选连接发送。当前子代理按各自的挂起游标补页。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/transport.rs` | `40bb497c316cb3f0b749d5fb0c415205f9c1b5f5` | 505–628、680–806、809–912、2208–2312、2382–2472 | 原连接、丢帧、前后台与网络切换 |
| `crates/orbit-client-core/src/app_core/transport.rs` | `b111ba691e0aad9ff7d58c59c2a8bdb701796bef` | 187–297、617–630、707–718、806–865 | 共同准备和发送订阅，代际校验 |
| `crates/orbit-client-core/src/app_core/timeline_sync.rs` | `60c0a919d3a8516746bd483553e9cc0bf30417b1` | 1–158 | 主时间线的连续副本游标与缺口看门狗 |
| `crates/orbit-client-core/src/app_core/tests/provider_subagents.rs` | `1b66fdb786d0eef8b9a304993ca7570f0d55dfb2` | 1069–1118 | 测试通道验证旧代无写入、当前代同时补两类时间线 |
| `docs/architecture/client-bridge.md` | `7097a532c6b2ad3dca3ddfa665198cbedafa061c` | 14 | 同连接丢帧后的补页 |

Client Core 406 通过、1 忽略，Clippy、WASM、格式、文档索引与 Desktop、Windows、Mobile guard 通过。测试直接驱动真实丢帧处理函数，未以外网负载模拟慢接收端。

## 接手批次一百五十一 · 复核 Stage 的公共投影类型与导出

沿同一基线复核 Stage 的数据类型、可选字段、旧默认值、分段序列化、折叠和停滞阈值。主 Stage 的整页、增量和头部拼接继续沿公开导出区进入各端，托管子代理身份处理在输出前完成。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/stage/mod.rs` | `cafa5b1e6688f4d1a179d10f752688fb80ae2536` | 19–390、420–495、769–913 | 基线剩余段，序列化契约、切片与导出 |
| `crates/orbit-client-core/src/stage/mod.rs` | `1a7d082d4ddf154007c5d7fcf964e00ecad347f2` | 19–390、420–495、788–932 | 当前 DTO 与导出，字段和序列化属性与基线逐项对照 |

本批次只记录审阅。统计覆盖 stage/mod.rs 全部 913 条基线行。功能测试沿用一百五十批记录，整仓复验仍在运行。

## 子代理时间线模块 · 集成验证

`1dd9d158` 的 Linux 四线程整仓测试通过 2,016 项，忽略 10 项，失败 0 项，包含 406 项 Client Core 测试和 22 项编排端到端测试。统计时仅累加 `test result` 中 filtered out 为 0 的顶层结果，排除 5 条嵌套测试进程结果。整仓全目标 Clippy、格式、文档、版本、Windows 守卫、doctor 和 wasm32 检查通过。

编排存储 PR #295 的 13 项检查通过后合入 `1b40c979`。将子代理模块的 18 个提交移到这个基线后，`git diff 67230402 78a848ba` 只包含 R19、R36 的测试夹具和两批台账。复跑两项恢复测试与千条子代理消息分页端到端测试，三项通过。跨平台 CI 和实机功耗仍待验证。

## 接手批次一百五十二 · Web 时间线拒绝过期事件的副作用

Web 已经按事件 epoch 拒收旧行，但卡片会先更新，旧补页的大纲和历史标志也会覆盖当前值。用真实 JSON 依次投递旧状态、旧补页、旧历史页，在修复前得到 Running、旧标题和最早可翻页序号 0，期望值为 Idle、当前标题和 10。现在拒收时也跳过通知、revision 递增和投影失效。空页没有事件代际，仍按原协议应用元数据。事件 epoch 与会话 timeline_epoch 独立，不能用后者过滤保留的旧历史。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-wasm/src/host.rs` | `483c98b2b2bb37c3c08684281a364112dba8b2c8` | 1–1189 | 整个基线文件，主机副本、消息、时间线、投影和测试 |
| `crates/orbit-client-wasm/src/host.rs` | `975632dbdcee085c0308d7c38a6b178cb0f2b67d` | 26–31、392–459、1138–1215 | 旧事件、整页过期、同代历史回补 |
| `apps/desktop/src/lib/wasm-web-backend.ts` | `151cbbfa21d1eabb7d08c455aa468fb505ce4651` | 1–58、280–439、492–645、754–859、980–1041 | Web 连接、通知、订阅和翻页调用 |
| `crates/orbit-protocol/src/agent.rs` | `dd1bbc1f027510a06061b163618c5c8c9ef5b73f` | 935–1036 | 摘要的时间线版本与兼容默认值 |
| `crates/orbit-protocol/src/wire.rs` | `785d6a24aae690f5b78ff00adcafd485da47acba` | 1277–1309、1355–1406 | 回退、补页、历史页和实时事件 |
| `crates/orbit-store/src/timeline.rs` | `423d0e241601ab4614c8140720bf752ca79ca59d` | 1750–1908 | 回退时保留行不改事件代际，响应有字节上限 |

WASM crate 5 项通过，包级全目标 Clippy、wasm32 目标、格式、文档和版本检查通过。Web 生产构建通过，有大分包提示。Chrome 在线和断网重载均通过，102 项缓存资源，WASM 12,951,600 字节，配对界面无浏览器错误。尚需验证同代回退截断后的补页和长历史浏览。

## 接手批次一百五十三 · Web 补齐另一台设备回退后的历史

回退广播只内联字节预算以内的事件。原生客户端比较末行与会话 latest_seq 后补页，Web 原先只替换本地副本。双主机模拟 WebSocket 测试在修改前期望一次订阅却收到零次。现在 WASM 应用回退后，只在该主机订阅的会话仍有缺口时沿用现有补页流程。测试确认游标从旧值 99 回到 1，按 1、3 续到 5，完整回退、未订阅会话和同名会话所在的另一主机都没有多发请求。协议、存储与原生端不变。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/lib/wasm-web-backend.ts` | `151cbbfa21d1eabb7d08c455aa468fb505ce4651` | 59–279、440–491、646–753 | 连接、主机生命周期、消息分发与 RPC |
| `apps/desktop/src/lib/wasm-web-backend.ts` | `8048f1130dec2ace8d8419afe659b4ae54bb549b` | 72–76、566–584 | 回退消息与补页条件 |
| `apps/desktop/src/lib/wasm-web-backend.test.ts` | `5973e1011f8892d0466d3a2fff537585756d39d9` | 1–100 | 双主机与分段回退 |
| `crates/orbit-client-core/src/app_core/inbound.rs` | `4ec1ba72e3ec4de956ac0350e5b592771ce3912c` | 1081–1186 | 原生端回退与补页 |
| `crates/orbit-daemon/src/server/session.rs` | `b6f592a4b7c6a02c2e6877e04e4e42abb6091e96` | 1320–1359 | 向其他已订阅连接广播 |
| `crates/orbit-daemon/src/server/rpc_collab.rs` | `881ea65823b48ac10edf0bb56eb5e589e36b51d1` | 228–327 | 尾页和前后翻页的不同语义 |

Desktop 类型检查、681 项测试、构建、9 项 Chrome Smoke、IPC 检查和 Tauri 格式通过。Web 构建及 Chrome 在线和离线配对界面通过，102 项缓存，WASM 12,951,600 字节。构建仍有分包和 WASM 特性检测提示。本机缺少 GLib/GObject 开发文件，Tauri Clippy 和测试在编译依赖时停止。模拟测试覆盖真实请求循环，游标与网络使用替身。实时更新穿插分页、重连及真实绑定仍待验证。

## 接手批次一百五十四 · Web 补页在实时消息与重连之间保留进度

同一会话收到序号 8 的直播消息后，序号 3 结束的补页错误地从 8 继续。改成读取响应末行后，断线重连仍从 8 开始。现在每台主机按会话保存未完成的分页进度，并合并同时打开的请求。断开连接保留位置，释放旧连接的任务。完整收齐后重新使用模型游标。回退替换订阅状态，删除会话取消续页和自动重订阅。协议、存储和客户端显示不变。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `apps/desktop/src/lib/wasm-web-backend.ts` | `8a539a214f369780837470ce09eeac2ecfa64854` | 72–95、181–190、516–530、576–591、603–611、645–656、803–838 | 订阅生命周期和逐页游标 |
| `apps/desktop/src/lib/wasm-web-backend.test.ts` | `174480140c0f3703ece84b7b65752cbe75d0d143` | 1–140 | 重入、插入实时事件、断线、删除和重订阅 |
| `crates/orbit-store/src/timeline.rs` | `423d0e241601ab4614c8140720bf752ca79ca59d` | 1496–1586 | 按序读取与大纲 |
| `crates/orbit-daemon/src/server/session.rs` | `b6f592a4b7c6a02c2e6877e04e4e42abb6091e96` | 1209–1254、1295–1317 | RPC 回包与实时广播 |
| `crates/orbit-daemon/src/manager/lifecycle.rs` | `dbae8df198c00cd5b132f23ee95241e3f15eb618` | 4857–4965 | 会话回退与可选文件恢复 |
| `crates/orbit-crypto/src/lib.rs` | `807a314d7574bb35c16420d435dc1b88a8900792` | 352–378 | 配对数据结构 |
| `crates/orbit-store/src/migrations.rs` | `64e69fc6c5af1f320176829d93dab11712e80a1c` | 232–287 | 临时库工作区、会话和事件结构 |
| `crates/orbit-cli/src/cli/daemon_cmd.rs` | `f8e945e4dbba3fb92bfaebb528afe28633819900` | 752–797 | 本机配对端点与 JSON 输出 |

- Linux、Node 26、生产 WASM 与模拟 WebSocket。旧游标 5000，回退到 4096，内联 1–96，插入实时 4097，补至 2096 后断开。重连从 2096 续至 4096，最后重放 4097。核对 4097 条连续事件和 4097 个 Stage 回合，无多余请求。
- 真实 orbit 0.15.33 前台 daemon，临时独立 HOME 与 ORBIT_HOME，仅监听回环。SQLite 中一条 Idle 会话，序号 1–4500，每条 user_prompt 正文为十进制序号、空格和 2048 个 x。Node 加载生产 WASM 与 Web 后端，两条独立连接。第一条打开尾页 4201–4500，第二条发送 rewind_agent，to_before_seq 为 4097，不恢复文件。响应内联 1872 条，接收端最终 4096 条，逐项检查序号和全部正文一致。已关闭临时 daemon。
- Desktop 681 项、生产构建、IPC 守卫、Chrome 9 项，Web 构建、在线和离线配对检查均通过。Tauri 本机依赖限制同上一批。删除后的迟到页是否仍写回模型需要单独验证。

## 接手批次一百五十五 · Web 重连后恢复其他设备回退过的会话

复用上一批的临时 daemon 和两条独立配对连接。第一端打开 4201–4500 后断线，第二端回退到 4096。修复前第一端重连仍显示截至 4500 的旧消息。现在每台主机跟踪摘要中的 timeline_epoch，版本提高时清除该会话旧历史和 Stage 缓存，Web 对失去游标的订阅重取尾页。保留的事件本身可能仍标注旧 epoch，不能据此判断整个会话的版本。没有新增协议、持久化字段或 UI 状态。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-wasm/src/host.rs` | `91a6a41fb579031aabeb3c47e44fbdfd739ccfd5` | 17–98、120–190、210–252、476–486、499–912、914–925、1158–1185 | 版本、卡片、投影、缓存及测试 |
| `apps/desktop/src/lib/wasm-web-backend.ts` | `8a539a214f369780837470ce09eeac2ecfa64854` | 843–918、922–971、976–1027、1044–1072 | 主机、会话和早期历史调用 |
| `apps/desktop/src/lib/wasm-web-backend.ts` | `8311f75e6931df00514626844da22d600ba6a417` | 551–619 | 握手、快照及重新订阅 |
| `crates/orbit-client-core/src/app_core/inbound.rs` | `4ec1ba72e3ec4de956ac0350e5b592771ce3912c` | 38–97、352–428 | 原生快照对照 |
| `crates/orbit-client-core/src/viewmodel.rs` | `d5f3d3bbdec80cd541daacee5005cac0ae821161` | 234–288 | 卡片字段 |
| `crates/orbit-daemon/src/server/rpc_agents.rs` | `738ddb5ba1a1a85056d131f81cf2bb95d724aedc` | 102–139 | 会话列表 |
| `crates/orbit-daemon/src/manager/lifecycle.rs` | `dbae8df198c00cd5b132f23ee95241e3f15eb618` | 4958–4994 | 回退结果与广播 |
| `apps/desktop/src/state/slices/stage-stream-slice.ts` | `8ab38573705e779d641619c8e4948267b400111d` | 671–756 | 历史加载 |
| `apps/web/scripts/build.mjs` | `d4305d079b5022fa6295eb1892b0255ba40cdcca` | 1–78 | 生产绑定与构建 |

- 修复后尾页为 3797–4096，向前取 13 页，逐条验证 4096 条序号和正文。再次断开重连并刷新列表，仍保留 4096 条。Rust 测试另覆盖回退后最新序号超过旧值和版本不变的刷新。
- WASM 6 项、严格 Clippy、Desktop 681 项、两端生产构建、IPC 检查、Chrome 9 项、PWA 在线与离线配对均通过。WASM 12,954,958 字节，较上一批增加 3,358 字节。构建提示和本机 Tauri 依赖限制同前。
- 上批删除后迟到页仅由测试手动倒置响应和广播顺序产生，未在实际 daemon 路径复现，不增加防御分支。上游 12550d5e 涉及 Windows 及启动流程，待同步审阅。

## 接手批次一百五十六 · 拆分 Wasm 主机 Stage 投影模块

`WasmHost` 的消息接收、单主机状态副本和 Stage 投影原先同处一个文件。将缓存投影、窗口增量与 turn 投影移到 `host/projection.rs`，由主机公开方法继续调用。事件排序、代次拒收、缓存时机、窗口范围和外部绑定均未改变；没有增加新的状态或兼容逻辑。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-wasm/src/host.rs` | `91a6a41fb579031aabeb3c47e44fbdfd739ccfd5` | 17–63、120–178、499–733、827–848、938–1099 | 主机状态、投影入口、Stage 缓存与回归测试 |
| `crates/orbit-client-wasm/src/host/projection.rs` | `b49e81d2fd0b7b2a7c2935706221f5c9f465c28d` | 1–239 | 完整的新投影与窗口增量模块 |

原文件由 1,332 行减至 1,100 行，新模块 239 行，总量增加 7 行接线与局部可见性。Wasm 6 项测试通过，包级全目标 Clippy 与格式检查通过。

## 接手批次一百五十七 · 独立单主机入站消息 reducer

`WasmHost` 的单条 wire 消息 reducer 与缓存访问、Stage 投影挤在一起。把完整的 `receive_wire` 匹配和状态归并移至 `host/inbound.rs`，保留 `receive` 的绑定入口。消息种类、早退条件、revision 更新和代次过滤逐段原样搬移。没有抽取额外状态机，也没有调整消息处理顺序。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-wasm/src/host.rs` | `ec325e4fe0cd97a22190251ab867c6bd621825e3` | 1–18、133–191、184–494 | 模块接线、绑定入口和原 reducer |
| `crates/orbit-client-wasm/src/host/inbound.rs` | `3fb82ae74db6f75c7c796ebee2b1015a61bf35de` | 1–315 | 完整搬移后的 reducer |
| `crates/orbit-client-wasm/src/host/projection.rs` | `b49e81d2fd0b7b2a7c2935706221f5c9f465c28d` | 1–239 | 同级 Stage 投影依赖 |

主机文件由 1,100 行降至 789 行，入站模块 315 行，既有投影模块 239 行。Wasm 六项回归、包级严格 Clippy、格式检查和 wasm32 发布构建通过。

## 接手批次一百五十八 · 独立 Wasm 时间线状态与入站归并辅助函数

时间线行、事件代次、大纲和历史页标志各自属于每个主机的时间线副本，移入 `host/timeline.rs`。从 `host.rs` 的顶部保留 JS 导出方法，事件列表由时间线模块提供。实时状态更新和 agent 运行标志归并本来就在 reducer 调用链中，随 reducer 一并放到 `host/inbound.rs`。处理顺序、代次比较和运行标志规则保持原样。本批没有基于假设场景新增防御分支。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-wasm/src/host.rs` | `760b27d7166fd7561ff134f7ef14bcb62cdfa894` | 1–166 | 状态字段、模块接线、绑定方法和投影入口 |
| `crates/orbit-client-wasm/src/host.rs` | `2f2de0b66c7968dba237ca8a891a19d5bfb4dd1e` | 1–191 | 拆分前的时间线类型与事件列表实现 |
| `crates/orbit-client-wasm/src/host/inbound.rs` | `550f7bc8cd055e1949f2341b6158377eba1a5a1b` | 1–315、316–443 | 已审 reducer 与新归并辅助函数 |
| `crates/orbit-client-wasm/src/host/timeline.rs` | `46aad0ede3b2fc1e1a4512c46c78cdb96450fa57` | 1–42 | 时间线状态与事件访问完整实现 |
| `crates/orbit-client-wasm/src/host/projection.rs` | `b49e81d2fd0b7b2a7c2935706221f5c9f465c28d` | 1–239 | 时间线读取调用点及 Stage 投影依赖 |

`host.rs` 从 789 行降到 626 行，入站 reducer 从 315 行增至 443 行，时间线状态模块 42 行，Stage 投影模块 239 行。Wasm crate 六项测试通过，全目标严格 Clippy、格式检查与 wasm32 发布构建通过。整体代码量略增，原因是 Rust 模块边界和可见性接线，不宣称本批减重。

## 接手批次一百五十九 · 将 Wasm 主机副本测试移出实现文件

`host.rs` 余下的 420 行包含五个 Wasm 主机副本测试及其夹具，和绑定方法、状态字段放在同一文件。将整个测试模块移到 `host/tests.rs`，只在父模块保留 `#[cfg(test)] mod tests;`。逐段对照旧模块，除去外层模块和缩进后测试主体一致，测试名称、断言和数据均未改变。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-wasm/src/host.rs` | `760b27d7166fd7561ff134f7ef14bcb62cdfa894` | 1–206、205–626 | 实现边界及原测试完整模块 |
| `crates/orbit-client-wasm/src/host.rs` | `6621ecb0c7e8c289f68fde90f2614032c5f0d74d` | 1–206 | 提取后绑定与模块接线 |
| `crates/orbit-client-wasm/src/host/tests.rs` | `466e6ee3bb1297a2f89687276d664278cf51152a` | 1–420 | 新文件完整测试主体，与原模块逐段对照 |

Wasm crate 六项测试通过，全目标严格 Clippy、格式检查、wasm32 发布构建及 diff 检查通过。`host.rs` 从 626 行减至 206 行，测试逻辑独立为 420 行文件。

## 接手批次一百六十 · 独立原生时间线读取方法

将 Core 的时间线全量视图、增量读取和工具调用 diff 移至 `stage_cache/timeline.rs`。读取按主机访问缓存，在写锁内取得事件快照并消费回退标志，释放主机锁后渲染；工具 diff 在锁外解析，未命中时读取本机副本。三种读取方法的实现逐字节一致。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/stage_cache.rs` | `0ff2ca81c0af612003cb0bbbf8e8518143daf1cd` | 236–343、345–675、740–850、923–1100、1234–1450 | 副本加载、快照与投影、增量窗口、原时间线读取 |
| `crates/orbit-client-core/src/app_core/stage_cache.rs` | `dbb3bd902a43521fc995cff1a83fc7268e5b8036` | 1–7、1100–1234 | 模块声明和缓存提交顺序 |
| `crates/orbit-client-core/src/app_core/stage_cache/timeline.rs` | `8fa34a3ce50acb2f6ca1df34f4381d1ad09730ab` | 1–222 | 三种读取方法 |

Core 四线程测试通过 406 项，忽略 1 项。包级全目标严格 Clippy、格式与 diff 检查通过。`stage_cache.rs` 从 1,450 行降为 1,234 行，新增的 222 行模块承载时间线读取。

## 上游增量 · Windows 受管启动与私有目录权限

`12550d5e` 修复了 v0.15.33 Windows 发布冒烟测试中 `orbit daemon up` 等待健康检查超时的问题。安装和启动流程现在批量检查私有文件与目录的权限，移除了阻塞服务接收健康检查请求的重复工作。启动继续读取已有身份，SQLite 在打开数据库前检查父目录与已有文件，在 WAL 初始化后检查随数据库生成的文件。检查服务健康的等待上限从 8 秒增至 20 秒。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-cli/src/cli/daemon_cmd.rs` | `cc20bd13386a6504a4ea7853154b612179c65bf0` | 222 | 前台启动及退出衔接 |
| `crates/orbit-cli/src/service.rs` | `4087537ca39f3f42efa48b141e5d49505876c487` | 435 | 受管服务健康检查等待时间 |
| `crates/orbit-cli/src/service/windows.rs` | `d277f0d990e4310727f4e532ba535eab8ad4e826` | 765–767、1426–1428、1551、1576–1632 | 安装和迁移按目录深度处理权限 |
| `crates/orbit-client-core/src/windows_acl.rs` | `094e92ae6896512fd5efdb22f23d412bf4be036c` | 75–90、101–113、132–241、255、258、260、263–267、360–375、397–398、400–401、453–515 | Windows 客户端私有路径批处理与回归覆盖 |
| `crates/orbit-daemon/src/mcp.rs` | `c485bdef485f979c2dc6cb0d5ef0280e456138b2` | 180–277 | MCP 凭据读取、初始化与并发收敛 |
| `crates/orbit-daemon/src/server/auth.rs` | `f727e5ca0e88dca877394d52abefffe3bd21e54d` | 58–68、93–96、138–156、162 | 配对凭据初始化和复用 |
| `crates/orbit-daemon/src/server/runtime.rs` | `808f50947980ffa3d70663c8932e2b7b831c896d` | 47–49、115、120–123、380–458、567–655、1807–2170 | 启动与配置写入顺序、身份并发初始化、健康检查测试 |
| `crates/orbit-relay/src/lib.rs` | `180d37abf76ce3e45a4692569e9e895d810e2be4` | 1176 | 保持 Relay 单路径输入 |
| `crates/orbit-shim/src/lib.rs` | `1bc070f1a9a05d47166c89ae7ef718ea47cbf0a9` | 47–49 | 批量权限 API 导出 |
| `crates/orbit-shim/src/private.rs` | `cd38473bdc4b6d97e691457831ba1b28a60a82cd` | 60–152、197–311、464–723 | 平台调用、路径编码、执行结果及测试 |
| `crates/orbit-shim/src/private_acl.ps1` | `95da0972be18346cfb50bbbd9e5de78113c89e93` | 1–129 | 单路径和批量入口、每条路径应用权限的顺序 |
| `crates/orbit-store/src/lib.rs` | `555530fb8ae6e0f4872bb8453305c76c34fa37dd` | 89–94、303–304、309–312、314–317、320–323、402–503 | 打开数据库时的权限处理及重开回归 |
| `crates/orbit-store/src/migrations.rs` | `5b5529c08930ed8419a75134b70c229399d7d121` | 175–190、192–208、210–229、233–238、240、243–247 | 父目录、数据库文件与 WAL 等伴随文件的顺序 |
| `scripts/check-windows-guards.mjs` | `355fe4e977d021faeb887e36be8f064c0de2a409` | 706–720、907–922 | PowerShell 调用约束及脚本自检 |

本地 Windows 规则检查通过。上游 PR #296 的 13 项 CI 全部通过，包含 Windows Rust 测试与 Tauri 构建。此处沿用上游 CI 结果，Windows 设备上的启动耗时尚未实测。

## 接手批次一百六十一 · 归拢打开会话时的本地历史读取

将本地 SQLite 时间线尾部、历史页标记、大纲、全量记录及缓存预加载移至原生时间线模块。打开会话时先在主机锁外查询并合并历史，再加锁检查实时事件是否已建立缓存。按主机查询和旧数据的回退规则沿用现有实现。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/stage_cache.rs` | `dbb3bd902a43521fc995cff1a83fc7268e5b8036` | 1–346 | 缓存判断、事件类型及本地历史读取 |
| `crates/orbit-client-core/src/app_core/stage_cache/timeline.rs` | `1637d3ae073af29a32775088bc3a79b50ad8dcf1` | 1–123 | 模块入口与五个搬移的方法 |

Core 四线程测试通过 406 项，忽略 1 项。包级全目标严格 Clippy、格式及 diff 检查通过。对照脚本确认实现只改动模块位置和两处方法可见性。Web 生产构建及在线、离线冒烟测试通过，缓存 102 项资源，打包后的 Wasm 为 12,958,092 字节。

## 接手批次一百六十二 · 独立打开较早历史时的 Stage 回合构建

从 Stage 缓存刷新中拆出全量回合构建。向上翻页时依旧检查已渲染的历史尾段和回合边界，条件满足时复用已有回合。否则沿用完整投影。主机锁外的调用位置、回合索引和缓存发布顺序保持一致。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/stage_cache.rs` | `0d13efada16ce9b6803f20a46a2febd56ce72106` | 237–1125 | 输入快照、全量与增量构建、缓存发布 |
| `crates/orbit-client-core/src/app_core/stage_cache/turns.rs` | `49f7d2d7bcf3a38c7a93271cffd4db7064e30793` | 1–82 | 回合投影和已加载尾段复用 |

Core 四线程测试通过 406 项，忽略 1 项。已有回归覆盖向前分页、回合索引、历史尾段复用和并发实时更新。包级全目标严格 Clippy、格式及 diff 检查通过。

## 接手批次一百六十三 · 归拢实时更新后的 Stage 回合计算

将增量回合计算移入 Stage 回合投影模块。实时事件到达后，模块从变化的事件定位受影响的回合，重建所需的历史段，然后将变更起点交给原有的增量历史记录。完整投影和增量投影现在可以在同一个文件里对照。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/stage_cache.rs` | `17797e36c351dc28af80ccf91fae0b7dbd3a571b` | 741–867、939–946 | 增量渲染、回合更新和变更起点 |
| `crates/orbit-client-core/src/app_core/stage_cache/turns.rs` | `e277f06708108d1786c63c8d10d0f5c6d4c3c4d3` | 83–176 | 从受影响回合重建尾段 |

Core 四线程测试通过 406 项，忽略 1 项。包级全目标严格 Clippy、格式及 diff 检查通过。

## 接手批次一百六十四 · 统一 Stage 附加数据的变更判断

Stage 全量重建与增量刷新共用一次比较实现，判断待审批项、待回答问题、计划审批、会话改动和大纲等信息是否需要重新发送。沿用现有字段比较与版本更新顺序。

| 文件 | Blob | 实读行 | 审阅范围 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/stage_cache.rs` | `09ea9171055046f7baeeba72e6d20773332bc9e8` | 40–111、645–710、775–866 | 原比较逻辑与两个调用路径 |
| `crates/orbit-client-core/src/app_core/stage_cache/auxiliary.rs` | `c4701c01adc5e4eebed75735c76e1f05e7a9b2b1` | 1–90 | 附加数据比较 |

Core 四线程测试通过 406 项，忽略 1 项，包含附加数据变更和未变更两条路径。包级全目标严格 Clippy、格式及 diff 检查通过。原生 Stage 缓存入口经本轮整理后由 1,450 行缩至 896 行。

## 原生 Stage 缓存 · 行为对照

在 Rust 1.100.1 下以同一份历史数据和事件录制运行 `d559a4a4` 与 `ae01ce31`。覆盖首次打开会话、实时消息更新、历史视窗和向前翻页。两边各 2,760 条 JSON，共 19,709,575 字节。逐字节比较一致，SHA-256 均为 `9489763f8f97946753008bc904e962c29234a5536d31c33c3e27c111235f11c1`。证据保存在 `/tmp/slim-orbit-evidence/stage-native-{baseline,candidate}.json`，复用第二批的 `probe.rs`。本轮对照验证的是输出行为，设备上的性能与能耗测量仍待验收。

## Web 历史恢复合入

[PR #301](https://github.com/danielgaoyy/orbit/pull/301) 于 2026 年 12 月 16 日合入 `main`，提交 `38e06947`。六项必需检查、Windows Rust 与 Tauri 打包通过。合入树与评审分支 `d559a4a4` 一致。原生 Stage 提交接到该合入点后逐文件对照，与原分支 `ccbe06b5` 内容一致。

## 侧栏项目归属与路径

侧栏创建项目组和归属现有工作区共用同一套根目录优先级。项目名与旧 worktree 路径匹配共用目录名提取。移动路径、归属和 Git 元数据函数到 `sidebar/projects.rs`，保留公共入口。Launchpad 的候选项目筛选仍按原有条件执行。

| 路径 | Blob | 实读区间 | 审阅内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/sidebar.rs` | `6c8533a9246b8f693c5aee6d8823ecee0884719f` | 1–1899、1970–2369、3283–3430、3778–3826 | 侧栏投影、项目归属、会话与工作区折叠、目录格式 |
| `crates/orbit-client-core/src/sidebar/projects.rs` | `17ac496b4fc524d12b1e80d01c55e71c26d76ca4` | 1–299 | 提取后的路径匹配、工作区归属和 Git 元数据 |
| `crates/orbit-client-core/src/app_core/mod.rs` | `3ac6f77da5eca68a4b973cdd8856828798975d58` | 1450–1660 | 主机快照、分支状态与释放读锁后的侧栏投影 |
| `crates/orbit-client-core/src/app_core/composer_ops.rs` | `1fbd5e64505c8111c2ae463582fc743a92ef7149` | 205–245 | 侧问题上下文复用分支解析 |
| `crates/orbit-client-core/src/viewmodel.rs` | `d5f3d3bbdec80cd541daacee5005cac0ae821161` | 888–1020 | 路径规范化与等价比较 |

侧栏 16 项测试和 Client Core 全目标严格 Clippy 通过。测试覆盖嵌套 worktree 归属、Windows 路径、项目列表和 Launchpad，以及切换筛选条件。侧栏入口由 4,059 行减到 3,770 行，新增模块 299 行。

## 侧栏搜索和筛选

将查询词解析、主机与 Provider 过滤、会话和项目匹配，以及「活跃与未读」筛选移到 `sidebar/search.rs`。保留 `ParsedSidebarQuery` 的导入路径和匹配顺序。iOS 消费 Core 搜索结果，Desktop 的标题高亮与模糊匹配仍由其侧栏模型处理。

| 路径 | Blob | 实读区间 | 审阅内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/sidebar.rs` | `6c8533a9246b8f693c5aee6d8823ecee0884719f` | 557–757、2369–2828、2932–3084 | 搜索、工作区和项目列显示、跨主机查询用例 |
| `crates/orbit-client-core/src/sidebar/search.rs` | `8a1f77c42ce39b2d638adc0e603c58593c8723ae` | 1–196 | 提取后的解析、筛选与匹配 |
| `apps/desktop/src/components/sidebar/sidebar-model.ts` | `bfc51bc81a472c3ca4e2292f37a260a1d2a80f62` | 338–433 | Desktop 查询词与标题高亮 |
| `apps/ios/Sources/Store/OrbitIosStore+Parity.swift` | `b31931f8f632b4b3d7ddc2f721ca4b1f2ffbf59b` | 1927–1971 | iOS 接收 Core 搜索结果并整理列表 |

侧栏 16 项测试及 Client Core 全目标严格 Clippy 通过。测试覆盖同一查询词在不同主机上的匹配、分支名与工作区标题，以及置顶和待审批会话。

## 新会话的项目候选

把 Launchpad 的项目候选构建移到 `sidebar/launchpad.rs`。新会话仍按主机筛选项目，同目录候选按置顶项目、活跃工作区、发现目录和当前目录的顺序去重。Desktop 和 iOS 的候选读取路径均已对照。

| 路径 | Blob | 实读区间 | 审阅内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/sidebar.rs` | `6c8533a9246b8f693c5aee6d8823ecee0884719f` | 1644–1801、2471–2602、2731–2828 | 候选顺序、目录名、多主机列表 |
| `crates/orbit-client-core/src/sidebar/launchpad.rs` | `d985158f1fe292d872127f6908eee0a7363e1840` | 1–165 | 提取后的候选构建 |
| `apps/desktop/src/components/composer/composer-hero-header.tsx` | `3f1a1c58d5360af52f5af974aeccc0ec83547a30` | 132–175、307–332 | 项目选择与 Git 能力 |
| `apps/ios/Sources/Store/OrbitIosStore.swift` | `f10c2744a7255815f536315d3687f71791d5d2e7` | 2045–2069 | 当前主机的项目候选 |

侧栏 16 项测试、全目标严格 Clippy、格式和 diff 检查通过。

## 侧栏和主机详情的会话排序

把排序与手动顺序应用放到 `sidebar/ordering.rs`。侧栏与主机详情共用用户发言时间和创建时间的提取逻辑。主机详情继续只在发言时间相同时解析第二个排序键，侧栏继续为每条会话预先计算时间键。

| 路径 | Blob | 实读区间 | 审阅内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/sidebar.rs` | `6c8533a9246b8f693c5aee6d8823ecee0884719f` | 1–4059 | 侧栏生产代码、测试夹具及 16 项回归，含跨主机审批、项目归属、排序与偏好 |
| `crates/orbit-client-core/src/sidebar/ordering.rs` | `77dcc1008d01e205aa749fb47e4aafb253240d60` | 1–135 | 手动排序、稳定顺序、共用时间键 |
| `crates/orbit-client-core/src/app_core/mod.rs` | `3ac6f77da5eca68a4b973cdd8856828798975d58` | 1331–1365 | 主机详情排序调用点 |

Client Core 四线程测试通过 406 项，忽略 1 项，严格 Clippy、格式和 diff 检查通过。

## 侧栏回归用例独立文件

将 16 项侧栏回归用例及其夹具移到 `sidebar/tests.rs`。与移动前的版本对照，差异只有外层缩进和一处格式化换行。侧栏入口现为 1,146 行，模块实现与用例各自可单独阅读。

| 路径 | Blob | 实读区间 | 审阅内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/sidebar/tests.rs` | `f40cb93cfbf50917eefec4aaab6568cf0443fc0e` | 1–2161 | 由原文件逐行审阅及移动前后对照确认，覆盖项目归属、搜索和排序 |

Client Core 四线程测试通过 406 项，忽略 1 项。全目标严格 Clippy 和 `orbit-client-wasm` 的 wasm32 编译检查通过。

## 上游 Overview 子代理修复

`102f6914` 合入 [PR #300](https://github.com/danielgaoyy/orbit/pull/300)。已完成的交互子代理仍显示在父会话 Overview。空闲运行时关闭前检查待发消息和运行代际，后续提示词可以恢复会话，用户仍可手动归档。ACP 工具更新和 Desktop 历史记录都读取延迟加载的 Orbit 工具参数。Android、iOS 和 HarmonyOS 对照了显式归档的过滤逻辑。

| 路径 | Blob | 实读区间 | 审阅内容 |
| --- | --- | --- | --- |
| `crates/orbit-daemon/src/manager/ingest.rs` | `3c2df79f195082de21859ca8b25423f7469cd41c` | 3270–3271、3380–3381、3573–3637 | 完成通知、后台归档与交互子代理休眠 |
| `crates/orbit-daemon/src/manager/lifecycle.rs` | `8263bf8e081972fa2ae5774af395a6ebfb70fe00` | 1326–1335、1603–1609、1654 | 交互子代理分类与后台标志 |
| `crates/orbit-daemon/src/manager/mod.rs` | `0265a13500c75b3cd6868e018a9432af8cd10055` | 1818–1946 | 运行时休眠、提示词锁顺序和进程清理 |
| `crates/orbit-daemon/src/manager/spill_journal.rs` | `eb4b33ec48c4c0280f7656050bd089576035efae` | 1331–1339 | 尚未确认和持久化的投递 |
| `crates/orbit-providers/src/managed_dispatch.rs` | `7016301f75b3121888fc5bf28875609d25443930` | 2–395 | 工具参数解析及已有字段在后续事件中的保留 |
| `apps/desktop/src/lib/subagents.ts` | `fab611bd03e51feb2884beb1e0b37f2db2a72042` | 898–923、979–1065、1204–1221、1284 | 旧工具记录的解析和子代理匹配 |
| `apps/ios/Sources/Sheets/SessionOverviewSheet.swift` | `90b3526ce72501d34348d04d59a539299905c0a3` | 174–192 | 子代理去重与归档过滤 |
| `apps/ios/Sources/Store/OrbitIosStore.swift` | `115169f26e698d2e320eba1c4e7df43f80ba39b6` | 9419–9441 | 收集本机和其他主机已归档子代理 |
| `apps/android/app/src/main/java/dev/orbit/android/ui/stage/StageRows.kt` | `a0f5bebf08b15d96a8bfb5bc6e4179d41c13a4fa` | 1589–1612、1626–1630 | 按主机过滤归档子代理 |
| `apps/harmony/entry/src/main/ets/model/stores/OrbitSubagentCrewStore.ets` | `251b8e76949ec34bb765309d1363184193f64cca` | 210、484、588 | 仅按显式归档状态隐藏会话 |
| `crates/orbit-cli/tests/e2e_orchestration.rs` | `886c7f99e0758c5de747fdb69982e49388167a08` | 3228–3475 | 运行中、完成、重连、追问和归档的 daemon 集成验证 |

PR #300 的 13 项 CI 检查全部通过。以上区间已纳入台账，其余新增测试和未列出的行随对应模块补审。上游改变的文件与原生 Stage 缓存及侧栏文件无交集。

## 侧栏合入前复验与上游变更

[原生 Stage PR #303](https://github.com/danielgaoyy/orbit/pull/303) 的 13 项检查全部通过，合入提交为 `851d0def`，合并结果与本地预检的树 `04f41d1220df09cc3eb3a49108f28d6b04ab1033` 一致。侧栏分支接到该提交后，Client Core 与重放前的 `2f34c0a8` 逐文件相同。解决了两段台账的追加冲突。

[上游 #302](https://github.com/danielgaoyy/orbit/pull/302) 新增了按主机更新 Web ACP 可用列表的处理。核对重复快照、其他主机和清空列表。其余登录、更新和平台界面变更留给对应模块审阅。

| 路径 | Blob | 实读区间 | 审阅内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-wasm/src/host/inbound.rs` | `50285dc895c3628b788d8927a2cbcd8534b299dd` | 172–202 | 可用 Provider 及目录快照 |
| `crates/orbit-client-wasm/src/host/tests.rs` | `1693981d20be89cec2fab902d34c48231c77943d` | 20–61 | 两台主机的 ACP 目录隔离 |
| `crates/orbit-protocol/src/wire.rs` | `2ffc25db4045e9981d29c10202c3099334a4d8bc` | 3287–3295、3384–3390 | 既有查询和登录消息注释 |

重放后 Core 406 项通过、1 项忽略，WASM 主机测试 7 项通过。Core 全目标严格 Clippy、wasm32 编译、工作区格式、文档索引与版本同步通过。侧栏入口由 4,059 行减至 1,146 行。计入拆出的实现与测试后 Rust 共净增 43 行。设备渲染与能耗仍待测量。

## Composer 斜杠命令

将命令菜单、前缀解析和工作流文案移到 `composer/slash_commands.rs`，保留 `composer` 的公共入口。和原文件对照，迁移的函数和类型定义逐字一致。用现有测试核对平台菜单、`/fork`、`/fast`、`/btw`、`/plan` 以及带转义的普通输入。

| 路径 | Blob | 实读区间 | 审阅内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/composer.rs` | `4b4d22a6b378158a88f7af8e0e01b5f6f51b2a88` | 1–721、748–875、1047–1158、2250–2296、2478–2544、2572–2729 | 菜单和指令解析、文案、提交行为与现有用例 |
| `crates/orbit-client-core/src/composer/slash_commands.rs` | `4d9f119289a8bddc80f514bb56c410040c996372` | 1–663 | 迁移定义与原文比较 |
| `crates/orbit-client-wasm/src/lib.rs` | `e166a5e9f76c8e4f98736279c9e527ac17bfe1b2` | 249–279 | Web 菜单和提交入口 |
| `crates/orbit-ffi-uniffi/src/conversions/composer_requests.rs` | `0eaf15cdcc928d0384e6eb7d8f8ae9654ebf04eb` | 1–47 | 平台枚举、命令结果和提交数据映射 |

Composer 15 项测试、Client Core 全目标严格 Clippy 和 WASM 编译通过。Composer 入口减少 652 行，新增命令模块 663 行。

## Composer 草稿保存与同步

将本机 SQLite 草稿、跨设备同步、发送前取消待发草稿和同步状态读取集中到 `app_core/composer_drafts.rs`。移动前后的方法逐字一致。核对了输入后节流、发送后清空，以及切换设备和重连时的更新顺序。

| 路径 | Blob | 实读区间 | 审阅内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/composer_ops.rs` | `1fbd5e64505c8111c2ae463582fc743a92ef7149` | 2612–2819、3311–3332 | 草稿同步与 SQLite 接口 |
| `crates/orbit-client-core/src/app_core/composer_drafts.rs` | `e37e09deea665c3a94b5b770a91f9b0e6748bd82` | 1–234 | 迁移方法与原文对照 |
| `crates/orbit-client-core/src/app_core/mod.rs` | `3ac6f77da5eca68a4b973cdd8856828798975d58` | 1045–1117 | 定时发送批次、锁释放与唤醒 |
| `crates/orbit-client-core/src/app_core/inbound.rs` | `4ec1ba72e3ec4de956ac0350e5b592771ce3912c` | 2530–2593 | 更新与重连快照应用 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `464205c2bd03be7478fd22d9676ab3ad31a21249` | 21630–21729 | 输入清空、提交时保留清空动作 |
| `crates/orbit-store/src/workspace_sync.rs` | `b54d89e44528639204653d8ac3b9338dff4764ce` | 1365–1402 | 本地草稿读写与删除 |

3 项现有草稿测试和 Client Core 全目标严格 Clippy 通过。

## Composer 附件上传

将本地附件暂存、远端版本判断和分块确认移到 `app_core/attachments.rs`。用户仍通过原有入口暂存附件。远端断开时返回重连提示，连续分块收到确认后才返回远端路径。

| 路径 | Blob | 实读区间 | 审阅内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/composer_ops.rs` | `4c40935b22c08d241f23e3832c58b26d14bcd2ae` | 1–26、2807–3015 | 上传版本判断、本机回退、远端分块确认 |
| `crates/orbit-client-core/src/app_core/attachments.rs` | `e8534af4c503b4faac6ace827d1c76e320caabef` | 1–237 | 上传方法迁移并收窄模块内部类型可见性 |
| `crates/orbit-client-core/src/app_core/rpc_mux/replies.rs` | `9fc33a8bfc550685c2521b7b57dc9a1deb040ca1` | 229–231 | 按请求回传分块结果 |
| `crates/orbit-cli/tests/e2e_relay_and_pty.rs` | `00e03749884167f0670b803494838e55a8cda473` | 380–452 | 实际中继连接上的附件上传 |

旧版本和断开主机的回归测试、Client Core 全目标严格 Clippy、Relay E2E 通过。E2E 验证了单块 PNG 和三块文件的字节一致性、临时文件清理及超限提示。

## Composer @ 提及候选

将文件、目录、同组会话、规则与其他上下文候选放入 `composer/mentions.rs`，保持公共导入路径。比较原文确认候选类型、排序和截断逻辑逐字一致。

| 路径 | Blob | 实读区间 | 审阅内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/composer.rs` | `522315205dc90cbf340bf46c12c25912660b558a` | 304–351、1127–1608 | URL 标签、文件状态优先级和候选排序 |
| `crates/orbit-client-core/src/composer/mentions.rs` | `69701fd6554c7ff9f093505cef0dc184de997cc3` | 1–492 | 迁移后的候选生成 |
| `crates/orbit-client-core/src/app_core/composer_ops.rs` | `4c40935b22c08d241f23e3832c58b26d14bcd2ae` | 86–175 | 主机范围、当前目录和工作区输入 |
| `crates/orbit-ffi-ohos/src/tests.rs` | `7829ba8f076b863cc85f4343377fa479ff382b7c` | 229–250 | HarmonyOS 菜单与提交映射用例 |

Composer 15 项测试和 Client Core 全目标严格 Clippy 通过。

## Composer 附件提示整理

复用附件标签和路径清理逻辑，统一图片、PDF、音频、视频、暂存文件和工作区文件的提示构造。媒体路径仍按图片、PDF、音频、视频、普通文件的既有顺序进入发送内容，暂存媒体继续按扩展名归入对应分组。此次修改只整理重复分支，未改变提示文本、徽章顺序或跨平台入口。

| 路径 | Blob | 实读区间 | 审阅内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/composer.rs` | `f312e3d05b9d7ffe894d3186fab861db19800e7f` | 399–1129、1280–1348、1593–1660 | 原提示构造、文件徽章与媒体扩展名回归 |
| `crates/orbit-client-core/src/composer.rs` | `d4425cf523499de9d782eab5def1bf1658085dfe` | 190–253、571–632、957–988 | 提取后的标签和按类型拼接逻辑 |
| `crates/orbit-client-core/src/app_core/composer_ops.rs` | `132d132b7e3439c0eb9960f55d8c626de78d48ca` | 565–981、983–1052 | 发送提示的本机乐观状态、稳定消息 ID、回执和队列入口 |
| `crates/orbit-ffi-uniffi/src/methods/fleet_stage.rs` | `d00e3fe9a0f6108721da30021d6ccb4d9f116efe` | 195–214 | 原生 Composer 入口映射 |
| `crates/orbit-ffi-ohos/src/napi/composer.rs` | `22e875092fe438ceab64d5cb595095655b0d89c6` | 43–54 | HarmonyOS JSON 提示和提及入口 |

本批运行时代码净减 70 行，分组时借用附件路径。Client Core 四线程测试 406 项通过、1 项忽略，全目标严格 Clippy 和 wasm32 编译通过。提示发送与失败回滚留到下一批。

## Composer 发送与重试

即时发送和等待确认的发送共用消息 ID 处理、本地消息登记、时间线更新和草稿清理。两条路径分别保留原有审批状态处理。等待回执的路径在重连后先检查已提交的时间线，传输失败、拒绝、断连或超时时由同一处调用回滚。锁外发送通知。对照了断线追赶逻辑，它还会处理重连状态和回退标志，因此保留独立处理。

| 路径 | Blob | 实读区间 | 审阅内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/composer_ops.rs` | `132d132b7e3439c0eb9960f55d8c626de78d48ca` | 1–36、554–982 | 发送接口与回滚 |
| `crates/orbit-client-core/src/app_core/prompt_send.rs` | `10b23cd5ccd8cb647c44fb83262f99049be850db` | 1–406 | 重试、乐观消息、状态恢复 |
| `crates/orbit-client-core/src/app_core/mod.rs` | `1ee94906b03e3466b16ad4f85f29bc6fb28d0f06` | 1–85、95–167 | 模块注册与导入 |
| `crates/orbit-client-core/src/app_core/state.rs` | `42f96d4ae4c03f9f6b3400adc0efa39fe2682012` | 1376–1437 | 断连与回滚的状态差异 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `81ee174254520efaab60476ba4c6891f033ec286` | 13080–13218、13671–13739 | 断线重试、已确认消息去重、拒绝发送 |
| `crates/orbit-ffi-uniffi/src/harmony_parity.rs` | `e587b72b820d1fcdb5c6899caa1b8a268a77b78c` | 931–946 | 原生发送行为和 ID |
| `crates/orbit-ffi-ohos/src/facade/composer.rs` | `cda0ec4d4500c6a3ff0e3166e82c04815807890e` | 205–252 | HarmonyOS 发送与排队参数 |

四项发送用例与 Core 全目标严格 Clippy 通过，运行时代码净减 21 行。队列删除、立即发送与排序在下一批核对。

## Composer 队列编辑与快照

排队、删除、排序和入站确认放在 `prompt_queue.rs`。本地同步操作、等待确认的操作和主机快照共用排序函数，复用原队列容量，按创建时间追加等待确认期间收到的新消息。删除在原位置保留恢复信息。比较迁移前后的回执处理，失败时恢复原相对位置的逻辑逐字相同。

| 路径 | Blob | 实读区间 | 审阅内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/composer_ops.rs` | `c57df51e3e62a6aba2b1b898073e59942df92ab2` | 550–1360 | 队列操作与两种立即发送入口 |
| `crates/orbit-client-core/src/app_core/state.rs` | `42f96d4ae4c03f9f6b3400adc0efa39fe2682012` | 2306–2594 | 待答问题、快照、拒绝与回滚 |
| `crates/orbit-client-core/src/app_core/prompt_queue.rs` | `4fb4739fa08eefa40fb2f2e5af160766289ae8a8` | 1–517 | 共享排序、乐观编辑与快照。后续回执处理按原文对照 |
| `crates/orbit-client-core/src/app_core/inbound.rs` | `4ec1ba72e3ec4de956ac0350e5b592771ce3912c` | 2234–2258、2389–2413 | 收到回执后先更新队列再通知等待者 |
| `crates/orbit-client-core/src/app_core/transport.rs` | `b111ba691e0aad9ff7d58c59c2a8bdb701796bef` | 335–383、639–664、1292–1351 | 重连代际与断开后状态 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `81ee174254520efaab60476ba4c6891f033ec286` | 12228–12580 | 重连、并发新增和回滚 |
| `crates/orbit-ffi-ohos/src/facade/composer.rs` | `cda0ec4d4500c6a3ff0e3166e82c04815807890e` | 254–306 | HarmonyOS 队列入口 |
| `apps/desktop/src-tauri/src/commands/stage.rs` | `c3418aaa2c699dfca981d4c39c64b9a6ab9f07b3` | 263–299 | Desktop 删除队列消息 |

按 queue、r5_02_full_channel 和 r6_03 筛选的 12 项测试通过，含排序被拒后保留新消息、删除被拒后原位恢复。Core 全目标严格 Clippy 通过。本批 Rust 净减 106 行。保留审批与提问的立即发送逻辑在下一批合并。

## Composer 队列立即发送

保留审批与待答问题的两个发送入口共用同一条路径。先取目标主机的会话和连接代际，释放锁后等待发送容量。提交时在同一写锁内核对主机连接、能力和待处理问题，登记回执并投递。同步入口仍在提交后台任务前返回校验错误，异步入口的容量等待和回执共用 20 秒期限。

| 路径 | Blob | 实读区间 | 审阅内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/composer_ops.rs` | `c57df51e3e62a6aba2b1b898073e59942df92ab2` | 852–1153 | 两条旧路径 |
| `crates/orbit-client-core/src/app_core/queue_steer.rs` | `c358fcf256570da5d4a4a98d752c330030613b99` | 1–199 | 连接快照、容量等待和投递 |
| `crates/orbit-client-core/src/native.rs` | `1aa6685606322564f5efc31a817a0a18a9fa2e23` | 489–523 | 预留通道和同一连接判定 |
| `crates/orbit-client-core/src/app_core/rpc_mux.rs` | `934f56f50b473369471248c830bd9b682d4e5009` | 68–98 | 等待回执的登记 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `81ee174254520efaab60476ba4c6891f033ec286` | 12976–13079、13221–13318 | 换代后新旧通道均无过期发送，旧通道满时仍能取消 |

四项现有立即发送回归通过，Core 全目标严格 Clippy 通过。本批 Rust 净减 102 行。移动端真机验证待补。

## Composer 按需读取主机差异

iOS 和 Android 提交普通消息时会传入主机和目录。先用现有主机测试通道接收 GitDiffResponse，旧实现发送 Continue 后触发了一次与内容无关的 Git 审阅缓存写入。缓存命中也会克隆解析后的文件列表。现在只在需要差异并且用户没有提供有效正文时取一次主机快照。遍历时借用原附件，缺失的 /review 差异按原顺序追加。保留外部 compose_prompt 的两种差异参数和原生端现有的快照选择规则。

| 路径 | Blob | 实读区间 | 审阅内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/composer_ops.rs` | `a0cdbbb939dabb3a5a8a76294a1a113fc3ca87bb` | 1–115 | 主机参数与差异准备 |
| `crates/orbit-client-core/src/app_core/git_review.rs` | `e8a2d819572d8d302d9cd97a6fd62440b792448a` | 1–100、218–463 | 选择变更、加锁、缓存和投影 |
| `crates/orbit-client-core/src/viewmodel.rs` | `d5f3d3bbdec80cd541daacee5005cac0ae821161` | 3173–3220 | 完整解析与 32 KiB 文本上限 |
| `crates/orbit-client-core/src/composer.rs` | `d4425cf523499de9d782eab5def1bf1658085dfe` | 1–40、60–202、392–1078、1080–1220 | 请求、附件顺序、差异来源、命令与标签测试 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `81ee174254520efaab60476ba4c6891f033ec286` | 1–34、14138–14230、22772–22870 | 复用 Git 通道与缓存检查 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `f8187dd1ea847879a5c11152c2581d5f1c43e212` | 14192–14240 | 普通发送、指定差异、自动附加 |
| `apps/ios/Sources/Store/OrbitComposerState.swift` | `dc8f61661d261e321893176021226c8da4ba2cdc` | 800–845、975–1012 | 直接发送与排队 |
| `apps/android/app/src/main/java/dev/orbit/android/ui/composer/OmniComposer.kt` | `e05df03c239cbe893dcdf4958e3d71020bd376ec` | 509–552 | 组装时传入当前目录与主机 |

同一 Linux x86_64 进程、仓库 release 配置、CPU 7。把 `git diff f7841d61..5645eab3 -- crates/orbit-client-core/src` 的 12 文件、254,991 字节差异注入主机并预热审阅缓存。对照 f7841d61 的两个组装函数和本次候选。组装前准备相同 Codex 请求，每组 5 次取均值，新旧交替先后，预热 10 组后各取 100 组。以下为升序第 50、95、99 个样本，单位 ns。四份完整输出序列化后逐字节一致。仅计组装与返回对象释放，未计渲染、网络和模型响应。

| 请求 | 原 p50 / p95 / p99 | 新 p50 / p95 / p99 | 输出字节 |
| --- | --- | --- | --- |
| Continue | 2389270 / 2525468 / 3505311 | 790 / 1030 / 1104 | 202 |
| /review 自动附加 | 2370895 / 2514353 / 2577823 | 2393984 / 2523102 / 2804090 | 15205 |
| /review 自带完整 diff | 2413847 / 2519642 / 2983053 | 2216 / 3648 / 30199 | 15194 |
| Summarize 配图片、PDF、暂存视频与工作区文件 | 2411840 / 2572551 / 2660750 | 2104 / 4051 / 4366 | 653 |

本机 `/tmp/slim-orbit-evidence/composer-compare/` 保留 compare.rs、sample.diff 和 results2。原始结果 SHA-256 为 `c96f73c3069ddcc10db3c0a210549d51932fccb8b97d26babfaab7ace0d8b17e`。自动附加仍承担审阅视图开销。没有推断整机内存或能耗收益。

新增回归先失败后通过。首轮 Core 混合版本组网测试的 fleet ID 比较失败，同参数四线程复跑 Core 407、WASM 6、HarmonyOS 27、UniFFI 12 通过，1 忽略。保留首次失败记录，组网原因未定。整仓严格 Clippy 与 wasm32 编译通过。相对 f7841d61，九批运行时代码合计净减 258 行，测试净增 49 行。

## Composer 测试归档

将组装、命令、提及和调度的 15 项现有回归移到 `composer/tests.rs`。独立测试模块保留原有路径 `composer::tests`。移出前后去除空白和参数列表的可选尾逗号后内容一致，15 项全过。入口从 1,910 行降至 1,069 行，测试文件 841 行，运行时逻辑未变。

| 路径 | Blob | 实读区间 | 审阅内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/composer.rs` | `cfc2e4786a0cf7319036ba590831fad76eea9ec8` | 40–59、203–391、1065–1106、1220–1910 | 权限等待的调度、引用格式、命令和附件用例 |
| `crates/orbit-client-core/src/composer/tests.rs` | `d27def86d210c69032de8e5819f1c0a1b0cd4ea9` | 迁移对照 | 复用前两批已读测试区间，未重复计入覆盖 |

## Composer 合入前复验与版本同步

[侧栏 PR #305](https://github.com/danielgaoyy/orbit/pull/305) 的 13 项检查均通过，合入提交 `652e86d4` 的树与在 `398e1654` 上通过 git merge-tree 计算的 `2c5bc5bb946f21879ea129439e5431a21fe2d1fb` 一致。Composer 十批重放到这个合入点，仅台账末尾追加冲突。和重放前的 `e57c6f5e` 对照，整个 Client Core 目录相同。

[版本同步 #304](https://github.com/danielgaoyy/orbit/pull/304) 把 0.15.34 改为 0.15.35，构建号为 15035。核对了发布说明、桌面模拟主机和各平台版本回退值。下表仅记录实际阅读的差异行。

| 路径 | 851d0def 原 Blob 与行号 | 398e1654 新 Blob 与行号 |
| --- | --- | --- |
| `CHANGELOG.md` | `078b748c0f1dab092f9326d44f09ec5f3996b335` · 256 | `550a77b1f76b72362b005a3dc23b4ac6b6d97585` · 13–25、269–270 |
| `Cargo.lock` | `5e5bdc60916f5eb051f7e027cbe1cbec1bc16a61` · 3040、3077、3109、3122、3143、3200、3221、3236、3248、3269、3287、3304、3322、3342 | `4307d260da688484521511b59f8ab897ede2f6af` · 3040、3077、3109、3122、3143、3200、3221、3236、3248、3269、3287、3304、3322、3342 |
| `Cargo.toml` | `608b75ca5c15c1b69799858fda3d41af293a5b68` · 24 | `b6a1e08abc102405336a0f4d4bd00cc2d789f6c4` · 24 |
| `apps/android/app/build.gradle.kts` | `bbf361057d2f98b133fe4a98445c9c03baa26750` · 49–50 | `76157aac331f6e29e81ea24ccfb9b69718592402` · 49–50 |
| `apps/desktop/package-lock.json` | `72473838bd9aacf79b3dae23428811a91361385a` · 3、9 | `a1f8a03ca83b03ea038fcf6af1dd51a91309e994` · 3、9 |
| `apps/desktop/package.json` | `6145642d6c521741feab52cdd83803d9b492eb83` · 4 | `0f488b7c262dbe5d3589c3d97c4061df8afaf741` · 4 |
| `apps/desktop/scripts/smoke-render.mjs` | `4919b5eb8c8dbf699e10d108c7e81996a3054e20` · 60、223、227 | `4a3753f7043a26c998d604561de8c02d608aeac8` · 60、223、227 |
| `apps/desktop/src-tauri/Cargo.lock` | `7b0654a39110dc77798c5f489f7bf1908606bf8d` · 3890、3922、3943、3979、3991、4012、4029、4047 | `5434bcc0252ad4964e42b81324d3aeaf129f4c17` · 3890、3922、3943、3979、3991、4012、4029、4047 |
| `apps/desktop/src-tauri/Cargo.toml` | `e3587465ae5bbf81d5f7720b1c346d501e17ad43` · 3 | `cfb43b7b5884e2c8d484093308ba1a624d50a390` · 3 |
| `apps/desktop/src-tauri/tauri.conf.json` | `329295f9f5b1a19cc69002a935b2827f4cbf7d0d` · 4 | `33cba994b7b28aefda2ccc42bf144a6ae74c8682` · 4 |
| `apps/desktop/src/components/settings/general-section.tsx` | `7bfb9f1097542303d1b108fc9143895cc53cdd53` · 51 | `fbe79bd007dd5e98da16b1a1c47cef793a3fec44` · 51 |
| `apps/desktop/src/lib/ipc/client.ts` | `fe96faf2624682e8d68587a71fefaaea096ef338` · 840 | `59e4020018c7e43858924e1441dcd9fc7c092c42` · 840 |
| `apps/docs/package-lock.json` | `e583b916b2dd22d85b3975ff67ca2da460e8ac12` · 3、9 | `8f45b512135ec689b5f8433f0faa952af67a9706` · 3、9 |
| `apps/docs/package.json` | `e0516354f774eff506c169a09b50a9c50c1cd06c` · 4 | `03c3a782312d4b5d83d18f6d198dd3d9b6a07cb3` · 4 |
| `apps/docs/src/data/landing-copy.ts` | `8c5b75c77942185a441c210196af53de3ef18b7d` · 3 | `ee0951a5258b6566b44375ebb8a185063220f055` · 3 |
| `apps/harmony/AppScope/app.json5` | `4f9c69e38062263a83b7901089af6cac01d8948e` · 5–6 | `9093838f7be9da3440a5cbdc9b6d3e75625fe838` · 5–6 |
| `apps/ios/Sources/Store/OrbitIosStore.swift` | `115169f26e698d2e320eba1c4e7df43f80ba39b6` · 10585 | `0806424cb876bc6177a4b4fc2e8e3f43f2f43efa` · 10585 |
| `apps/ios/project.yml` | `2f397169d5d7759d710415547d53fcfa56852146` · 13–14 | `76171536ac160bce2b756e91f0879b18367a2ef9` · 13–14 |

在 `652e86d4` 上复验，Core 407、WASM 7、HarmonyOS 27、UniFFI 12 项通过，1 项忽略。此前失败的混合版本组网用例连续两轮通过。工作区全目标严格 Clippy 与 wasm32 编译通过。

## 离线发件箱投递与回滚

[Composer PR #307](https://github.com/danielgaoyy/orbit/pull/307) 13 项 CI 全部通过。合入提交 `611407e6` 的树与预检结果 `b2297c3f1267975b3874a792c6412685d2f2326f` 相同。用独立脚本从 400 组原始样本复算分位数，与上表一致。本机归档 `~/.orbit/refactor-evidence/composer-fe050426.tar.gz` 包含对照源代码、输入、原始结果和复算方法。

离线队列对每个主机串行写入，保留原来的连接检查、回执等待和重试次数。回滚直接传入请求、会话和消息 ID，去掉构造空 SendPrompt 的代码。正常投递、无法解析或编码、耗尽重试时共用同一行的 SQLite 删除操作。传输失败仍保留队首并暂停发送。

| 路径 | Blob | 实读区间 | 审阅内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/transport.rs` | `b111ba691e0aad9ff7d58c59c2a8bdb701796bef` | 1520–1904 | 偏好通知、主机锁、出站回执与暂存 |
| `crates/orbit-client-core/src/app_core/transport.rs` | `8d6d37cc419df1fb84324ed19521132b6ae17a01` | 1641–1690 | 直接使用消息标识，释放写锁后通知 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `f8187dd1ea847879a5c11152c2581d5f1c43e212` | 762–893、24725–24886 | 重开数据库、传输失败、直接回滚、相邻用例 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `5c9ceb3584a65f60565416a0adffb359747f8f79` | 24724–24769 | 两条消息经测试通道依次返回编码失败和成功 |
| `crates/orbit-client-core/src/app_core/mod.rs` | `70282ebcd76a233d9a454bda1b9f666b3a22f1a7` | 1256–1280、3234–3291 | 通知、失败提示与锁外回调 |
| `crates/orbit-client-core/src/app_core/state.rs` | `808d07595c5ec30843ebac8234ade8768d82e07b` | 1388–1440 | 仅清除未确认消息 |
| `crates/orbit-client-core/src/app_core/prompt_send.rs` | `10b23cd5ccd8cb647c44fb83262f99049be850db` | 1–131、289–406 | 发送登记和异步失败的区别 |
| `crates/orbit-client-core/src/native.rs` | `1aa6685606322564f5efc31a817a0a18a9fa2e23` | 521–540 | 传输回执 |
| `crates/orbit-store/src/client_replica.rs` | `995c8fd924aece72a75c17e6865c860e647211dc` | 77–162 | 每台主机上限、按行号投递与持久化 |

新用例最初把错误提示计作多余消息。核对现有行为后，改为检查一条失败提示、一条仍待确认的用户消息和最后清空的发件箱。修改生产代码前 4 项发件箱测试通过。修改后 Core 全套 408 项通过、1 忽略，全目标严格 Clippy 通过。运行时净减 35 行，测试净增 46 行。此批为行为等价重构，未改变重试策略或存储格式。连接恢复与搜索是后续审阅项。

### 持久发件箱模块化及上游合并

`287fed60` 合入 `7f869e23`（#306）。上游在 app_core 和 stage 各增加一个测试，tests.rs 自动合并，未修改 transport.rs。原台账误记为三项，并扩大了传输层的审阅范围，现按实际版本和已核对的行更正。

将持久队列投递和重放移入 outbox.rs。暂存请求只在内存等待，持久请求在传输失败后保留到重试、回执成功或淘汰。原 1590–1878 与新 6–294 一致，运行时净增 6 行。筛选 4 项通过，Core 全套 410 通过、1 忽略，严格 Clippy、格式及差异检查通过。

| 文件 | Git blob | 实读行 | 核对内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/transport.rs` | `8d6d37cc419df1fb84324ed19521132b6ae17a01` | 1590–1879 | 移出队列方法 |
| `crates/orbit-client-core/src/app_core/outbox.rs` | `831f6242844e1c48618899d594144c585713f508` | 1–295 | 主机写入互斥、锁外持久化、回执与回滚 |
| `crates/orbit-client-core/src/app_core/mod.rs` | `1c97e68dd03a98fbb05df69cbf52a5994ba967a1` | 136–154 | 模块注册 |
| `docs/architecture/client-bridge.md` | `79efd545791a82d232eac0cd254f78bf50b66bb4` | 1–15、106 | 离线队列约定 |

### 发件箱回归用例归档

移出离线重开、拒绝后继续投递及乐观消息回滚三项测试，测试净增 3 行。更正移动前文件版本。筛选 3 项通过，严格 Clippy、格式、差异与文档索引检查通过。

| 文件 | Git blob | 实读行 | 核对内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/tests.rs` | `970a2d3e52d887ab56768243ebe3315cc3aec202` | 1–14、761–893、24724–24853 | 共享夹具和移动前的测试 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `b7f6156275cd0e57939255373cc9a655f34cf1a9` | 1–14 | 声明子模块 |
| `crates/orbit-client-core/src/app_core/tests/outbox.rs` | `bea73b48741f0a4e6aa1702c256d2b0558fd9df5` | 1–265 | 保持夹具和断言 |

### 重连与意外断线的主机请求清理

将两条路径共有的请求清理和待发检查集中起来。连接成功后不再重复过滤同一把写锁内已清理的 Git 和终端请求。队列编辑仍仅在掉线时清除，连接代际校验、按主机读取持久队列和解锁后通知的顺序保留。净减 47 行。Core 全套 410 通过、1 忽略。未引入新的计时器。传输层其余区间待续。

| 文件 | Git blob | 实读行 | 核对内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/transport.rs` | `b6c16c64169da5a476d8cbd8a89d402803bb29b2` | 1–878、1280–1403、1579–1596 | 连接、重新订阅、异常断线与待发判断 |
| `crates/orbit-client-core/src/native.rs` | `1aa6685606322564f5efc31a817a0a18a9fa2e23` | 340–550、1090–1146、1823–1880、2580–2625 | 会话通道、传输和重连 |
| `crates/orbit-client-core/src/app_core/state.rs` | `16c93a74053ae5b5acf4524bc7fe0a31d25b3da3` | 227–262、1375–1444、2410–2541 | 请求索引、回滚、清理 |
| `crates/orbit-client-core/src/app_core/terminals.rs` | `c966ae67970dc185ef8f90f645f12f0d8fe2aba9` | 430–504 | 终端请求 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `b7f6156275cd0e57939255373cc9a655f34cf1a9` | 14006–14037、24743–24771 | 主机夹具与断线断言 |
| `crates/orbit-client-core/src/app_core/mod.rs` | `1c97e68dd03a98fbb05df69cbf52a5994ba967a1` | 2708–2752 | 主机状态 |
| `crates/orbit-client-core/src/app_core/transport.rs` | `e5c88d8439885e08c561a451b95652856753e6e2` | 1、257–287、450–451、680–699、1264–1312、1800–1845 | 共享清理函数及其调用 |

#### 上游 #306 的 app_core 变动

核对主会话对同伴消息的过滤、缓存、时间线、发送及回归用例。下表仅计入逐行读过的增删行，其余目录另记。

| 文件 | Git blob | 实读行 | 核对内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/composer_ops.rs` | `67c3dd05efee84827c3531427d0b80f6ceae06e6` | 1163、1165–1167 | 611407e6 删除 |
| `crates/orbit-client-core/src/app_core/composer_ops.rs` | `a925a4904acbd1117fb1d00804e49e3e995f6273` | 1164–1169 | 7f869e23 新增 |
| `crates/orbit-client-core/src/app_core/stage_cache.rs` | `e116a0fff87c64645d14145a5f64c251c71d8d65` | 207–221、259、358、394、398、411、413、415–441、513、525、555、688 | 611407e6 删除 |
| `crates/orbit-client-core/src/app_core/stage_cache.rs` | `6d625c170c258329ad5e87cc9eaab418232680df` | 180–186、213–228、230–231、249–255、258、277、282、377、408、414、418、426、432、434、436、448–450、452、512–514、526–527、557、567、603、666、693、703、746–748、784–786 | 7f869e23 新增 |
| `crates/orbit-client-core/src/app_core/stage_cache/timeline.rs` | `1637d3ae073af29a32775088bc3a79b50ad8dcf1` | 264 | 611407e6 删除 |
| `crates/orbit-client-core/src/app_core/stage_cache/timeline.rs` | `92a3fe9e76e7e0fe52d8d20a99b3cb3af0a2f3b3` | 188–191、268、278 | 7f869e23 新增 |
| `crates/orbit-client-core/src/app_core/state.rs` | `808d07595c5ec30843ebac8234ade8768d82e07b` | 1561、1563、1565、1574–1581、1651–1671 | 611407e6 删除 |
| `crates/orbit-client-core/src/app_core/state.rs` | `16c93a74053ae5b5acf4524bc7fe0a31d25b3da3` | 396–398、1564–1568、1570、1572、1578–1580、1584–1616、1686 | 7f869e23 新增 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `987eeaefe272a6fba8c52de164ddd10732a90a08` | 24988–25260 | 7f869e23 新增 |

### 发件箱已满时撤回未保存的消息

在连接尚未恢复时，先排入一条消息和 99 个标记请求，再通过公开发送入口提交另一会话的消息。修复前 SQLite 拒绝写入，主机已经报错，但该会话仍是 `Running(pending)`，回归测试在 Idle 断言失败。现复用投递淘汰时的清理，按请求和消息 ID 清除占位并给出错误提示。仍保留主机错误，释放主机锁后发送通知。未改上限、重试、协议、数据库和等候 daemon 回执的异步路径。

改后 4 项发件箱用例通过，含原有 100 行 ID 与顺序不变、另一会话消息和请求索引保留、失败会话回到空闲及仅有一条失败提示。运行时增加 29 行，回归测试增加 58 行。实机交互未测。

| 文件 | Git blob | 实读行 | 核对内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/outbox.rs` | `831f6242844e1c48618899d594144c585713f508` | 1–295 | 旧入队失败路径和异步淘汰 |
| `crates/orbit-client-core/src/app_core/tests/outbox.rs` | `bea73b48741f0a4e6aa1702c256d2b0558fd9df5` | 1–265 | 重开、回执、拒绝与乐观回滚 |
| `crates/orbit-client-core/src/app_core/prompt_send.rs` | `10b23cd5ccd8cb647c44fb83262f99049be850db` | 1–406 | 对照持久发送与直接等待回执 |
| `crates/orbit-client-core/src/app_core/mod.rs` | `1c97e68dd03a98fbb05df69cbf52a5994ba967a1` | 3234–3262 | 失败提示与缓存 |
| `crates/orbit-client-core/src/app_core/state.rs` | `16c93a74053ae5b5acf4524bc7fe0a31d25b3da3` | 1380–1445 | 只撤回序号为零的消息 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `b7f6156275cd0e57939255373cc9a655f34cf1a9` | 14006–14037、22015–22058 | 会话和主机夹具 |
| `crates/orbit-store/src/client_replica.rs` | `1fc44cc385b080083490642592757600cc7610e8` | 75–145 | 队列容量、入队事务和行序 |
| `apps/desktop/src-tauri/src/commands/stage.rs` | `c3418aaa2c699dfca981d4c39c64b9a6ab9f07b3` | 179–210 | 桌面发送入口 |
| `crates/orbit-ffi-uniffi/src/methods/session_tools.rs` | `7ba25b357432e050f4ed83ef83c761aa198a476c` | 84–111 | 移动端发送入口 |
| `crates/orbit-ffi-ohos/src/facade/composer.rs` | `cda0ec4d4500c6a3ff0e3166e82c04815807890e` | 102–118 | HarmonyOS 发送入口 |
| `crates/orbit-client-core/src/app_core/outbox.rs` | `ff2846019e8c64154cc65c4548429b321f180f49` | 5–32、87–100、276–306 | 复用失败清理和锁外通知 |
| `crates/orbit-client-core/src/app_core/tests/outbox.rs` | `986c98e20c681f18d35af06e67b532eeec27554c` | 266–323 | 容量达到上限的发送测试 |

### 发件箱与普通通知共用派发逻辑

异步发件箱回滚和主线程通知原来分开维护版本号、后台抑制及订阅回调。现在两者共用 CoreNotifications，保留在后台递增版本、前台补同步和释放订阅锁后调用的顺序。刷新任务只克隆一个通知句柄，原有四个单独克隆及装箱回调移除。新增与替换订阅复用同一包装逻辑。Core 411 通过、1 忽略，严格 Clippy、差异与文档索引通过。运行时净增 8 行，测试行数不变。未据此推算实机收益。

| 文件 | Git blob | 实读行 | 核对内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/mod.rs` | `1c97e68dd03a98fbb05df69cbf52a5994ba967a1` | 119–181、560–635、991–1055、1190–1292 | 订阅、初始化和派发 |
| `crates/orbit-client-core/src/app_core/notifications.rs` | `92f7c569912ed1be2460f62e084929941f03ccf3` | 1–68、415–492 | 合并事件及终端字节策略 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `b7f6156275cd0e57939255373cc9a655f34cf1a9` | 24010–24092 | 后台抑制、前台补发 |
| `crates/orbit-client-core/src/app_core/transport.rs` | `e5c88d8439885e08c561a451b95652856753e6e2` | 185–350、1518–1600、1780–2083 | 移动端刷新和追赶准备 |
| `crates/orbit-client-core/src/app_core/timeline_sync.rs` | `60c0a919d3a8516746bd483553e9cc0bf30417b1` | 1–146 | 主机游标、旧副本回退 |
| `crates/orbit-client-core/src/native.rs` | `1aa6685606322564f5efc31a817a0a18a9fa2e23` | 83–103、360–398 | 传输测试句柄 |
| `crates/orbit-client-core/src/app_core/fleet_mesh.rs` | `1166642f8fd7f026204bdd134c6dfae55a3b46f2` | 3484 | 通知派发和调用点 · 删除 |
| `crates/orbit-client-core/src/app_core/fleet_mesh.rs` | `d16d54aba47d6a4edb56dc4d3460d88421467a2e` | 3484 | 通知派发和调用点 · 新增 |
| `crates/orbit-client-core/src/app_core/git_review.rs` | `e8a2d819572d8d302d9cd97a6fd62440b792448a` | 272 | 通知派发和调用点 · 删除 |
| `crates/orbit-client-core/src/app_core/git_review.rs` | `7281b1104b2fce8700a0d4f46595e4f168407c56` | 272 | 通知派发和调用点 · 新增 |
| `crates/orbit-client-core/src/app_core/mod.rs` | `1c97e68dd03a98fbb05df69cbf52a5994ba967a1` | 599、602、625–626、1024、1027、1050–1051、1192–1254、1259–1275、1312、1332、1424、1664、1734 | 通知派发和调用点 · 删除 |
| `crates/orbit-client-core/src/app_core/mod.rs` | `81b7068d93aa2521be75390a9bc697f4101b59b1` | 599、1021、1226、1246、1338、1578、1648 | 通知派发和调用点 · 新增 |
| `crates/orbit-client-core/src/app_core/notifications.rs` | `1b6ad2af244e1877f884e64965c6bd51c99dde34` | 432–535 | 通知派发和调用点 · 新增 |
| `crates/orbit-client-core/src/app_core/outbox.rs` | `ff2846019e8c64154cc65c4548429b321f180f49` | 65–68、71–85、96–100、103–109 | 通知派发和调用点 · 删除 |
| `crates/orbit-client-core/src/app_core/outbox.rs` | `f8d123456dea5743223dbf71800bb7a554aacf7c` | 65、78–81、84–88 | 通知派发和调用点 · 新增 |
| `crates/orbit-client-core/src/app_core/stage_cache/timeline.rs` | `92a3fe9e76e7e0fe52d8d20a99b3cb3af0a2f3b3` | 139 | 通知派发和调用点 · 删除 |
| `crates/orbit-client-core/src/app_core/stage_cache/timeline.rs` | `35cb19e4e8baaa2a151b4233a74189a048f07c3f` | 139 | 通知派发和调用点 · 新增 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `b7f6156275cd0e57939255373cc9a655f34cf1a9` | 24047、24063、24066–24067、24087、24090 | 通知派发和调用点 · 删除 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `66de1376fb434d82fc9f2e2058e90968b911643c` | 24047、24063、24066–24067、24087、24090 | 通知派发和调用点 · 新增 |
| `crates/orbit-client-core/src/app_core/transport.rs` | `e5c88d8439885e08c561a451b95652856753e6e2` | 519、876、1314、1330、1807–1808、1947、1980 | 通知派发和调用点 · 删除 |
| `crates/orbit-client-core/src/app_core/transport.rs` | `63cfc558314e4506ce22c347dec9a6af79058b9a` | 519、876–880、1318、1334、1811–1817、1956–1958、1991 | 通知派发和调用点 · 新增 |

### 移动端前台和网络恢复刷新模块

把前台、网络变更、连接活性检测和移动端主机列表/时间线刷新拆入 `transport/mobile.rs`，传输层剩余模块继续负责连接、握手、同步状态和媒体等。合并两种刷新共用的主机代际、时间线游标计算及订阅发送。前台继续刷新工作区与草稿，并排空持久发件箱。网络变更仍只刷新 Agent 和时间线，不主动重放队列。两条路径仍分别执行各自的断线重拨时机、后台检查和远端四秒活性确认。测试经测试发送通道断言消息集合、主机游标状态和队列回执顺序。Client Core 412 通过、1 忽略，严格全工作区 Clippy 通过，格式、差异和文档索引通过。测试净增 75 行，transport.rs 净减 310 行，新模块 242 行，合计运行时代码净减 68 行，测试增 75 行。

| 文件 | Git blob | 实读行 | 核对内容 |
| --- | --- | --- | --- |
| `crates/orbit-client-core/src/app_core/transport.rs` | `63cfc558314e4506ce22c347dec9a6af79058b9a` | 1–2094 | 拆分前连接生命周期和移动端刷新 |
| `crates/orbit-client-core/src/app_core/transport/mobile.rs` | `b62721055e6197e0d7fe81569a8d44a53b679609` | 1–242 | 新移动端生命周期模块 |
| `crates/orbit-client-core/src/app_core/transport.rs` | `63cfc558314e4506ce22c347dec9a6af79058b9a` | 1–5、30–105、165–258、270–326、1780–2083 | 拆分后调用者、同步刷新及订阅 |
| `crates/orbit-client-core/src/app_core/timeline_sync.rs` | `60c0a919d3a8516746bd483553e9cc0bf30417b1` | 1–146 | 逐主机连续游标 |
| `crates/orbit-client-core/src/app_core/tests.rs` | `66de1376fb434d82fc9f2e2058e90968b911643c` | 20402–20508、24010–24092、24230–24267 | 连接代际、后台与网络恢复 |
| `crates/orbit-client-core/src/native.rs` | `1aa6685606322564f5efc31a817a0a18a9fa2e23` | 83–103、350–398 | 接收队列及传输测试通道 |
| `crates/orbit-client-core/src/app_core/tests/outbox.rs` | `986c98e20c681f18d35af06e67b532eeec27554c` | 1–323 | 既有发件箱测试 |
| `crates/orbit-client-core/src/app_core/tests/outbox.rs` | `53c863d650f535405abe5b2ae21d629d848ea185` | 324–398 | 网络与前台请求/回执顺序回归 |
| `crates/orbit-client-core/src/app_core/tests/outbox.rs` | `53c863d650f535405abe5b2ae21d629d848ea185` | 324–398 | 生命周期分模块及调用点 · 新增 |
| `crates/orbit-client-core/src/app_core/transport.rs` | `63cfc558314e4506ce22c347dec9a6af79058b9a` | 195–204、227、229、234、236–237、241、243、246、289、1788–2078 | 生命周期分模块及调用点 · 删除 |
| `crates/orbit-client-core/src/app_core/transport.rs` | `a4648a5d4f9b8d9766e395631d3bd307e4e1403d` | 5–6、189–201、210、233、235、237–240、243–245、247、252、258–262、303、311–315 | 生命周期分模块及调用点 · 新增 |
