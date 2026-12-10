# 测试策略、E2E 回归门禁与 CI/Release 并行矩阵

本文档说明 Orbit 的本地测试体系、端到端踩坑回归套件（E2E）、Headless Chrome 运行时烟测与 CI/Release 工作流规范。

---

## 1. CI 与 Release 并行流水线结构

为兼顾高覆盖度与短执行时长，[`.github/workflows/ci.yml`](../../.github/workflows/ci.yml) 与 [`.github/workflows/release.yml`](../../.github/workflows/release.yml) 将全量 Rust 校验拆为**单元测试**与 **4 个并行 E2E 分片**：

1. **`rust-quality-and-unit`**（`Rust Format, Clippy & Unit Tests`）：
   - `deploy/install.sh` / `deploy/install-desktop-linux.sh` Shell 语法检查（`bash -n` & `sh -n`）
   - 文档索引与体积防膨胀检查（`bash scripts/check-docs-index.sh`）
   - Workspace 与 `apps/desktop/src-tauri` 格式检查（`cargo fmt --all -- --check`）
   - 严格静态检查（`cargo clippy --workspace --all-targets -- -D warnings`）
   - WASM ViewModel 编译校验（`cargo check -p orbit-client-wasm --target wasm32-unknown-unknown`）
   - 单元测试与二进制内部测试（`cargo test --workspace --lib --bins`）
2. **`e2e-regression-matrix`**（4 分片并发执行，共享 `Swatinem/rust-cache@v2` `shared-key: "orbit-rust-e2e"`，固定使用 `TMPDIR=/tmp ... -- --test-threads=4`）：
   - `Pitfall Regressions`：`-p orbit-cli --test e2e_pitfall_regressions`
   - `Relay E2EE & Isolation`：`-p orbit-cli --test e2e_relay_and_pty --test e2e_multi_user_isolation --test e2e_browser_noise`
   - `Orchestration & Fleet Mesh`：`-p orbit-cli --test e2e_orchestration --test e2e_scoped_mesh --test e2e_voice`
     此分片同时验证多用户共享宿主的 Mesh 隔离/Scoped Token 安全边界、插件安装/启停/调用/条件 MCP 目录以及本地离线语音控制面端到端流程。
   - `Workspace Sync & Worktree`：`-p orbit-cli --test e2e_workspace_sync_and_worktree`
3. **跨端构建与烟测任务**：
   - `desktop-frontend-build`（`Desktop Frontend Typecheck & Build`）：Node unit tests + `npm run build` + `npm run test:smoke` + `apps/docs` Astro Starlight 双语文档站构建校验
   - `tauri-rust-check`（macOS）：Tauri crate fmt / clippy / tests
   - `windows-rust-and-desktop-check`（Windows）：`cargo build -p orbit-cli --bin orbit` + `cargo test --workspace -- --skip live_devbox_ssh_one_click_e2e` + Desktop check
   - `ios-build-and-simulator-smoke`（macOS）：XCFramework + `xcodegen` + 并行唤醒模拟器与单遍 Simulator `xcodebuild test` + Launch 截图烟测
   - Android UniFFI & Debug APK build（含 `testDebugUnitTest` + `lintDebug` + `assembleDebug`）

In Release ([`release.yml`](../../.github/workflows/release.yml)) 与 TestFlight ([`testflight.yml`](../../.github/workflows/testflight.yml))：

- **全量门禁后置并行**：`release.yml` 中所有跨平台构建任务（Linux/macOS/Windows CLI、`*-desktop-bin` 桌面二进制、Android、iOS、HarmonyOS）与 `rust-quality-and-unit`、`e2e-regression-matrix`、`desktop-frontend-quality` 从 `t = 0` **并发启动**，由最终的 `publish-github-release` 通过 `needs:` 统一拦截——任何质量、E2E 或前端烟测失败均不会创建 GitHub Release。
- **CLI 与桌面二进制并行编译 + 纯打包拆分（`--no-bundle` / `tauri bundle`）**：
  - Windows 与 macOS 将 CLI（`orbit-cli`）与 Desktop（`tauri build --no-bundle`）拆到两个独立 Runner 从 `t = 0` 并行冷编，完成后分别流转给轻量的 `tauri bundle`（Windows MSI/NSIS、macOS `.app`/`.dmg` + 公证签名）Job 组装最终安装包。
  - Linux 桌面端（`x64` / `arm64`）直接复用 `build-host-binaries` 编出的零依赖 musl 静态 `orbit-cli` 作为 sidecar，消除两次重复冷编后再执行 `tauri bundle --bundles deb`。
  - `publish-github-release` 在计算 `SHA256SUMS.txt` 前清理 `_internal-*` 中间产物，确保公开发布资产清单纯净。
- **轻量 UniFFI Bindgen 与 Release 精简切片**：独立 `crates/orbit-uniffi-bindgen` 负责生成 Swift/Kotlin 绑定，避免移动构建时重编宿主 debug `orbit-ffi-uniffi`；`release.yml` 与 `testflight.yml` 通过 `./apps/ios/scripts/build-rust-xcframework.sh --device-only` 仅构建真机 `aarch64-apple-ios` 切片，Android Release 通过 `./apps/android/scripts/build-rust-android.sh --arm64-only` 搭配 `-PorbitAndroidAbis=arm64-v8a` 仅打 `arm64-v8a` 真机 APK（`ci.yml` 仍保留 iOS Simulator 与 Android 双 ABI 检查）。
- **TestFlight Ubuntu 凭据预检**：`testflight.yml` 先在 `ubuntu-latest` 执行 `check-credentials`，缺失 Apple Secrets 时直接跳过，避免空占 `macos-latest` 队列。
- **统一编译并发与精准缓存治理**：CI/Release/TestFlight 统一设置 `CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16`（保留 `lto = "thin"`）；仅在 `ci.yml` 与 `release.yml` Profile 匹配的 Rust Job 保留 `Swatinem/rust-cache@v2`（限定 `save-if: ${{ github.ref == 'refs/heads/main' }}`），移除独立 Release/Desktop Job 中跨工作区命中率极低（~1.5%）的本地磁盘 `sccache` 与无效 `rust-cache` 恢复，并在 `build-harmony-hap` 将 `ErBWs/setup-ohos@v2` 设为 `cache: false`，防止每次 `v*` Tag 写入 4.1 GiB SDK 缓存把 `main` Rust 缓存挤出 10 GB 配额。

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

[HarmonyOS PR Build](../../.github/workflows/harmony-ci.yml)（Job `harmony-build`）在鸿蒙相关 PR 上依次执行：N-API 声明同步（`bash scripts/check-ohos-dts-sync.sh --print-count`，当前基线 **305** 导出）、Rust DTO fixture 可再生性（`export_dto_fixtures --check`）与 ArkTS 契约比对（`node scripts/check-harmony-dto-contract.mjs`，**29** 份 fixture 覆盖 **28** 个接口）、三项 HarmonyOS 资源与文案门禁（均运行于 Node 24）及 500 帧宿主回放测试（`cargo test -p orbit-ffi-ohos --features perf-hooks --test stage_replay`），随后交叉编译 `x86_64` `.so` 并组装 unsigned debug HAP（`entry@default`）。工具链沿用 Release 的 Temurin 17 与 API 26（26.0.0.821），关闭 SDK 缓存。该任务独立显示结果，稳定运行两周后再评估纳入 Ruleset。

### 任务路由、QA 契约与多账号切换端到端验证

- **QA 裁决对抗基准（10 缺陷 + 10 干净用例）**：`crates/orbit-daemon/src/qa_verifier.rs` 单元测试对空检查列表、虚构产物 ID、越权自称模式、未归因失败、过期修订、自检 recall 跌破 `0.60`、必填命令非零退出与超预算等 10 类对抗缺陷与 10 类干净场景执行零容忍断言。
- **Daemon ↔ Client E2E（`crates/orbit-cli/tests/e2e_routing_and_failover.rs`）**：纳入 `ci.yml` 的 `Orchestration & Fleet Mesh`（`orchestration`）矩阵分片执行，端到端覆盖 10 角色任务路由解析与自定义回退、沙箱 QA 实命令执行与修改后 `Stale` 失效、每 Provider 至多 3 个单调账号槽（含 Antigravity OAuth 诚实能力拒绝）、以及同 `agent_id` Codex `slot_1 -> slot_3` Tier-1 热切换（保留并发同槽 sibling 会话、插入分界线、重放被阻塞 Prompt 与 `DeliveryUncertain` 恢复）。

- **`node scripts/gen-harmony-strings.mjs --check`**：以 `apps/desktop/src/lib/i18n/locales/{en,zh-CN,ja}.ts`、`apps/harmony/i18n-keys.txt`（桌面 key 白名单）与 `apps/harmony/i18n-harmony-only.json`（鸿蒙独有文案）为输入，在内存中重新生成 `resources/{base,zh_CN,ja_JP}/element/string.json` 并逐字节比对，防止三语资源漂移或 key 冲突。
- **`bash scripts/check-harmony-i18n.sh`**：校验三套 `string.json` 的 key 集合、每个槽位的占位符类型与出现次数（拦截混用、空槽与同槽冲突）、禁用术语（如旧“个人路由/机群网/Personal Router/Hermes/パーソナルルーター”），并对渐进式覆盖清单（已涵盖 `shell/`、`personal-agent/`、`settings/`、核心面板与模态组件）执行单行及跨行裸英文扫描（支持 `--all` 扫描全仓）。
- **`node scripts/gen-harmony-avatars.mjs --check`**：直接通过 Node 24 原生 TS 剥离导入 `apps/desktop/src/lib/subagent-avatar.ts` 的 `SUBAGENT_AVATAR_ROSTER`，在内存中校验 24 个无背景静态 SVG（`orbit_avatar_*.svg`）、浅/深色 `color.json` 背景色条目与 `OrbitAvatarRoster.ets` 是否与桌面端保持逐项一致。
- **Mate80 真机烟测与 Hypium 真机门槛**：合入或发版前在 Mate80（HarmonyOS 7+ API 26）连接 `hdc` 后，分别以两条独立非增量命令编译 `entry@default` 与 `entry@ohosTest` Debug HAP（`hvigorw assembleHap --mode module -p module=entry@default -p product=default -p buildMode=debug --no-daemon --no-incremental` 与 `hvigorw assembleHap --mode module -p module=entry@ohosTest -p product=default -p buildMode=debug --no-daemon --no-incremental`），执行 `hdc shell aa test -b dev.orbit.harmony -m entry_test -s unittest OpenHarmonyTestRunner` 跑通全套 Hypium 测试（`OrbitSmoke` / `OrbitStatePr1` / `OrbitPr2` / `OrbitPr4` / `OrbitPr5` / `OrbitPr6`），并通过 `./apps/harmony/scripts/smoke.sh` 与 `./apps/harmony/scripts/perf/run-stream-replay.sh` 核验冷启动布局、流式帧率、深浅色切换与 0 崩溃日志。

本机双 ABI 构建使用 `bash apps/harmony/scripts/build-rust-ohos.sh`。该脚本与 Swift/Kotlin 绑定检查 `bash scripts/sync-bindings.sh --check` 均支持 `CARGO_TARGET_DIR`。绑定检查生成到临时目录并使用 Node 逐字节比对两端生成树（不受 DevEco `toolchains/diff` 路径遮蔽影响）。

[Orbit Patrol’s opt-in workflow](../../.github/workflows/orbit-pr-review.yml.example) runs on read-only pull request events. It builds the reviewer at the trusted base SHA and reads the fork head as Git objects. Download the JSON report from the run artifacts.

The bilingual showcase and documentation site (`apps/docs`, Astro Starlight + Pagefind) is automatically deployed to GitHub Pages via [`.github/workflows/docs-pages.yml`](../../.github/workflows/docs-pages.yml) on `main` pushes touching `apps/docs/**` or `apps/desktop/**` (or via manual `workflow_dispatch`). Before building Astro, both `ci.yml` (`desktop-frontend-build`) and `docs-pages.yml` compile the interactive embedded desktop demo (`apps/desktop/scripts/build-docs-demo.mjs`) into `apps/docs/public/desktop-demo/`, and `docs-pages.yml` resolves `ORBIT_DOCS_SITE` and `ORBIT_DOCS_BASE` from `actions/configure-pages@v5` so it works cleanly under both `/orbit/` and any future root custom domain.
