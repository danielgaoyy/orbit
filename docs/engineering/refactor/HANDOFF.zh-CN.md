# Orbit 整仓重构阶段交接

2026-12-15 · `origin/refactor/orbit-slimdown`

本阶段代码已推送至 `f478118b6c9bbc80d2133c1a9e0f34d2f253e7e4`。原始基线为 `d5fd60e97e0a23ad680244d1f1d52ec9d79c30c0`。分支通过 `1735c58d` 合入了 `origin/main` 的 `2d93ee055f5de076eb21d07d651700eafc9261e9`，无冲突。整仓重构仍有工作待实施，按下文的范围接续。

## 从新电脑接手

在已有 Orbit 仓库中拉取分支并创建独立 worktree。已有同名本地分支时，去掉创建分支的 `--track -b` 参数，使用本地分支名。

```bash
git fetch origin
git worktree add --track -b refactor/orbit-slimdown ../orbit-slimdown origin/refactor/orbit-slimdown
cd ../orbit-slimdown
git log --oneline origin/main..HEAD
```

本目录随分支提交，包含已审定的方案、审阅区间与 Git 文件清单。`baseline.json` 覆盖原始提交的 1,751 个文件，路径、模式、大小和 blob ID 已与 `git ls-tree` 核对。审阅过的文件与具体行号以台账为准。交付后可以独立移除这批临时交接资料及其文档索引项。见 [重构方案](PLAN.zh-CN.md)、[审阅台账](PROGRESS.zh-CN.md)、[基线清单](baseline.json)。

## 已完成的代码

| 范围 | 实施结果 | 提交 |
| --- | --- | --- |
| 媒体服务 | 按 HTTP、缓存、远端分块和下载拆分，共用有序分块读取与缓存字节。新增真实 daemon 跨三块 HTTP Range 验证。 | `954c0121`、`c3f8bc88`、`8ce1797e` |
| Core 入站 | 迁出预览隧道、终端二进制帧、类型化 RPC 和 Git 回包。RPC 保留连接代际检查，Git 保留锁外请求与通知的顺序。`inbound.rs` 从 5,089 行降为 3,084 行。 | `c1870dd6`、`ff9ecbd5`、`92d976c4`、`d805a432`、`1fb86d9a` |
| Stage | 将历史搜索、对话导出、订阅和分页补拉移到各自模块。`stage_cache.rs` 从 3,861 行降为 2,726 行。 | `e2f5c203`、`97f5bc14` |
| SQLite 副本 | 复用批次缓冲容量。修复事件替换失败时游标仍被写入的问题，将事件、FTS 和游标元数据纳入同一事务。 | `bc880a8b`、`dfebcb4c` |
| Provider 用量 | 抽出 Codex 的每轮累计和上下文投影。Claude 从逐帧重扫所有步骤改为按步更新累计值，保留重复帧处理与重连恢复。 | `3d6a7a0d`、`7ca303eb` |
| Daemon 上下文 | 把交接历史、路径规则、首轮记忆和工作区上下文移到 `prompt_context.rs`。`prompt_delivery.rs` 从 4,944 行降为 4,440 行。 | `f478118b` |

截至代码提交，相对同步后的 `origin/main`，代码与测试共增加 6,467 行、删除 6,267 行，净增 200 行。大文件已按职责缩小，全仓行数和实机性能仍待按方案验收。当前性能证据包括减少缓存拷贝和重复读取、复用批次容量，以及 Claude 逐步用量的增量更新。

## 已验证的行为

- `f478118b` 的 daemon 管理器定向测试 122 项通过，严格 Clippy 和 workspace `cargo fmt` 检查通过。上下文实现按源区间对比确认内容一致。
- 上述各代码批次中，`orbit-client-core` 387 项通过、1 项忽略，`orbit-store` 121 项通过，`orbit-providers` 290 项通过、1 项文档测试忽略。真实 daemon 的 Harmony Rust facade 集成套件 6 项通过。副本游标回归已确认修复前失败、修复后通过。
- 在 daemon 拆分前启动的 Rust workspace 全量测试中，daemon 649 项及已执行的 CLI E2E 均通过。整轮测试因 `pi_auto_compaction_events_emit_live_and_completed_notices` 启动超时退出，后续包未运行。Pi 用例单测重跑通过，交接前重跑 Provider 全套 290 项也通过。Rust workspace 全量仍需复跑。
- Desktop 分页及历史测试 10 项通过。本机 Node 26 的并行全量测试遇到 Vite `ENOTEMPTY`，同版本下串行全量执行通过。Desktop CI 对应的 Node 22 构建、Smoke 和视觉对照仍待验证。
- macOS 复跑 Rust 测试时使用 `TMPDIR=/tmp`，避免长路径超出 Unix socket 路径限制。本机测试进程还将软文件描述符上限从 256 提升到了 4096。桌面、移动端设备以及性能、能耗和包体积的整体验收见 [重构方案](PLAN.zh-CN.md#6-性能与减重验收)。

```bash
cargo fmt --all -- --check
cargo clippy -p orbit-daemon --all-targets -- -D warnings
TMPDIR=/tmp cargo test -p orbit-daemon --lib manager::tests -- --test-threads=4
TMPDIR=/tmp cargo test --workspace -- --test-threads=4
bash scripts/check-docs-index.sh
```

## 续做顺序

1. 按现有台账继续 `inbound.rs` 的通用错误和实时事件分发，再读 Stage 缓存剩余实现与测试。保留连接代际、按主机隔离的游标和锁外副作用顺序。选取真实重复或有清晰归属的逻辑做下一小批。见 [Core 入站](../../../crates/orbit-client-core/src/app_core/inbound.rs)、[Stage 缓存](../../../crates/orbit-client-core/src/app_core/stage_cache.rs)、[客户端桥接](../../architecture/client-bridge.md)。
2. 按队列、投递确认、失败重试与 cold reattach 继续读 daemon。梳理各阶段的锁、持久化和 shim 恢复边界。Provider 后续从 Claude 结果用量及 Codex 剩余 actor 状态着手。见 [投递入口](../../../crates/orbit-daemon/src/manager/prompt_delivery.rs)、[Daemon 与 Shim](../../architecture/daemon-and-shim.md)、[Provider 契约](../../architecture/providers-and-routing.md)。
3. 按方案推进 Desktop/Tauri、Web/WASM 和三个移动端 Store，沿现有 reducer、订阅及生命周期划分职责。随后覆盖其余 crate、脚本、生成物和发布链路，并补齐同输入的视觉、性能、实机能耗及发布资产对照。见 [重构方案](PLAN.zh-CN.md)、[测试与 CI](../testing-and-ci.md)。
4. 每批记录原路径、blob 和实际阅读区间。拆分、重命名和上游变更都要更新映射。分批同步 `origin/main` 并复验受影响范围，按实际风险选用已有测试。保持现有 UI、交互、端到端功能及协议和存储兼容，最终通过 PR 流程进入主线。见 [审阅台账](PROGRESS.zh-CN.md)、[发布流程](../release-workflow.md)、[工程约束](../../../AGENTS.md)。

## 第一个合入里程碑

接手后已完成 Core 入站与 Stage 两个文件的基线逐行审阅，以及投递模块的离线回放拆分。首个里程碑包含交接历史和接手批次一至五。后续以完整功能模块为 PR 单位。模块内保留可独立验证和回滚的提交，待功能链路和相关回归验证齐备后再发起评审。每个 PR 的工作量以最近小批次的 5–10 倍为参考，范围随模块边界确定。按仓库必需检查和触及的平台检查合入。检查、已读行和未决项继续记入同一台账，保留原始审阅基线。下一轮沿 Daemon 回执与 shim 恢复调用者继续审阅，同时推进 Claude 结果用量。见 [审阅台账](PROGRESS.zh-CN.md)。

## 后续里程碑的 PR 摘要

面向没有参与开发讨论的读者写标题和摘要。先说明受影响的场景、原先会发生什么、合入后有什么变化，再用必要的实现细节解释原因。纯重构说明合并了哪些重复逻辑、保留了哪些行为，能量化的收益注明口径。测试结果和限制放在验证区，批次编号与续做进度留在台账。

排查缺陷时，从用户实际会执行的操作出发。优先处理能够通过正常使用流程复现，或有实际故障证据的问题。
