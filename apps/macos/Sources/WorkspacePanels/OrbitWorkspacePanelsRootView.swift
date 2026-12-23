import AppKit
import OrbitAppleDesign
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Native macOS Workspace Panels (Automations Workbench & Personal Agent Overview)

struct OrbitMacWorkspacePanelsView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let onOpenSettings: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let palette = preferences.resolvedPalette(for: colorScheme)

        Group {
            switch store.workspacePanel {
            case .automations:
                OrbitMacAutomationsView(
                    store: store,
                    preferences: preferences,
                    onOpenSettings: onOpenSettings
                )
            case .personalAgentOverview:
                OrbitMacPersonalAgentOverviewView(
                    store: store,
                    preferences: preferences,
                    onOpenSettings: onOpenSettings
                )
            case .conversation:
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
        .environment(\.orbitPalette, palette)
    }
}

// MARK: - Sheet-Anchored Non-Blocking Open Panel Helper

@MainActor
func orbitPresentSheetAnchoredOpenPanel(
    _ panel: NSOpenPanel,
    onPick: @escaping @MainActor (URL) -> Void
) {
    let handler: (NSApplication.ModalResponse) -> Void = { response in
        guard response == .OK, let url = panel.url else { return }
        Task { @MainActor in
            onPick(url)
        }
    }
    if var targetWindow = NSApp?.keyWindow ?? NSApp?.mainWindow {
        while let sheet = targetWindow.attachedSheet {
            targetWindow = sheet
        }
        panel.beginSheetModal(for: targetWindow, completionHandler: handler)
    } else {
        panel.begin(completionHandler: handler)
    }
}

// MARK: - Automations Shared Models, JSON Payloads & Helpers

enum OrbitAutomationsTab: String, CaseIterable, Identifiable {
    case schedules
    case triggers
    case liveRuns
    case workflows

    var id: String { rawValue }

    var title: String {
        switch self {
        case .schedules: return OrbitL10n.tr("Schedules")
        case .triggers: return OrbitL10n.tr("Triggers")
        case .liveRuns: return OrbitL10n.tr("Live Runs")
        case .workflows: return OrbitL10n.tr("Workflows")
        }
    }

    var systemImage: String {
        switch self {
        case .schedules: return "calendar.badge.clock"
        case .triggers: return "bolt.horizontal.circle"
        case .liveRuns: return "waveform.path.ecg"
        case .workflows: return "point.3.connected.trianglepath.dotted"
        }
    }
}

enum OrbitScheduleFilter: String, CaseIterable, Identifiable {
    case all
    case active
    case paused

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return OrbitL10n.tr("All")
        case .active: return OrbitL10n.tr("Active")
        case .paused: return OrbitL10n.tr("Paused")
        }
    }
}

struct OrbitScheduleTemplate: Identifiable {
    let id: String
    let name: String
    let cronExpr: String
    let subtitle: String
    let prompt: String
    let icon: String
    let recommendedMode: String
}

struct OrbitSchedulePreset: Identifiable {
    let id: String
    let label: String
    let cronExpr: String
}

enum OrbitAutomationsProviderCatalog {
    static var selectableSlugs: [(slug: String, label: String, ffi: FfiProviderKind)] {
        [
            ("claude_code", "Claude Code", .claudeCode),
            ("codex", "Codex", .codex),
            ("antigravity", "Antigravity", .antigravity),
            ("gemini_cli", "Gemini CLI", .geminiCli),
            ("acp", "Hermes", .acp),
            ("opencode", "OpenCode", .openCode),
            ("cursor_agent", "Cursor Agent", .cursorAgent),
            ("copilot", "Copilot", .copilot),
            ("pi", "Pi", .pi),
            ("goose", "Goose", .goose),
            ("kimi", "Kimi", .kimi),
            ("cline", "Cline", .cline),
            ("mistral_vibe", "Mistral Vibe", .mistralVibe),
            ("augment", "Augment", .augment),
            ("dsh", "DSH", .dsh),
        ]
    }

    static var sessionModes: [(slug: String, label: String)] {
        [
            ("accept_edits", OrbitL10n.tr("Accept Edits")),
            ("default", OrbitL10n.tr("Ask Before Tools")),
            ("auto", OrbitL10n.tr("Auto (Guardian)")),
            ("full_access", OrbitL10n.tr("Full Access")),
            ("plan", OrbitL10n.tr("Plan Only")),
        ]
    }

    static func slug(for provider: FfiProviderKind) -> String {
        switch provider {
        case .antigravity: return "antigravity"
        case .codex: return "codex"
        case .claudeCode: return "claude_code"
        case .openCode: return "opencode"
        case .geminiCli: return "gemini_cli"
        case .cursorAgent: return "cursor_agent"
        case .copilot: return "copilot"
        case .goose: return "goose"
        case .pi: return "pi"
        case .kimi: return "kimi"
        case .cline: return "cline"
        case .mistralVibe: return "mistral_vibe"
        case .augment: return "augment"
        case .dsh: return "dsh"
        case .acp: return "acp"
        }
    }

    static func label(for slug: String) -> String {
        selectableSlugs.first(where: { $0.slug == slug })?.label ?? slug
    }

    static func ffiProvider(for slug: String) -> FfiProviderKind {
        selectableSlugs.first(where: { $0.slug == slug })?.ffi ?? .claudeCode
    }

    static func modeSlug(for mode: FfiSessionMode?) -> String {
        guard let mode else { return "accept_edits" }
        switch mode {
        case .default: return "default"
        case .plan: return "plan"
        case .acceptEdits: return "accept_edits"
        case .fullAccess: return "full_access"
        case .auto: return "auto"
        case .custom: return "default"
        }
    }

    /// Resolves a safe host-scoped default working directory without ever leaking Host A's local
    /// macOS filesystem path into a different remote Host B.
    @MainActor
    static func defaultWorkspaceCwd(forHostId hostId: String, in store: OrbitMacAppStore) -> String {
        let activeHostId = store.activeScope?.hostId ?? store.fleet.selectedHostId
        if !hostId.isEmpty, hostId == activeHostId {
            let active = store.activeCwd
            if !active.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && active != "~" {
                return active
            }
            let draft = store.draftCwd
            if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && draft != "~" {
                return draft
            }
        }
        if let projectCwd = store.fleet.sidebar?.projects.first(where: {
            $0.hostId == hostId && !$0.primaryCwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        })?.primaryCwd {
            return projectCwd
        }
        if let discovered = store.fleet.detail(forHostId: hostId)?.discoveredProjects.first(where: {
            !$0.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        })?.path {
            return discovered
        }
        return "~"
    }

    static var cronPresets: [OrbitSchedulePreset] {
        [
            OrbitSchedulePreset(id: "hourly", label: OrbitL10n.tr("Every Hour"), cronExpr: "0 * * * *"),
            OrbitSchedulePreset(id: "4h", label: OrbitL10n.tr("Every 4 Hours"), cronExpr: "0 */4 * * *"),
            OrbitSchedulePreset(id: "daily9", label: OrbitL10n.tr("Daily 09:00"), cronExpr: "0 9 * * *"),
            OrbitSchedulePreset(id: "weekdays9", label: OrbitL10n.tr("Weekdays 09:00"), cronExpr: "0 9 * * 1-5"),
            OrbitSchedulePreset(id: "nightly2", label: OrbitL10n.tr("Nightly 02:00"), cronExpr: "0 2 * * *"),
            OrbitSchedulePreset(id: "weeklyMon", label: OrbitL10n.tr("Weekly Mon 09:00"), cronExpr: "0 9 * * 1"),
        ]
    }

    static var scheduleTemplates: [OrbitScheduleTemplate] {
        [
            OrbitScheduleTemplate(
                id: "daily_standup",
                name: OrbitL10n.tr("Daily Standup Digest"),
                cronExpr: "0 9 * * 1-5",
                subtitle: OrbitL10n.tr("Weekdays 09:00 · Git commits, PRs & blockers"),
                prompt: "Summarize the last 24 hours of git commits, open pull requests, and failing checks into a concise standup digest with top priorities for today.",
                icon: "sun.horizon",
                recommendedMode: "plan"
            ),
            OrbitScheduleTemplate(
                id: "pr_health",
                name: OrbitL10n.tr("PR Health Sweep"),
                cronExpr: "0 */4 * * *",
                subtitle: OrbitL10n.tr("Every 4h · Stale PRs, CI failures & conflicts"),
                prompt: "Inspect open pull requests and CI checks for regressions, merge conflicts, or review bottlenecks, and report actionable next steps.",
                icon: "arrow.triangle.pull",
                recommendedMode: "plan"
            ),
            OrbitScheduleTemplate(
                id: "dep_audit",
                name: OrbitL10n.tr("Dependency Audit"),
                cronExpr: "0 3 * * 1",
                subtitle: OrbitL10n.tr("Mondays 03:00 · Security advisories & updates"),
                prompt: "Audit project dependencies for known security vulnerabilities, outdated critical packages, and lockfile drift. List safe upgrade candidates.",
                icon: "shield.lefthalf.filled",
                recommendedMode: "accept_edits"
            ),
            OrbitScheduleTemplate(
                id: "nightly_test",
                name: OrbitL10n.tr("Nightly Test Run"),
                cronExpr: "0 2 * * *",
                subtitle: OrbitL10n.tr("Daily 02:00 · Full test suite & flake triage"),
                prompt: "Run the repository test suite, identify any failures or flaky tests, and summarize root causes with proposed minimal fixes.",
                icon: "checkmark.seal",
                recommendedMode: "accept_edits"
            ),
        ]
    }

    static func describeCronExpression(_ expr: String) -> String {
        let trimmed = expr.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard parts.count == 5 else {
            return OrbitL10n.tr("Expected 5-field cron (min hour dom month dow)")
        }
        let (min, hour, dom, month, dow) = (parts[0], parts[1], parts[2], parts[3], parts[4])
        if min == "0" && hour == "*" && dom == "*" && month == "*" && dow == "*" {
            return OrbitL10n.tr("Runs every hour on the hour")
        }
        if min.hasPrefix("*/"), hour == "*", dom == "*", month == "*", dow == "*" {
            let step = String(min.dropFirst(2))
            return OrbitL10n.fmt("Runs every %@ minutes", step)
        }
        if min == "0", hour.hasPrefix("*/"), dom == "*", month == "*", dow == "*" {
            let step = String(hour.dropFirst(2))
            return OrbitL10n.fmt("Runs every %@ hours", step)
        }
        if let m = Int(min), let h = Int(hour), (0..<60).contains(m), (0..<24).contains(h),
           dom == "*", month == "*"
        {
            let hh = String(format: "%02d:%02d", h, m)
            switch dow {
            case "*":
                return OrbitL10n.fmt("Runs daily at %@", hh)
            case "1-5", "MON-FRI":
                return OrbitL10n.fmt("Runs weekdays at %@", hh)
            case "1", "MON":
                return OrbitL10n.fmt("Runs every Monday at %@", hh)
            case "0", "7", "SUN":
                return OrbitL10n.fmt("Runs every Sunday at %@", hh)
            default:
                return OrbitL10n.fmt("Runs at %@ on day-of-week %@", hh, dow)
            }
        }
        return "\(OrbitL10n.tr("Custom schedule")): \(trimmed)"
    }
}

enum OrbitAutomationsTimeHelpers {
    private static let lock = NSLock()
    private static let isoFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let shortDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    static func parseRfc3339Date(_ raw: String?) -> Date? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        lock.lock()
        defer { lock.unlock() }
        return isoFraction.date(from: trimmed) ?? isoBasic.date(from: trimmed)
    }

    static func formatShortTimestamp(_ raw: String?) -> String {
        guard let date = parseRfc3339Date(raw) else { return "" }
        lock.lock()
        defer { lock.unlock() }
        return shortDateFormatter.string(from: date)
    }

    static func formatDuration(startRfc3339: String, finishRfc3339: String?) -> String? {
        guard let start = parseRfc3339Date(startRfc3339),
              let end = parseRfc3339Date(finishRfc3339)
        else {
            return nil
        }
        let ms = max(0, Int64(end.timeIntervalSince(start) * 1_000))
        return OrbitMacStageOverviewLogic.formatDurationCompact(milliseconds: ms)
    }

    static func formatRelativeMs(_ timestampMs: UInt64?) -> String {
        guard let ts = timestampMs, ts > 0 else { return "" }
        return OrbitMacStageLogic.formatRelativeTime(timestampMs: Int64(clamping: ts))
    }
}

// MARK: - Wire JSON Models for Schedules, Triggers, Timers & Workflows

struct OrbitCreateScheduleJsonRequest: Encodable {
    struct Target: Encodable {
        let type: String
        let cwd: String?
        let provider: String?
        let model: String?
        let mode: String?
        let modeExact: Bool?
        let worktree: Bool?
        let archiveOnFinish: Bool?
        let background: Bool?
        let agentId: String?

        enum CodingKeys: String, CodingKey {
            case type
            case cwd
            case provider
            case model
            case mode
            case modeExact = "mode_exact"
            case worktree
            case archiveOnFinish = "archive_on_finish"
            case background
            case agentId = "agent_id"
        }
    }

    let hostId: String
    let name: String
    let cronExpr: String
    let timezone: String?
    let prompt: String
    let target: Target
    let maxRuns: UInt32?

    enum CodingKeys: String, CodingKey {
        case hostId = "host_id"
        case name
        case cronExpr = "cron_expr"
        case timezone
        case prompt
        case target
        case maxRuns = "max_runs"
    }
}

enum OrbitTriggerSourceKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case github
    case slack
    case linear
    case genericWebhook = "generic_webhook"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .github: return "GitHub"
        case .slack: return "Slack"
        case .linear: return "Linear"
        case .genericWebhook: return OrbitL10n.tr("Webhook")
        }
    }

    var systemImage: String {
        switch self {
        case .github: return "chevron.left.forwardslash.chevron.right"
        case .slack: return "number.square"
        case .linear: return "square.stack.3d.up"
        case .genericWebhook: return "globe"
        }
    }

    var defaultFilter: String {
        switch self {
        case .github: return "pull_request.opened, pull_request.synchronize"
        case .slack: return "app_mention"
        case .linear: return "Issue.create"
        case .genericWebhook: return ""
        }
    }

    var defaultPrompt: String {
        switch self {
        case .github:
            return "Handle GitHub {{event}} on {{repo}} by {{actor}}.\nTitle: {{title}}\nURL: {{url}}\n\n{{body}}"
        case .slack:
            return "Respond to Slack {{event}} in {{repo}} from {{actor}}:\n\n{{body}}"
        case .linear:
            return "Triage Linear {{event}} ({{repo}}) by {{actor}}.\nTitle: {{title}}\nURL: {{url}}\n\n{{body}}"
        case .genericWebhook:
            return "Process webhook event `{{event}}`:\nTitle: {{title}}\n\n{{body}}"
        }
    }
}

struct OrbitTriggerTargetPayload: Codable, Equatable, Sendable {
    let type: String
    let agentId: String?
    let cwd: String?
    let provider: String?
    let model: String?
    let mode: String?

    enum CodingKeys: String, CodingKey {
        case type
        case agentId = "agent_id"
        case cwd
        case provider
        case model
        case mode
    }
}

struct OrbitGitHubPollConfigPayload: Codable, Equatable, Sendable {
    let repo: String
    let pollIntervalSecs: UInt64
    let watchPrs: Bool
    let watchIssues: Bool
    let watchCiFailures: Bool
    let hasToken: Bool

    enum CodingKeys: String, CodingKey {
        case repo
        case pollIntervalSecs = "poll_interval_secs"
        case watchPrs = "watch_prs"
        case watchIssues = "watch_issues"
        case watchCiFailures = "watch_ci_failures"
        case hasToken = "has_token"
    }
}

struct OrbitEventTriggerRecord: Codable, Identifiable, Equatable, Sendable {
    var id: String { triggerId }
    let triggerId: String
    let name: String
    let source: OrbitTriggerSourceKind
    let eventFilters: [String]
    let promptTemplate: String
    let target: OrbitTriggerTargetPayload
    let webhookPath: String
    let hasSecret: Bool
    let maskedSecret: String?
    let githubPoll: OrbitGitHubPollConfigPayload?
    let enabled: Bool
    let triggerCount: UInt64
    let lastTriggeredAtMs: UInt64?
    let createdAtMs: UInt64
    let updatedAtMs: UInt64

    enum CodingKeys: String, CodingKey {
        case triggerId = "trigger_id"
        case name
        case source
        case eventFilters = "event_filters"
        case promptTemplate = "prompt_template"
        case target
        case webhookPath = "webhook_path"
        case hasSecret = "has_secret"
        case maskedSecret = "masked_secret"
        case githubPoll = "github_poll"
        case enabled
        case triggerCount = "trigger_count"
        case lastTriggeredAtMs = "last_triggered_at_ms"
        case createdAtMs = "created_at_ms"
        case updatedAtMs = "updated_at_ms"
    }
}

struct OrbitEventTriggerDelivery: Codable, Identifiable, Equatable, Sendable {
    var id: String { deliveryId }
    let deliveryId: String
    let triggerId: String
    let source: OrbitTriggerSourceKind
    let eventType: String
    let status: String
    let summary: String
    let dispatchedAgentId: String?
    let receivedAtMs: UInt64

    enum CodingKeys: String, CodingKey {
        case deliveryId = "delivery_id"
        case triggerId = "trigger_id"
        case source
        case eventType = "event_type"
        case status
        case summary
        case dispatchedAgentId = "dispatched_agent_id"
        case receivedAtMs = "received_at_ms"
    }
}

struct OrbitEventTriggersSnapshot: Codable, Equatable, Sendable {
    let triggers: [OrbitEventTriggerRecord]
    let recentDeliveries: [OrbitEventTriggerDelivery]
    let baseWebhookUrl: String

    enum CodingKeys: String, CodingKey {
        case triggers
        case recentDeliveries = "recent_deliveries"
        case baseWebhookUrl = "base_webhook_url"
    }
}

struct OrbitUpsertEventTriggerRequestPayload: Encodable {
    let hostId: String
    let triggerId: String?
    let name: String
    let source: OrbitTriggerSourceKind
    let eventFilters: [String]
    let promptTemplate: String
    let target: OrbitTriggerTargetPayload
    let secret: String?
    let keepExistingSecret: Bool
    let githubPoll: OrbitGitHubPollConfigPayload?
    let githubToken: String?
    let keepExistingToken: Bool
    let enabled: Bool

    enum CodingKeys: String, CodingKey {
        case hostId = "host_id"
        case triggerId = "trigger_id"
        case name
        case source
        case eventFilters = "event_filters"
        case promptTemplate = "prompt_template"
        case target
        case secret
        case keepExistingSecret = "keep_existing_secret"
        case githubPoll = "github_poll"
        case githubToken = "github_token"
        case keepExistingToken = "keep_existing_token"
        case enabled
    }
}

struct OrbitStartBestOfNPayload: Encodable {
    struct Candidate: Encodable {
        let label: String
        let provider: String
        let model: String?
        let effort: String?
    }

    let hostId: String
    let name: String
    let cwd: String
    let prompt: String
    let candidates: [Candidate]
    let mode: String
    let verifyCommand: String?

    enum CodingKeys: String, CodingKey {
        case hostId = "host_id"
        case name
        case cwd
        case prompt
        case candidates
        case mode
        case verifyCommand = "verify_command"
    }
}

struct OrbitStartBatchFanoutPayload: Encodable {
    let hostId: String
    let name: String
    let cwd: String
    let csvContent: String
    let promptTemplate: String
    let provider: String
    let model: String?
    let mode: String
    let maxConcurrency: UInt32?
    let isolatedWorktree: Bool

    enum CodingKeys: String, CodingKey {
        case hostId = "host_id"
        case name
        case cwd
        case csvContent = "csv_content"
        case promptTemplate = "prompt_template"
        case provider
        case model
        case mode
        case maxConcurrency = "max_concurrency"
        case isolatedWorktree = "isolated_worktree"
    }
}

struct OrbitStartDagWorkflowPayload: Encodable {
    struct Step: Encodable {
        let stepId: String
        let name: String
        let dependsOn: [String]
        let promptTemplate: String
        let provider: String?
        let model: String?
        let isolatedWorktree: Bool
        let retryCount: UInt32
        let timeoutSecs: UInt64

        enum CodingKeys: String, CodingKey {
            case stepId = "step_id"
            case name
            case dependsOn = "depends_on"
            case promptTemplate = "prompt_template"
            case provider
            case model
            case isolatedWorktree = "isolated_worktree"
            case retryCount = "retry_count"
            case timeoutSecs = "timeout_secs"
        }
    }

    let hostId: String
    let name: String
    let cwd: String
    let steps: [Step]
    let defaultProvider: String
    let defaultMode: String
    let maxConcurrency: UInt32?

    enum CodingKeys: String, CodingKey {
        case hostId = "host_id"
        case name
        case cwd
        case steps
        case defaultProvider = "default_provider"
        case defaultMode = "default_mode"
        case maxConcurrency = "max_concurrency"
    }
}

struct OrbitSelectBestOfNWinnerPayload: Encodable {
    let hostId: String
    let runId: String
    let winnerStepId: String
    let applyToWorkspace: Bool

    enum CodingKeys: String, CodingKey {
        case hostId = "host_id"
        case runId = "run_id"
        case winnerStepId = "winner_step_id"
        case applyToWorkspace = "apply_to_workspace"
    }
}
