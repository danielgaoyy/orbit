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
- 交接版本全量首次在跨主机场景 11、17 退出。清除继承的 Orbit 会话变量后运行 `cargo test --workspace --no-fail-fast -- --test-threads=4`，编排 19、Provider 290（含 Pi）通过。全轮 1,823 通过、2 失败、10 忽略。Daemon R24、R25 观察到 D 的文本落入 A。同一测试二进制只选这两项串行重跑通过，仍需排查并行复现并重跑全量。
