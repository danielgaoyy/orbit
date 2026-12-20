import Foundation
import os
import SwiftUI

// MARK: - Authentic Native macOS 16-Destination Settings Catalog & Memoized Trilingual Search

public enum OrbitMacSettingsGroup: String, CaseIterable, Identifiable, Sendable {
    case preferences
    case fleetAndSync
    case agentsAndSafety
    case contextAndExtensions

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .preferences: return OrbitL10n.tr("Preferences")
        case .fleetAndSync: return OrbitL10n.tr("Fleet & Sync")
        case .agentsAndSafety: return OrbitL10n.tr("Agents & Safety")
        case .contextAndExtensions: return OrbitL10n.tr("Context & Extensions")
        }
    }
}

public struct OrbitMacSettingsSearchRowHit: Identifiable, Equatable, Sendable {
    public let id: String
    public let settingId: String
    public let label: String
    public let section: OrbitMacSettingsSection
    public let score: Int
    public let subTabTarget: OrbitSettingsSubTabTarget?

    public init(
        id: String,
        settingId: String,
        label: String,
        section: OrbitMacSettingsSection,
        score: Int,
        subTabTarget: OrbitSettingsSubTabTarget? = nil
    ) {
        self.id = id
        self.settingId = settingId
        self.label = label
        self.section = section
        self.score = score
        self.subTabTarget = subTabTarget
    }
}

public enum OrbitMacSettingsSection: String, CaseIterable, Identifiable, Sendable {
    // 1. Preferences (4)
    case general
    case appearance
    case shortcuts
    case voice
    // 2. Fleet & Sync (4)
    case hosts
    case relay
    case cloudSync
    case quotas
    // 3. Agents & Safety (4)
    case providers
    case routing
    case sandbox
    case security
    // 4. Context & Extensions (4)
    case plugins
    case skills
    case automations
    case migration

    public var id: String { rawValue }

    public var group: OrbitMacSettingsGroup {
        switch self {
        case .general, .appearance, .shortcuts, .voice:
            return .preferences
        case .hosts, .relay, .cloudSync, .quotas:
            return .fleetAndSync
        case .providers, .routing, .sandbox, .security:
            return .agentsAndSafety
        case .plugins, .skills, .automations, .migration:
            return .contextAndExtensions
        }
    }

    public var title: String {
        switch self {
        case .general: return OrbitL10n.tr("General")
        case .appearance: return OrbitL10n.tr("Appearance")
        case .shortcuts: return OrbitL10n.tr("Shortcuts")
        case .voice: return OrbitL10n.tr("Voice")
        case .hosts: return OrbitL10n.tr("Hosts")
        case .relay: return OrbitL10n.tr("Relay")
        case .cloudSync: return OrbitL10n.tr("Cloud Sync")
        case .quotas: return OrbitL10n.tr("Quotas")
        case .providers: return OrbitL10n.tr("Providers")
        case .routing: return OrbitL10n.tr("Routing")
        case .sandbox: return OrbitL10n.tr("Sandbox")
        case .security: return OrbitL10n.tr("Security")
        case .plugins: return OrbitL10n.tr("Plugins")
        case .skills: return OrbitL10n.tr("Skills")
        case .automations: return OrbitL10n.tr("Automations")
        case .migration: return OrbitL10n.tr("Migration")
        }
    }

    public var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .appearance: return "paintbrush"
        case .shortcuts: return "command"
        case .voice: return "mic"
        case .hosts: return "desktopcomputer"
        case .relay: return "dot.radiowaves.left.and.right"
        case .cloudSync: return "cloud"
        case .quotas: return "chart.bar"
        case .providers: return "cpu"
        case .routing: return "signpost.right"
        case .sandbox: return "shield"
        case .security: return "lock"
        case .plugins: return "puzzlepiece"
        case .skills: return "book.closed"
        case .automations: return "clock"
        case .migration: return "square.and.arrow.down"
        }
    }

    /// Host-scoped settings destinations display the independent Scoped Host Switcher in the detail toolbar
    /// without mutating the main Stage's active host selection.
    public var isHostScoped: Bool {
        switch self {
        case .general, .hosts, .relay, .quotas, .providers, .routing, .sandbox, .security,
             .plugins, .skills, .automations, .migration, .voice:
            return true
        case .appearance, .shortcuts, .cloudSync:
            return false
        }
    }

    /// Trilingual search keywords (English, Simplified Chinese, Japanese) for each section.
    /// Carefully curated so `"credits"` uniquely matches `.quotas` and `"hotkey"` uniquely matches `.shortcuts`.
    public var searchKeywords: String {
        switch self {
        case .general:
            return "startup login tray sparkle updates storage database language locale cli path worktree editor lsp notifications quiet hours chime push 通用 语言 通知 免打扰 勿扰 工作区 编辑器 提示音 一般 言語 通知 おやすみ時間 ワークスペース"
        case .appearance:
            return "theme dark light obsidian graphite font family typeface code zoom scale diff layout step display 外观 主题 字体 缩放 布局 外観 テーマ フォント ズーム レイアウト"
        case .shortcuts:
            return "hotkey global keybindings quick dispatch space recorder 快捷键 键位 录制 ショートカット キーバインド"
        case .voice:
            return "speech whisper transcription microphone tts dictation audio kokoro openai 语音 麦克风 听写 朗读 音声 マイク 読み上げ"
        case .hosts:
            return "daemon sidecar ssh pair fleet machines mesh qr diagnostic archived 主机 配对 集群 网格 诊断 归档 ホスト ペアリング フリート メッシュ 診断 アーカイブ"
        case .relay:
            return "e2ee noise tunnel remote network cloudflare self-hosted 中继 隧道 远程网络 リレー トンネル"
        case .cloudSync:
            return "vault zero-knowledge passphrase sync recovery oauth github google 云同步 保险库 口令 恢复密钥 クラウド同期 パスフレーズ"
        case .quotas:
            return "limits credits usage claude codex antigravity hermes accounts billing spend tokens 配额 用量 额度 账单 凭据 使用量 クォータ 認証"
        case .providers:
            return "cli harness acp models personal router profiles runtime keep awake 代理 模型 提供商 个人代理 プロバイダー エージェント モデル"
        case .routing:
            return "subagent 10-role orchestration policy orchestrator executor recommended 路由 编排 模型策略 ルーティング オーケストレーター"
        case .sandbox:
            return "guardian filesystem isolation writable permission rules auto-approve 沙箱 权限规则 自动审批 ガーディアン サンドボックス 権限ルール"
        case .security:
            return "keychain data protection audit chain cryptographic diagnostics 安全 钥匙串 审计链 加密审计 セキュリティ 監査ログ"
        case .plugins:
            return "mcp servers extensions wasm channels lark feishu telegram slack discord 插件 扩展 频道 渠道 プラグイン 拡張機能 チャネル"
        case .skills:
            return "hooks slash commands prompts instructions agents.md rules memory 技能 钩子 指令 路径规则 项目记忆 スキル フック 指示 メモリ"
        case .automations:
            return "goals schedules cron workflows timers monitors triggers 自动化 目标 定时任务 工作流 自動化 スケジュール ワークフロー"
        case .migration:
            return "import cursor zed vscode windsurf claude desktop ide migration 迁移 导入 移行 インポート"
        }
    }

    /// Maps any canonical row-level `OrbitSettingsSearchEntry` onto its hosting macOS Settings section.
    public static func fromCatalogEntry(_ entry: OrbitSettingsSearchEntry) -> OrbitMacSettingsSection {
        let id = entry.id
        if id.hasPrefix("securityOps.migration") {
            return .migration
        }
        if id == "settings.advancedRelayTitle" {
            return .relay
        }
        if id == "securityOps.auditChainTitle" {
            return .security
        }
        if id == "settings.orchestratorModel" || id == "settings.executorModel" {
            return .routing
        }

        switch entry.targetPage {
        case "general", "workspace", "lsp", "notifications":
            return .general
        case "appearance":
            return .appearance
        case "shortcuts":
            return .shortcuts
        case "voice":
            return .voice
        case "hosts", "connection", "data_diagnostics", "archived":
            return .hosts
        case "cloud_sync":
            return .cloudSync
        case "usage":
            return .quotas
        case "agents", "router":
            return .providers
        case "guardian", "permissions":
            return .sandbox
        case "mcp", "plugins", "channels":
            return .plugins
        case "instructions", "rules", "memory", "skills", "hooks":
            return .skills
        default:
            switch entry.coreSection {
            case .general, .workspace, .notifications: return .general
            case .appearance: return .appearance
            case .shortcuts: return .shortcuts
            case .voice: return .voice
            case .hosts: return .hosts
            case .cloudSync: return .cloudSync
            case .agents: return .providers
            case .permissions: return .sandbox
            case .usage: return .quotas
            case .context, .hooks, .extensions: return .skills
            case .mcp, .channels: return .plugins
            }
        }
    }

    /// Resolves the exact sub-tab within sub-tabbed Settings views when deep-linking from a search hit.
    public static func subTabTarget(for entry: OrbitSettingsSearchEntry) -> OrbitSettingsSubTabTarget? {
        let id = entry.id
        if id == "securityOps.sandboxModeTitle" { return .sandbox }
        if id == "permissionRules.sectionTitle" { return .permissionRules }
        if id == "usage.hermesAccounts" { return .hermesCredentials }
        if id == "settings.agentProfiles" { return .acpAndProfiles }
        if id == "settings.agentMcpInjector"
            || id == "settings.agentKeepAwake"
            || id == "settings.agentIdleCleanup"
            || id == "settings.agentAutoResume" {
            return .runtimeConfig
        }
        if id == "settings.agentInstalledClis" { return .cliHarnesses }

        switch entry.targetPage {
        case "mcp": return .mcpServers
        case "plugins": return .wasmPlugins
        case "channels": return .imChannels
        case "instructions": return .instructions
        case "rules": return .pathRules
        case "memory": return .projectMemory
        case "skills": return .managedSkills
        case "hooks": return .lifecycleHooks
        case "guardian", "permissions": return .guardian
        case "router": return .personalRouter
        case "usage": return .quotasAndSpend
        default: return nil
        }
    }

    // MARK: Precomputed & Memoized Trilingual Search Index

    private struct PrecomputedCatalogItem: Sendable {
        let section: OrbitMacSettingsSection
        let normalizedBlob: String
    }

    private struct SearchMemoState: Sendable {
        var lastMatchingKey: String = ""
        var lastMatchingResult: [OrbitMacSettingsSection] = OrbitMacSettingsSection.allCases
        var lastRowHitsKey: String = ""
        var lastRowHitsResult: [OrbitMacSettingsSearchRowHit] = []
    }

    private static let precomputedCatalogItems: [PrecomputedCatalogItem] = {
        OrbitSettingsSearchCatalog.entries.map { entry in
            let combined = "\(entry.labelEn)\n\(entry.labelZh)\n\(entry.labelJa)\n\(entry.keywords)"
            return PrecomputedCatalogItem(
                section: fromCatalogEntry(entry),
                normalizedBlob: normalizedSearchText(combined)
            )
        }
    }()

    private static let precomputedSectionKeywords: [OrbitMacSettingsSection: String] = {
        Dictionary(uniqueKeysWithValues: allCases.map { ($0, normalizedSearchText($0.searchKeywords)) })
    }()

    private static let searchMemoLock = OSAllocatedUnfairLock<SearchMemoState>(initialState: SearchMemoState())

    private static func normalizedSearchText(_ raw: String) -> String {
        raw.precomposedStringWithCompatibilityMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    /// Matches sections by localized section title, group title, trilingual section keywords,
    /// AND precomputed row-level trilingual `OrbitSettingsSearchCatalog` entries.
    public static func matching(query: String) -> [OrbitMacSettingsSection] {
        let q = normalizedSearchText(query)
        guard !q.isEmpty else { return allCases }

        let titleSignature = allCases.map(\.title).joined(separator: "|")
        let memoKey = "\(q)::\(titleSignature)"
        if let cached = searchMemoLock.withLock({ state -> [OrbitMacSettingsSection]? in
            state.lastMatchingKey == memoKey ? state.lastMatchingResult : nil
        }) {
            return cached
        }

        var catalogMatchedSections = Set<OrbitMacSettingsSection>()
        for item in precomputedCatalogItems where item.normalizedBlob.contains(q) {
            catalogMatchedSections.insert(item.section)
        }

        let matched = allCases.filter { section in
            catalogMatchedSections.contains(section)
                || (precomputedSectionKeywords[section]?.contains(q) == true)
                || normalizedSearchText(section.title).contains(q)
                || normalizedSearchText(section.group.title).contains(q)
        }

        searchMemoLock.withLock { state in
            state.lastMatchingKey = memoKey
            state.lastMatchingResult = matched
        }
        return matched
    }

    /// Returns ranked trilingual row-level search hits for quick jump pills inside the Settings shell.
    @MainActor
    public static func searchRowHits(query: String, limit: Int = 10) -> [OrbitMacSettingsSearchRowHit] {
        let trimmed = query.precomposedStringWithCompatibilityMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let lang = OrbitLocalizationState.shared.resolvedLanguageCode.lowercased()
        let memoKey = "\(trimmed.lowercased())::\(lang)::\(limit)"
        if let cached = searchMemoLock.withLock({ state -> [OrbitMacSettingsSearchRowHit]? in
            state.lastRowHitsKey == memoKey ? state.lastRowHitsResult : nil
        }) {
            return cached
        }

        let rawMatches = OrbitSettingsSearchCatalog.search(trimmed)
        var seenIds = Set<String>()
        var hits: [OrbitMacSettingsSearchRowHit] = []
        hits.reserveCapacity(min(limit, rawMatches.count))

        for match in rawMatches {
            let entry = match.entry
            guard seenIds.insert(entry.id).inserted else { continue }
            let localizedLabel: String
            if lang.hasPrefix("zh") {
                localizedLabel = entry.labelZh
            } else if lang.hasPrefix("ja") {
                localizedLabel = entry.labelJa
            } else {
                localizedLabel = entry.labelEn
            }
            hits.append(
                OrbitMacSettingsSearchRowHit(
                    id: entry.id,
                    settingId: entry.id,
                    label: localizedLabel,
                    section: fromCatalogEntry(entry),
                    score: match.score,
                    subTabTarget: subTabTarget(for: entry)
                )
            )
            if hits.count >= limit {
                break
            }
        }

        let finalHits = hits
        searchMemoLock.withLock { state in
            state.lastRowHitsKey = memoKey
            state.lastRowHitsResult = finalHits
        }
        return finalHits
    }
}
