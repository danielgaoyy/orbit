import SwiftUI
import UIKit

// MARK: - 4-Group Full-Screen Settings Navigation & Trilingual Search Model (H-51, H-52, H-54, H-58)

enum OrbitSettingsGroupId: String, CaseIterable, Hashable {
    case preferences
    case fleetSync
    case agentsSafety
    case contextExtensions
}

enum OrbitSettingsDestination: Hashable {
    case general(focusKey: String? = nil)
    case appearance(focusKey: String? = nil)
    case notifications(focusKey: String? = nil)
    case hosts(focusKey: String? = nil)
    case hostDetail(hostId: String, focusKey: String? = nil)
    case pairHost(focusKey: String? = nil)
    case cloudSync(focusKey: String? = nil)
    case archivedSessions(focusKey: String? = nil)
    case agentsModels(focusKey: String? = nil)
    case permissionsGuardian(focusKey: String? = nil)
    case usageQuotas(focusKey: String? = nil)
    case mcp(focusKey: String? = nil)
    case skills(focusKey: String? = nil)
    case memory(focusKey: String? = nil)
    case plugins(focusKey: String? = nil)
    case sandbox(focusKey: String? = nil)
}

struct OrbitSettingsSearchEntry: Identifiable, Hashable {
    let id: String
    let group: OrbitSettingsGroupId
    let destinationKind: String
    let focusKey: String
    let requiresHost: Bool
    let titleEn: String
    let titleZh: String
    let titleJa: String
    let groupEn: String
    let groupZh: String
    let groupJa: String
    let keywords: String
    let systemImage: String

    func destination(resolvedHostId: String) -> OrbitSettingsDestination {
        switch destinationKind {
        case "general": return .general(focusKey: focusKey)
        case "appearance": return .appearance(focusKey: focusKey)
        case "notifications": return .notifications(focusKey: focusKey)
        case "hosts": return .hosts(focusKey: focusKey)
        case "host_detail":
            if !resolvedHostId.isEmpty {
                return .hostDetail(hostId: resolvedHostId, focusKey: focusKey)
            }
            return .hosts(focusKey: "hosts")
        case "pair_host": return .pairHost(focusKey: focusKey)
        case "cloud_sync": return .cloudSync(focusKey: focusKey)
        case "archived_sessions": return .archivedSessions(focusKey: focusKey)
        case "agents_models": return .agentsModels(focusKey: focusKey)
        case "permissions_guardian": return .permissionsGuardian(focusKey: focusKey)
        case "usage_quotas": return .usageQuotas(focusKey: focusKey)
        case "mcp": return .mcp(focusKey: focusKey)
        case "skills": return .skills(focusKey: focusKey)
        case "memory": return .memory(focusKey: focusKey)
        case "plugins": return .plugins(focusKey: focusKey)
        case "sandbox": return .sandbox(focusKey: focusKey)
        default: return .general(focusKey: focusKey)
        }
    }

    func localizedTitle(preferredLanguageCode: String) -> String {
        let lang = Self.effectiveLanguage(preferredLanguageCode)
        switch lang {
        case "zh": return titleZh
        case "ja": return titleJa
        default: return titleEn
        }
    }

    func localizedGroup(preferredLanguageCode: String) -> String {
        let lang = Self.effectiveLanguage(preferredLanguageCode)
        switch lang {
        case "zh": return groupZh
        case "ja": return groupJa
        default: return groupEn
        }
    }

    private static func effectiveLanguage(_ preferredCode: String) -> String {
        let raw = preferredCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let active = raw.isEmpty ? (Locale.preferredLanguages.first?.lowercased() ?? "en") : raw
        if active.hasPrefix("zh") { return "zh" }
        if active.hasPrefix("ja") { return "ja" }
        return "en"
    }
}

struct OrbitSettingsSearchHit: Identifiable {
    let entry: OrbitSettingsSearchEntry
    let score: Int
    var id: String { entry.id }
}

enum OrbitSettingsSearchCatalog {
    static let entries: [OrbitSettingsSearchEntry] = [
        // Group 1: Preferences
        OrbitSettingsSearchEntry(
            id: "pref_general",
            group: .preferences,
            destinationKind: "general",
            focusKey: "general",
            requiresHost: false,
            titleEn: "General",
            titleZh: "通用",
            titleJa: "一般",
            groupEn: "Preferences",
            groupZh: "偏好设置",
            groupJa: "環境設定",
            keywords: "general preferences language locale send behavior worktree step display collapse expand active thinking tool about version 通用 偏好 语言 默认发送 工作区 步骤展示 折叠 展开 仅展开当前 思考 工具 关于 版本 一般 言語 送信 ステップの表示 折りたたみ 展開 実行中のみ 思考 ツール バージョン",
            systemImage: "slider.horizontal.3"
        ),
        OrbitSettingsSearchEntry(
            id: "pref_default_permission_mode",
            group: .preferences,
            destinationKind: "general",
            focusKey: "default_mode",
            requiresHost: false,
            titleEn: "Default Permission Mode",
            titleZh: "默认权限模式",
            titleJa: "デフォルト権限モード",
            groupEn: "Preferences",
            groupZh: "偏好设置",
            groupJa: "環境設定",
            keywords: "permission mode default always ask auto guardian accept edits full access 默认权限模式 始终询问 自动 接受编辑 完全访问 権限モード 自動承認",
            systemImage: "checkmark.shield"
        ),
        OrbitSettingsSearchEntry(
            id: "pref_send_behavior",
            group: .preferences,
            destinationKind: "general",
            focusKey: "send_behavior",
            requiresHost: false,
            titleEn: "Default Send Behavior While Running",
            titleZh: "代理运行时的默认发送行为",
            titleJa: "実行中のデフォルト送信動作",
            groupEn: "Preferences",
            groupZh: "偏好设置",
            groupJa: "環境設定",
            keywords: "send behavior queue steer interrupt composer running 排队 引导 中断 发送行为 キュー ステア 中断 送信",
            systemImage: "arrow.up.circle"
        ),
        OrbitSettingsSearchEntry(
            id: "pref_language",
            group: .preferences,
            destinationKind: "general",
            focusKey: "language",
            requiresHost: false,
            titleEn: "Language",
            titleZh: "界面语言",
            titleJa: "表示言語",
            groupEn: "Preferences",
            groupZh: "偏好设置",
            groupJa: "環境設定",
            keywords: "language locale i18n english chinese japanese zh-hans ja 语言 简体中文 日语 言語 日本語",
            systemImage: "globe"
        ),
        OrbitSettingsSearchEntry(
            id: "pref_step_display",
            group: .preferences,
            destinationKind: "general",
            focusKey: "step_display",
            requiresHost: false,
            titleEn: "Step display",
            titleZh: "步骤展示方式",
            titleJa: "ステップの表示",
            groupEn: "Preferences",
            groupZh: "偏好设置",
            groupJa: "環境設定",
            keywords: "step display thinking tool collapse expand active only always collapsed always expanded 步骤展示方式 步骤 思考 工具 始终折叠 仅展开当前 始终展开 ステップの表示 思考 ツール 常に折りたたむ 実行中のみ 常に展開",
            systemImage: "list.bullet.indent"
        ),
        OrbitSettingsSearchEntry(
            id: "pref_appearance",
            group: .preferences,
            destinationKind: "appearance",
            focusKey: "appearance",
            requiresHost: false,
            titleEn: "Appearance",
            titleZh: "外观",
            titleJa: "外観",
            groupEn: "Preferences",
            groupZh: "偏好设置",
            groupJa: "環境設定",
            keywords: "appearance theme mode system light dark color scheme 外观 主题 深色 浅色 跟随系统 外観 テーマ ダーク ライト システム",
            systemImage: "circle.lefthalf.filled"
        ),
        OrbitSettingsSearchEntry(
            id: "pref_notifications",
            group: .preferences,
            destinationKind: "notifications",
            focusKey: "notifications",
            requiresHost: false,
            titleEn: "Notifications",
            titleZh: "通知",
            titleJa: "通知",
            groupEn: "Preferences",
            groupZh: "偏好设置",
            groupJa: "環境設定",
            keywords: "notifications alert approval permission completion error wakeup timer live activity dynamic island preview 通知 推送 权限 提醒 完成 错误 唤醒 实时活动 通知 アラート 承認 完了 エラー",
            systemImage: "bell"
        ),

        // Group 2: Fleet & Sync
        OrbitSettingsSearchEntry(
            id: "fleet_hosts",
            group: .fleetSync,
            destinationKind: "hosts",
            focusKey: "hosts",
            requiresHost: false,
            titleEn: "Hosts",
            titleZh: "主机管理",
            titleJa: "ホスト",
            groupEn: "Fleet & Sync",
            groupZh: "主机与同步",
            groupJa: "フリートと同期",
            keywords: "hosts fleet relay direct route mode daemon update 主机 配对 中继 直连 守护进程 升级 ホスト フリート リレー",
            systemImage: "server.rack"
        ),
        OrbitSettingsSearchEntry(
            id: "fleet_host_detail",
            group: .fleetSync,
            destinationKind: "host_detail",
            focusKey: "host_detail",
            requiresHost: true,
            titleEn: "Host Details & Pairing QR",
            titleZh: "主机详情与配对二维码",
            titleJa: "ホスト詳細とペアリングQR",
            groupEn: "Fleet & Sync",
            groupZh: "主机与同步",
            groupJa: "フリートと同期",
            keywords: "host detail share pairing qr uri export daemon upgrade pubkey reconnect direct relay mesh participate 主机详情 分享配对 二维码 导出 升级 公钥 重连 网格 ホスト詳細 ペアリングQR 共有 エクスポート メッシュ",
            systemImage: "qrcode"
        ),
        OrbitSettingsSearchEntry(
            id: "fleet_pair_host",
            group: .fleetSync,
            destinationKind: "pair_host",
            focusKey: "pair_host",
            requiresHost: false,
            titleEn: "Pair New Host",
            titleZh: "配对新主机",
            titleJa: "新しいホストをペアリング",
            groupEn: "Fleet & Sync",
            groupZh: "主机与同步",
            groupJa: "フリートと同期",
            keywords: "pair new host scan qr code paste uri orbit://pair 添加主机 扫码配对 粘贴 ホスト追加 スキャン",
            systemImage: "qrcode.viewfinder"
        ),
        OrbitSettingsSearchEntry(
            id: "fleet_cloud_sync",
            group: .fleetSync,
            destinationKind: "cloud_sync",
            focusKey: "cloud_sync",
            requiresHost: false,
            titleEn: "Cloud Sync",
            titleZh: "云同步",
            titleJa: "クラウド同期",
            groupEn: "Fleet & Sync",
            groupZh: "主机与同步",
            groupJa: "フリートと同期",
            keywords: "cloud sync github gist e2ee vault device link qr passphrase auto sync token 云同步 密钥 口令 设备关联 クラウド同期 パスフレーズ",
            systemImage: "icloud"
        ),
        OrbitSettingsSearchEntry(
            id: "fleet_archived_sessions",
            group: .fleetSync,
            destinationKind: "archived_sessions",
            focusKey: "archived_sessions",
            requiresHost: false,
            titleEn: "Archived Sessions",
            titleZh: "归档会话",
            titleJa: "アーカイブ済みセッション",
            groupEn: "Fleet & Sync",
            groupZh: "主机与同步",
            groupJa: "フリートと同期",
            keywords: "archived sessions conversations threads restore recover delete permanently empty archive 归档 已归档 会话 对话 恢复 永久删除 清空 アーカイブ 復元 完全削除",
            systemImage: "archivebox"
        ),

        // Group 3: Agents & Safety
        OrbitSettingsSearchEntry(
            id: "agents_models",
            group: .agentsSafety,
            destinationKind: "agents_models",
            focusKey: "agents_models",
            requiresHost: true,
            titleEn: "Agents & Models",
            titleZh: "代理与模型",
            titleJa: "エージェントとモデル",
            groupEn: "Agents & Safety",
            groupZh: "代理与安全",
            groupJa: "エージェントと安全",
            keywords: "agents models providers default effort claude codex antigravity pi acp registry custom test 代理 模型 提供商 推理深度 注册表 エージェント モデル プロバイダー レジストリ",
            systemImage: "cpu"
        ),
        OrbitSettingsSearchEntry(
            id: "agents_permissions_guardian",
            group: .agentsSafety,
            destinationKind: "permissions_guardian",
            focusKey: "permissions_guardian",
            requiresHost: true,
            titleEn: "Permissions & Guardian",
            titleZh: "权限与 Guardian",
            titleJa: "権限と Guardian",
            groupEn: "Agents & Safety",
            groupZh: "代理与安全",
            groupJa: "エージェントと安全",
            keywords: "permissions guardian policy auto approve risk threshold rules allow deny safety audit 权限规则 策略 自动批准 风险阈值 安全 审计 権限ルール ガーディアン 承認 ルール",
            systemImage: "shield.lefthalf.filled"
        ),
        OrbitSettingsSearchEntry(
            id: "agents_usage_quotas",
            group: .agentsSafety,
            destinationKind: "usage_quotas",
            focusKey: "usage_quotas",
            requiresHost: true,
            titleEn: "Usage & Quotas",
            titleZh: "用量与配额",
            titleJa: "使用量とクォータ",
            groupEn: "Agents & Safety",
            groupZh: "代理与安全",
            groupJa: "エージェントと安全",
            keywords: "usage insights quotas tokens cost 7d 30d forecast burn rate rate limit cache savings 用量 费用 配额 预测 令牌 使用量 トークン コスト クォータ",
            systemImage: "chart.bar"
        ),

        // Group 4: Context & Extensions
        OrbitSettingsSearchEntry(
            id: "ext_mcp",
            group: .contextExtensions,
            destinationKind: "mcp",
            focusKey: "mcp",
            requiresHost: true,
            titleEn: "MCP Servers",
            titleZh: "MCP 服务器",
            titleJa: "MCP サーバー",
            groupEn: "Context & Extensions",
            groupZh: "上下文与扩展",
            groupJa: "コンテキストと拡張",
            keywords: "mcp model context protocol external servers stdio http toggle tools 工具 服务 启停 MCPサーバー サーバー",
            systemImage: "powerplug"
        ),
        OrbitSettingsSearchEntry(
            id: "ext_skills",
            group: .contextExtensions,
            destinationKind: "skills",
            focusKey: "skills",
            requiresHost: true,
            titleEn: "Skills",
            titleZh: "技能",
            titleJa: "スキル",
            groupEn: "Context & Extensions",
            groupZh: "上下文与扩展",
            groupJa: "コンテキストと拡張",
            keywords: "skills skill.md workflows commands triggers read only 技能 扩展 命令 スキル コマンド",
            systemImage: "book.closed"
        ),
        OrbitSettingsSearchEntry(
            id: "ext_memory",
            group: .contextExtensions,
            destinationKind: "memory",
            focusKey: "memory",
            requiresHost: true,
            titleEn: "Project Memory",
            titleZh: "项目记忆",
            titleJa: "プロジェクトメモリ",
            groupEn: "Context & Extensions",
            groupZh: "上下文与扩展",
            groupJa: "コンテキストと拡張",
            keywords: "project memory conventions architecture confirm delete hypothesis 项目记忆 确认 删除 プロジェクトメモリ 確認 削除",
            systemImage: "brain"
        ),
        OrbitSettingsSearchEntry(
            id: "ext_plugins",
            group: .contextExtensions,
            destinationKind: "plugins",
            focusKey: "plugins",
            requiresHost: true,
            titleEn: "Plugins",
            titleZh: "插件",
            titleJa: "プラグイン",
            groupEn: "Context & Extensions",
            groupZh: "上下文与扩展",
            groupJa: "コンテキストと拡張",
            keywords: "plugins wasm extensions enable disable capabilities 插件 扩展 启停 プラグイン 有効 無効",
            systemImage: "puzzlepiece.extension"
        ),
        OrbitSettingsSearchEntry(
            id: "ext_sandbox",
            group: .contextExtensions,
            destinationKind: "sandbox",
            focusKey: "sandbox",
            requiresHost: true,
            titleEn: "OS Sandbox",
            titleZh: "操作系统沙箱",
            titleJa: "OS サンドボックス",
            groupEn: "Context & Extensions",
            groupZh: "上下文与扩展",
            groupJa: "コンテキストと拡張",
            keywords: "sandbox os policy isolation workspace write strict read only network credential paths 沙箱 隔离 只读 网络 凭据路径 サンドボックス 隔離 ネットワーク",
            systemImage: "lock.shield"
        )
    ]

    private struct IndexedEntry {
        let entry: OrbitSettingsSearchEntry
        let titleEn: String
        let titleZh: String
        let titleJa: String
        let titles: String
        let groups: String
        let haystack: String

        init(entry: OrbitSettingsSearchEntry) {
            self.entry = entry
            let tEn = entry.titleEn.lowercased()
            let tZh = entry.titleZh.lowercased()
            let tJa = entry.titleJa.lowercased()
            self.titleEn = tEn
            self.titleZh = tZh
            self.titleJa = tJa
            let titles = "\(tEn) \(tZh) \(tJa)"
            let groups = "\(entry.groupEn) \(entry.groupZh) \(entry.groupJa)".lowercased()
            self.titles = titles
            self.groups = groups
            self.haystack = "\(titles) \(groups) \(entry.keywords.lowercased()) \(entry.destinationKind)"
        }
    }

    private static let indexedEntries: [IndexedEntry] = entries.map(IndexedEntry.init)

    static func search(query: String, hasHost: Bool = true) -> [OrbitSettingsSearchHit] {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return [] }
        let tokens = clean.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return [] }

        var hits: [OrbitSettingsSearchHit] = []
        for indexed in indexedEntries {
            var matchedAll = true
            var score = 0
            for tok in tokens {
                if !indexed.haystack.contains(tok) {
                    matchedAll = false
                    break
                }
                if indexed.titles.contains(tok) {
                    score += 30
                } else if indexed.groups.contains(tok) {
                    score += 15
                } else {
                    score += 8
                }
            }
            if matchedAll {
                if indexed.titleEn == clean || indexed.titleZh == clean || indexed.titleJa == clean {
                    score += 50
                } else if indexed.titleEn.hasPrefix(clean) || indexed.titleZh.hasPrefix(clean) || indexed.titleJa.hasPrefix(clean) {
                    score += 20
                }
                if !hasHost && indexed.entry.requiresHost {
                    score -= 2
                }
                hits.append(OrbitSettingsSearchHit(entry: indexed.entry, score: score))
            }
        }
        hits.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.entry.id < rhs.entry.id
        }
        return hits
    }
}

// MARK: - Bounded Non-Looping Pull-to-Refresh Helper (H-47, H-50, H-57)

enum OrbitSettingsRefreshHelper {
    @MainActor
    private final class SettleGate {
        private var resumed = false
        private var continuation: CheckedContinuation<Void, Never>?
        var workTask: Task<Void, Never>?
        var timeoutTask: Task<Void, Never>?

        func install(_ continuation: CheckedContinuation<Void, Never>) -> Bool {
            if resumed {
                continuation.resume()
                return false
            }
            self.continuation = continuation
            return true
        }

        func resumeOnce() {
            guard !resumed else { return }
            resumed = true
            workTask?.cancel()
            timeoutTask?.cancel()
            let cont = continuation
            continuation = nil
            cont?.resume()
        }
    }

    /// Ensures `.refreshable` async work settles cleanly within `[minSettleMs, maxWaitMs]`
    /// and never hangs on an unresponsive/non-cancellable UniFFI RPC or flickers on same-tick completion.
    @MainActor
    static func settle(
        minSettleMs: UInt64 = 160,
        maxWaitMs: UInt64 = 10_000,
        work: @escaping @MainActor () async -> Void
    ) async {
        guard !Task.isCancelled else { return }
        let startNs = DispatchTime.now().uptimeNanoseconds
        let gate = SettleGate()

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard gate.install(continuation) else { return }
                if Task.isCancelled {
                    gate.resumeOnce()
                    return
                }
                gate.workTask = Task { @MainActor in
                    await work()
                    gate.resumeOnce()
                }
                gate.timeoutTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: maxWaitMs * 1_000_000)
                    gate.resumeOnce()
                }
            }
        } onCancel: {
            Task { @MainActor in
                gate.resumeOnce()
            }
        }

        guard !Task.isCancelled else { return }
        let elapsedNs = DispatchTime.now().uptimeNanoseconds - startNs
        let minNs = minSettleMs * 1_000_000
        if elapsedNs < minNs {
            try? await Task.sleep(nanoseconds: minNs - elapsedNs)
        }
    }
}

// MARK: - Shared Grouped-Inset Settings Primitives & Focus Highlight

struct OrbitSettingsFocusHighlightModifier: ViewModifier {
    let key: String
    let activeFocusKey: String?
    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHighlighted = false

    func body(content: Content) -> some View {
        content
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        isHighlighted ? palette.accentSky : Color.clear,
                        lineWidth: isHighlighted ? 1.5 : 0
                    )
            )
            .task(id: activeFocusKey) {
                guard let activeFocusKey, activeFocusKey == key else {
                    isHighlighted = false
                    return
                }
                if reduceMotion {
                    isHighlighted = true
                } else {
                    withAnimation(OrbitMotion.ui) { isHighlighted = true }
                }
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard !Task.isCancelled else { return }
                if reduceMotion {
                    isHighlighted = false
                } else {
                    withAnimation(OrbitMotion.ui) { isHighlighted = false }
                }
            }
            .onDisappear {
                isHighlighted = false
            }
    }
}

/// Subtle list-row background pulse for native `.insetGrouped` `List` sections targeted by search jumps.
private struct OrbitSettingsListFocusBackground: View {
    let key: String
    let activeFocusKey: String?

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHighlighted = false

    var body: some View {
        ZStack {
            palette.elevated
            if isHighlighted {
                palette.accentSky.opacity(palette.isDark ? 0.14 : 0.08)
            }
        }
        .task(id: activeFocusKey) {
            guard let activeFocusKey, activeFocusKey == key else {
                isHighlighted = false
                return
            }
            if reduceMotion {
                isHighlighted = true
            } else {
                withAnimation(OrbitMotion.ui) { isHighlighted = true }
            }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            if reduceMotion {
                isHighlighted = false
            } else {
                withAnimation(OrbitMotion.ui) { isHighlighted = false }
            }
        }
        .onDisappear {
            isHighlighted = false
        }
    }
}

/// Pairs a `FfiPushDevicesSnapshot` strictly with the `hostId` it was fetched for to prevent cross-host leaks.
struct OrbitScopedPushSnapshot: Equatable {
    let hostId: String
    let snapshot: FfiPushDevicesSnapshot
}

extension View {
    func orbitSettingsFocusHighlight(_ key: String, activeFocusKey: String?) -> some View {
        modifier(OrbitSettingsFocusHighlightModifier(key: key, activeFocusKey: activeFocusKey))
    }
}

struct OrbitSettingsSectionHeader: View {
    let title: String
    var trailingTitle: String? = nil
    var trailingAction: (() -> Void)? = nil

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: OrbitSpacing.sm) {
            Text(title)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgMuted)
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: OrbitSpacing.xs)
            if let trailingTitle, let trailingAction {
                Button(action: trailingAction) {
                    Text(trailingTitle)
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.accentSky)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, OrbitSpacing.xs)
        .padding(.bottom, trailingAction == nil ? 2 : 0)
    }
}

struct OrbitSettingsNavRow: View {
    let icon: String
    let title: String
    let subtitle: String
    let destination: OrbitSettingsDestination

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        NavigationLink(value: destination) {
            HStack(spacing: OrbitSpacing.md) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .frame(width: 24, alignment: .center)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(OrbitTypography.meta(.regular))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .alignmentGuide(.listRowSeparatorLeading) { dimensions in
                    dimensions[.leading]
                }
            }
            .padding(.vertical, 10)
            .frame(minHeight: 54)
            .contentShape(Rectangle())
        }
        .listRowInsets(EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg))
        .listRowBackground(palette.elevated)
        .listRowSeparatorTint(palette.hairline)
    }
}

struct OrbitSettingsEmptyCard: View {
    let icon: String
    let title: String
    var subtitle: String? = nil

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        VStack(spacing: OrbitSpacing.sm) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(palette.fgMuted)
                .frame(width: 40, height: 40)
                .background(palette.subtleFill, in: Circle())
                .accessibilityHidden(true)

            Text(title)
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgPrimary)
                .multilineTextAlignment(.center)

            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, OrbitSpacing.xl)
        .orbitGroupedInsetCard()
        .accessibilityElement(children: .combine)
    }
}

struct OrbitSettingsLoadingCard: View {
    var message: String = OrbitL10n.tr("Loading…")
    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: OrbitSpacing.sm) {
            OrbitSpinnerRingView(color: palette.fgSecondary, size: 14)
                .accessibilityHidden(true)
            Text(message)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgMuted)
            Spacer(minLength: 0)
        }
        .padding(OrbitSpacing.lg)
        .orbitGroupedInsetCard()
        .accessibilityElement(children: .combine)
    }
}

struct OrbitSettingsErrorCard: View {
    let message: String
    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(alignment: .top, spacing: OrbitSpacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.danger)
                .padding(.top, 1)
                .accessibilityHidden(true)
            Text(message)
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.danger)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 12)
        .accessibilityElement(children: .combine)
    }
}

struct OrbitSettingsHostScopeBar: View {
    let hosts: [FfiHostCard]
    let selectedHostId: String
    let showsHeader: Bool
    let onSelect: (String) -> Void

    @Environment(\.orbitPalette) private var palette

    init(
        hosts: [FfiHostCard],
        selectedHostId: String,
        showsHeader: Bool = true,
        onSelect: @escaping (String) -> Void
    ) {
        self.hosts = hosts
        self.selectedHostId = selectedHostId
        self.showsHeader = showsHeader
        self.onSelect = onSelect
    }

    var body: some View {
        if hosts.count > 1 {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                if showsHeader {
                    Text(OrbitL10n.tr("Target Host"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, OrbitSpacing.xs)
                        .accessibilityAddTraits(.isHeader)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: OrbitSpacing.xs + 2) {
                        ForEach(hosts, id: \.hostId) { host in
                            let isSelected = host.hostId == selectedHostId
                            let compactName = OrbitFormatters.compactHostLabel(for: host, in: hosts)
                            Button {
                                OrbitHaptics.trigger(.selection)
                                onSelect(host.hostId)
                            } label: {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(palette.connectionColor(host.connectionState))
                                        .frame(width: 6, height: 6)
                                        .overlay(
                                            Circle()
                                                .strokeBorder(
                                                    isSelected ? palette.onPrimary.opacity(0.24) : Color.clear,
                                                    lineWidth: 0.5
                                                )
                                        )
                                        .accessibilityHidden(true)
                                    Text(compactName)
                                        .font(OrbitTypography.meta(isSelected ? .semibold : .medium))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .foregroundStyle(isSelected ? palette.onPrimary : palette.fgSecondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .frame(minHeight: 34)
                                .background(
                                    isSelected ? palette.primary : palette.elevated,
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(
                                            isSelected ? Color.clear : palette.hairline,
                                            lineWidth: 0.5
                                        )
                                )
                                .frame(minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(compactName)
                            .accessibilityValue(OrbitFormatters.connectionLabel(host.connectionState))
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
        }
    }
}

/// Non-blocking transient toast overlay mounted inside `.fullScreenCover` surfaces (Settings & Automations)
/// so `store.showToast(...)` feedback stays visible above the cover chrome.
struct OrbitFullScreenToastOverlay: View {
    @ObservedObject var store: OrbitIosStore
    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack {
            if let message = store.toastMessage, !message.isEmpty {
                HStack(spacing: OrbitSpacing.sm) {
                    Image(systemName: store.toastIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(OrbitTypography.iconSmall)
                        .foregroundStyle(store.toastIsWarning ? palette.warning : palette.direct)
                        .accessibilityHidden(true)
                    Text(message)
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(2)
                }
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, OrbitSpacing.sm)
                .orbitGlassSurface(
                    in: Capsule(),
                    fallbackFill: palette.elevated,
                    fallbackBorder: palette.borderDefault,
                    fallbackShadowOpacity: 0.14
                )
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.top, OrbitSpacing.sm)
                .accessibilityElement(children: .combine)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
            Spacer(minLength: 0)
        }
        .allowsHitTesting(false)
        .animation(OrbitMotion.resolve(OrbitMotion.overlay, reduceMotion: reduceMotion), value: store.toastMessage)
    }
}

// MARK: - Settings Root (Full-Screen Single-Stack 4-Group Hierarchy)

struct SettingsAndQuotasSheet: View {
    @ObservedObject var store: OrbitIosStore
    @Binding var appearanceRaw: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    @State private var navPath: [OrbitSettingsDestination] = []
    @State private var searchQuery: String = ""
    @State private var targetHostId: String = ""
    @State private var rootScopeEpoch: UInt64 = 0
    @State private var pushSnapshotsByHost: [String: FfiPushDevicesSnapshot] = [:]
    @State private var showResetVaultConfirmation: Bool = false

    private var resolvedHostId: String {
        let trimmed = targetHostId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, store.hosts.contains(where: { $0.hostId == trimmed }) {
            return trimmed
        }
        if let selected = store.selectedHostId?.trimmingCharacters(in: .whitespacesAndNewlines), !selected.isEmpty {
            return selected
        }
        return store.hosts.first?.hostId ?? ""
    }

    private var selectedAppearance: OrbitAppearanceMode {
        OrbitAppearanceMode.fromStorage(appearanceRaw)
    }

    private var searchHits: [OrbitSettingsSearchHit] {
        OrbitSettingsSearchCatalog.search(query: searchQuery, hasHost: !store.hosts.isEmpty)
    }

    private var appVersionLabel: String {
        let short = store.appShortVersion
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "v\(short) (\(build))"
    }

    private var languageSummary: String {
        switch store.preferredLanguageCode {
        case "en": return "English"
        case "zh-Hans": return "简体中文"
        case "ja": return "日本語"
        default: return OrbitL10n.tr("System")
        }
    }

    private var notificationsSummary: String {
        let target = resolvedHostId
        if target.isEmpty {
            return store.liveActivitiesEnabled ? OrbitL10n.tr("Enabled") : OrbitL10n.tr("Off")
        }
        if let prefs = pushSnapshotsByHost[target]?.preferences {
            return prefs.enabled ? OrbitL10n.tr("Enabled") : OrbitL10n.tr("Off")
        }
        return OrbitL10n.tr("Alerts & Live Activity")
    }

    private var cloudSyncSummary: String {
        guard let st = store.cloudSyncStatus else {
            return OrbitL10n.tr("Not Connected")
        }
        switch st.state {
        case .signedOut: return OrbitL10n.tr("Not Connected")
        case .locked: return OrbitL10n.tr("Locked")
        case .syncing: return OrbitL10n.tr("Syncing…")
        case .error: return OrbitL10n.tr("Auth Expired")
        case .ready:
            if let login = st.accountLogin, !login.isEmpty {
                return (st.authProvider == "github" && !login.contains("@")) ? "@\(login)" : login
            }
            return OrbitL10n.tr("Synced")
        }
    }

    private var rootPushScopeKey: String {
        "\(resolvedHostId)::\(rootScopeEpoch)"
    }

    var body: some View {
        NavigationStack(path: $navPath) {
            List {
                if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    searchResultsSection
                } else {
                    if store.hosts.count > 1 {
                        Section {
                            OrbitSettingsHostScopeBar(
                                hosts: store.hosts,
                                selectedHostId: resolvedHostId,
                                showsHeader: false
                            ) { nextHost in
                                targetHostId = nextHost
                                rootScopeEpoch &+= 1
                            }
                            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                        } header: {
                            listSectionHeader(OrbitL10n.tr("Target Host"))
                        }
                    }

                    preferencesGroup
                    fleetSyncGroup
                    agentsSafetyGroup
                    contextExtensionsGroup

                    if store.core == nil {
                        vaultRecoverySection
                    }

                    footerSummary
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(palette.groupedCanvas.ignoresSafeArea())
            .environment(\.defaultMinListRowHeight, OrbitSpacing.hitTarget)
            .orbitSoftScrollEdgeEffect()
            .refreshable {
                let hostId = resolvedHostId
                await OrbitSettingsRefreshHelper.settle {
                    store.reloadFleet()
                    store.refreshCloudSyncStatus()
                    guard !hostId.isEmpty else { return }
                    store.reloadHostDetail(hostId)
                    if hostId == store.selectedHostId {
                        store.refreshQuotas()
                    } else {
                        _ = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
                            core.refreshQuotas(hostId: hid)
                        }
                    }
                    await loadScopedPushSnapshot(for: hostId)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(OrbitL10n.tr("Settings"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(
                text: $searchQuery,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: Text(OrbitL10n.tr("Search settings"))
            )
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                    }
                    .accessibilityLabel(OrbitL10n.tr("Close"))
                }
            }
            .navigationDestination(for: OrbitSettingsDestination.self) { dest in
                destinationView(for: dest)
                    .environment(\.orbitPalette, palette)
            }
            .confirmationDialog(
                OrbitL10n.tr("Reset Local Store"),
                isPresented: $showResetVaultConfirmation,
                titleVisibility: .visible
            ) {
                Button(OrbitL10n.tr("Reset Local Store"), role: .destructive) {
                    OrbitHaptics.trigger(.warning)
                    pushSnapshotsByHost = [:]
                    store.resetLocalVaultAndReinitialize()
                }
                Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
            } message: {
                Text(OrbitL10n.tr("This resets the local Orbit store and removes locally cached data on this device."))
            }
        }
        .overlay(alignment: .top) {
            OrbitFullScreenToastOverlay(store: store)
                .environment(\.orbitPalette, palette)
        }
        .onAppear {
            // Migrate any legacy appearance storage (`graphite` / `oled`) strictly into 3 modes (H-58)
            let normalizedAppearance = OrbitAppearanceMode.fromStorage(appearanceRaw).rawValue
            if appearanceRaw != normalizedAppearance {
                appearanceRaw = normalizedAppearance
            }
            if targetHostId.isEmpty {
                targetHostId = store.selectedHostId ?? store.hosts.first?.hostId ?? ""
            }
            if let pendingSection = store.pendingSettingsInitialSection {
                store.pendingSettingsInitialSection = nil
                if navPath.isEmpty {
                    if pendingSection == "hosts" {
                        navPath = [.hosts()]
                    } else if pendingSection == "archived_sessions" || pendingSection == "archived" {
                        navPath = [.archivedSessions()]
                    }
                }
            }
        }
        .task {
            store.refreshCloudSyncStatus()
        }
        .task(id: rootPushScopeKey) {
            await loadScopedPushSnapshot(for: resolvedHostId)
        }
        .onChange(of: store.selectedHostId) { _, nextSelected in
            rootScopeEpoch &+= 1
            if let nextSelected, !nextSelected.isEmpty {
                targetHostId = nextSelected
            }
        }
        .onChange(of: store.hosts.map(\.hostId)) { _, hostIds in
            let validIds = Set(hostIds)
            pushSnapshotsByHost = pushSnapshotsByHost.filter { validIds.contains($0.key) }
        }
    }

    @MainActor
    private func loadScopedPushSnapshot(for hostId: String) async {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
            try core.listPushDevices(hostId: hid)
        }
        guard !Task.isCancelled else { return }
        if case let .success(snap) = outcome {
            pushSnapshotsByHost[target] = snap
            if target == store.selectedHostId {
                store.pushDevicesSnapshot = snap
            }
        }
    }

    private func listSectionHeader(_ title: String) -> some View {
        Text(title)
            .font(OrbitTypography.meta(.medium))
            .foregroundStyle(palette.fgMuted)
    }

    // MARK: - Search Results

    @ViewBuilder
    private var searchResultsSection: some View {
        if searchHits.isEmpty {
            Section {
                if #available(iOS 17.0, *) {
                    ContentUnavailableView {
                        Label(OrbitL10n.tr("No Matching Settings"), systemImage: "magnifyingglass")
                            .foregroundStyle(palette.fgPrimary)
                    } description: {
                        Text(OrbitL10n.tr("Try another keyword in English, 中文, or 日本語."))
                            .foregroundStyle(palette.fgMuted)
                    } actions: {
                        Button {
                            OrbitHaptics.trigger(.selection)
                            searchQuery = ""
                        } label: {
                            Text(OrbitL10n.tr("Clear Search"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.primary)
                                .padding(.horizontal, OrbitSpacing.sm)
                                .frame(minHeight: OrbitSpacing.hitTarget - 10)
                        }
                        .buttonStyle(.bordered)
                        .tint(palette.primary)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, OrbitSpacing.lg)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } else {
                    VStack(spacing: OrbitSpacing.md) {
                        OrbitSettingsEmptyCard(
                            icon: "magnifyingglass",
                            title: OrbitL10n.tr("No Matching Settings"),
                            subtitle: OrbitL10n.tr("Try another keyword in English, 中文, or 日本語.")
                        )
                        Button {
                            OrbitHaptics.trigger(.selection)
                            searchQuery = ""
                        } label: {
                            Text(OrbitL10n.tr("Clear Search"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.primary)
                                .padding(.horizontal, 14)
                                .frame(minHeight: OrbitSpacing.hitTarget)
                        }
                        .buttonStyle(.bordered)
                        .tint(palette.primary)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowInsets(EdgeInsets(top: OrbitSpacing.sm, leading: 0, bottom: OrbitSpacing.sm, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }
        } else {
            Section {
                ForEach(searchHits) { hit in
                    Button {
                        OrbitHaptics.trigger(.selection)
                        let dest = hit.entry.destination(resolvedHostId: resolvedHostId)
                        searchQuery = ""
                        navPath.append(dest)
                    } label: {
                        HStack(spacing: OrbitSpacing.md) {
                            Image(systemName: hit.entry.systemImage)
                                .font(.system(size: 14.5, weight: .medium))
                                .foregroundStyle(palette.fgPrimary)
                                .frame(width: 24, alignment: .center)
                                .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(hit.entry.localizedTitle(preferredLanguageCode: store.preferredLanguageCode))
                                    .font(OrbitTypography.subhead(.medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(2)
                                Text(hit.entry.localizedGroup(preferredLanguageCode: store.preferredLanguageCode))
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .alignmentGuide(.listRowSeparatorLeading) { dimensions in
                                dimensions[.leading]
                            }

                            Image(systemName: "chevron.right")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(palette.fgFaint)
                                .accessibilityHidden(true)
                        }
                        .padding(.vertical, 10)
                        .frame(minHeight: 54)
                        .contentShape(Rectangle())
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg))
                    .listRowBackground(palette.elevated)
                    .listRowSeparatorTint(palette.hairline)
                }
            }
        }
    }

    // MARK: - 4 Canonical Groups

    private var preferencesGroup: some View {
        Section {
            OrbitSettingsNavRow(
                icon: "slider.horizontal.3",
                title: OrbitL10n.tr("General"),
                subtitle: "\(languageSummary) · \(OrbitFormatters.sessionModeLabel(OrbitIosStore.sessionModeFromRaw(store.defaultPermissionModeRaw)))",
                destination: .general()
            )
            OrbitSettingsNavRow(
                icon: selectedAppearance.systemImage,
                title: OrbitL10n.tr("Appearance"),
                subtitle: selectedAppearance.label,
                destination: .appearance()
            )
            OrbitSettingsNavRow(
                icon: "bell",
                title: OrbitL10n.tr("Notifications"),
                subtitle: notificationsSummary,
                destination: .notifications()
            )
        } header: {
            listSectionHeader(OrbitL10n.tr("Preferences"))
        }
    }

    private var archivedSessionsSummary: String {
        let count = store.archivedAgentsCount
        if count <= 0 {
            return OrbitL10n.tr("No archived sessions")
        }
        if count == 1 {
            return OrbitL10n.tr("1 archived session")
        }
        return OrbitL10n.fmt("%d archived sessions", count)
    }

    private var fleetSyncGroup: some View {
        Section {
            OrbitSettingsNavRow(
                icon: "server.rack",
                title: OrbitL10n.tr("Hosts"),
                subtitle: store.hosts.count == 1
                    ? OrbitL10n.tr("1 host paired")
                    : OrbitL10n.fmt("%d hosts paired", store.hosts.count),
                destination: .hosts()
            )
            OrbitSettingsNavRow(
                icon: "icloud",
                title: OrbitL10n.tr("Cloud Sync"),
                subtitle: cloudSyncSummary,
                destination: .cloudSync()
            )
            OrbitSettingsNavRow(
                icon: "archivebox",
                title: OrbitL10n.tr("Archived Sessions"),
                subtitle: archivedSessionsSummary,
                destination: .archivedSessions()
            )
        } header: {
            listSectionHeader(OrbitL10n.tr("Fleet & Sync"))
        }
    }

    private var agentsSafetyGroup: some View {
        Section {
            OrbitSettingsNavRow(
                icon: "cpu",
                title: OrbitL10n.tr("Agents & Models"),
                subtitle: OrbitL10n.tr("Default provider, models & ACP registry"),
                destination: .agentsModels()
            )
            OrbitSettingsNavRow(
                icon: "shield.lefthalf.filled",
                title: OrbitL10n.tr("Permissions & Guardian"),
                subtitle: OrbitL10n.tr("Guardian policy & permission rules"),
                destination: .permissionsGuardian()
            )
            OrbitSettingsNavRow(
                icon: "chart.bar",
                title: OrbitL10n.tr("Usage & Quotas"),
                subtitle: OrbitL10n.tr("Spend, token insights & rate limits"),
                destination: .usageQuotas()
            )
        } header: {
            listSectionHeader(OrbitL10n.tr("Agents & Safety"))
        }
    }

    private var contextExtensionsGroup: some View {
        Section {
            OrbitSettingsNavRow(
                icon: "powerplug",
                title: OrbitL10n.tr("MCP Servers"),
                subtitle: OrbitL10n.tr("External Model Context Protocol tools"),
                destination: .mcp()
            )
            OrbitSettingsNavRow(
                icon: "book.closed",
                title: OrbitL10n.tr("Skills"),
                subtitle: OrbitL10n.tr("Installed workflows & slash skills"),
                destination: .skills()
            )
            OrbitSettingsNavRow(
                icon: "brain",
                title: OrbitL10n.tr("Project Memory"),
                subtitle: OrbitL10n.tr("Conventions & learned project context"),
                destination: .memory()
            )
            OrbitSettingsNavRow(
                icon: "puzzlepiece.extension",
                title: OrbitL10n.tr("Plugins"),
                subtitle: OrbitL10n.tr("Installed WASM plugins"),
                destination: .plugins()
            )
            OrbitSettingsNavRow(
                icon: "lock.shield",
                title: OrbitL10n.tr("OS Sandbox"),
                subtitle: OrbitL10n.tr("Filesystem & network isolation policy"),
                destination: .sandbox()
            )
        } header: {
            listSectionHeader(OrbitL10n.tr("Context & Extensions"))
        }
    }

    private var vaultRecoverySection: some View {
        Section {
            if let err = store.lastError, !err.isEmpty {
                HStack(alignment: .top, spacing: OrbitSpacing.sm) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.danger)
                        .padding(.top, 1)
                        .accessibilityHidden(true)
                    Text(err)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.danger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 10)
                .accessibilityElement(children: .combine)
                .listRowInsets(EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg))
                .listRowBackground(palette.elevated)
                .listRowSeparatorTint(palette.hairline)
            }

            Button(role: .destructive) {
                OrbitHaptics.trigger(.warning)
                showResetVaultConfirmation = true
            } label: {
                Text(OrbitL10n.tr("Reset Local Store"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.danger)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget, alignment: .center)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
            }
            .listRowInsets(EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg))
            .listRowBackground(palette.elevated)
            .listRowSeparatorTint(palette.hairline)
        } header: {
            listSectionHeader(OrbitL10n.tr("Local Store Recovery"))
        }
    }

    private var footerSummary: some View {
        Section {
            EmptyView()
        } footer: {
            Text("Orbit \(appVersionLabel) · Noise NK E2EE")
                .font(OrbitTypography.meta(.regular))
                .monospacedDigit()
                .foregroundStyle(palette.fgFaint)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.bottom, OrbitSpacing.sm)
        }
    }

    // MARK: - Single NavigationStack Destination Router (All 15 Subpages)

    @ViewBuilder
    private func destinationView(for dest: OrbitSettingsDestination) -> some View {
        switch dest {
        case let .general(focusKey):
            OrbitSettingsGeneralPage(store: store, composerState: store.composerState, focusKey: focusKey)
        case let .appearance(focusKey):
            OrbitSettingsAppearancePage(store: store, appearanceRaw: $appearanceRaw, focusKey: focusKey)
        case let .notifications(focusKey):
            let scopedHostId = resolvedHostId
            let scopedCached = pushSnapshotsByHost[scopedHostId].map {
                OrbitScopedPushSnapshot(hostId: scopedHostId, snapshot: $0)
            }
            OrbitSettingsNotificationsPage(
                store: store,
                hostId: scopedHostId,
                rootEpoch: rootScopeEpoch,
                focusKey: focusKey,
                cachedSnapshot: scopedCached,
                onSnapshotUpdated: { updatedHostId, snap in
                    pushSnapshotsByHost[updatedHostId] = snap
                }
            )
        case let .hosts(focusKey):
            OrbitSettingsHostsPage(
                store: store,
                focusKey: focusKey,
                onSelectHostDetail: { hostId in
                    navPath.append(.hostDetail(hostId: hostId))
                },
                onOpenPairHost: {
                    navPath.append(.pairHost())
                }
            )
        case let .hostDetail(hostId, focusKey):
            OrbitSettingsHostDetailPage(
                store: store,
                hostId: hostId,
                focusKey: focusKey,
                onHostRemoved: {
                    if !navPath.isEmpty {
                        navPath.removeLast()
                    }
                    if store.hosts.isEmpty {
                        dismiss()
                    }
                }
            )
        case let .pairHost(focusKey):
            OrbitSettingsPairHostPage(
                store: store,
                focusKey: focusKey,
                onPaired: {
                    if !navPath.isEmpty {
                        navPath.removeLast()
                    }
                }
            )
        case let .cloudSync(focusKey):
            OrbitSettingsCloudSyncPage(store: store, focusKey: focusKey)
        case let .archivedSessions(focusKey):
            OrbitSettingsArchivedSessionsPage(
                store: store,
                focusKey: focusKey,
                onCloseAll: { dismiss() }
            )
        case let .agentsModels(focusKey):
            OrbitSettingsAgentsModelsPage(
                store: store,
                hostId: resolvedHostId,
                rootEpoch: rootScopeEpoch,
                focusKey: focusKey
            )
        case let .permissionsGuardian(focusKey):
            OrbitSettingsPermissionsGuardianPage(
                store: store,
                hostId: resolvedHostId,
                rootEpoch: rootScopeEpoch,
                focusKey: focusKey
            )
        case let .usageQuotas(focusKey):
            OrbitSettingsUsageQuotasPage(
                store: store,
                hostId: resolvedHostId,
                rootEpoch: rootScopeEpoch,
                focusKey: focusKey
            )
        case let .mcp(focusKey):
            OrbitSettingsMcpPage(
                store: store,
                hostId: resolvedHostId,
                rootEpoch: rootScopeEpoch,
                focusKey: focusKey
            )
        case let .skills(focusKey):
            OrbitSettingsSkillsPage(
                store: store,
                hostId: resolvedHostId,
                rootEpoch: rootScopeEpoch,
                focusKey: focusKey
            )
        case let .memory(focusKey):
            OrbitSettingsMemoryPage(
                store: store,
                hostId: resolvedHostId,
                rootEpoch: rootScopeEpoch,
                focusKey: focusKey
            )
        case let .plugins(focusKey):
            OrbitSettingsPluginsPage(
                store: store,
                hostId: resolvedHostId,
                rootEpoch: rootScopeEpoch,
                focusKey: focusKey
            )
        case let .sandbox(focusKey):
            OrbitSettingsSandboxPage(
                store: store,
                hostId: resolvedHostId,
                rootEpoch: rootScopeEpoch,
                focusKey: focusKey
            )
        }
    }
}

// MARK: - Group 1: Preferences Subpages (General, Appearance, Notifications)

struct OrbitSettingsGeneralPage: View {
    @ObservedObject var store: OrbitIosStore
    @ObservedObject var composerState: OrbitComposerState
    let focusKey: String?

    private static let defaultSendBehaviorDefaultsKey = "orbit.ios.defaultSendBehavior"

    @Environment(\.orbitPalette) private var palette
    @AppStorage(OrbitSettingsGeneralPage.defaultSendBehaviorDefaultsKey) private var savedSendBehaviorRaw: String = OrbitComposerDeliveryBehavior.queue.rawValue

    private let permissionModes: [(mode: FfiSessionMode, title: String, subtitle: String)] = [
        (.default, "Always Ask", "Prompt before edits, commands, and external tools"),
        (.auto, "Auto (Guardian)", "Auto-approve safe actions using your Guardian policy"),
        (.acceptEdits, "Accept Edits", "Auto-accept workspace file edits, prompt on shell commands"),
        (.fullAccess, "Full Access", "Execute edits and commands without prompts")
    ]

    private let languages: [(code: String, label: String)] = [
        ("", "System"),
        ("en", "English"),
        ("zh-Hans", "简体中文"),
        ("ja", "日本語")
    ]

    private var activeDeliveryBehavior: OrbitComposerDeliveryBehavior {
        OrbitComposerDeliveryBehavior.fromStorage(savedSendBehaviorRaw)
    }

    private var appVersionLabel: String {
        let short = store.appShortVersion
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    private var rowInsets: EdgeInsets {
        EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg)
    }

    var body: some View {
        let currentPermissionMode = OrbitIosStore.sessionModeFromRaw(store.defaultPermissionModeRaw)
        List {
            // 1. Default Permission Mode (EXCLUSIVELY here — H-55)
            Section {
                ForEach(Array(permissionModes.enumerated()), id: \.offset) { _, item in
                    let selected = currentPermissionMode == item.mode
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.setDefaultPermissionMode(item.mode)
                    } label: {
                        HStack(spacing: OrbitSpacing.md) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(OrbitL10n.tr(item.title))
                                    .font(OrbitTypography.subhead(selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? palette.primary : palette.fgPrimary)
                                Text(OrbitL10n.tr(item.subtitle))
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            if selected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(palette.primary)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.vertical, 10)
                        .frame(minHeight: 52)
                        .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .listRowInsets(rowInsets)
                    .listRowBackground(
                        OrbitSettingsListFocusBackground(key: "default_mode", activeFocusKey: focusKey)
                    )
                    .listRowSeparatorTint(palette.hairline)
                }
            } header: {
                sectionHeader(OrbitL10n.tr("Default Permission Mode"))
            }

            // 2. Default Send Behavior While Running
            Section {
                sendBehaviorRow(
                    behavior: .queue,
                    title: OrbitL10n.tr("Queue"),
                    subtitle: OrbitL10n.tr("Deliver after the current turn completes")
                )
                sendBehaviorRow(
                    behavior: .steer,
                    title: OrbitL10n.tr("Steer"),
                    subtitle: OrbitL10n.tr("Inject guidance mid-turn where supported")
                )
                Toggle(isOn: Binding(
                    get: { store.composerState.enterToSend },
                    set: { enabled in
                        OrbitHaptics.trigger(.selection)
                        store.composerState.setEnterToSend(enabled)
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Return Key Sends Message"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                        Text(OrbitL10n.tr("Use the keyboard's bottom-right key to send prompts"))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                .tint(palette.primary)
                .padding(.vertical, 10)
                .frame(minHeight: 52)
                .listRowInsets(rowInsets)
                .listRowBackground(
                    OrbitSettingsListFocusBackground(key: "send_behavior", activeFocusKey: focusKey)
                )
                .listRowSeparatorTint(palette.hairline)
            } header: {
                sectionHeader(OrbitL10n.tr("Default Send Behavior While Running"))
            }

            // 3. Language
            Section {
                ForEach(languages, id: \.code) { lang in
                    let isSelected = store.preferredLanguageCode == lang.code
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.setPreferredLanguage(lang.code)
                    } label: {
                        HStack {
                            Text(lang.code.isEmpty ? OrbitL10n.tr(lang.label) : lang.label)
                                .font(OrbitTypography.subhead(isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? palette.primary : palette.fgPrimary)
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(palette.primary)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.vertical, 10)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .listRowInsets(rowInsets)
                    .listRowBackground(
                        OrbitSettingsListFocusBackground(key: "language", activeFocusKey: focusKey)
                    )
                    .listRowSeparatorTint(palette.hairline)
                }
            } header: {
                sectionHeader(OrbitL10n.tr("Language"))
            }

            // 4. Workspace & Reading
            Section {
                HStack(spacing: OrbitSpacing.md) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Default Execution Mode"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                        Text(store.draftUseWorktree ? OrbitL10n.tr("Isolated Git Worktree") : OrbitL10n.tr("Direct Local Folder"))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                    Spacer(minLength: OrbitSpacing.sm)
                    Picker(
                        OrbitL10n.tr("Default Execution Mode"),
                        selection: Binding(
                            get: { store.draftUseWorktree },
                            set: { nextVal in
                                OrbitHaptics.trigger(.selection)
                                store.setDraftUseWorktree(nextVal)
                            }
                        )
                    ) {
                        Text(OrbitL10n.tr("Local")).tag(false)
                        Text(OrbitL10n.tr("Worktree")).tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 156)
                }
                .padding(.vertical, 10)
                .frame(minHeight: 52)
                .listRowInsets(rowInsets)
                .listRowBackground(palette.elevated)
                .listRowSeparatorTint(palette.hairline)

                VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Step display"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                        Text(OrbitL10n.tr("Control how thinking and tool step groups expand during runs. Earlier folded steps and item details always stay collapsed."))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Picker(
                        OrbitL10n.tr("Step display"),
                        selection: Binding(
                            get: { store.stepDisplayMode },
                            set: { nextMode in
                                guard nextMode != store.stepDisplayMode else { return }
                                OrbitHaptics.trigger(.selection)
                                store.setStepDisplayMode(nextMode.ffiValue)
                            }
                        )
                    ) {
                        ForEach(OrbitStepDisplayMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
                .padding(.vertical, 10)
                .frame(minHeight: 52)
                .listRowInsets(rowInsets)
                .listRowBackground(
                    OrbitSettingsListFocusBackground(key: "step_display", activeFocusKey: focusKey)
                )
                .listRowSeparatorTint(palette.hairline)
            } header: {
                sectionHeader(OrbitL10n.tr("Workspace & Reading"))
            }

            // 5. About
            Section {
                LabeledContent {
                    Text(appVersionLabel)
                        .font(OrbitTypography.code(.regular))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgMuted)
                } label: {
                    Text(OrbitL10n.tr("Version"))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgPrimary)
                }
                .padding(.vertical, 10)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .listRowInsets(rowInsets)
                .listRowBackground(palette.elevated)
                .listRowSeparatorTint(palette.hairline)

                LabeledContent {
                    Text("Noise NK · E2EE")
                        .font(OrbitTypography.code(.regular))
                        .foregroundStyle(palette.fgMuted)
                } label: {
                    Text(OrbitL10n.tr("Encryption"))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgPrimary)
                }
                .padding(.vertical, 10)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .listRowInsets(rowInsets)
                .listRowBackground(palette.elevated)
                .listRowSeparatorTint(palette.hairline)
            } header: {
                sectionHeader(OrbitL10n.tr("About"))
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(palette.groupedCanvas.ignoresSafeArea())
        .environment(\.defaultMinListRowHeight, OrbitSpacing.hitTarget)
        .orbitSoftScrollEdgeEffect()
        .navigationTitle(OrbitL10n.tr("General"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            let currentRaw = store.composerState.deliveryBehavior.rawValue
            if savedSendBehaviorRaw != currentRaw {
                savedSendBehaviorRaw = currentRaw
            }
        }
        .onChange(of: savedSendBehaviorRaw) { _, newRaw in
            let parsed = OrbitComposerDeliveryBehavior.fromStorage(newRaw)
            if store.composerState.deliveryBehavior != parsed {
                store.composerState.deliveryBehavior = parsed
            }
        }
        .onChange(of: store.composerState.deliveryBehavior) { _, newBehavior in
            if savedSendBehaviorRaw != newBehavior.rawValue {
                savedSendBehaviorRaw = newBehavior.rawValue
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(OrbitTypography.meta(.medium))
            .foregroundStyle(palette.fgMuted)
    }

    private func sendBehaviorRow(
        behavior: OrbitComposerDeliveryBehavior,
        title: String,
        subtitle: String
    ) -> some View {
        let selected = activeDeliveryBehavior == behavior
        return Button {
            OrbitHaptics.trigger(.selection)
            savedSendBehaviorRaw = behavior.rawValue
            store.setDefaultSendBehavior(behavior)
        } label: {
            HStack(spacing: OrbitSpacing.md) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(OrbitTypography.subhead(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? palette.primary : palette.fgPrimary)
                    Text(subtitle)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.primary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 10)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .listRowInsets(rowInsets)
        .listRowBackground(
            OrbitSettingsListFocusBackground(key: "send_behavior", activeFocusKey: focusKey)
        )
        .listRowSeparatorTint(palette.hairline)
    }
}

struct OrbitSettingsAppearancePage: View {
    @ObservedObject var store: OrbitIosStore
    @Binding var appearanceRaw: String
    let focusKey: String?

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var selectedMode: OrbitAppearanceMode {
        OrbitAppearanceMode.fromStorage(appearanceRaw)
    }

    var body: some View {
        List {
            Section {
                Picker(
                    OrbitL10n.tr("Theme"),
                    selection: Binding(
                        get: { selectedMode },
                        set: { mode in
                            guard mode != selectedMode else { return }
                            OrbitHaptics.trigger(.selection)
                            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                appearanceRaw = mode.rawValue
                            }
                            store.setAppearanceMode(mode.rawValue)
                        }
                    )
                ) {
                    ForEach(OrbitAppearanceMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .padding(.vertical, 10)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .listRowInsets(EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg))
                .listRowBackground(
                    OrbitSettingsListFocusBackground(key: "appearance", activeFocusKey: focusKey)
                )
                .listRowSeparatorTint(palette.hairline)
            } header: {
                Text(OrbitL10n.tr("Theme"))
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgMuted)
            } footer: {
                Text(OrbitL10n.tr("System automatically follows your iOS Light and Dark appearance."))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(palette.groupedCanvas.ignoresSafeArea())
        .environment(\.defaultMinListRowHeight, OrbitSpacing.hitTarget)
        .orbitSoftScrollEdgeEffect()
        .navigationTitle(OrbitL10n.tr("Appearance"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            let normalized = OrbitAppearanceMode.fromStorage(appearanceRaw).rawValue
            if appearanceRaw != normalized {
                appearanceRaw = normalized
            }
        }
    }
}

struct OrbitSettingsNotificationsPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let rootEpoch: UInt64
    let focusKey: String?
    let cachedSnapshot: OrbitScopedPushSnapshot?
    let onSnapshotUpdated: ((String, FfiPushDevicesSnapshot) -> Void)?

    @Environment(\.orbitPalette) private var palette
    @State private var snapshot: FfiPushDevicesSnapshot? = nil
    @State private var snapshotHostId: String = ""
    @State private var loadedScopeKey: String = ""
    @State private var loading: Bool = false
    @State private var saving: Bool = false
    @State private var errorText: String? = nil
    @State private var scopeNonce: UInt64 = 0
    @State private var loadNonce: UInt64 = 0
    @State private var retryTask: Task<Void, Never>? = nil
    @State private var saveTask: Task<Void, Never>? = nil

    init(
        store: OrbitIosStore,
        hostId: String,
        rootEpoch: UInt64,
        focusKey: String?,
        cachedSnapshot: OrbitScopedPushSnapshot? = nil,
        onSnapshotUpdated: ((String, FfiPushDevicesSnapshot) -> Void)? = nil
    ) {
        self.store = store
        self.hostId = hostId
        self.rootEpoch = rootEpoch
        self.focusKey = focusKey
        self.cachedSnapshot = cachedSnapshot
        self.onSnapshotUpdated = onSnapshotUpdated
    }

    private var normalizedHostId: String {
        hostId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var scopeKey: String {
        "\(normalizedHostId)::\(rootEpoch)"
    }

    /// Strictly bound to `normalizedHostId` — never falls back to un-keyed `store.pushDevicesSnapshot`
    /// or synthetic defaults so another host's preferences can never leak into or overwrite `hostId`.
    private var activePrefs: FfiPushPreferences? {
        let target = normalizedHostId
        guard !target.isEmpty else { return nil }
        if let snapshot, snapshotHostId == target {
            return snapshot.preferences
        }
        if let cachedSnapshot, cachedSnapshot.hostId == target {
            return cachedSnapshot.snapshot.preferences
        }
        return nil
    }

    private var isAwaitingLoad: Bool {
        loading || loadedScopeKey != scopeKey
    }

    private var canMutatePrefs: Bool {
        let target = normalizedHostId
        return !target.isEmpty
            && !loading
            && !saving
            && loadedScopeKey == scopeKey
            && snapshot != nil
            && snapshotHostId == target
    }

    private var scopedHostCompactName: String? {
        guard store.hosts.count > 1 else { return nil }
        let target = normalizedHostId
        guard !target.isEmpty,
              let host = store.hosts.first(where: { $0.hostId == target }) else {
            return nil
        }
        return OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
    }

    private var rowInsets: EdgeInsets {
        EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg)
    }

    var body: some View {
        let target = normalizedHostId
        let livePrefs = activePrefs
        let masterLocked = !canMutatePrefs

        List {
            // 1. Live Activity (iOS Dynamic Island & Lock Screen)
            Section {
                Toggle(isOn: Binding(
                    get: { store.liveActivitiesEnabled },
                    set: { enabled in
                        OrbitHaptics.trigger(.selection)
                        store.setLiveActivitiesEnabled(enabled)
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Live Activity"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                        Text(OrbitL10n.tr("Dynamic Island & Lock Screen agent status + approval badge"))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                .tint(palette.direct)
                .padding(.vertical, 10)
                .frame(minHeight: 54)
                .listRowInsets(rowInsets)
                .listRowBackground(
                    OrbitSettingsListFocusBackground(key: "notifications", activeFocusKey: focusKey)
                )
                .listRowSeparatorTint(palette.hairline)
            } header: {
                Text(OrbitL10n.tr("Live Activity"))
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgMuted)
            }

            // 2. Notification Preferences (Pruned H-53: ONLY meaningful toggles, ZERO token/test card!)
            Section {
                if let err = errorText, !err.isEmpty {
                    HStack(alignment: .top, spacing: OrbitSpacing.sm) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.danger)
                            .padding(.top, 1)
                            .accessibilityHidden(true)
                        Text(err)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.danger)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 10)
                    .accessibilityElement(children: .combine)
                    .listRowInsets(rowInsets)
                    .listRowBackground(palette.elevated)
                    .listRowSeparatorTint(palette.hairline)
                }

                if target.isEmpty {
                    alertsEmptyStateRow(
                        icon: "bell.slash",
                        title: OrbitL10n.tr("No Host Selected"),
                        subtitle: OrbitL10n.tr("Pair or select a host to manage alert preferences."),
                        showRetry: false
                    )
                } else if isAwaitingLoad && livePrefs == nil {
                    HStack(spacing: OrbitSpacing.sm) {
                        OrbitSpinnerRingView(color: palette.fgSecondary, size: 14)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Loading…"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgMuted)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 12)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .accessibilityElement(children: .combine)
                    .listRowInsets(rowInsets)
                    .listRowBackground(palette.elevated)
                    .listRowSeparatorTint(palette.hairline)
                } else if let prefs = livePrefs {
                    let subToggleDisabled = masterLocked || !prefs.enabled

                    notificationToggleRow(
                        title: OrbitL10n.tr("Allow Notifications"),
                        subtitle: OrbitL10n.tr("Receive alerts when agents need input or finish work"),
                        isBold: true,
                        value: prefs.enabled,
                        disabled: masterLocked,
                        dimWhenDisabled: isAwaitingLoad || snapshotHostId != target
                    ) { nextVal in
                        guard canMutatePrefs else { return }
                        if nextVal {
                            store.requestPushPermissionsAndRegister()
                        }
                        var next = prefs.asPushPreferences
                        next.enabled = nextVal
                        applyPushPreferences(next, expectedHostId: target)
                    }

                    notificationToggleRow(
                        title: OrbitL10n.tr("Approval Requests"),
                        isBold: false,
                        value: prefs.notifyPermissionRequired,
                        disabled: subToggleDisabled
                    ) { nextVal in
                        var next = prefs.asPushPreferences
                        next.notifyPermissionRequired = nextVal
                        applyPushPreferences(next, expectedHostId: target)
                    }

                    notificationToggleRow(
                        title: OrbitL10n.tr("Task Completions"),
                        isBold: false,
                        value: prefs.notifyTurnCompleted,
                        disabled: subToggleDisabled
                    ) { nextVal in
                        var next = prefs.asPushPreferences
                        next.notifyTurnCompleted = nextVal
                        applyPushPreferences(next, expectedHostId: target)
                    }

                    notificationToggleRow(
                        title: OrbitL10n.tr("Agent Errors"),
                        isBold: false,
                        value: prefs.notifyAgentError,
                        disabled: subToggleDisabled
                    ) { nextVal in
                        var next = prefs.asPushPreferences
                        next.notifyAgentError = nextVal
                        applyPushPreferences(next, expectedHostId: target)
                    }

                    notificationToggleRow(
                        title: OrbitL10n.tr("Goal Finished"),
                        isBold: false,
                        value: prefs.notifyGoalFinished,
                        disabled: subToggleDisabled
                    ) { nextVal in
                        var next = prefs.asPushPreferences
                        next.notifyGoalFinished = nextVal
                        applyPushPreferences(next, expectedHostId: target)
                    }

                    notificationToggleRow(
                        title: OrbitL10n.tr("Background Wakeups"),
                        isBold: false,
                        value: prefs.notifyTimerFired,
                        disabled: subToggleDisabled
                    ) { nextVal in
                        var next = prefs.asPushPreferences
                        next.notifyTimerFired = nextVal
                        applyPushPreferences(next, expectedHostId: target)
                    }

                    notificationToggleRow(
                        title: OrbitL10n.tr("Include Message Preview"),
                        isBold: false,
                        value: prefs.includeMessagePreview,
                        disabled: subToggleDisabled
                    ) { nextVal in
                        var next = prefs.asPushPreferences
                        next.includeMessagePreview = nextVal
                        applyPushPreferences(next, expectedHostId: target)
                    }

                    if !isAwaitingLoad && snapshotHostId != target {
                        Button {
                            triggerRetryLoad()
                        } label: {
                            HStack(spacing: OrbitSpacing.sm) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 13, weight: .semibold))
                                    .accessibilityHidden(true)
                                Text(OrbitL10n.tr("Retry"))
                                    .font(OrbitTypography.subhead(.semibold))
                            }
                            .foregroundStyle(palette.primary)
                            .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget, alignment: .center)
                            .contentShape(Rectangle())
                        }
                        .listRowInsets(rowInsets)
                        .listRowBackground(palette.elevated)
                        .listRowSeparatorTint(palette.hairline)
                    }
                } else {
                    alertsEmptyStateRow(
                        icon: "bell.slash",
                        title: OrbitL10n.tr("Unable to Load Alert Preferences"),
                        subtitle: OrbitL10n.tr("Check that this host is online and try again."),
                        showRetry: true
                    )
                }
            } header: {
                HStack(spacing: OrbitSpacing.xs + 2) {
                    Text(OrbitL10n.tr("Alerts"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                    if (loading && livePrefs != nil) || saving {
                        OrbitSpinnerRingView(color: palette.fgMuted, size: 10)
                            .accessibilityHidden(true)
                    }
                }
            } footer: {
                if let hostLabel = scopedHostCompactName {
                    Text(OrbitL10n.fmt("Applies to %@", hostLabel))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(palette.groupedCanvas.ignoresSafeArea())
        .environment(\.defaultMinListRowHeight, OrbitSpacing.hitTarget)
        .orbitSoftScrollEdgeEffect()
        .refreshable {
            guard !saving else { return }
            retryTask?.cancel()
            retryTask = nil
            await OrbitSettingsRefreshHelper.settle {
                await loadPushPreferences()
            }
        }
        .navigationTitle(OrbitL10n.tr("Notifications"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scopeKey) {
            retryTask?.cancel()
            retryTask = nil
            saveTask?.cancel()
            saveTask = nil
            scopeNonce &+= 1
            loadNonce &+= 1
            saving = false
            snapshot = nil
            snapshotHostId = ""
            errorText = nil
            if normalizedHostId.isEmpty {
                loading = false
                loadedScopeKey = scopeKey
                return
            }
            await loadPushPreferences()
        }
        .onDisappear {
            scopeNonce &+= 1
            loadNonce &+= 1
            retryTask?.cancel()
            retryTask = nil
            saveTask?.cancel()
            saveTask = nil
            loading = false
            saving = false
        }
    }

    @ViewBuilder
    private func alertsEmptyStateRow(
        icon: String,
        title: String,
        subtitle: String,
        showRetry: Bool
    ) -> some View {
        VStack(spacing: OrbitSpacing.sm) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(palette.fgMuted)
                .frame(width: 40, height: 40)
                .background(palette.subtleFill, in: Circle())
                .accessibilityHidden(true)

            Text(title)
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgPrimary)
                .multilineTextAlignment(.center)

            Text(subtitle)
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgMuted)
                .multilineTextAlignment(.center)

            if showRetry {
                Button {
                    triggerRetryLoad()
                } label: {
                    Text(OrbitL10n.tr("Retry"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(minHeight: OrbitSpacing.hitTarget - 10)
                }
                .buttonStyle(.bordered)
                .tint(palette.primary)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .padding(.top, OrbitSpacing.xs)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, OrbitSpacing.lg)
        .accessibilityElement(children: showRetry ? .contain : .combine)
        .listRowInsets(rowInsets)
        .listRowBackground(palette.elevated)
        .listRowSeparatorTint(palette.hairline)
    }

    private func notificationToggleRow(
        title: String,
        subtitle: String? = nil,
        isBold: Bool,
        value: Bool,
        disabled: Bool,
        dimWhenDisabled: Bool = true,
        onChange: @escaping (Bool) -> Void
    ) -> some View {
        Toggle(isOn: Binding(
            get: { value },
            set: { nextVal in
                guard !disabled, nextVal != value else { return }
                onChange(nextVal)
            }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(OrbitTypography.subhead(isBold ? .medium : .regular))
                    .foregroundStyle(palette.fgPrimary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                }
            }
        }
        .tint(palette.direct)
        .disabled(disabled)
        .opacity(disabled && dimWhenDisabled ? 0.55 : 1.0)
        .padding(.vertical, 10)
        .frame(minHeight: subtitle == nil ? OrbitSpacing.hitTarget : 54)
        .listRowInsets(rowInsets)
        .listRowBackground(palette.elevated)
        .listRowSeparatorTint(palette.hairline)
    }

    @MainActor
    private func triggerRetryLoad() {
        guard !loading, !saving, !normalizedHostId.isEmpty else { return }
        OrbitHaptics.trigger(.selection)
        retryTask?.cancel()
        let capturedNonce = scopeNonce
        retryTask = Task { @MainActor in
            await loadPushPreferences()
            if scopeNonce == capturedNonce {
                retryTask = nil
            }
        }
    }

    @MainActor
    private func loadPushPreferences() async {
        let target = normalizedHostId
        let capturedScopeKey = scopeKey
        guard !target.isEmpty else {
            loading = false
            loadedScopeKey = capturedScopeKey
            return
        }
        let capturedNonce = scopeNonce
        loadNonce &+= 1
        let capturedLoadNonce = loadNonce
        loading = true
        errorText = nil
        let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
            try core.listPushDevices(hostId: hid)
        }
        guard scopeNonce == capturedNonce, loadNonce == capturedLoadNonce else { return }
        loading = false
        loadedScopeKey = capturedScopeKey
        guard !Task.isCancelled else { return }
        switch outcome {
        case let .success(snap):
            snapshot = snap
            snapshotHostId = target
            onSnapshotUpdated?(target, snap)
            if target == store.selectedHostId {
                store.pushDevicesSnapshot = snap
            }
        case .stale:
            break
        case let .failure(msg):
            errorText = msg
        }
    }

    @MainActor
    private func applyPushPreferences(_ prefs: PushPreferences, expectedHostId: String) {
        let target = normalizedHostId
        guard target == expectedHostId, canMutatePrefs else { return }
        let capturedNonce = scopeNonce
        let capturedScopeKey = scopeKey
        saveTask?.cancel()
        saving = true
        errorText = nil
        OrbitHaptics.trigger(.selection)
        let req = UpdatePushPreferencesRequest(
            preferences: prefs,
            gatewayAuthToken: nil,
            keepExistingGatewayToken: true
        )
        saveTask = Task { @MainActor in
            let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
                try core.updatePushPreferences(hostId: hid, req: req)
            }
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
            saveTask = nil
            saving = false
            switch outcome {
            case let .success(snap):
                snapshot = snap
                snapshotHostId = target
                loadedScopeKey = capturedScopeKey
                onSnapshotUpdated?(target, snap)
                if target == store.selectedHostId {
                    store.pushDevicesSnapshot = snap
                }
            case .stale:
                break
            case let .failure(msg):
                errorText = msg
                OrbitHaptics.trigger(.warning)
            }
        }
    }
}
