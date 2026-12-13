---
title: 安全边界、内核沙箱与审计链
description: 覆盖 Noise_NKpsk0 端到端加密、macOS Seatbelt 与 Linux bubblewrap 内核沙箱、/btw 默认隔离、防 SSRF 出站代理、权限规则与 Ed25519 防篡改审计链的纵深安全架构。
---

Orbit 在开发者的本地与远端机器上执行 AI 编程代理、交互式 Shell 与 Git 变更。所有安全边界均作为**编译期与协议层硬不变量**贯彻，而非事后补丁。

## 密码学与进程安全红线

- **全仓强制 `unsafe_code = "deny"`**：Workspace 下所有 Rust crate 均禁止 `unsafe` 代码并显式传播错误。
- **默认回环监听**：`orbit daemon` 默认仅监听 `127.0.0.1:6868`，强制校验持久化配对密钥与 `Origin` 头，防御本地浏览器跨站 WebSocket 劫持（CSWSH）。
- **零 `argv` 凭据泄露**：配对密钥、MCP Bearer Token 与 Fleet Token 绝不通过进程命令行参数传递，一律走 stdin/管道或 `$ORBIT_HOME` 下 `0600` 私有文件。
- **轮换密钥主动断链**：运行 `orbit pair --rotate-secret` 会轮换持久化配对密钥、立即断开现有 E2EE 会话并级联吊销 Scoped Mesh Token。
- **供应链强校验**：`deploy/install.sh`、`orbit upgrade` 与桌面更新强制 HTTPS、GitHub 发布域名白名单、防降级检查及 `SHA256SUMS.txt` SHA-256 校验。
- **动态链接注入防护**：自定义 ACP 代理环境变量覆盖会自动剥离高危注入变量（`LD_PRELOAD`、`DYLD_*`、`NODE_OPTIONS`、`ORBIT_*`）。

## OS 内核级工具沙箱（`sandbox_policy`）

在 `$ORBIT_HOME/config.json`（或桌面端 **设置 → 上下文与扩展 → 沙箱**）配置 `sandbox_policy`，即可将新启动的代理进程、PTY、ACP 终端、Hook 命令、目标校验命令与本地 MCP stdio 服务约束在内核沙箱中：

```json
{
  "sandbox_policy": {
    "mode": "workspace_write",
    "network_enabled": true,
    "allowed_domains": ["crates.io", "*.github.com", "api.anthropic.com"],
    "denied_domains": ["metadata.google.internal"]
  }
}
```

### 隔离模式与操作系统后端

- **隔离模式**：`off`（无约束）、`workspace_write`（允许读工作区，仅允许写入当前工作区与隔离临时目录）及 `strict_read_only`。
- **强制凭据屏蔽**：任何启用的策略均自动阻断读取 SSH 密钥（`~/.ssh`）、AWS 凭据（`~/.aws`）、GnuPG（`~/.gnupg`）、Kubernetes 配置（`~/.kube`）及 Orbit 宿主密钥目录（`$ORBIT_HOME`，含多账号槽位与路由配置）。
- **各平台内核执行**：
  - **macOS**：原生 Seatbelt（`sandbox-exec`）内核配置文件。
  - **Linux**：`bubblewrap`（`bwrap`）用户与网络命名空间，配合隔离回环转发。
  - **Windows**：清除凭据环境变量并绑定工作区独立临时目录（协作式文件/网络策略）。
- 在任意主机运行 `orbit doctor` 可直接查看当前可用的沙箱后端与内核强制状态。

### `/btw` 旁路问答默认开启 OS 级沙箱

旁路问答（`/btw`）默认自动启用工作区只读 / 写时复制（Copy-on-Write）沙箱，并与宿主 `sandbox_policy` 取交集：

- **Linux**：`bubblewrap` 在 `$HOME` 与工作区挂载磁盘写时复制覆盖层，确保运行只读检查与测试不会改动宿主工作区，同时彻底隐藏 `$ORBIT_HOME`、本机 IPC 套接字（`docker.sock`、`$SSH_AUTH_SOCK`）及各类云/代码托管凭据。
- **macOS**：默认拒绝（deny-default）Seatbelt 策略锁定工作区写入，阻断篡改代理配置/Hook 文件并隐藏本机凭据。
- **只读 MCP 能力令牌**：旁路工作进程仅获得临时只读能力令牌，服务端强制拦截一切写入型工具调用。

## 防 SSRF 会话级出站代理（Egress Proxy）

沙箱默认关闭网络访问；开启后：

- 全部出站 HTTP 与 `CONNECT` 流量均需认证连接由独立 `orbit shim` 托管的**会话级出站代理**。
- **拒绝规则始终优先**于 `allowed_domains`（支持精确域名与 `*.example.com` 通配）。
- **DNS 钉选防 SSRF**：代理由自身解析 DNS，拒绝一切私网、回环、链路本地或非公网 IP，并直接连接校验通过的 IP，彻底杜绝 DNS 重绑定攻击。
- 在 Linux 隔离网络命名空间中，回环监听严格经由私有 Unix 域套接字转发。

## 细粒度权限规则、Guardian 与生命周期钩子

将确定性规则与上下文预审结合使用：

- **持久化权限规则**：按工作区、Provider、工具类型与命令前缀配置 `allow` / `deny` 规则（`orbit permit`），并支持 DecisionDock 安全批量放行。
- **三级 Guardian**：Tier-1 低危自动放行、Tier-2 Personal Agent / 分类器预审、协议层硬阻断的 Tier-3 人类专属审批。
- **生命周期 Hook**：按项目显式信任开关接入 `PreToolUse`、`PostToolUse` 与 `Notification` 钩子。

## Ed25519 防篡改安全审计链

每台主机的安全事件（沙箱拦截、权限决策、E2EE 密钥轮换、策略变更）都会写入 SQLite 防篡改审计链：

- 每条记录通过 **SHA-256 哈希链**串联前序摘要，并使用由宿主身份派生的域隔离 **Ed25519** 密钥签名。
- 随时校验链条完整性、负载、签名与序列高水位：

```bash
# 校验本机安全审计链与 Ed25519 签名完整性
orbit audit verify

# 导出升序 JSONL 副本用于独立归档或接入 SIEM
orbit audit export --output security-events.jsonl
```

在外部独立保留定期导出的 JSONL，即使数据库被整库回滚也能提供可验证的密码学证据。
