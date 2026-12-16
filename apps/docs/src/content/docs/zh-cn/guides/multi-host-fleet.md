---
title: 多主机舰队与零知识中继
description: 同时连接 Mac、Linux 与云端 GPU 守护进程，支持 Happy-Eyeballs 竞速、自托管零知识中继（TCP 或 Cloudflare Tunnel）、Peer-Bridge 多跳隧道与端到端加密 Orbit 云同步。
---

Orbit 将**多主机舰队视为一等架构不变量**。每台物理工作站、Mac mini、Linux 构建机或云端 GPU 都拥有独立主机 ID 与静态 X25519 身份密钥对；Orbit 纯 Rust 客户端核心并发维护所有主机的连接池与独立单调序列游标。

## Happy-Eyeballs 智能路由竞速

客户端连接已配对主机时自动竞速全部可用链路，稳定收敛到最低延迟健康通道：

1. **本地回环 / 局域网直连（`127.0.0.1:6868` 或 LAN IP）**：亚毫秒级本地或同网段 WebSocket 直连。
2. **Tailscale / WireGuard / SSH 隧道（`ssh+relay`）**：加密私网直连或强制校验主机密钥的 SSH 转发隧道。
3. **自托管零知识中继（BYOR）**：离开办公室或手机切到蜂窝网络时无缝切换至盲中继。

## 自托管零知识中继（`< 6 MB`）

`orbit relay` 直接内置在单一静态 `orbit` 二进制中，一条命令即可在云主机开放 TCP 端口，或在零公网入站端口的内网主机启用 Cloudflare Tunnel：

```bash
# 方案 A：零公网入站端口（Cloudflare Quick Tunnel 或 Named Tunnel）
orbit relay tunnel --port 7878 --allow-pubkey <HOST_1_PUBKEY>

# 方案 B：公网云主机 / 跳板机直开 TCP 端口
orbit relay up --port 7878 --allow-pubkey <HOST_1_PUBKEY> --allow-pubkey <HOST_2_PUBKEY>
```

在舰队内各主机一键挂载：

```bash
# 支持 hostname:port、Tunnel URL 或 ~/.ssh/config 别名自动部署
orbit use-relay relay.example.com:7878
```

### 为什么 Relay 是真正的零知识盲转发

- **端到端 Noise 加密**：经中继传输的所有流量均使用 `Noise_NKpsk0_25519_ChaChaPoly_SHA256`（序言 `orbit-relay-e2ee/2`）端到端加密，32 字节 PSK 派生自宿主配对密钥并校验 X25519 贡献性。
- **控制信道 PoP 防劫持**：守护进程使用 1-RTT `Noise_NK` Proof-of-Possession（`orbit-relay-pop/1`）认证控制信道，并以 HMAC-SHA256 挂载隧道，杜绝伪造注册。
- **可选 `fleet_token` 准入**：在 WebSocket 升级前执行常量时间 Bearer Token 校验（`--fleet-token-stdin`，`0600` 持久化且在日志与 UI 中自动脱敏）。
- **严格盲转发**：中继只转发不透明密文帧，无法窥探提示词、代码 Diff、终端流或任何凭据。

## Peer-Bridge 多跳 E2EE 隧道

部分构建机或实验室 GPU 位于隔离内网，既无公网入站，也无法直接出站访问外部中继。Orbit 通过 **Peer-Bridge 多跳端到端加密隧道**解决这一场景：

- 任意可达的 Orbit Daemon 暴露带 `Origin` 校验与并发上限的 `/ws/e2ee` 端点。
- 充当桥接节点的中间主机**仅允许**连接其已配对 Mesh 目录内显式登记的目标主机（彻底阻断任意 SSRF）。
- 客户端直接与目标内网守护进程完成 `Noise_NKpsk0` 双向握手，中间桥接节点仅透传密文字节，永不持有目标配对密钥或明文。

## 零知识云同步与自动隔离 Fleet Mesh

支持使用 GitHub 或 Google 一键登录，在桌面、Web 与移动端自动同步主机目录、中继路由、置顶项目与跨端 UI 偏好：

```bash
orbit login --mesh    # 使用 GitHub 或 Google 一键登录（或扫描 Device Link 二维码）
orbit sync --mesh     # 拉取/合并加密 Vault 并收敛跨机 Mesh 成员
```

- **端侧本地加密**：Vault 在本地经 Zstd 压缩与 **AES-256-GCM** 加密后存入 Orbit 云同步（Cloudflare Workers + D1）；默认启用零口令秒解（Instant Unlock），高安全偏好用户随时可切换为纯手动 **Argon2id** 同步口令模式。
- **不限设备数与一扫即登 Device Link 二维码**：每台设备拥有独立的 365 天滑动会话（`orb_v1_...`），彻底告别 GitHub 10 个 Token 顶掉限制；已登录设备还可导出自包含 `orbit://sync-login?v=2&p=...` 二维码/URI 一步关联新设备。
- **共享主机 Auto-Scoped Fleet Mesh**：多人共享的开发机按独立 `mesh_id` 逻辑隔离各自网格，并使用可随时吊销的最小权限 **Scoped Mesh Token** 互联，绝不将宿主主配对密钥复制到共享机器。
- **自适应心跳与弱网秒切**：客户端内置入向保活看门狗，在 Wi-Fi 与蜂窝切换时立即抢占半开握手并重连，确保离网移动体验流畅不断流。
