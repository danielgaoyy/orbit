import AppKit
import SwiftUI

// MARK: - Authentic Native macOS 16-Destination Settings Modal Sheet (`⌘,`) across 4 Canonical Groups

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

    public init(
        id: String,
        settingId: String,
        label: String,
        section: OrbitMacSettingsSection,
        score: Int
    ) {
        self.id = id
        self.settingId = settingId
        self.label = label
        self.section = section
        self.score = score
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
        case .hosts, .relay, .quotas, .providers, .routing, .sandbox, .security,
             .plugins, .skills, .automations, .migration, .voice:
            return true
        case .general, .appearance, .shortcuts, .cloudSync:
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
            return "theme dark light raycast obsidian font family typeface code zoom scale diff layout step display 外观 主题 字体 缩放 布局 外観 テーマ フォント ズーム レイアウト"
        case .shortcuts:
            return "hotkey global keybindings quick dispatch space recorder 快捷键 键位 录制 ショートカット キーバインド"
        case .voice:
            return "speech whisper transcription microphone tts dictation audio 语音 麦克风 听写 朗读 音声 マイク 読み上げ"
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

    private static func normalizedSearchText(_ raw: String) -> String {
        raw.precomposedStringWithCompatibilityMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    /// Matches sections by localized section title, group title, trilingual section keywords,
    /// AND row-level trilingual `OrbitSettingsSearchCatalog` entries (en / zh-Hans / ja).
    public static func matching(query: String) -> [OrbitMacSettingsSection] {
        let q = normalizedSearchText(query)
        guard !q.isEmpty else { return allCases }

        var catalogMatchedSections = Set<OrbitMacSettingsSection>()
        for entry in OrbitSettingsSearchCatalog.entries {
            if normalizedSearchText(entry.labelEn).contains(q)
                || normalizedSearchText(entry.labelZh).contains(q)
                || normalizedSearchText(entry.labelJa).contains(q)
                || normalizedSearchText(entry.keywords).contains(q) {
                catalogMatchedSections.insert(fromCatalogEntry(entry))
            }
        }

        return allCases.filter { section in
            normalizedSearchText(section.title).contains(q)
                || normalizedSearchText(section.group.title).contains(q)
                || normalizedSearchText(section.searchKeywords).contains(q)
                || catalogMatchedSections.contains(section)
        }
    }

    /// Returns ranked trilingual row-level search hits for quick jump pills inside the Settings shell.
    @MainActor
    public static func searchRowHits(query: String, limit: Int = 10) -> [OrbitMacSettingsSearchRowHit] {
        let trimmed = query.precomposedStringWithCompatibilityMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let lang = OrbitLocalizationState.shared.resolvedLanguageCode.lowercased()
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
                    score: match.score
                )
            )
            if hits.count >= limit {
                break
            }
        }
        return hits
    }
}

// MARK: - Settings Modal Sheet Window & Window Controller

@MainActor
final class OrbitMacSettingsSheetWindow: NSWindow {
    var isPresentedAsSheet: Bool = false
    var onDismissSheet: (() -> Void)?

    override var toolbar: NSToolbar? {
        didSet {
            lockToolbarCustomization()
        }
    }

    func lockToolbarCustomization() {
        toolbar?.allowsUserCustomization = false
        if #available(macOS 15.0, *) {
            toolbar?.allowsDisplayModeCustomization = false
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if isPresentedAsSheet {
            onDismissSheet?()
            return
        }
        super.cancelOperation(sender)
    }

    override func keyDown(with event: NSEvent) {
        if isPresentedAsSheet,
           event.keyCode == 53,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
            cancelOperation(nil)
            return
        }
        super.keyDown(with: event)
    }

    override func performClose(_ sender: Any?) {
        if isPresentedAsSheet {
            onDismissSheet?()
            return
        }
        super.performClose(sender)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if isPresentedAsSheet, item.action == #selector(NSWindow.performClose(_:)) {
            return true
        }
        return super.validateUserInterfaceItem(item)
    }
}

@MainActor
final class OrbitMacSettingsWindowController: NSWindowController, NSWindowDelegate {
    /// Canonical Settings modal geometry aligned with Tauri Desktop (`min(1180, 92vw) × min(820, 88vh)`).
    static let defaultSheetSize = NSSize(width: 1180, height: 820)
    static let minSheetSize = NSSize(width: 640, height: 460)
    static let maxSheetSize = NSSize(width: 1180, height: 820)
    /// Users can drag-resize the Settings sheet freely up to 1360×920 for wide Usage/Instructions panes.
    static let maxUserResizableSheetSize = NSSize(width: 1360, height: 920)
    static let sheetWidthRatio: CGFloat = 0.92
    static let sheetHeightRatio: CGFloat = 0.88
    /// Left sidebar column width aligned with Tauri Desktop's `240px` Settings rail.
    static let sidebarMinWidth: CGFloat = 240
    static let sidebarIdealWidth: CGFloat = 240
    static let sidebarMaxWidth: CGFloat = 272

    static func resolveSheetSize(forParentSize parentSize: NSSize?) -> NSSize {
        guard let parent = parentSize, parent.width > 0, parent.height > 0 else {
            return defaultSheetSize
        }
        let horizontalMargin: CGFloat = 40
        let verticalMargin: CGFloat = 64
        let maxAvailableWidth = max(520, (parent.width - horizontalMargin).rounded())
        let maxAvailableHeight = max(380, (parent.height - verticalMargin).rounded())
        let proportionalWidth = (parent.width * sheetWidthRatio).rounded()
        let proportionalHeight = (parent.height * sheetHeightRatio).rounded()
        let width = min(maxSheetSize.width, min(maxAvailableWidth, max(minSheetSize.width, proportionalWidth)))
        let height = min(maxSheetSize.height, min(maxAvailableHeight, max(minSheetSize.height, proportionalHeight)))
        return NSSize(width: width, height: height)
    }

    private let store: OrbitMacAppStore
    private let preferences: OrbitMacWindowPreferences
    private let hotkeyController: OrbitMacGlobalHotkeyController
    private let onHotkeyPresetChanged: (OrbitGlobalHotkeyPreset) -> Void
    private let onMenuBarVisibilityChanged: (Bool) -> Void
    private weak var presentingParentWindow: NSWindow?
    private weak var pendingParentWindow: NSWindow?
    private var presentationGeneration: UInt64 = 0

    var isPresentedAsSheet: Bool {
        guard let sheetWindow = window as? OrbitMacSettingsSheetWindow else { return false }
        return sheetWindow.isPresentedAsSheet || sheetWindow.sheetParent != nil || presentingParentWindow != nil
    }

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        hotkeyController: OrbitMacGlobalHotkeyController,
        onHotkeyPresetChanged: @escaping (OrbitGlobalHotkeyPreset) -> Void,
        onMenuBarVisibilityChanged: @escaping (Bool) -> Void
    ) {
        self.store = store
        self.preferences = preferences
        self.hotkeyController = hotkeyController
        self.onHotkeyPresetChanged = onHotkeyPresetChanged
        self.onMenuBarVisibilityChanged = onMenuBarVisibilityChanged

        let window = OrbitMacSettingsSheetWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSheetSize),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = OrbitL10n.tr("Orbit Settings")
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.minSize = Self.minSheetSize
        window.maxSize = Self.maxUserResizableSheetSize
        window.center()

        super.init(window: window)
        window.delegate = self
        window.onDismissSheet = { [weak self] in
            self?.dismissSheet()
        }
        window.lockToolbarCustomization()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func mountContentIfNeeded(on sheetWindow: OrbitMacSettingsSheetWindow) {
        guard sheetWindow.contentViewController == nil else { return }
        let initialSection = store.requestedSettingsSection ?? .general
        store.requestedSettingsSection = nil
        let hostingController = NSHostingController(
            rootView: OrbitMacSettingsRootView(
                store: store,
                preferences: preferences,
                hotkeyController: hotkeyController,
                initialSection: initialSection,
                onHotkeyPresetChanged: onHotkeyPresetChanged,
                onMenuBarVisibilityChanged: onMenuBarVisibilityChanged,
                onDismiss: { [weak self] in self?.dismissSheet() }
            )
        )
        hostingController.sizingOptions = []
        sheetWindow.contentViewController = hostingController
        sheetWindow.lockToolbarCustomization()
        applySidebarColumnWidth(on: sheetWindow)
    }

    /// Enforces the canonical Tauri-aligned `240pt` Settings sidebar width on the backing
    /// AppKit `NSSplitView` / `NSSplitViewController` created by SwiftUI `NavigationSplitView`.
    /// On macOS 26/27 Tahoe, `NavigationSplitView` inside a modal sheet can initialize its
    /// sidebar wrapper to `144pt` before applying `.navigationSplitViewColumnWidth`.
    private func applySidebarColumnWidth(on sheetWindow: OrbitMacSettingsSheetWindow) {
        let applyNow: @MainActor () -> Void = { [weak sheetWindow] in
            guard let sheetWindow, let rootView = sheetWindow.contentView else { return }
            rootView.layoutSubtreeIfNeeded()
            if let splitVC = Self.findSplitViewController(from: sheetWindow.contentViewController),
               let sidebarItem = splitVC.splitViewItems.first {
                sidebarItem.minimumThickness = Self.sidebarMinWidth
                sidebarItem.maximumThickness = Self.sidebarMaxWidth
            }
            if let splitView = Self.findSplitView(in: rootView),
               let sidebarPane = splitView.arrangedSubviews.first {
                let currentWidth = sidebarPane.frame.width
                if currentWidth < Self.sidebarMinWidth - 1.0 || currentWidth > Self.sidebarMaxWidth + 1.0 {
                    splitView.setPosition(Self.sidebarIdealWidth, ofDividerAt: 0)
                    splitView.layoutSubtreeIfNeeded()
                }
            }
        }
        applyNow()
        DispatchQueue.main.async {
            applyNow()
        }
    }

    private static func findSplitViewController(from controller: NSViewController?) -> NSSplitViewController? {
        guard let controller else { return nil }
        if let splitVC = controller as? NSSplitViewController {
            return splitVC
        }
        for child in controller.children {
            if let found = findSplitViewController(from: child) {
                return found
            }
        }
        return nil
    }

    private static func findSplitView(in view: NSView) -> NSSplitView? {
        if let sv = view as? NSSplitView {
            return sv
        }
        for subview in view.subviews {
            if let found = findSplitView(in: subview) {
                return found
            }
        }
        return nil
    }

    private func unmountContentIfHidden() {
        guard let sheetWindow = window as? OrbitMacSettingsSheetWindow,
              !isPresentedAsSheet,
              !sheetWindow.isVisible else { return }
        store.shortcuts.isRecordingShortcut = false
        sheetWindow.contentViewController = nil
    }

    func presentAsSheet(on parentWindow: NSWindow, initialSection: OrbitMacSettingsSection? = nil) {
        if let initialSection {
            store.requestedSettingsSection = initialSection
        }
        presentAsSheet(in: parentWindow)
    }

    func presentAsSheet(in parentWindow: NSWindow) {
        guard let sheetWindow = window as? OrbitMacSettingsSheetWindow else { return }
        if (presentingParentWindow === parentWindow || sheetWindow.sheetParent === parentWindow)
            && sheetWindow.isPresentedAsSheet {
            sheetWindow.makeKey()
            return
        }

        presentationGeneration &+= 1
        let gen = presentationGeneration

        // If currently attached to another parent window, defer presenting on `parentWindow`
        // until the prior `endSheet` completes so AppKit never throws a double-sheet exception.
        if let existingParent = sheetWindow.sheetParent {
            store.shortcuts.isRecordingShortcut = false
            pendingParentWindow = parentWindow
            presentingParentWindow = nil
            sheetWindow.isPresentedAsSheet = false
            existingParent.endSheet(sheetWindow)
            return
        }

        pendingParentWindow = nil
        if sheetWindow.isVisible {
            sheetWindow.orderOut(nil)
        }
        beginSheetPresentation(on: parentWindow, sheetWindow: sheetWindow, generation: gen)
    }

    private func beginSheetPresentation(
        on parentWindow: NSWindow,
        sheetWindow: OrbitMacSettingsSheetWindow,
        generation gen: UInt64
    ) {
        let targetSize = Self.resolveSheetSize(forParentSize: parentWindow.frame.size)
        sheetWindow.minSize = NSSize(
            width: min(Self.minSheetSize.width, targetSize.width),
            height: min(Self.minSheetSize.height, targetSize.height)
        )
        sheetWindow.maxSize = Self.maxUserResizableSheetSize
        sheetWindow.setContentSize(targetSize)
        mountContentIfNeeded(on: sheetWindow)
        sheetWindow.setContentSize(targetSize)
        sheetWindow.isPresentedAsSheet = true
        sheetWindow.isMovable = false
        sheetWindow.lockToolbarCustomization()
        presentingParentWindow = parentWindow
        applySidebarColumnWidth(on: sheetWindow)

        parentWindow.beginSheet(sheetWindow) { [weak self, weak sheetWindow] _ in
            Task { @MainActor in
                guard let self else { return }
                if let nextParent = self.pendingParentWindow, let sheetWindow {
                    self.pendingParentWindow = nil
                    if nextParent.isVisible {
                        self.beginSheetPresentation(
                            on: nextParent,
                            sheetWindow: sheetWindow,
                            generation: self.presentationGeneration
                        )
                        return
                    }
                }
                // Guard against stale completion handlers clobbering a rapid reopen.
                guard self.presentationGeneration == gen else {
                    if self.pendingParentWindow == nil && !self.isPresentedAsSheet {
                        self.unmountContentIfHidden()
                    }
                    return
                }
                self.presentingParentWindow = nil
                sheetWindow?.isPresentedAsSheet = false
                self.store.shortcuts.isRecordingShortcut = false
                self.unmountContentIfHidden()
            }
        }
    }

    func dismissSheet() {
        guard let sheetWindow = window as? OrbitMacSettingsSheetWindow else { return }
        store.shortcuts.isRecordingShortcut = false
        pendingParentWindow = nil
        if let parent = sheetWindow.sheetParent ?? presentingParentWindow {
            presentingParentWindow = nil
            sheetWindow.isPresentedAsSheet = false
            parent.endSheet(sheetWindow)
        } else {
            sheetWindow.isPresentedAsSheet = false
            sheetWindow.orderOut(nil)
            unmountContentIfHidden()
        }
    }

    func windowWillClose(_ notification: Notification) {
        store.shortcuts.isRecordingShortcut = false
        presentationGeneration &+= 1
        pendingParentWindow = nil
        presentingParentWindow = nil
        if let sheetWindow = window as? OrbitMacSettingsSheetWindow {
            sheetWindow.isPresentedAsSheet = false
            sheetWindow.contentViewController = nil
        }
    }

    override func showWindow(_ sender: Any?) {
        if let sheetWindow = window as? OrbitMacSettingsSheetWindow, isPresentedAsSheet {
            sheetWindow.makeKey()
            return
        }
        presentationGeneration &+= 1
        pendingParentWindow = nil
        if let sheetWindow = window as? OrbitMacSettingsSheetWindow {
            mountContentIfNeeded(on: sheetWindow)
            sheetWindow.isPresentedAsSheet = false
            sheetWindow.isMovable = true
            sheetWindow.maxSize = Self.maxUserResizableSheetSize
            sheetWindow.lockToolbarCustomization()
            applySidebarColumnWidth(on: sheetWindow)
        }
        super.showWindow(sender)
    }
}

// MARK: - Root Settings Shell (Sidebar + Trilingual Row Search + Independent Scoped Host Switcher)

private struct OrbitMacSettingsRootView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var hotkeyController: OrbitMacGlobalHotkeyController
    let onHotkeyPresetChanged: (OrbitGlobalHotkeyPreset) -> Void
    let onMenuBarVisibilityChanged: (Bool) -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var selectedSection: OrbitMacSettingsSection
    @State private var searchQuery: String = ""
    @State private var highlightedSettingId: String? = nil
    @State private var highlightClearTask: Task<Void, Never>? = nil

    private let l10n = OrbitLocalizationState.shared
    private let nativeSidebarMetrics = OrbitMacNativeSidebarMetrics.shared

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        hotkeyController: OrbitMacGlobalHotkeyController,
        initialSection: OrbitMacSettingsSection = .general,
        onHotkeyPresetChanged: @escaping (OrbitGlobalHotkeyPreset) -> Void,
        onMenuBarVisibilityChanged: @escaping (Bool) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.preferences = preferences
        self.hotkeyController = hotkeyController
        self._selectedSection = State(initialValue: initialSection)
        self.onHotkeyPresetChanged = onHotkeyPresetChanged
        self.onMenuBarVisibilityChanged = onMenuBarVisibilityChanged
        self.onDismiss = onDismiss
    }

    /// Independent host ID strictly for Settings views — never mutates `store.fleet.selectedHostId`.
    private var effectiveSettingsHostId: String? {
        if let explicit = store.ui.settingsHostId,
           store.fleet.hosts.contains(where: { $0.hostId == explicit }) {
            return explicit
        }
        return store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId
    }

    private var effectiveSettingsHost: FfiHostCard? {
        guard let hostId = effectiveSettingsHostId else { return nil }
        return store.fleet.hosts.first(where: { $0.hostId == hostId })
    }

    private var accountLoginBinding: Binding<OrbitMacAccountLoginRequest?> {
        Binding(
            get: { store.ui.accountLoginRequest },
            set: { store.ui.accountLoginRequest = $0 }
        )
    }

    var body: some View {
        let _ = l10n.revision
        let palette = preferences.resolvedPalette(for: colorScheme)
        let sidebarSizing = nativeSidebarMetrics.sizing
        let filteredSections = OrbitMacSettingsSection.matching(query: searchQuery)
        let rowHits = OrbitMacSettingsSection.searchRowHits(query: searchQuery, limit: 12)

        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: $selectedSection) {
                ForEach(OrbitMacSettingsGroup.allCases) { group in
                    let items = filteredSections.filter { $0.group == group }
                    if !items.isEmpty {
                        Section(group.title) {
                            ForEach(items) { section in
                                OrbitMacSettingsSidebarRow(
                                    section: section,
                                    isSelected: selectedSection == section,
                                    sizing: sidebarSizing
                                )
                                .tag(section)
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .listItemTint(.monochrome)
            .overlay {
                if filteredSections.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 18, weight: .regular))
                            .foregroundStyle(.tertiary)
                        Text(OrbitL10n.tr("No Matching Settings"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationSplitViewColumnWidth(
                min: OrbitMacSettingsWindowController.sidebarMinWidth,
                ideal: OrbitMacSettingsWindowController.sidebarIdealWidth,
                max: OrbitMacSettingsWindowController.sidebarMaxWidth
            )
            .toolbar(removing: .sidebarToggle)
        } detail: {
            detailDestinationView
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .top, spacing: 0) {
                    if !rowHits.isEmpty {
                        VStack(spacing: 0) {
                            searchHitsPillStrip(hits: rowHits, palette: palette)
                            OrbitMacHairline()
                        }
                    }
                }
                .navigationTitle(selectedSection.title)
                .toolbar {
                    if selectedSection.isHostScoped, !store.fleet.hosts.isEmpty {
                        ToolbarItem(placement: .automatic) {
                            scopedHostSwitcherToolbarMenu()
                        }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button(action: onDismiss) {
                            Image(systemName: "xmark")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .help("\(OrbitL10n.tr("Close")) (Esc)")
                        .accessibilityLabel(OrbitL10n.tr("Close"))
                    }
                }
        }
        .searchable(
            text: $searchQuery,
            placement: .sidebar,
            prompt: OrbitL10n.tr("Search settings…")
        )
        .environment(\.orbitPalette, palette)
        .environment(\.orbitDensity, preferences.density)
        .onExitCommand {
            guard !store.shortcuts.isRecordingShortcut else { return }
            onDismiss()
        }
        .onAppear {
            if let requested = store.requestedSettingsSection {
                selectedSection = requested
                store.requestedSettingsSection = nil
            }
            if store.ui.settingsHostId == nil {
                store.ui.settingsHostId = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId
            }
        }
        .onDisappear {
            highlightClearTask?.cancel()
            highlightClearTask = nil
            store.shortcuts.isRecordingShortcut = false
        }
        .task(id: "\(selectedSection.rawValue)::\(effectiveSettingsHostId ?? "")") {
            await store.refreshSettingsAndAutomations(for: selectedSection)
            if let hostId = effectiveSettingsHostId,
               let core = store.session?.core,
               hostId != store.fleet.selectedHostId {
                await store.fleet.refreshHostDetail(hostId: hostId, core: core)
            }
        }
        .onChange(of: store.requestedSettingsSection) { _, requested in
            if let requested {
                selectedSection = requested
                store.requestedSettingsSection = nil
            }
        }
        .sheet(item: accountLoginBinding) { request in
            OrbitAccountLoginSheet(
                store: store,
                request: request,
                onDismiss: { store.ui.accountLoginRequest = nil }
            )
        }
    }

    // MARK: - Independent Scoped Host Switcher (Toolbar)

    @ViewBuilder
    private func scopedHostSwitcherToolbarMenu() -> some View {
        Menu {
            ForEach(store.fleet.hosts, id: \.hostId) { host in
                let badge = OrbitSettingsHostBadge.transportLabel(for: host)
                Toggle(
                    "\(host.displayName) · \(badge)",
                    isOn: Binding(
                        get: { host.hostId == effectiveSettingsHostId },
                        set: { selected in
                            if selected {
                                store.ui.settingsHostId = host.hostId
                            }
                        }
                    )
                )
            }
        } label: {
            HStack(spacing: 6) {
                if let host = effectiveSettingsHost {
                    OrbitSettingsHostStatusDot(state: host.connectionState, size: 7)
                    Text(host.displayName)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("· \(OrbitSettingsHostBadge.transportLabel(for: host))")
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Image(systemName: "desktopcomputer")
                        .symbolRenderingMode(.monochrome)
                        .foregroundStyle(.secondary)
                    Text(OrbitL10n.tr("No Host"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(OrbitL10n.tr("Inspect and configure a specific host without changing your active conversation"))
    }

    // MARK: - Row-Level Search Jump Pills

    private func searchHitsPillStrip(hits: [OrbitMacSettingsSearchRowHit], palette: OrbitPalette) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            OrbitLiquidGlassGroup(spacing: 6) {
                HStack(spacing: 6) {
                    Label(OrbitL10n.tr("Matches"), systemImage: "magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 2)

                    ForEach(hits) { hit in
                        let isActive = selectedSection == hit.section && highlightedSettingId == hit.settingId
                        Button {
                            jumpToSearchHit(hit)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: hit.section.systemImage)
                                    .symbolRenderingMode(.monochrome)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(isActive ? palette.onPrimary : palette.fgSecondary)
                                Text(hit.label)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(isActive ? palette.onPrimary : palette.fgPrimary)
                                    .lineLimit(1)
                                Text(hit.section.title)
                                    .font(.system(size: 10.5, weight: .regular))
                                    .foregroundStyle(isActive ? palette.onPrimary.opacity(0.75) : palette.fgMuted)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .orbitSettingsSearchHitCapsule(isActive: isActive, palette: palette)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            }
        }
        .background(.bar)
    }

    private func jumpToSearchHit(_ hit: OrbitMacSettingsSearchRowHit) {
        withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
            selectedSection = hit.section
            highlightedSettingId = hit.settingId
        }
        highlightClearTask?.cancel()
        highlightClearTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 1_600_000_000)
            } catch {
                return
            }
            if highlightedSettingId == hit.settingId {
                withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                    highlightedSettingId = nil
                }
            }
        }
    }

    // MARK: - 16-Destination Routing

    @ViewBuilder
    private var detailDestinationView: some View {
        switch selectedSection {
        // Group 1: Preferences (Worker 6A)
        case .general:
            OrbitMacSettingsGeneralView(
                store: store,
                preferences: preferences,
                hostId: effectiveSettingsHostId,
                highlightedSettingId: highlightedSettingId,
                onMenuBarVisibilityChanged: onMenuBarVisibilityChanged,
                onReopenOnboarding: {
                    onDismiss()
                    store.ui.isOnboardingPresented = true
                },
                onJumpToSection: { section in
                    selectedSection = section
                }
            )

        case .appearance:
            OrbitMacSettingsAppearanceView(
                store: store,
                preferences: preferences,
                highlightedSettingId: highlightedSettingId
            )

        case .shortcuts:
            OrbitMacSettingsShortcutsView(
                store: store,
                preferences: preferences,
                hotkeyController: hotkeyController,
                highlightedSettingId: highlightedSettingId,
                onHotkeyPresetChanged: onHotkeyPresetChanged
            )

        case .voice:
            OrbitMacSettingsVoiceView(
                store: store,
                hostId: effectiveSettingsHostId
            )

        // Group 2: Fleet & Sync (Worker 6A: hosts/relay/cloudSync; Worker 6B: quotas)
        case .hosts:
            OrbitMacSettingsHostsView(
                store: store,
                hostId: effectiveSettingsHostId,
                onOpenArchived: {
                    onDismiss()
                    store.ui.isArchivedSheetPresented = true
                },
                onJumpToSection: { section in
                    selectedSection = section
                }
            )

        case .relay:
            OrbitMacSettingsRelayView(
                store: store,
                hostId: effectiveSettingsHostId
            )

        case .cloudSync:
            OrbitMacSettingsCloudSyncView(store: store)

        case .quotas:
            OrbitMacSettingsUsageAndAccountsView(
                store: store,
                hostId: effectiveSettingsHostId
            )

        // Group 3: Agents & Safety (Worker 6B)
        case .providers:
            OrbitMacSettingsProvidersAndRuntimesView(
                store: store,
                hostId: effectiveSettingsHostId
            )

        case .routing:
            OrbitMacSettingsTaskRoutingView(
                store: store,
                hostId: effectiveSettingsHostId
            )

        case .sandbox:
            OrbitMacSettingsSandboxAndGuardianView(
                store: store,
                hostId: effectiveSettingsHostId
            )

        case .security:
            OrbitMacSettingsSecurityAndAuditView(
                store: store,
                hostId: effectiveSettingsHostId
            )

        // Group 4: Context & Extensions (Worker 6B: plugins/skills/automations; Worker 6A: migration)
        case .plugins:
            OrbitMacSettingsPluginsMcpChannelsView(
                store: store,
                hostId: effectiveSettingsHostId
            )

        case .skills:
            OrbitMacSettingsContextSkillsHooksView(
                store: store,
                hostId: effectiveSettingsHostId
            )

        case .automations:
            OrbitMacSettingsAutomationsOverviewView(
                store: store,
                hostId: effectiveSettingsHostId,
                onOpenFullAutomations: {
                    store.openAutomations()
                    onDismiss()
                }
            )

        case .migration:
            OrbitMacSettingsMigrationView(
                store: store,
                hostId: effectiveSettingsHostId
            )
        }
    }
}

// MARK: - Shared Internal Settings Chrome Helpers (Used Across Preferences & Fleet/Cloud Views)

enum OrbitSettingsBadgeTone: Equatable, Sendable {
    case neutral
    case success
    case warning
    case danger
    case info
    case relay
}

struct OrbitSettingsStatusBadge: View, Equatable {
    let text: String
    var tone: OrbitSettingsBadgeTone = .neutral

    @Environment(\.orbitPalette) private var palette

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.tone == rhs.tone
    }

    var body: some View {
        let accent = resolvedAccent
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(tone == .neutral ? palette.fgSecondary : accent)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(
                Capsule().fill(tone == .neutral ? palette.subtleFill : accent.opacity(0.14))
            )
            .overlay(
                Capsule().strokeBorder(
                    tone == .neutral ? palette.hairline : accent.opacity(0.28),
                    lineWidth: 0.5
                )
            )
            .lineLimit(1)
    }

    private var resolvedAccent: Color {
        switch tone {
        case .neutral: return palette.fgSecondary
        case .success: return palette.direct
        case .warning: return palette.warning
        case .danger: return palette.danger
        case .info: return palette.accentSky
        case .relay: return palette.relay
        }
    }
}

struct OrbitSettingsHostStatusDot: View, Equatable {
    let state: FfiConnectionState
    var size: CGFloat = 7

    @Environment(\.orbitPalette) private var palette

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state == rhs.state && lhs.size == rhs.size
    }

    var body: some View {
        Circle()
            .fill(dotColor)
            .frame(width: size, height: size)
    }

    private var dotColor: Color {
        switch state {
        case .onlineDirect: return palette.direct
        case .onlineRelay: return palette.relay
        case .connectingDirect, .connectingRelay: return palette.warning
        case .disconnected: return palette.fgFaint
        }
    }
}

enum OrbitSettingsHostBadge {
    static func transportLabel(for host: FfiHostCard) -> String {
        switch host.connectionState {
        case .onlineDirect:
            if host.isLocal { return OrbitL10n.tr("Local") }
            return host.viaSshTunnel ? OrbitL10n.tr("SSH Tunnel") : OrbitL10n.tr("Direct")
        case .onlineRelay:
            return OrbitL10n.tr("Relay")
        case .connectingDirect, .connectingRelay:
            return OrbitL10n.tr("Connecting")
        case .disconnected:
            return OrbitL10n.tr("Offline")
        }
    }

    static func transportTone(for host: FfiHostCard) -> OrbitSettingsBadgeTone {
        switch host.connectionState {
        case .onlineDirect: return .success
        case .onlineRelay: return .relay
        case .connectingDirect, .connectingRelay: return .warning
        case .disconnected: return .neutral
        }
    }

    static func isOnline(_ host: FfiHostCard?) -> Bool {
        guard let host else { return false }
        return host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
    }
}

struct OrbitSettingsFeedbackBanner: View {
    let message: String
    var tone: OrbitSettingsBadgeTone = .danger
    var onDismiss: (() -> Void)? = nil

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        let tint: Color = {
            switch tone {
            case .danger: return palette.danger
            case .warning: return palette.warning
            case .success: return palette.direct
            case .info: return palette.accentSky
            case .relay: return palette.relay
            case .neutral: return palette.fgSecondary
            }
        }()

        HStack(alignment: .top, spacing: 8) {
            Image(systemName: iconName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .padding(.top, 1)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(palette.fgPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(tint.opacity(0.28), lineWidth: 0.5)
        )
    }

    private var iconName: String {
        switch tone {
        case .danger: return "exclamationmark.triangle.fill"
        case .warning: return "exclamationmark.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .info, .relay, .neutral: return "info.circle.fill"
        }
    }
}

enum OrbitSettingsPasteboard {
    @MainActor
    static func copy(_ value: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
    }

    static func redactRelayURL(_ raw: String) -> String {
        var result = raw
        let patterns = [
            (#"([?&])ft=[^&#]*"#, "$1ft=***"),
            (#"([?&])token=[^&#]*"#, "$1token=***"),
        ]
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: replacement)
            }
        }
        return result
    }
}

enum OrbitSettingsSecureExport {
    /// Atomically writes sensitive export payloads off the main thread with strict `0o600` POSIX permissions
    /// from creation (never creating an intermediate world-readable `0o644` file).
    static func writePrivateFile(data: Data, to destinationURL: URL) async throws {
        try await Task.detached(priority: .utility) {
            guard destinationURL.isFileURL else {
                throw CocoaError(.fileWriteUnsupportedScheme)
            }
            let fm = FileManager.default
            let parentDir = destinationURL.deletingLastPathComponent()
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

            let tempURL = parentDir.appendingPathComponent(
                ".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp"
            )
            var movedToDestination = false
            defer {
                if !movedToDestination {
                    try? fm.removeItem(at: tempURL)
                }
            }

            let created = fm.createFile(
                atPath: tempURL.path,
                contents: data,
                attributes: [.posixPermissions: 0o600]
            )
            guard created else {
                throw NSError(
                    domain: NSCocoaErrorDomain,
                    code: NSFileWriteUnknownError,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Failed to create private export file at \(destinationURL.lastPathComponent)."
                    ]
                )
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)

            let destinationExists = fm.fileExists(atPath: destinationURL.path)
                || ((try? fm.attributesOfItem(atPath: destinationURL.path)) != nil)
            if destinationExists {
                do {
                    _ = try fm.replaceItemAt(
                        destinationURL,
                        withItemAt: tempURL,
                        backupItemName: nil,
                        options: [.usingNewMetadataOnly]
                    )
                } catch {
                    try fm.removeItem(at: destinationURL)
                    try fm.moveItem(at: tempURL, to: destinationURL)
                }
            } else {
                try fm.moveItem(at: tempURL, to: destinationURL)
            }
            movedToDestination = true
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destinationURL.path)
        }.value
    }
}

enum OrbitSettingsURLGuard {
    /// Strictly allows only `http`/`https` web URLs with a non-empty host and no embedded credentials,
    /// blocking `file://`, `javascript:`, and arbitrary custom OS URL schemes before `NSWorkspace.shared.open`.
    static func validatedWebURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = components.host,
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              let url = components.url else {
            return nil
        }
        return url
    }
}

private struct OrbitMacSettingsSidebarRow: View {
    let section: OrbitMacSettingsSection
    let isSelected: Bool
    let sizing: OrbitMacNativeSidebarSizing

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: section.systemImage)
                .symbolRenderingMode(.monochrome)
                .font(.system(size: max(12.5, sizing.iconFontSize - 0.5), weight: isSelected ? .medium : .regular))
                .foregroundStyle(
                    isSelected
                        ? HierarchicalShapeStyle.primary
                        : HierarchicalShapeStyle.secondary
                )
                .frame(width: 18, alignment: .center)

            Text(section.title)
                .font(.system(size: sizing.titleFontSize, weight: isSelected ? .medium : .regular))
                .foregroundStyle(HierarchicalShapeStyle.primary)
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .listItemTint(.monochrome)
    }
}

private extension View {
    @ViewBuilder
    func orbitSettingsSearchHitCapsule(isActive: Bool, palette: OrbitPalette) -> some View {
        if isActive {
            self.background(Capsule().fill(palette.primary))
        } else if #available(macOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            self
                .background(Capsule().fill(Color(nsColor: .quaternarySystemFill)))
                .overlay(
                    Capsule().strokeBorder(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 0.5)
                )
        }
    }
}

extension View {
    @ViewBuilder
    func orbitSettingsHighlight(active: Bool, accent: Color? = nil) -> some View {
        if active {
            let highlightColor = accent ?? Color(nsColor: .labelColor)
            self
                .padding(.vertical, 2)
                .background(highlightColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(highlightColor.opacity(0.28), lineWidth: 1)
                )
        } else {
            self
        }
    }
}
