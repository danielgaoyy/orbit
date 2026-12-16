---
title: 五分钟上手
description: 安装单一静态 orbit 二进制，启动本机守护进程，配对桌面/移动设备并激活你的常驻 Personal Agent。
---

Orbit 以**单一静态 Rust 二进制**（`orbit`）交付，零 Node.js 与 Python 运行时依赖。`daemon`、`shim`、`relay`、`pair`、`doctor` 以及全套多机编排 CLI 命令全部内聚在一个可执行文件中。

## 1. 安装 Orbit

在 **macOS（Apple Silicon）**、**Linux（`x86_64` / `aarch64`）** 与 **Windows Git Bash** 上执行：

```bash
curl -fsSL https://raw.githubusercontent.com/danielgaoyy/orbit/main/deploy/install.sh | sh
```

在 **Windows（PowerShell 5.1 / 7+）** 上执行：

```powershell
irm https://raw.githubusercontent.com/danielgaoyy/orbit/main/deploy/install.ps1 | iex
```

也支持参数化调用（`-Version`、`-Arch x64|arm64`、`-InstallDir`、`-NoPath`），或前往 [下载页](../../download/) 与 [GitHub Releases](https://github.com/danielgaoyy/orbit/releases) 下载桌面安装包（`Orbit-Windows-x64-setup.exe`、`Orbit-Windows-arm64-setup.exe`、`.msi`）。

两个安装脚本均通过 HTTPS 请求发布文件，并在安装前使用 `SHA256SUMS.txt` 校验二进制文件的 SHA-256。Windows 上 `install.ps1` 会将 `orbit.exe` 安装到 `%USERPROFILE%\.local\bin`，升级时自动将正在运行的旧文件重命名为 `orbit.exe.old.<pid>.<suffix>` 以保持活跃会话不中断，并幂等更新用户 `PATH` 且广播 `WM_SETTINGCHANGE`。Fork 或企业镜像可通过 `ORBIT_GITHUB_REPO=owner/repo` 覆盖下载源。

:::tip[一键迁移现有 IDE / CLI 配置]
运行 `orbit migrate` 可预览从 Claude Code、Codex、Antigravity、Cursor 或 VS Code 导入 MCP Server 与规则，确认后加 `--apply` 应用迁移。
:::

## 2. 检查环境并启动守护进程

```bash
orbit doctor        # 检查身份密钥、内核沙箱后端与本机已安装的 AI CLI
orbit daemon up     # 安装并启动持久化本地守护进程（127.0.0.1:6868）
orbit pair          # 输出 orbit://pair/... 配对 URI 与终端二维码
```

执行 `orbit daemon up` 后会自动建立三层保障：

- **默认回环监听**：仅监听 `127.0.0.1:6868`，并强制持久化配对密钥与 `Origin` 校验。
- **零中断 Shim 隔离**：所有有状态代理与 PTY 运行在独立脱离会话组的 `orbit shim` 中，后续 `orbit upgrade` 热升级绝不会杀死正在运行的会话。
- **Windows 服务托管**：Windows 上 `orbit daemon up` 默认注册交互式用户任务（推荐用于桌面开发机，可完整继承用户态 AI CLI 登录态与 PATH）；`orbit daemon up --service` 适用于无头服务器或 Relay 节点（以 `NT AUTHORITY\LocalService` 身份运行并带崩溃自恢复）。

### Windows 安装、数据目录与排错说明

- **NSIS 与 MSI 升级建议**：个人工作站推荐使用用户态 **NSIS**（`Orbit-Windows-*-setup.exe`，安装到 `%LOCALAPPDATA%\Orbit`）；企业批量部署可使用机级 **MSI**（`Orbit-Windows-*.msi`，安装到 `Program Files`）。升级时请保持同类型安装包，避免产生重复的快捷方式或双份安装。
- **数据目录（`%USERPROFILE%\.orbit`）**：主机身份密钥、配对密钥、`orbit.db`、`config.json`、独立 Shim 日志均存放在 `%USERPROFILE%\.orbit`（可用 `ORBIT_HOME` 覆盖）。桌面端升级或卸载均会保留此目录。
- **运行时与清理**：用户 CLI 位于 `%USERPROFILE%\.local\bin\orbit.exe`，机器服务使用 `%ProgramData%\Orbit\bin\orbit.exe`。卸载桌面端后，如不再使用单独安装的 CLI，请停止守护进程后手动删除用户 CLI。仅当其他工具不再使用该目录时，才从用户 `PATH` 中移除该目录。
- **彻底卸载**：如需同时停止后台守护进程并移除计划任务，先运行 `orbit daemon down`，再在 **设置 → 应用** 中卸载 **Orbit**；仅在确认不再需要历史记录与密钥时手动删除 `%USERPROFILE%\.orbit`。
- **PowerShell 5.1 与 SmartScreen 排错**：Windows PowerShell 5.1 不支持 `&&`，串联命令请改用分号 `;`（例如 `orbit daemon up; orbit pair`）。若未签名版本触发 Microsoft Defender SmartScreen 提示，可先执行 `Get-FileHash .\Orbit-Windows-x64-setup.exe -Algorithm SHA256` 核对 `SHA256SUMS.txt`，再点击 **更多信息 → 仍要运行**；遇到 PATH、WebView2 或 AI CLI 探测问题可随时执行 `orbit doctor`。

## 3. 连接桌面端、Web WASM 或原生移动端

1. 启动 **Orbit Desktop**（macOS / Linux / Windows），会自动发现并连上本机 `127.0.0.1:6868` 守护进程。
2. 在 **iOS**、**Android**、**HarmonyOS 7+** 或 **Web WASM PWA** 中扫描 `orbit pair` 输出的二维码（或粘贴 `orbit://pair/...`）。
3. 在你的 Linux 构建机、Mac mini 或云端 GPU 上重复第 1–2 步，即可将全部主机纳入同一舰队。

## 4. 可选：开启离网（Off-LAN）远程访问

同一局域网、Tailscale 或 SSH 隧道可达时，Orbit 会自动走直连。如需在离网或公司 NAT 后稳定访问，可一键部署 `< 6 MB` 自托管零知识中继：

```bash
# 方案 A：零公网入站端口（通过 Cloudflare Tunnel）
orbit relay tunnel --port 7878 --allow-pubkey <YOUR_HOST_PUBKEY>

# 方案 B：在轻量云主机开放公网 TCP 端口
orbit relay up --port 7878 --allow-pubkey <YOUR_HOST_PUBKEY>

# 在每台工作站 / 构建机 / Mac Studio 挂载中继
orbit use-relay <YOUR_RELAY_HOST>:7878
```

也可以通过零知识 Orbit 云同步（支持 GitHub / Google 一键登录）在所有设备间自动同步主机目录与 Mesh 拓扑：

```bash
orbit login --mesh
```

## 5. 激活你的 Personal Agent

告别在多台机器和多个终端标签间来回切换：

1. 在 Orbit Desktop 打开 **设置 → 代理与安全**，配置全局 **Personal Agent** 宿主。
2. 从在线舰队中选定任意一台常驻机器（如家里的 Mac Studio 或云端服务器）担任全局 **Personal Agent**。
3. 选择你偏好的总控引擎（`Claude Code`、`Codex`、`Antigravity`、`Pi` 或任意 ACP 代理），按需接入 **飞书 / Lark**、**Slack Socket Mode** 或 **Discord Gateway v10**（零公网 Webhook）。

此后，Personal Agent 会持续掌握全舰队实时状态，自动在独立 Git Worktree 跨机派发专家，仅在涉及生产发布、高危变更或凭据操作等 **Tier-3 人类拍板** 节点通知你。

## 下一步

- [Personal Agent 与全局调度](../../guides/personal-agent/) — 跨机编排、10 角色任务路由、多账号容灾与零 Webhook IM 卡片。
- [多主机舰队与零知识中继](../../guides/multi-host-fleet/) — Happy-Eyeballs 竞速、Cloudflare Tunnel 中继、Peer-Bridge 与云同步。
- [安全边界、内核沙箱与审计链](../../guides/security-sandbox/) — 内核沙箱、`/btw` 隔离、出站白名单与防篡改审计链。
