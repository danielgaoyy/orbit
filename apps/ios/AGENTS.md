# `apps/ios/` 局部工程规范

在遵守 [`../AGENTS.md`](../AGENTS.md) 与 [`docs/CLIENT_BRIDGE_ARCHITECTURE.md`](../../docs/CLIENT_BRIDGE_ARCHITECTURE.md) 的基础上，改动 iOS 客户端时必须满足：

1. **UniFFI 绑定同步**：若修改了 `crates/orbit-client-core` 或 `crates/orbit-ffi-uniffi` 中的暴露接口/DTO，动手前先执行 `bash scripts/sync-bindings.sh` 刷新 `apps/ios/Generated/orbit_ffi_uniffi.swift`。
2. **XcodeGen 项目文件管理**：`project.yml` 是 Xcode 工程真实定义；增删 Swift 文件、修改版本号（`MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`）或构建配置后，执行 `cd apps/ios && xcodegen generate`；不要手改生成的 `.pbxproj` 脱离 `project.yml`。
3. **数据存储安全**：数据库与 sidecar 路径必须经由 `OrbitStorageProtection`（如 `prepareProtectedDatabaseURL`）配置备份排除与文件保护，禁止弱化保护等级。
4. **签名与发布**：云端 TestFlight 签名流程遵循 [`deploy/TESTFLIGHT.md`](../../deploy/TESTFLIGHT.md)，严禁将个人 Apple 证书、描述文件或 API Key 提交进仓库。
5. **移动端 1:1 交互契约与共享生成资产**：
   - 保持与 HarmonyOS / Desktop 一致的交互规范：单段 `.presentationDetents([.large])` 底部工具抽屉、独立全屏 `.fullScreenCover` 承载 4 组 15 项 Settings（带三语 `.searchable` 与 `.refreshable`）及极简 Automations、行级扁平化虚拟 Stage 与 1 屏自动预拉防跳锚点、单槽 `32pt` 圆形 Composer 按钮 + `300ms` 长按送达/停机菜单、纯只读移动端 File Preview（`openNonce` 自动拉新 + `>2 MiB` 透明流式续载 + 视口 160 行高亮）、轻量内联 `~ / Code / orbit` 面包屑（无左上 `<` 返回键）、`OrbitPalette.groupedCanvas`（`#F1F3F6` / `#111217`）与原生 SF Symbols + 静态子代理头像（由 `node scripts/gen-mobile-avatars.mjs` 生成并以 `--check` 校验）。
   - 新增 UniFFI 跨端扩展接口均收敛于 `Sources/Store/OrbitIosStore+HarmonyParity.swift` 并强制使用 `OrbitHostRequestScope` / `OrbitScopedOutcome` 防跨主机串台。
   - **全机群侧栏与顶层会话目录对齐 Desktop**：侧栏采用单画布连续滚动 `List(.plain)`（零分割线、`Automations`/`Personal Agent` 随列表滚动，`drawerTopBar` 与 `drawerFooterBar` 通过 `safeAreaInset` 悬浮并配合 `.scrollEdgeEffectStyle(.soft)` 羽化；`List` 行修饰符 `.listRow*` 与 `.swipeActions` 必须置于 `.equatable()` 外侧防 `EquatableView` 吞掉样式/手势），Curated Workspace 默认折叠为单行（点击直接进入活跃/上次访问会话，尾部 `N ▾` 打开共享 `WorkspaceSessionDirectorySheet`，内联展开经右键/长按菜单显式开启），未归类会话扁平展示于工作区下方（移除旧版可折叠 Unassigned 收件箱壳），动物子代理头像仅限真实子代理（`parentAgentId != nil` / `orbit.session_tier == "subagent"`）；顶层采用精简单行 Chrome 风格会话切换条（`[Layers/Alert · N ▾]` 目录触发器 + 语义标题标签页 + 活跃页关闭并邻近焦点切换 + `+` 快速新会话）与条件内联冲突雷达一键 `Resolve`，Overview/Briefing 指示点与 Desktop 对齐且在面板已展开时隐藏；按 Core 原序展示全部已配对主机（不按当前主机重排，Pinned 按 `(hostId, agentId)` 去重并从下方项目/工作区树去重，所有行动作/目录/Board/Peer/Workspace Sheet 显式携带 `hostId`），底栏采用紧致自适应宽度 `[Settings]` 胶囊（含过旧 Daemon 更新提示点）+ 条件健康胶囊（纯连接态显示旋转环，`→ Settings → Hosts`）+ 跨主机 `[Archived]` 圆形按钮；外部网页链接经 `OrbitExternalLinkRouter` 零厂商硬编码两步路由（公网先试 `universalLinksOnly: true`，未命中或内网/本地在最顶层 `UIViewController` 上弹出 `.pageSheet` `SFSafariViewController` 持久化登录态且不关闭下层模态页，OAuth 保持 `UIApplication.shared.open`）。
6. **本地验证（macOS arm64 Simulator）**：
   ```bash
   ./apps/ios/scripts/build-rust-xcframework.sh
   cd apps/ios && xcodegen generate
   xcodebuild -project OrbitMobile.xcodeproj -scheme OrbitMobile -configuration Debug \
     -destination "platform=iOS Simulator,id=<SIM_ID>" ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
     -only-testing:OrbitMobileLogicTests CODE_SIGN_ALLOWED=NO test
   ```
