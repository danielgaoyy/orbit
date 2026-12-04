# `apps/android/` 局部工程规范

在遵守 [`../AGENTS.md`](../AGENTS.md) 与 [`docs/CLIENT_BRIDGE_ARCHITECTURE.md`](../../docs/CLIENT_BRIDGE_ARCHITECTURE.md) 的基础上，改动 Android 客户端时必须满足：

1. **SDK 基线与 Contract v2 对齐**：保持与 `app/build.gradle.kts`（`minSdk 29`、`targetSdk 36`）及 Jetpack Compose Material 3 一致，所有领域状态经 UniFFI Contract v2 与 `orbit-client-core` 对齐。
2. **UniFFI 绑定与 JNI 构建**：涉及 Rust Core / `orbit-ffi-uniffi` DTO 调整时，先运行 `bash scripts/sync-bindings.sh` 与 `./apps/android/scripts/build-rust-android.sh` 更新 Kotlin 绑定与 `.so`。
3. **发版版本号规范**：版本升级需同步更新 `app/build.gradle.kts` 的 `versionCode` 与 `versionName`（遵循 [`docs/engineering/git-pr-release-workflow.md`](../../docs/engineering/git-pr-release-workflow.md)）。
4. **移动端 1:1 交互契约与图标/头像生成资产**：
   - 保持与 HarmonyOS / Desktop 一致的交互规范：全屏 `Surface(groupedCanvas)` + `BackHandler` 承载 4 组 15 项 Settings（带三语搜索与 `PullToRefreshBox`）及极简 Automations、`skipPartiallyExpanded = true` 单段工具抽屉、行级扁平化虚拟 Stage + 1 屏自动预拉 + Prompt 撤回回溯 + `StageLinkLogic` 文件链接 `#L` 跳转、单槽 `32dp` Composer 按钮 + `300ms` 长按送达/停机菜单、纯图标 Provider Tab 模型选择器、纯只读虚拟化 File Preview（`openNonce` + `>2 MiB` 流式 + 160 行视口高亮 + 无手势冲突滚动）、轻量内联 `~ / Code / orbit` 面包屑与 `OrbitColors.groupedCanvas`（`#F1F3F6` / `#111217`）。
   - Lucide VectorDrawable（134 枚 `ic_lucide_*.xml` + `OrbitLucideIcons.kt`）与 24 枚静态子代理矢量头像（`orbit_avatar_*.xml` + `OrbitSubagentAvatar.kt`）分别由 `node scripts/gen-android-lucide-icons.mjs` 和 `node scripts/gen-mobile-avatars.mjs` 生成，提交前执行 `--check` 校验。
   - 新增 UniFFI 扩展接口均收敛于 `store/OrbitAndroidStoreParity.kt` 并统一通过 `OrbitHostRequestScope` / `OrbitScopedOutcome` 防跨主机串台。
   - **全机群侧栏与通用外部链接路由**：侧栏直接展示全部已配对主机的 Needs Attention / Pinned（按 `(hostId, agentId)` 去重）/ Projects（多主机行内显示 `[状态点 + 主机名]`，所有侧栏/目录/归档/自动化动作严格显式携带 `hostId`），底栏采用 `[Settings]` + 条件健康胶囊（`→ Settings → Hosts`）+ 保留的跨主机 `[Archived]` 圆形按钮；外部网页链接经 `OrbitExternalLinkRouter` 零厂商硬编码两步路由（公网先试 API 30+ `FLAG_ACTIVITY_REQUIRE_NON_BROWSER` 原生 App，未命中或内网/本地直开 Chrome Custom Tabs 持久化登录态，OAuth 保持系统浏览器）。
5. **本地验证**：
   ```bash
   node scripts/gen-android-lucide-icons.mjs --check
   node scripts/gen-mobile-avatars.mjs --check
   ./apps/android/scripts/build-rust-android.sh
   cd apps/android && gradle testDebugUnitTest lintDebug assembleDebug --no-daemon
   ```
