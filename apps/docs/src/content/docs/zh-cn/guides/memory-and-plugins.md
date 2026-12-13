---
title: 跨引擎记忆与 WASM 插件
description: 用可提交 Git 的 Markdown + FTS5 + RRF 在 Claude Code、Codex、Antigravity、Pi 与 ACP 代理间共享项目记忆，并用 wasmi 沙箱 WASM 插件安全扩展 Orbit。
---

AI 编程沉淀的工程知识应当属于**你的项目与团队**，而不是锁死在单一厂商的黑盒云缓存里。Orbit 将透明可读的 Markdown 项目记忆与按能力授权的 WebAssembly 插件运行时融为一体。

## 跨引擎项目记忆

Orbit 按每台主机的规范工作目录隔离项目记忆，所有记录均以人类可直接编辑的 Markdown 文件落盘：

```text
<project-root>/
└── .orbit/
    └── memory/
        ├── noise-rekey-invariant.md
        └── worktree-handoff-rules.md
```

每份文件包含结构化 YAML frontmatter（`id`、`category`、`status`、`confidence`、`bound_paths`、`tags`、`source` 与时间戳）以及纯 Markdown 正文，可随代码一同审阅与提交 Git。

### 离线混合召回（FTS5 + RRF）

- **零云端依赖**：Orbit 在本地 SQLite 中结合 **FTS5 BM25 词法排序** 与内置 **256 维特征哈希余弦相似度**（兼容英文词、代码标识符与中文字符切片），以 **Reciprocal Rank Fusion（`k = 60`）** 融合排序。
- **自动去重与源码变更失效感知**：新建记忆与已有记录余弦相似度高于 `0.92` 时自动合并。防抖文件监听器追踪编辑、重命名与删除，当 `bound_paths` 关联的源码变动时自动将已确认记忆标记为 `needs_revalidation` 并写回 Markdown。
- **确认后才注入**：AI 创建的记忆默认处于 `hypothesis`（待核验）态，仅在显式确认后才按严格 Token 预算自动注入各引擎的首轮对话。

### 可选本地或远程 Embedding

如需用 OpenAI 兼容的 Embedding 模型（例如本地 Ollama `nomic-embed-text`）增强内置离线向量，在 `$ORBIT_HOME/config.json` 配置 `memory_embedding` 并重启守护进程即可：

```json
{
  "memory_embedding": {
    "provider": "open_ai_compatible",
    "endpoint_url": "http://127.0.0.1:11434/v1/embeddings",
    "model": "nomic-embed-text",
    "auto_inject_budget_tokens": 1200
  }
}
```

请求固定 3 秒超时，端点不可用时自动无缝回退至内置本地向量。

### 跨引擎共享的 `orbit_memory` 核心工具

运行在 Orbit 主机上的所有代理——无论是 Claude Code、Codex、Antigravity、Pi 还是 34+ ACP 代理——均共享统一的 `orbit_memory` 工具，提供四个动作：

- `recall`（支持 `include_unconfirmed: true` 检索待核验假设）
- `remember`（新建当前工作区作用域的 `hypothesis` 记录）
- `confirm`（将已验证记忆晋升为首轮自动注入）
- `forget`（从磁盘与索引中移除过时记忆）

你也可以在桌面端 **设置 → 上下文与扩展 → Context** 中直接浏览、确认、编辑与清理记忆。

## `wasmi` 沙箱 WASM 插件 SDK

传统 IDE 插件以完整用户权限运行任意原生代码；Orbit 将插件约束在纯 Rust 嵌入式 **`wasmi` WebAssembly 沙箱**中：

- **零原生系统权限**：插件在严格限额燃料（fuel）与内存的 WASM 实例中确定性运行（无 WASI、无子进程），仅允许访问清单显式声明的工作区只读 glob 文件与 HTTPS GET 域名。
- **CLI 与 MCP 统一接入**：通过 `orbit plugin install <source> --enable` 从本地目录或公开 GitHub 仓库安装，使用 `orbit plugin list` / `orbit plugin invoke` 或统一 `orbit_plugin` MCP 工具调用。
- **跨五端声明式 UI**：无需为 React、SwiftUI、Compose 和 ArkTS 分别编写界面，插件直接输出声明式 UI 树（指标、表格、操作按钮、表单），自动以各平台原生组件渲染。
- **SEP-1865 MCP Apps 桥接**：同步支持 MCP Server 提供的交互式 `ui://` 资源与服务端绑定工具调用，直接在桌面端 Artifacts 标签页呈现。
