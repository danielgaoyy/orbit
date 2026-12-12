# Mission Workspace 并行协作、Worktree 隔离与 Handle 别名架构

本文档定义多 Agent 在同一 Mission Workspace 内安全并发修改代码的工程约束。涉及协作看板、Worktree 隔离、Peer 通讯与定时器改动的 PR 必须遵守下列不变量。

---

## 1. 并行优先（Parallel-First）与 Worktree 自动隔离

- **禁止无故阻塞**：当多个 Peer 被分配同一项目内不同职责时，应基于同一基线尽早分化独立 `git worktree` 并行推进，而非串行排队等他人结束，也不得在同一检出目录直接混改彼此的未提交文件。
- **Worktree 隔离标签**：在精编 Mission Workspace 中通过 `orbit_agent(action="fork", worktree=true)` 分叉出的新成员应保留在同一个 `workspace_id` 下继续协同，并在 `labels` 中携带 `orbit.worktree_branch` 与 `orbit.worktree_source_cwd`（通过 `resolve_git_main_checkout_root` 规范化主仓库根目录以支持嵌套 worktree 分叉），发出 `PeerJoined` 事件（实现位于 `crates/orbit-daemon/src/manager.rs`、`tools.rs`、`mcp.rs`）。
- **双向 Handoff**：工作树修改完成后，通过 `worktree_handoff.rs` 提供的安全备份 ref 与冲突感知策略（`apply` / `move` / `dry_run`）合并回目标本地工作区；`PreviewWorktreeHandoff` / `ExecuteWorktreeHandoff` 支持传入 `source_agent_id` 以精确绑定源 Peer 的隔离工作树。

---

## 2. 共享看板 `BOARD.md`、双向目标同步与阶段重置（`reset_board`）

- 每个 Mission Workspace 维护共享 `BOARD.md`（由 `crates/orbit-daemon/src/workspace_board.rs` 与 `crates/orbit-store/src/workspace_sync.rs` 管理）。
- **分节局部更新 + 乐观并发控制**：修改特定 `## Section` 时应传入 `section` 与 `expected_revision`，通过 Compare-And-Swap（CAS）避免并发全量覆盖他人刚写入的决策与进展。
- **`mission_goal` 与 `## Goal` 原子双向同步**：`update_workspace_goal_and_board` 与 `upsert_workspace_board_with_cas` 在同一 SQLite 事务内保持 `workspaces.mission_goal` 与 `BOARD.md` 中 `## Goal` 的一致性，避免创建期目标锁定。
- **长期复用阶段重置（`reset_board` + `BOARD.history.md`）**：长期复用的 Workspace 可通过 `orbit_workspace(action="reset_board")` 或 `WireMessage::ResetWorkspaceBoard` 开启新阶段——若旧看板包含实质笔记，先追加备份至 `$ORBIT_HOME/workspaces/<ws_id>/BOARD.history.md`，再写入干净的 `BOARD.md`（新目标 + 可选保留约定）并推进 `workspaces.board_reset_seq` 文件编辑/冲突水位线，**同时保持左侧边栏中的历史会话完全不变**。
- **冲突雷达闭环自消解（Conflict Radar Self-Resolution）**：
  - 协议新增 `WorkspaceEventKind::ConflictResolved` 与 `WireMessage::ResolveWorkspaceConflict`；全仓通过 `orbit_protocol::compute_active_workspace_conflicts`（顺序无关 SSOT）计算未解冲突：支持按文件或全工作区消解，消解后若同一文件再发新一轮冲突预警仍可重新浮出；全员 Idle 超过 30 分钟（`WORKSPACE_CONFLICT_IDLE_DECAY_MS`）自动自然衰减。
  - **Agent 自治闭环**：Agent 解决冲突后可直接调用 `orbit_workspace(action="resolve_conflict", file_path?, resolution?)`（Guardian Tier-1 自动放行），同步清除冷却缓存与 `roster_state` 并在 SQLite `recent_workspace_file_editors` 建立水位线，防止单方后续二次编辑误触发假冲突；冲突预警 Steer 提示与 `<orbit-workspace>` 注入均引导自消解并过滤已消解冲突，`workspace_peers` 同步返回 `active_conflicts`。
  - **自动与人工消解**：干净的 `execute_worktree_handoff`（无 `--3way` 冲突）、归档/终止/移出导致冲突检出目录仅剩 ≤ 1 个活跃 Peer 时自动触发 `auto_resolve_stale_workspace_conflicts`；Desktop / Web / iOS / Android / HarmonyOS 均提供一键按文件或全部消解按钮。
  - **Windows 路径归一**：Rust Daemon / Store / Hooks 与五端 UI 统一剥离 `\\?\` / `\\?\UNC\`、将 `\` 转为 `/` 后再剥离 `./`，并在 Windows 盘符/UNC 路径上执行大小写不敏感比对。

---

## 3. `@handle` 重命名历史别名解析（Historical Handle Alias）

Mission Workspace 中会话标题与 `@handle` 会根据进展自动或手动更新，**严禁改名后导致旧消息、旧路由或旧定时器的 `@old-handle` 查找失败**：

1. **原子持久化别名表**：
   - `crates/orbit-store/src/workspace_sync.rs` 中的 `set_agent_handle`、`set_agent_semantic_identity_with_options` 与 `crates/orbit-store/src/orchestration.rs` 中的 `update_agent_fields`（对应 `WireMessage::UpdateAgent`、`OrbitAppCore::update_agent_with_handle`、`orbit_agent(action="update")` MCP 调用）在替换 `handle` 时，**必须**在同一 SQLite 事务中调用 `record_previous_handle_alias` 把非空旧 handle 追加入 `labels["orbit.handle_aliases"]`。
2. **全链路别名解析**：
   - Peer 解析函数与 `ConditionalTimerEngine`（`crates/orbit-daemon/src/timers.rs` 的 `sender:<handle>`）必须同时匹配当前 `handle` 与 `orbit.handle_aliases`。

---

## 4. Peer 通信与防反复唤醒原则

- 向同工作区伙伴发消息时，`message_peer` 默认 `notify_on_finish = false`（避免普通交接/同步触发无穷唤醒回声链）；仅在确需等待对方完成后异步唤醒时显式传入 `notify_on_finish = true`，且独立可见兄弟会话的完成订阅不会把已 `Idle` 的发信方渲染为 working 转圈。
- **非打断默认排队（Non-Interrupting Async Delivery）**：`message_peer`、`send_agent_prompt` 与带 `ORBIT_AGENT_ID` 的 `orbit send` 在未显式传入 `active_turn_behavior` 时**一律默认使用 `queue`**；持久化完成唤醒（`finish_subscriptions.rs`）同样以 `Queue` 合批投递并仅在入队时记录 `Enqueued ... notification`（绝不提前宣称 `Delivered`，也不将消息正文写入日志），绝不自动取消父 Agent 正在进行的思考或工具回合。
- **必跑验证**：改动上述任何模块必跑 `pitfall_05`、`pitfall_08`、`pitfall_20`（`e2e_pitfall_regressions`）及 `e2e_workspace_sync_and_worktree`、`e2e_orchestration`。

---

## 5. 会话主权分层（`SessionTier`）与 Personal Router（常驻分工师）

- **严格会话主权（Zero Surprise Sidebar Threads）**：`SessionTier`（`orbit-protocol/src/router.rs`，持久化于 `labels["orbit.session_tier"]`）将所有会话划分为 `Conversation`、`Subagent`、`PersonalRouter`、`Automation`。**仅人类与 `PersonalRouter` 可创建侧边栏可见的 `Conversation`**；普通 `Conversation` 或 `Subagent` 通过 `create_agent`、`spawn_workspace_peer`、`orbit_agent(action="fork")` 或 `orbit run` 派生的本机/跨主机子会话一律锁定为 `SessionTier::Subagent`，在侧边栏、全局总控台与自动归类中严格隐藏（跨主机/多级子代理待审批时将审批徽章冒泡至根 `Conversation`）；归档父会话时绝不自动调用 `detach_agent` 将子代理提升为顶层会话（仅用户显式执行 `DetachAgent` 时才提升为 `Conversation`）。
- **`routed_by` 与手动收回会话（Manual Reclaim Only）**：`PersonalRouter` 通过 `dispatch_conversation`（或 `create_agent`）派发的本机/远端会话统一标记 `labels["orbit.routed_by_agent"]`（`parent_agent_id = None`，`SessionTier::Conversation`），确保本机与远端派单一致显示在侧边栏并支持 `finish_subscriptions` 与 Tier-2 预审归属校验。已完成会话仅在用户发出明确指令或点击 UI「收回 / Reclaim」按钮（`reclaim_conversation` / `WireMessage::HarvestConversation`）时才提炼结论归档，禁止分工师擅自自动归档。
- **一等公民角色与持久化 Router 宪法**：`AgentRole::PersonalRouter` 允许用户在多主机 Fleet 中显式选择任意在线主机作为全局唯一主分工师（持久化于 `primary_router_selection` 并自动同步全网 `ConnectedHostsManager`）。启动时必须预先注入角色标签并通过 `SessionLaunchConfig.system_prompt_append` 跨回合持久挂载精炼分工师宪法：保留原生只读侦察/技能能力以精准拆解任务，禁止直接修改业务仓库代码或调用 Harness 黑盒内部子代理，强制使用高信噪比短回复汇报路由坐标。
- **跨主机项目 + Workspace 目标全景地图（Fleet Atlas）**：`PersonalRouterManager`（`crates/orbit-daemon/src/personal_router.rs`）聚合全部在线远端主机的能力摘要、项目、精编 Workspace（含 `mission_goal`）与活跃 `Conversation` 注入 `<orbit-fleet-state>` / `<orbit-fleet-delta>`，配合 `orbit_control(action="list_projects" | "inspect_project_context")` 实现零盲区跨设备精准派单。
- **后台定时器（Timer）空闲可对话不变量**：仅持有关闭后待触发定时器（`schedule` / `orbit_timer` / `AgentStatus::Waiting { waiting_on: { timers > 0 } }` → `AgentActivityState::WaitingForTimer`）的会话与子代理保持前台空闲可随时继续对话（`is_running == false`，`is_foreground_running == false`，`has_background_tasks == false`，`has_armed_timers == true`），禁止在对话输入框、Stage 尾部或侧边栏显示阻塞性停止按钮、思考中计时或旋转加载圈。
- **三级风控与飞书双向闭环**：Tier-1 低危由 `GuardianManager`（需底层认证就绪，且默认放行只读 Orbit MCP / 看板工具）自动放行；Tier-2 中危可由分工师结合上下文预审（严格校验目标会话归属当前分工师 `parent_agent_id` 或 `orbit.routed_by_agent`）；Tier-3 高危（`High` / `Critical`）在协议层硬禁止分工师自动放行并剥离 `allow_always`，强制交由人类在原生端或飞书交互卡片拍板。飞书通道支持 `ImRoutingMode::PersonalRouter` 直接路由至唯一常驻分工师会话。

## 5. Barrier-First 子代理编排与非侵入对话边界

- **同步 Barrier 等待原语（`orbit_agent(action="wait")` + 内联 `wait=true`）**：
  - `orbit_agent(action="wait" | "await", agent_ids, wait_mode="all" | "any", timeout_seconds=1..=1800, break_on_permission=true, break_on_error=false, suppress_finish_notifications=true, max_response_chars=200..=16000)` 允许主控会话在单轮次内同步等待单个、扇出并行或跨主机的子代理收敛；默认保持即时逐个异步完成通知（不引入隐式全批抑制，避免慢尾阻塞与早错信号延迟），需要 fail-fast 语义的调用方可显式传入 `break_on_error=true`（触发时返回 `broken_on_error: true, completed: false`）。`create_agent`、`send_agent_prompt` 与 `spawn_workspace_peer` 同步暴露内联 `wait=true` 参数。
  - **零虚晃轮次（`min_settled_seq` + `flush_recipient`）与无死锁深度/并发守卫**：`send_agent_prompt(wait=true)` 在投递前捕获目标当前 `latest_seq` 基线（含跨主机 RPC 预取），本地调用即时冲刷接收者队列并要求新轮次真正执行完结后才返回；超时且调用方未显式禁用 `notify_on_finish` 时自动回退注册异步完成订阅，保证不丢尾通知。嵌套子代理等待自动通过 `SubagentScheduler::suspend_for_wait` 临时让渡并发槽位；`create_agent` / `spawn_workspace_peer` 对非顶层调用强制校验 `OrchestrationConfig.max_subagent_depth`（默认 `4`，`0`=不限），超限时以 `subagent_depth_limit_exceeded` 拒绝递归风暴。
  - **审批断点（`break_on_permission`）与 Guardian Tier-1 自动放行**：目标子代理进入 `AwaitingPermission` 时立即中断等待（即便是 `wait_mode="all"`）并携 `pending_permissions` 返回，避免主从死锁；`GuardianManager` 在无敏感凭证引用前提下对 `orbit_agent(list|status|activity|wait|await)` Tier-1 自动放行。`orbit mcp` stdio 桥接 HTTP 超时提升至 `1920s` 以覆盖 `1800s` 最大等待窗口。
- **本地/远端终止一致性、精准失败归因与四端概览排序**：
  - `orbit_agent(action="kill")` 统一通过 `WireMessage::KillAgent` 执行跨主机终止（仅在对接旧版远端 Daemon 时回退 `WireMessage::ArchiveAgent`，严禁误走 `DeleteAgent` 删除历史）；`archive_agent`、`reclaim_conversation` 与 `kill_agent` 在由调用方发起时静默撤销对应完成订阅，禁止将 `"was closed"` / `"was archived"` 回声反向注入父会话对话流。
  - `ToolCallDetail::Subagent` 与 `SessionSubagentEntryView` 持久化目标 `provider`、`model`、`error_preview` 与 `updated_at_ms`，即使 `create_agent` 在创建子会话前失败也能在四端准确展示目标引擎/模型（而非误归因为父会话 `Antigravity`）；概览列表保持 `awaiting_permission` / `running` 置顶，全部终态（`Finished` / `Failed` / `Stopped`）同级并按统一 Unix 毫秒时间戳倒序排列。
  - 队列阻塞中的跨代理 `AgentMessage` 不再触发未定稿 turn 追踪或割裂 `ToolCall` 同源 `call_id` 合并；客户端 `stage` / `subagents` 按 `call_id -> child_agent_id` 升级去重并在父会话前台已收敛时自动结算无绑定幽灵行。
