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
| `d5fd60e9:crates/orbit-client-core/src/app_core/inbound.rs` | `ec6c8a0cc469cee925e9ea745ee9aafe5e80108a` | 1–315、349–565、2127–3631、3864–3879、4966–5068 | 部分已读。`c1870dd6` 迁出预览生命周期，`ff9ecbd5` 迁出二进制帧，`92d976c4` 迁出类型化单次回复并保留 generation 校验。`d805a432` 和 `1fb86d9a` 迁出 Git 状态、diff、mutation 与切换分支回包，复用 diff 缓存失效和状态路径归一化，按原顺序在锁外补发 diff、状态与通知。主分发文件从 5,089 行降至 3,084 行。其余分发、错误分支和锁外效果仍待审阅。 |
| `d5fd60e9:crates/orbit-client-core/src/app_core/workspace_ops.rs` | `23d3394674880ba0892164fcde75aa4b0e7d4349` | 1706–2024 | 部分已读。`c1870dd6` 迁出预览监听和关闭入口；调用签名与所属 `OrbitAppCore` 保持。 |
| `d5fd60e9:crates/orbit-client-core/src/app_core/stage_cache.rs` | `a0172de0b65de8439c06efcedc8c9dd94e54a0c1` | 287–510、688–738、2674–3216、3231–3546 | 部分已读。`e2f5c203` 迁出对话搜索和完整历史导出，`97f5bc14` 迁出来源受限的副本读取、订阅、重连补拉、预热、分页和缺口看门狗。Stage 缓存从 3,861 行降至 2,726 行。 |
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
