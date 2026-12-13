---
title: Personal Agent 与全局调度
description: 通过唯一常驻的 Personal Agent 跨主机编排 Claude Code、Codex、Antigravity、Pi 与 34+ ACP 子代理，支持 10 角色路由、多账号热切换与零 Webhook IM 审批卡片。
---

Orbit 以 **Personal Agent** 为多机研发中枢——它是常驻运行、统筹你全部在线主机的唯一总控协调者。

你不再需要手动开一堆 SSH 窗口，把 Mac 上的 Claude Code、Linux 构建机上的 Codex 与云端 GPU 上的 Antigravity 上下文来回粘贴；只需面对**唯一常驻协调者**下达目标，它便会自动拆解并行任务、武装条件定时唤醒，并只在需要高信号人类决策时介入提醒。

## Personal Agent 主页与右侧 Briefing 简报栏

在 Orbit Desktop 点击侧边栏 **Personal Agent**（或按 `⌘⇧O` / `Ctrl+Shift+O`）即可进入主对话与右侧停靠的 **Briefing Rail**：

- **需要你拍板（Needs you）**：集中呈现 Tier-3 人类高危审批、计划审阅与异常子代理，支持一键允许 / 拒绝 / 查看、低危批量放行，以及 **Personal Agent 预审建议**（说明为何建议放行或拒绝）。
- **进行中（In progress）**：按跨机任务聚合正在推进的工作流，展示涉及主机、进度计数、实时 Diff 统计与最新步骤预览；点击任意子代理即可在右侧边栏实时预览流式输出（`⌘/Ctrl+点击` 直接跳转原会话）。
- **已为你处理（Handled for you）**：完整审计 Personal Agent、Guardian Tier-1 与持久化权限规则自动放行/拒绝的每一条决定，含时间戳、执行者、风险等级、原因与一键回看。
- **等待中与主机状态（Waiting & Hosts）**：追踪已武装的条件定时器、自主目标（`/goal`）、后台任务与在线主机状态条。
- **回归速览与窄窗自适应**：离开回来时展示可关闭的一行回归摘要（已完成任务与自动处理决策数）；窄窗下自动收起为顶部胶囊浮层。

## 全局总控选举与跨机零 SSH 感知

- **任意在线主机均可担任总控**：将 Mac Studio、常驻 Mac mini 或云端服务器选定为全局 Personal Agent，配置通过加密云同步在桌面与移动端自动生效。
- **实时增量舰队全景**：持续以低开销增量同步全部在线主机、项目、精编 Mission Workspace、子代理状态与待审批节点。
- **免 SSH 远端上下文探测**：向远端主机派单前，Personal Agent 直接经由加密 Mesh 探测目标仓库的 `AGENTS.md`、`README.md`、目录结构与当前 Git 分支，无需人工 SSH 拷贝。

## 并行 Mission Workspace 与非打断协同

面对跨模块、跨主机的复杂任务，Orbit 默认执行并行优先协同：

1. **独立 Git Worktree 隔离**：通过 `orbit fork --worktree` 为并行成员自动创建隔离工作树，彻底避免多代理在同一目录互相覆盖未提交改动。
2. **CAS 共享看板 `BOARD.md` 与冲突雷达**：成员按节以 Compare-And-Swap 乐观锁更新共享 `BOARD.md`，冲突雷达自动识别并发改写同一文件的碰撞并支持一键/自治消解。
3. **非打断异步投递**：人类 `Steer` 可即时引导当前轮次，而子代理或同伴的异步完成汇报一律按 FIFO 安全排队，绝不打断总控正在进行的思考或工具调用。
4. **显式 Barrier 同步等待**：主控可通过 `orbit wait` / MCP `wait` 同步收敛一批并行子代理，遇到待审批闸门自动提前断点返回，且嵌套等待自动让渡并发槽位杜绝死锁。
5. **冷静定时等待与历史 `@handle` 别名**：仅持待触发定时器的会话保持安静可随时对话（不展示假转圈）；重命名 `@handle` 自动保留历史别名，确保在途消息与定时器不断链。

## 10 角色任务路由与同引擎多账号热切换

- **零配置 10 角色任务路由**：在 **设置 → Agents** 提供极简 **Orchestrator / Executor** 双层固定模型入口，并可展开按 `architecture`、`coding`、`debug`、`qa_verify`、`ui_design`、`research`、`writing`、`proofread`、`frontier`、`quick` 10 个角色精细定制与跨家族容灾回退。
- **同引擎多账号槽位与无感切号**：除自动探测宿主默认登录外，每个 Provider 支持额外隔离配置最多 3 个账号槽位。某账号触发订阅配额耗尽时，Orbit 统一拦截并支持在同一会话内一键原地切号、自动重放被阻断 Prompt 且完整保留上下文。

## 三级 Guardian 风险审批阶梯

| 级别 | 风险范围 | 处理机制 |
| --- | --- | --- |
| **Tier 1** | 低危（只读工具、工作区测试、白名单命令） | Guardian 自动放行并写入签名审计链。 |
| **Tier 2** | 中危（限定目录写入、依赖安装、分支操作） | 由 Personal Agent / Guardian 结合工作区上下文预审。 |
| **Tier 3** | 高危 / 致命（凭据读取、破坏性命令、生产发布、密钥轮换） | **协议层硬阻断自动放行**，强制交由人类在原生 DecisionDock 或 IM 交互卡片拍板。 |

## 零公网 Webhook 的 IM 长连接闭环

Orbit 内置纯 Rust 主动出站长连接，在家庭宽带或企业内网 NAT 后无需暴露任何公网端口或 Webhook 即可直连手机 IM：

- **Slack Socket Mode（WSS）**：基于 App-Level Token 主动出站接收事件与交互按钮并即时 ACK。
- **Discord Gateway v10（WSS）**：主动出站维持抖动心跳看门狗与断线重连，启用 HTTP 交互时强制 Ed25519 验签。
- **飞书 / Lark WebSocket 长连接**：原生二进制帧协议编解码、分片重组、`< 3s` 快速 ACK、事件去重，并支持 **Tier-3 审批双向交互卡片**。

所有连接 URL 与查询凭据（如 Slack ticket 或飞书 access_key）在日志与持久化前均自动脱敏。
