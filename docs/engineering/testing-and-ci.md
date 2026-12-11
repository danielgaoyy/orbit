# 测试策略、E2E 回归门禁与 CI/Release 并行矩阵

本文档说明 Orbit 的本地测试体系、端到端踩坑回归套件（E2E）、Headless Chrome 运行时烟测与 CI/Release 工作流规范。

---

## 1. CI 与 Release 并行流水线结构

为兼顾高覆盖度、快速反馈与 10 GiB 缓存健康，[`.github/workflows/ci.yml`](../../.github/workflows/ci.yml)、[`.github/workflows/release.yml`](../../.github/workflows/release.yml)、[`.github/workflows/harmony-ci.yml`](../../.github/workflows/harmony-ci.yml)、[`.github/workflows/testflight.yml`](../../.github/workflows/testflight.yml) 与 [`.github/workflows/nightly.yml`](../../.github/workflows/nightly.yml) 采用**变更感知分层 + 高速链接/并发单测 + 全产物真包烟测**架构：

1. **`detect-changes`（`scripts/ci-detect-changes.py`）**：
   - 毫秒级识别变更面（`docs_only`、`version_bump_only`、`release_bump_push`、`rust_core`、`desktop`、`tauri_rust`、`windows_rust`、`ios`、`android`、`bindings_sync`、`web_wasm`）。
   - **严守 Ruleset 锁定**：6 个 Required Check Job 始终执行并上报绿灯，在纯文档 PR 或纯 15 文件版本号 PR（`chore/release-vX.Y.Z`，且对源码文件做逐行版本号 diff 校验防夹带）下内部短路跳过冗余重编译；非 Required 跨端重型 Job（macOS Tauri / Windows / iOS / Android）按影响路径精准触发；`main` 上的 `chore(release):` push 跳过重型跨端构建，避免与紧随其后的 `release.yml` 争抢 5 个 macOS 并发槽位。
2. **`rust-quality-and-unit`**（`Rust Format, Clippy & Unit Tests`）：
   - **全量快速静态与契约门禁（<15s）**：Installer & Release 校验脚本 Shell 语法检查（`bash -n` / `sh -n`）、文档索引治理（`bash scripts/check-docs-index.sh`）、15 文件版本号与 `versionCode` 公式对齐（`node scripts/check-version-sync.mjs`）、Desktop IPC 注册对齐与 React #185 选择器守卫（`node scripts/check-desktop-guards.mjs`）、Android 三语占位符 + HarmonyOS 列表禁 `<Web>` / ≤600 行 / 零本机签名 + iOS `.equatable()` 守卫（`node scripts/check-mobile-guards.mjs`）、HarmonyOS N-API/DTO/i18n/头像检查，以及移动端头像/图标检查（`gen-mobile-avatars.mjs --check`、`gen-android-lucide-icons.mjs --check`）。
   - **高速 Rust 工具链**：CI Dev/Test Job 启用 `CARGO_PROFILE_DEV_DEBUG=line-tables-only` / `CARGO_PROFILE_TEST_DEBUG=line-tables-only`（不污染移动端 Release 缓存键），Linux 启用 `clang` + `mold` 目标作用域高速链接器，单测固定使用 `--test-threads=4`（匹配 4 vCPU Runner，杜绝高并发过载导致的时间敏感单测抖动）并同步执行 `orbit-ffi-ohos --test pr6_real_daemon_paths`，涉及 FFI/Core 变更时自动执行 `bash scripts/sync-bindings.sh --check` 防 Swift/Kotlin 绑定漂移。
   - 保留 `cargo fmt --all -- --check`、`apps/desktop/src-tauri` fmt、`cargo clippy --workspace --all-targets -- -D warnings` 与 `cargo check -p orbit-client-wasm --target wasm32-unknown-unknown`。
3. **`e2e-regression-matrix`**（4 分片并发执行，共享 `Swatinem/rust-cache@v2` `shared-key: "orbit-rust-e2e"` + `mold` 链接，固定 `TMPDIR=/tmp ... -- --test-threads=4`，`ci.yml` 与 `release.yml` 100% 同步）：
   - `Pitfall Regressions`：`-p orbit-cli --test e2e_pitfall_regressions`
   - `Relay E2EE & Isolation`：`-p orbit-cli --test e2e_relay_and_pty --test e2e_multi_user_isolation --test e2e_browser_noise`
   - `Orchestration & Fleet Mesh`：`-p orbit-cli --test e2e_orchestration --test e2e_scoped_mesh --test e2e_voice --test e2e_routing_and_failover`
   - `Workspace Sync & Worktree`：`-p orbit-cli --test e2e_workspace_sync_and_worktree`
4. **跨端构建与烟测任务（全部显式配置 `timeout-minutes`）**：
   - `desktop-frontend-build`（`Desktop Frontend Typecheck & Build`）：PR 仅只读恢复 `~/.npm` 缓存（`main` 才写入，消除 PR 重复 npm 缓存膨胀），执行 `npm test`（覆盖全部 `src/**/*.test.ts`）+ `npm run build` + `npm run test:smoke` + `build-docs-demo.mjs` + `apps/docs` Astro Starlight 构建。
   - `tauri-rust-check`（macOS）：Tauri crate fmt / clippy / tests（`apps/desktop/src-tauri/Cargo.toml` 精简为 `crate-type = ["rlib"]`，消除无用的移动端 `staticlib`/`cdylib` 3 遍 thin-LTO）。
   - `windows-rust-and-desktop-check`（Windows）：排除 Windows Defender 对构建目录的实时扫描 + 自动启用预装 `lld-link`，执行 `cargo clippy --workspace --lib --bins -- -D warnings`（清零 Windows 警告）、`cargo test --workspace --lib --bins` + 跨平台 `e2e_pitfall_regressions`（不再浪费时间编译 13 个 `#[cfg(unix)]` 空测试二进制）以及 `src-tauri` crate check。
   - **iOS 双 Job 并行拆分**（消除原单体 39 分钟瓶颈及 14 分钟冷编 `orbit-cli`）：
     - `ios-device-release-guard`（macOS）：`--device-only` Release XCFramework + `xcodebuild` Release Device + `check-ios-release-binary.py` Mach-O 弱引用栈提升守卫。
     - `ios-simulator-tests-and-smoke`（macOS）：`--sim-only --profile ci-sim`（`opt-level = 1, lto = false`）极速 XCFramework + 并行唤醒模拟器 + `OrbitMobileLogicTests` + 基于 `-orbitDemoChat` 与冷启动的全 Sheet 截图烟测。
   - `android-build-check`（Ubuntu）：`gradle/actions/setup-gradle@v4` 在 PR 开启 `cache-read-only: true`（仅 `main` 写入，防止 2+ GiB `gradle-transforms` 重复缓存撑爆配额），构建双 ABI JNI 库后执行 `verify-release-artifacts.sh elf-16k` 校验 16KB 页对齐，随后运行 `testDebugUnitTest lintDebug assembleDebug`（启用 `org.gradle.parallel=true` & `org.gradle.caching=true`）。

In Release ([`release.yml`](../../.github/workflows/release.yml))、TestFlight ([`testflight.yml`](../../.github/workflows/testflight.yml)) 与 Nightly ([`nightly.yml`](../../.github/workflows/nightly.yml))：

- **全量门禁后置并行 + 100% 对齐 CI**：`release.yml` 与 `ci.yml` 共享同一套静态/版本号（含 `--tag` 对齐断言）/单测/4 分片完整 E2E 门禁，与全平台构建从 `t = 0` 并发启动，由 `publish-github-release` 统一通过 `needs:` 兜底拦截。
- **关键路径 Release 缓存与精简优化 Profile**：`Cargo.toml` 与 `apps/desktop/src-tauri/Cargo.toml` 统一采用 `[profile.release]` (`opt-level = 2`, `lto = false`, `codegen-units = 16`, `strip = "symbols"`, `panic = "abort"`)，彻底消除跨 crate ThinLTO 在 3–4 核 macOS/Windows Runner 上长达 9–12 分钟的单点链接瓶颈与 `.rlib` LLVM bitcode 膨胀（二进制体积反而更小、缓存体积缩减 ~40%）。所有 `Swatinem/rust-cache@v2` 缓存严格**仅在 `refs/heads/main` 写入**（绝不写入 `refs/tags/v*`——Tag 作用域缓存无法跨版本 Tag 复读），且只持久化 4 条关键路径 Release 缓存（macOS/Windows CLI & Desktop）与复用的移动端 CI 缓存（`orbit-rust-ios`、`orbit-rust-android`、`orbit-rust-ohos-ci`），将全仓总缓存稳定控制在 7–8 GiB（远低于 10 GiB 淘汰红线）；可通过 `gh workflow run release.yml --ref main -f warm_caches_only=true` 在依赖升级后按需预热 4 条关键路径缓存。HarmonyOS Release 将 `arm64-v8a` 与 `x86_64` `.so` 拆分为 2 个并行 Runner 编译后由 `build-harmony-hap` 组装签名；Linux 桌面端启用 `clang + lld`，Windows CLI 与桌面端均排除 Defender 扫描并启用 `lld-link`。
- **真产物上线前烟测（`scripts/verify-release-artifacts.sh`）**：每个构建/打包 Job 在上传产物前自动核验——Linux CLI 零 `NEEDED` 动态库（纯静态 musl 红线）+ `--version` / `doctor` 实跑；macOS/Windows CLI `--version` / `doctor` 实跑；Android/HarmonyOS `.so` 16KB ELF 页对齐；`.deb`/`.apk`/`.hap` 包内核心资产完整性；`testflight.yml` 在 `app-store-connect publish` 前解压 IPA 并强制运行 `check-ios-release-binary.py`。
- **Nightly 压测、安全审计与缓存自动瘦身（`nightly.yml`）**：每日定时跑 4 进程高压混沌套件 `e2e_stress_cross_env`、`cargo-deny` + `npm audit` 供应链安全扫描、`apps/web` 独立 WASM 构建、iOS `OrbitMobileChaosUITests`（`TEST_RUNNER_ORBIT_STRICT_GATES=1`）以及过期 PR/冗余缓存自动清理。

---

## 2. `e2e_pitfall_regressions` 历史踩坑回归清单

[`crates/orbit-cli/tests/e2e_pitfall_regressions.rs`](../../crates/orbit-cli/tests/e2e_pitfall_regressions.rs) 固化了过往生产故障的自动化端到端拦截（其中基于 Unix Python mock / 进程组的 16 条通过 `#[cfg(unix)]` 门控，跨平台 4 条在 Linux/macOS/Windows 均运行）：

| 用例名 | 平台 | 覆盖的历史生产故障 |
| --- | --- | --- |
| `pitfall_01_claude_no_off_by_one_on_multi_turn_interrupt_and_queue_flush` | Unix | Claude 多轮打断与排队消息冲刷后回复与轮次严格对齐，不返回上一轮滞后消息 |
| `pitfall_02_codex_no_off_by_one_on_multi_turn_steer_and_interrupt` | Unix | Codex 多轮 `steer` 与打断后当前轮响应精准对齐 |
| `pitfall_03_tail_first_pagination_fetch_before_and_lazy_tool_diff` | 全平台 | 大话会尾部分页（`SubscribeTimeline.tail_limit`、`FetchTimelineBefore`、`TimelineHistoryPage`、`has_older_history`）与超长 Tool Diff 懒加载/截断 |
| `pitfall_04_off_lan_relay_propagation_and_fleet_configure_host_relay` | 全平台 | 非局域网下经 `ConfigureHostRelay` / `apply_relay_to_fleet` 实现跨端 Relay 配置下发与连接对齐 |
| `pitfall_05_mission_workspace_parallel_worktree_isolation_and_handle_alias` | Unix | Mission Workspace 并行开发 worktree 自动隔离，以及 `UpdateAgent` 等路径改名后历史 `@handle` 别名解析 |
| `pitfall_06_late_assistant_finalization_cross_turn_dedup_over_ws` | 全平台 | WebSocket 层跨轮次迟到 assistant finalize 消息去重 |
| `pitfall_07_archive_agent_terminates_only_target_shim_pgid_without_signaling_siblings` | Unix | 归档会话终止目标 `orbit shim` / PGID 时仅杀目标进程组，绝不因缺少 `--` 误触发 `kill(-1)` 波及同级会话或无关进程 |
| `pitfall_08_multi_agent_non_interrupting_delivery_and_stall_recovery` | Unix | Antigravity + Codex + Claude 多代理非打断异步投递（`0 session/cancel` + `Queued -> Dispatched -> Settled` FIFO）、纯思考停滞检测（`latest_visible_progress_ms < latest_activity_ms`）+ 保队列打断继续（`interrupt_agent_and_continue`）及人类抢占重排优先顺序 |
| `pitfall_09_antigravity_interrupt_steer_bg_isolation_subagent_order_and_stderr` | Unix | Antigravity 会话标题实时同步（`session_info_update`）、多命令 Shell 与后台任务隔离防劫持、打断/Steer 事务回滚上下文交接 + 原位 `bg_task` 收敛 + 抢占轮次用量补记（`usage_ledger`）、空队列 `InterruptAndDrainQueue` 干净回 `Idle`、原生子代理前后台实时轮询 + 中途取消 + 重启回放 `seq` 保序及致命 `stderr` 错误提示上浮 |
| `pitfall_10_nonblocking_workspace_watcher_and_initializing_cancel` | Unix | 异步剪枝/限流工作区文件监听不阻塞 `CreateAgent` 与同连接 `Ping/Pong`、消除会话循环头阻塞、以及 `opt_*` / `Initializing` 阶段取消链路干净回落到 `Idle` |
| `pitfall_11_antigravity_open_rpc_background_wait_settles_and_wakes_without_stall` | Unix | Antigravity 在 `session/prompt` 持长挂起等待后台定时器期间，已生成回复即时收敛为 `streaming: false` 并转入 `Waiting for 1 timer` 静止态、定时器触发后经同一长连接唤醒续写独立回复并干净回到 `Idle` |
| `pitfall_12_antigravity_event_driven_wakeup_late_reply_and_acp_replay_dedup` | Unix | Antigravity OS 事件驱动（`notify`）监听唤醒：`WAKEUP_IDLE_SETTLE_GRACE` 回落后迟到 `PLANNER_RESPONSE` 零等待自动冲刷恢复、以及新一轮提示词触发 `agy` ACP 重放历史唤醒消息/思考/工具/运行中后台任务的幂等去重与真实回复保留 |
| `pitfall_13_antigravity_watcher_no_deadlock_initializing_reattach_and_archive_ack` | Unix | `AgyBrainWatcher` 并发文件写入与 watch 变更无 AB-BA 死锁、重启重连 `Initializing` 会话恢复 `Idle` 并提示未送达首条消息、以及 `archive_workspace_confirmed` 真实 Ack 与错误透传 |
| `pitfall_14_cross_provider_bg_wait_synthetic_plan_gate_and_permission_steer` | Unix | 跨 Provider 交互语义对齐：Claude `bgwait_*` 后台任务等待态 Stage 持久展示、Codex 合成计划审批门（`plan_approval`）排队队列冲刷零死锁、以及待审批门期间人类 Steer 走 Option A 无损排队不丢失 |
| `pitfall_15_stale_cursor_subscribe_timeline_tail_jumps_and_pages_backward` | 全平台 | 客户端持过期游标重连订阅长会话时 `SubscribeTimeline` 按尾预算直跳最新页而非 `O(N)` 全量追帧，并与 `FetchTimelineBefore` 向前分页衔接不丢段 |
| `pitfall_16_daemon_restart_clears_wedged_awaiting_permission_shim_and_preserves_siblings` | Unix | Daemon 热升级重启时仅终止卡在 `AwaitingPermission` 无法应答的 `shim`、结算时间线未决审批并清零 `Personal Agent` `needs_you` 角标、后续发消息无损续跑，同时保持同机健康 `Idle` 兄弟 `shim` 进程原 PID 无损重连 |
| `pitfall_17_shared_devbox_mesh_isolation_and_token_revocation` | Unix | 共享宿主多用户 Mesh 隔离与 Scoped Token 吊销实时断连 |
| `pitfall_18_antigravity_bg_still_running_notification_preserves_bg_wait` | Unix | Antigravity 后台命令触发 `NotificationTimeoutSeconds`（`Background command is still running...`）时保留运行态，回复即时收敛 `streaming: false` 并二次回落 `Waiting for 1 background task`，直到真正结束后转 `Idle` |
| `pitfall_19_archive_while_spawning_no_ghost_subagent_and_no_close_echo` | Unix | 父会话归档/终止子代理静音撤销完成订阅（0 `"was closed"` 回声）、队列阻塞中的跨代理 `AgentMessage` 不打断 `ToolCall` 同源 `call_id` 合并，且仅在等定时器的父会话自动结算无绑定幽灵子代理 |
| `pitfall_20_message_peer_no_orphan_sub_no_cycle_deadlock_and_no_false_working` | Unix | `message_peer` 默认 `notify_on_finish=false`、重复注册同 `(caller, child, host)` 原子替换杜绝 SQLite 孤儿僵尸订阅行、双向 `A <-> B` 订阅及 `orbit_agent(wait)` 零环形死锁、独立兄弟会话订阅不令已 `Idle` 发信方虚假显示 working 转圈，同时保持归属隐藏子代理的 `has_pending_async_work` 联动 |
| `pitfall_21_session_state_ssot_no_phantom_resurrection_self_heal_and_silent_thinking` | Unix | 跨轮 `schedule` 后台工具完结转 `Idle` 经 Daemon 热重启永不复活为假 `Running`、旧版遗留同 `source_shim_seq` 假 `Running` 污染在冷重附时满足 5 条件自动自愈回 `Idle`、零输出帧的真实静默长考轮跨重启保持 `Running` 与 `foreground_started_at_ms` 并在放行后完整收尾、以及点击 Stop 可靠结算回 `Idle` |
| `pitfall_22_activity_state_machine_schedule_hijack_and_native_subagent_wait` | Unix | 正交活动状态机全栈回归：失败短定时器（30s）后挂起 40m 看门狗绝不劫持失败调用，直接转入 `AgentStatus::Waiting` / `WaitingForTimer` 并即时放行并发 Peer 消息；原生 `invoke_subagent` 等待准确投影为 `WaitingForSubagent`（`is_background_waiting == false`、零伪造后台任务卡）且即时响应并发消息；真实思考阶段准确广播 `activity_state=Thinking` + `foreground_phase=Thinking` 并在结束后干净回落 `Idle` |

`crates/orbit-cli/tests/e2e_orchestration.rs` 同时覆盖 Barrier-First 多代理量化基准与高压混沌场景：
- **`scenario_14_multi_agent_barrier_vs_async_quantitative_benchmark`**：在同一 4 并行子代理 + 追问汇总负载下对比传统异步唤醒与 Barrier-First（`create_agent(notify_on_finish=false)` + `orbit_agent(action="wait")` + `send_agent_prompt(wait=true)`），量化校验主会话 LLM 唤醒轮次、`AgentMessage` 打断次数、端到端耗时、0 幽灵子代理与 0 悬挂订阅。
- **`scenario_15_multi_agent_violence_stress_test`**：并发压测 16 个两级嵌套子代理/协调器、快速/慢速/报错/等待中归档混合结果、`break_on_permission` 审批断点续等、超时后切 `wait_mode="any"` 再排空、5 轮高速往返 `send_agent_prompt(wait=true)`、跨主机 Fleet Mesh `wait=true`，以及全链路 SQLite 与 `orbit-client-core` Stage 折叠审计。
- **`scenario_16_subagent_lifecycle_admission_depth_and_remote_kill`**：验证 `close_idle_runtime` 完整保留 `AgentStatus::Idle`（`Finished`）、`max_concurrent_subagents = 2` 下两级嵌套协调器 `wait` 零死锁、`max_subagent_depth = 2` 拒绝第 3 层递归、`orbit_agent(action="wait", wait_mode="all", break_on_error=true)` 遇错提前返回，以及跨主机 `orbit_agent(action="kill")` 经 `WireMessage::KillAgent` 收敛为 `Closed` 且保留远端会话历史。

> **编写规则**：凡修复涉及消息流转、分端状态同步、Relay 建连或并行协作的生产 Bug，必须在同一 PR 中新增最小复现回归用例。

---

`cargo test -p orbit-cli --test e2e_voice` 使用临时目录和已配对的 Daemon 验证语音配置持久化、CLI WAV 转写、客户端回退与缺失授权请求的拒绝。模型完整性与兼容音频端点测试使用本地数据和回环服务。

## 3. Desktop Chrome Runtime Smoke & iOS Chaos Perf UI 套件

[`apps/desktop/scripts/smoke-render.mjs`](../../apps/desktop/scripts/smoke-render.mjs) 启动真实静态资源服务器与无头 Chrome CDP，校验 0 console/pageerror 与非空 UI 渲染，当前固定验证 5 个场景：

1. `bare-browser-empty-host`
2. `mocked-tauri-active-session`
3. `mocked-tauri-paginated-large-session`（模拟 `total_turn_count: 120` 仅下发尾部 3 轮窗口 `turn_index` 117..119 的分页大图渲染）
4. `mocked-tauri-local-settings`（全窗布局、键盘搜索与重置、抽屉关闭、草稿和焦点恢复）
5. `mocked-tauri-multi-host-settings`（主机切换保留当前设置页、MCP 配置按主机隔离）

### iOS Chaos Perf & Ghosting UI Suite（`OrbitMobileChaosUITests`）

[`apps/ios/UITests/OrbitMobileChaosUITests.swift`](../../apps/ios/UITests/OrbitMobileChaosUITests.swift) 通过独立 Scheme `OrbitMobileChaosUITests` 针对长会话加载、高速切换、暴力纵横滚动、`Load earlier turns` 锚点固定、25Hz 实时流式锁屏、键盘弹出/收起残影与冻屏、以及抽屉/设置表单切换做高压 UI 回归：

- `#if DEBUG` 下内置 `OrbitPerfProbe`（main-queue watchdog + `CADisplayLink` + FFI 埋点）与调试启动参数 `-orbitResetData`、`-orbitPairUri <uri>`、`-orbitSelectAgent <id>`、`-orbitPerfProbe <jsonl>`。
- 设置环境变量 `TEST_RUNNER_ORBIT_STRICT_GATES=1` 时启用硬门禁：要求 `main_thread_ffi == 0`、`steady_state_hangs (>= 250ms) == 0`、`in_flight_stalls (>= 500ms) == 0`、`freezes (>= 1000ms) == 0`、Composer 收起零位移零假死，以及滚动位置/抽屉手势严格隔离。

---

## 4. 修改 CI Job 时的 Ruleset 锁步要求

**硬性禁止**在未同步更新 GitHub Branch Ruleset 的情况下修改或删除 `ci.yml` 中的任何必填 Check 名称！
若需增删或重命名 `rust-quality-and-unit`、`e2e-regression-matrix` 标签或 `desktop-frontend-build`，**必须在同一 PR 合入前后同步调整 GitHub Ruleset `protect-main-and-master`（ID `27444583`）的 `required_status_checks`**，否则所有 PR 将被永久挂起。

### HarmonyOS PR 验证

Rust 质量任务通过 `bash scripts/check-ohos-dts-sync.sh --print-count` 核对 N-API 声明。脚本先读 crate 根文件，再按路径字典序读取 `src/napi/**/*.rs`。同一类重名或签名漂移会导致失败。修改导出后使用 `--write` 重新生成声明。

[HarmonyOS PR Build](../../.github/workflows/harmony-ci.yml)（Job `harmony-build`）在鸿蒙相关 PR 上依次执行：N-API 声明同步（`bash scripts/check-ohos-dts-sync.sh --print-count`，当前基线 **303** 导出）、Rust DTO fixture 可再生性（`export_dto_fixtures --check`）与 ArkTS 契约比对（`node scripts/check-harmony-dto-contract.mjs`，**29** 份 fixture 覆盖 **28** 个接口）、三项 HarmonyOS 资源与文案门禁（均运行于 Node 24）及 500 帧宿主回放测试（`cargo test -p orbit-ffi-ohos --features perf-hooks --test stage_replay`），随后交叉编译 `x86_64` `.so` 并组装 unsigned debug HAP（`entry@default`）。工具链沿用 Release 的 Temurin 17 与 API 26（26.0.0.821），关闭 SDK 缓存。该任务独立显示结果，稳定运行两周后再评估纳入 Ruleset。

### 任务路由与多账号切换端到端验证

- **Daemon ↔ Client E2E（`crates/orbit-cli/tests/e2e_routing_and_failover.rs`）**：纳入 `ci.yml` 的 `Orchestration & Fleet Mesh`（`orchestration`）矩阵分片执行，端到端覆盖 10 角色任务路由解析与自定义回退、每 Provider 至多 3 个单调账号槽（含 Antigravity OAuth 诚实能力拒绝）、以及同 `agent_id` Codex `slot_1 -> slot_3` Tier-1 热切换（保留并发同槽 sibling 会话、插入分界线、重放被阻塞 Prompt 与 `DeliveryUncertain` 恢复）。

- **`node scripts/gen-harmony-strings.mjs --check`**：以 `apps/desktop/src/lib/i18n/locales/{en,zh-CN,ja}.ts`、`apps/harmony/i18n-keys.txt`（桌面 key 白名单）与 `apps/harmony/i18n-harmony-only.json`（鸿蒙独有文案）为输入，在内存中重新生成 `resources/{base,zh_CN,ja_JP}/element/string.json` 并逐字节比对，防止三语资源漂移或 key 冲突。
- **`bash scripts/check-harmony-i18n.sh`**：校验三套 `string.json` 的 key 集合、每个槽位的占位符类型与出现次数（拦截混用、空槽与同槽冲突）、禁用术语（如旧“个人路由/机群网/Personal Router/Hermes/パーソナルルーター”），并对渐进式覆盖清单（已涵盖 `shell/`、`personal-agent/`、`settings/`、核心面板与模态组件）执行单行及跨行裸英文扫描（支持 `--all` 扫描全仓）。
- **`node scripts/gen-harmony-avatars.mjs --check`**：直接通过 Node 24 原生 TS 剥离导入 `apps/desktop/src/lib/subagent-avatar.ts` 的 `SUBAGENT_AVATAR_ROSTER`，在内存中校验 24 个无背景静态 SVG（`orbit_avatar_*.svg`）、浅/深色 `color.json` 背景色条目与 `OrbitAvatarRoster.ets` 是否与桌面端保持逐项一致。
- **Mate80 真机烟测与 Hypium 真机门槛**：合入或发版前在 Mate80（HarmonyOS 7+ API 26）连接 `hdc` 后，分别以两条独立非增量命令编译 `entry@default` 与 `entry@ohosTest` Debug HAP（`hvigorw assembleHap --mode module -p module=entry@default -p product=default -p buildMode=debug --no-daemon --no-incremental` 与 `hvigorw assembleHap --mode module -p module=entry@ohosTest -p product=default -p buildMode=debug --no-daemon --no-incremental`），执行 `hdc shell aa test -b dev.orbit.harmony -m entry_test -s unittest OpenHarmonyTestRunner` 跑通全套 Hypium 测试（`OrbitSmoke` / `OrbitStatePr1` / `OrbitPr2` / `OrbitPr4` / `OrbitPr5` / `OrbitPr6`），并通过 `./apps/harmony/scripts/smoke.sh` 与 `./apps/harmony/scripts/perf/run-stream-replay.sh` 核验冷启动布局、流式帧率、深浅色切换与 0 崩溃日志。

本机双 ABI 构建使用 `bash apps/harmony/scripts/build-rust-ohos.sh`。该脚本与 Swift/Kotlin 绑定检查 `bash scripts/sync-bindings.sh --check` 均支持 `CARGO_TARGET_DIR`。绑定检查生成到临时目录并使用 Node 逐字节比对两端生成树（不受 DevEco `toolchains/diff` 路径遮蔽影响）。

[Orbit Patrol’s opt-in workflow](../../.github/workflows/orbit-pr-review.yml.example) runs on read-only pull request events. It builds the reviewer at the trusted base SHA and reads the fork head as Git objects. Download the JSON report from the run artifacts.

The bilingual showcase and documentation site (`apps/docs`, Astro Starlight + Pagefind) can be deployed to GitHub Pages manually via `workflow_dispatch` in [`.github/workflows/docs-pages.yml`](../../.github/workflows/docs-pages.yml) (re-enable `push: branches: [main]` once GitHub Pages Actions deployment is enabled in repository Settings). Every PR still validates both the interactive embedded desktop demo (`apps/desktop/scripts/build-docs-demo.mjs`) and the Astro Starlight site build inside `ci.yml` (`desktop-frontend-build`), and `docs-pages.yml` resolves `ORBIT_DOCS_SITE` and `ORBIT_DOCS_BASE` from `actions/configure-pages@v5`.
