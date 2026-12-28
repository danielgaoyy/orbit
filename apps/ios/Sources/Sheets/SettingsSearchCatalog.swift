import Foundation
import SwiftUI

// MARK: - 4-Group Full-Screen Settings Navigation & Trilingual Search Model (H-51, H-52, H-54, H-58)

enum OrbitSettingsGroupId: String, CaseIterable, Hashable {
    case preferences
    case fleetSync
    case agentsSafety
    case contextExtensions
}

enum OrbitIosSettingsDestination: Hashable {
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

struct OrbitIosSettingsSearchEntry: Identifiable, Hashable {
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

    func destination(resolvedHostId: String) -> OrbitIosSettingsDestination {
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
    let entry: OrbitIosSettingsSearchEntry
    let score: Int
    var id: String { entry.id }
}

enum OrbitIosSettingsSearchCatalog {
    static let entries: [OrbitIosSettingsSearchEntry] = [
        // Group 1: Preferences
        OrbitIosSettingsSearchEntry(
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
        OrbitIosSettingsSearchEntry(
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
        OrbitIosSettingsSearchEntry(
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
        OrbitIosSettingsSearchEntry(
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
        OrbitIosSettingsSearchEntry(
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
        OrbitIosSettingsSearchEntry(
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
        OrbitIosSettingsSearchEntry(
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
        OrbitIosSettingsSearchEntry(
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
        OrbitIosSettingsSearchEntry(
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
        OrbitIosSettingsSearchEntry(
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
        OrbitIosSettingsSearchEntry(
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
        OrbitIosSettingsSearchEntry(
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
        OrbitIosSettingsSearchEntry(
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
        OrbitIosSettingsSearchEntry(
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
        OrbitIosSettingsSearchEntry(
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
        OrbitIosSettingsSearchEntry(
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
        OrbitIosSettingsSearchEntry(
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
        OrbitIosSettingsSearchEntry(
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
        OrbitIosSettingsSearchEntry(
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
        OrbitIosSettingsSearchEntry(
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
        let entry: OrbitIosSettingsSearchEntry
        let titleEn: String
        let titleZh: String
        let titleJa: String
        let titles: String
        let groups: String
        let haystack: String

        init(entry: OrbitIosSettingsSearchEntry) {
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
