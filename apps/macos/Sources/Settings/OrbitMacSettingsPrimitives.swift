import AppKit
import Foundation
import os
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Settings Visibility & Deep-Link Jump Primitives

private struct OrbitSettingsVisibilityEnvironmentKey: EnvironmentKey {
    static let defaultValue: Bool = true
}

extension EnvironmentValues {
    var orbitSettingsIsVisible: Bool {
        get { self[OrbitSettingsVisibilityEnvironmentKey.self] }
        set { self[OrbitSettingsVisibilityEnvironmentKey.self] = newValue }
    }
}

/// Canonical sub-tab routing target for search-jump deep-linking across sub-tabbed Settings views.
public enum OrbitSettingsSubTabTarget: String, Equatable, Hashable, Sendable {
    // Quotas / Usage
    case quotasAndSpend
    case providerAccounts
    case hermesCredentials

    // Providers & Runtimes
    case cliHarnesses
    case acpAndProfiles
    case runtimeConfig
    case personalRouter

    // Sandbox & Safety
    case sandbox
    case guardian
    case permissionRules

    // Plugins, MCP & Channels
    case mcpServers
    case wasmPlugins
    case imChannels

    // Context, Skills & Hooks
    case instructions
    case pathRules
    case projectMemory
    case managedSkills
    case lifecycleHooks
}

// MARK: - Multi-Host Scoped Resolution & Workspace Discovery (`P1-SET-01`)

enum OrbitSettingsHostScope {
    /// Resolves the target Settings host strictly via explicit parameter or `store.effectiveSettingsHostId`
    /// (`store.ui.settingsHostId ?? store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId`).
    /// Settings views MUST NEVER read `store.fleet.selectedHostId` directly.
    @MainActor
    static func resolveHostId(explicit: String?, store: OrbitMacAppStore) -> String? {
        if let explicit {
            let trimmed = explicit.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return store.effectiveSettingsHostId
    }

    @MainActor
    static func hostCard(for hostId: String?, store: OrbitMacAppStore) -> FfiHostCard? {
        guard let hid = resolveHostId(explicit: hostId, store: store) else { return nil }
        return store.fleet.hosts.first(where: { $0.hostId == hid })
            ?? store.fleet.detail(forHostId: hid)?.host
    }

    @MainActor
    static func isHostOnline(_ hostId: String?, store: OrbitMacAppStore) -> Bool {
        OrbitSettingsHostBadge.isOnline(hostCard(for: hostId, store: store))
    }

    /// Verifies after an `await` suspension that `capturedHostId` still matches both the view's
    /// resolved host and the live `store.effectiveSettingsHostId` (defeating stale struct-copy races).
    @MainActor
    static func isActiveHost(
        _ capturedHostId: String?,
        resolvedHostId: String?,
        store: OrbitMacAppStore
    ) -> Bool {
        guard let captured = capturedHostId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !captured.isEmpty else {
            return false
        }
        return resolvedHostId == captured && store.effectiveSettingsHostId == captured
    }

    /// Returns candidate workspace directories strictly scoped to `hostId`.
    /// Only includes `store.activeCwd` when `hostId == store.activeComposerHostId` so local Mac paths
    /// never pollute remote Linux/SSH/Relay hosts. Preserves valid trailing spaces on POSIX paths.
    @MainActor
    static func workspaceOptions(for hostId: String?, store: OrbitMacAppStore) -> [String] {
        guard let targetHostId = resolveHostId(explicit: hostId, store: store),
              !targetHostId.isEmpty else {
            return []
        }
        var seen = Set<String>()
        var result: [String] = []

        func appendPath(_ raw: String?) {
            guard let raw else { return }
            let trimmedCheck = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedCheck.isEmpty, trimmedCheck != "~" else { return }
            let cleaned = raw.trimmingCharacters(in: .newlines)
            guard !cleaned.isEmpty, seen.insert(cleaned).inserted else { return }
            result.append(cleaned)
        }

        if targetHostId == store.activeComposerHostId {
            appendPath(store.activeCwd)
        }

        if let sidebar = store.fleet.sidebar {
            for project in sidebar.projects where project.hostId == targetHostId {
                appendPath(project.primaryCwd)
                for dir in project.directories {
                    appendPath(dir)
                }
                for ws in project.workspaces {
                    appendPath(ws.cwd)
                }
            }
        }

        if let detail = store.fleet.detail(forHostId: targetHostId) {
            for project in detail.discoveredProjects {
                appendPath(project.path)
            }
            for agent in detail.agents {
                appendPath(agent.cwd)
            }
        }

        return result
    }
}

// MARK: - Canonical Selectable Providers Catalog (Including Hermes / ACP)

struct OrbitSettingsProviderOption: Identifiable, Equatable, Sendable {
    var id: String { slug }
    let slug: String
    let label: String
    let protocolKind: ProviderKind
    let ffiKind: FfiProviderKind
}

enum OrbitSettingsProviderCatalog {
    static let allSelectableProviders: [OrbitSettingsProviderOption] = [
        OrbitSettingsProviderOption(slug: "claude_code", label: "Claude Code", protocolKind: .claudeCode, ffiKind: .claudeCode),
        OrbitSettingsProviderOption(slug: "codex", label: "Codex", protocolKind: .codex, ffiKind: .codex),
        OrbitSettingsProviderOption(slug: "antigravity", label: "Antigravity", protocolKind: .antigravity, ffiKind: .antigravity),
        OrbitSettingsProviderOption(slug: "acp", label: "Hermes / Custom Agent", protocolKind: .acp, ffiKind: .acp),
        OrbitSettingsProviderOption(slug: "gemini_cli", label: "Gemini CLI", protocolKind: .geminiCli, ffiKind: .geminiCli),
        OrbitSettingsProviderOption(slug: "opencode", label: "OpenCode", protocolKind: .openCode, ffiKind: .openCode),
        OrbitSettingsProviderOption(slug: "cursor_agent", label: "Cursor Agent", protocolKind: .cursorAgent, ffiKind: .cursorAgent),
        OrbitSettingsProviderOption(slug: "copilot", label: "GitHub Copilot", protocolKind: .copilot, ffiKind: .copilot),
        OrbitSettingsProviderOption(slug: "goose", label: "Goose", protocolKind: .goose, ffiKind: .goose),
        OrbitSettingsProviderOption(slug: "pi", label: "Pi", protocolKind: .pi, ffiKind: .pi),
        OrbitSettingsProviderOption(slug: "kimi", label: "Kimi", protocolKind: .kimi, ffiKind: .kimi),
        OrbitSettingsProviderOption(slug: "cline", label: "Cline", protocolKind: .cline, ffiKind: .cline),
        OrbitSettingsProviderOption(slug: "mistral_vibe", label: "Mistral Vibe", protocolKind: .mistralVibe, ffiKind: .mistralVibe),
        OrbitSettingsProviderOption(slug: "augment", label: "Augment", protocolKind: .augment, ffiKind: .augment),
        OrbitSettingsProviderOption(slug: "dsh", label: "DeepSeek Harness", protocolKind: .dsh, ffiKind: .dsh),
    ]

    static func jsonQuoted(_ raw: String) -> String {
        if let data = try? JSONEncoder().encode(raw),
           let encoded = String(data: data, encoding: .utf8) {
            return encoded
        }
        let escaped = raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    static func providerSlug(_ provider: FfiProviderKind) -> String {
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

    static func providerSlug(_ provider: ProviderKind) -> String {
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

    static func providerLabel(_ slug: String) -> String {
        switch slug.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "antigravity", "agy": return "Antigravity"
        case "codex", "openai": return "Codex"
        case "claude_code", "claude", "claude-code": return "Claude Code"
        case "opencode", "open_code": return "OpenCode"
        case "gemini_cli", "gemini": return "Gemini CLI"
        case "cursor_agent", "cursor": return "Cursor Agent"
        case "copilot", "github_copilot": return "GitHub Copilot"
        case "goose": return "Goose"
        case "pi": return "Pi"
        case "kimi", "kimi_cli": return "Kimi"
        case "cline": return "Cline"
        case "mistral_vibe", "vibe": return "Mistral Vibe"
        case "augment", "auggie": return "Augment"
        case "dsh", "deepseek", "deepseek-harness", "deepseek_harness": return "DeepSeek Harness"
        case "acp", "hermes": return "Hermes / Custom Agent"
        default: return slug
        }
    }

    static func toFfiProvider(_ provider: ProviderKind) -> FfiProviderKind {
        switch provider {
        case .antigravity: return .antigravity
        case .codex: return .codex
        case .claudeCode: return .claudeCode
        case .openCode: return .openCode
        case .geminiCli: return .geminiCli
        case .cursorAgent: return .cursorAgent
        case .copilot: return .copilot
        case .goose: return .goose
        case .pi: return .pi
        case .kimi: return .kimi
        case .cline: return .cline
        case .mistralVibe: return .mistralVibe
        case .augment: return .augment
        case .dsh: return .dsh
        case .acp: return .acp
        }
    }

    static func toProtocolProvider(_ provider: FfiProviderKind) -> ProviderKind {
        switch provider {
        case .antigravity: return .antigravity
        case .codex: return .codex
        case .claudeCode: return .claudeCode
        case .openCode: return .openCode
        case .geminiCli: return .geminiCli
        case .cursorAgent: return .cursorAgent
        case .copilot: return .copilot
        case .goose: return .goose
        case .pi: return .pi
        case .kimi: return .kimi
        case .cline: return .cline
        case .mistralVibe: return .mistralVibe
        case .augment: return .augment
        case .dsh: return .dsh
        case .acp: return .acp
        }
    }

    static func protocolProvider(fromSlug slug: String) -> ProviderKind? {
        if let option = allSelectableProviders.first(where: { $0.slug == slug }) {
            return option.protocolKind
        }
        return OrbitStageFailoverLogic.parseProviderKind(from: slug).map(toProtocolProvider)
    }
}

// MARK: - Cached Formatters & Text Utilities (Zero Per-Call ICU Allocation)

enum OrbitSettingsFormatters {
    private final class FormatterBox: @unchecked Sendable {
        private struct State {
            let isoFractional: ISO8601DateFormatter = {
                let fmt = ISO8601DateFormatter()
                fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                return fmt
            }()
            let isoPlain: ISO8601DateFormatter = {
                let fmt = ISO8601DateFormatter()
                fmt.formatOptions = [.withInternetDateTime]
                return fmt
            }()
            let relative: RelativeDateTimeFormatter = {
                let fmt = RelativeDateTimeFormatter()
                fmt.unitsStyle = .abbreviated
                return fmt
            }()
        }

        private let lock = OSAllocatedUnfairLock<State>(initialState: State())

        func parseIso8601(_ trimmed: String) -> Date? {
            lock.withLock { state in
                if let parsed = state.isoFractional.date(from: trimmed) {
                    return parsed
                }
                return state.isoPlain.date(from: trimmed)
            }
        }

        func formatIso8601Now() -> String {
            let now = Date()
            return lock.withLock { state in
                state.isoPlain.string(from: now)
            }
        }

        func formatRelative(_ date: Date, relativeTo now: Date) -> String {
            lock.withLock { state in
                state.relative.localizedString(for: date, relativeTo: now)
            }
        }
    }

    private static let sharedBox = FormatterBox()

    static func parseIso8601Date(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return sharedBox.parseIso8601(trimmed)
    }

    static func currentIso8601Timestamp() -> String {
        sharedBox.formatIso8601Now()
    }

    static func formatUsd(_ value: Double) -> String {
        guard value.isFinite else { return "$0.00" }
        if value == 0 { return "$0.00" }
        if value < 0.01 { return String(format: "$%.4f", value) }
        return String(format: "$%.2f", value)
    }

    static func formatTokens(_ count: UInt64) -> String {
        if count >= 1_000_000_000 {
            return String(format: "%.2fB", Double(count) / 1_000_000_000.0)
        }
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.1fK", Double(count) / 1_000.0)
        }
        return "\(count)"
    }

    static func formatResetCountdown(_ rfc3339: String?) -> String? {
        guard let date = parseIso8601Date(rfc3339) else { return nil }
        return formatResetCountdown(deltaSeconds: date.timeIntervalSinceNow)
    }

    static func formatResetCountdownMs(_ resetsAtMs: Int64?, nowMs: Int64) -> String? {
        guard let resetsAtMs else { return nil }
        let delta = Double(resetsAtMs - nowMs) / 1000.0
        guard delta > 0 else { return nil }
        return formatResetCountdown(deltaSeconds: delta)
    }

    private static func formatResetCountdown(deltaSeconds delta: TimeInterval) -> String {
        if delta <= 60 { return OrbitL10n.tr("Resets soon") }
        let totalMinutes = Int(delta / 60)
        let days = totalMinutes / (60 * 24)
        let hours = (totalMinutes % (60 * 24)) / 60
        let minutes = totalMinutes % 60
        if days > 0 {
            return OrbitL10n.fmt("Resets in %dd %dh", days, hours)
        }
        if hours > 0 {
            return OrbitL10n.fmt("Resets in %dh %dm", hours, minutes)
        }
        return OrbitL10n.fmt("Resets in %dm", max(1, minutes))
    }

    static func formatCompactResetDurationMs(_ resetsAtMs: Int64?, nowMs: Int64) -> String? {
        guard let resetsAtMs else { return nil }
        let delta = Double(resetsAtMs - nowMs) / 1000.0
        guard delta > 0 else { return nil }
        if delta < 60 { return "<1m" }
        let totalMinutes = Int((delta / 60.0).rounded())
        let days = totalMinutes / (60 * 24)
        let hours = (totalMinutes % (60 * 24)) / 60
        let minutes = totalMinutes % 60
        if days > 0 {
            return hours > 0 ? "\(days)d \(hours)h" : "\(days)d"
        }
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return "\(max(1, minutes))m"
    }

    static func formatHours(_ hours: Double) -> String {
        guard hours.isFinite, hours >= 0 else { return "—" }
        if hours < 1 {
            return "\(max(1, Int((hours * 60).rounded())))m"
        }
        if hours < 24 {
            return String(format: "%.1fh", hours)
        }
        return String(format: "%.1fd", hours / 24.0)
    }

    static func formatRelativeMs(_ ms: UInt64) -> String {
        guard ms > 0 else { return "—" }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000.0)
        return sharedBox.formatRelative(date, relativeTo: Date())
    }

    static func parseKeyValueLines(_ raw: String, separator: Character) -> [String: String] {
        var out: [String: String] = [:]
        for line in raw.split(whereSeparator: \.isNewline) {
            let trimmed = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            guard let idx = trimmed.firstIndex(of: separator) else { continue }
            let key = String(trimmed[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let val = String(trimmed[trimmed.index(after: idx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            out[key] = val
        }
        return out
    }

    static func formatKeyValueLines(_ map: [String: String], separator: String) -> String {
        map.keys.sorted().map { "\($0)\(separator)\(map[$0] ?? "")" }.joined(separator: "\n")
    }

    static func slugify(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var chars: [Character] = []
        var lastDash = false
        for ch in lower {
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                chars.append(ch)
                lastDash = false
            } else if !lastDash && !chars.isEmpty {
                chars.append("-")
                lastDash = true
            }
        }
        return String(chars).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    static func estimateTokens(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return max(1, (text.utf8.count + 3) / 4)
    }

    static func hasLoopbackOAuthCallback(_ rawUrl: String?) -> Bool {
        guard let raw = rawUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https" else {
            return false
        }
        let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]
        for key in ["redirect_uri", "callback_url"] {
            guard let candidate = components.queryItems?.first(where: { $0.name == key })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !candidate.isEmpty,
                  let cb = URLComponents(string: candidate),
                  cb.scheme?.lowercased() == "http",
                  let host = cb.host?.lowercased(),
                  loopbackHosts.contains(host),
                  let port = cb.port,
                  (1024...65535).contains(port),
                  cb.path.hasPrefix("/") else {
                continue
            }
            return true
        }
        return false
    }

    static func isRemoteLoopbackManualFallback(
        authUrl: String?,
        needsCodeInput: Bool,
        isLocalHost: Bool
    ) -> Bool {
        !isLocalHost && needsCodeInput && hasLoopbackOAuthCallback(authUrl)
    }
}

// MARK: - Unified Settings Chrome Primitives (Replaces 3x Triplicated Badges & Banners)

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
            .font(.system(size: 10.5, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(tone == .neutral ? palette.fgSecondary : accent)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(
                Capsule().fill(
                    tone == .neutral
                        ? Color(nsColor: .quaternarySystemFill)
                        : accent.opacity(0.11)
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

/// Shared Tahoe-native inline sub-tab header replacing duplicate opaque double-toolbar `.bar` bands.
struct OrbitSettingsSubTabBar<Leading: View, Trailing: View>: View {
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    init(
        @ViewBuilder leading: @escaping () -> Leading,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.leading = leading
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 12) {
            leading()
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }
}

extension OrbitSettingsSubTabBar where Trailing == EmptyView {
    init(@ViewBuilder leading: @escaping () -> Leading) {
        self.leading = leading
        self.trailing = { EmptyView() }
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
    let tone: OrbitSettingsBadgeTone
    let onRetry: (() -> Void)?
    let onDismiss: (() -> Void)?

    @Environment(\.orbitPalette) private var palette

    init(
        message: String,
        tone: OrbitSettingsBadgeTone = .danger,
        onDismiss: (() -> Void)? = nil
    ) {
        self.message = message
        self.tone = tone
        self.onRetry = nil
        self.onDismiss = onDismiss
    }

    init(
        message: String,
        tone: OrbitSettingsBadgeTone = .danger,
        onRetry: (() -> Void)?,
        onDismiss: (() -> Void)? = nil
    ) {
        self.message = message
        self.tone = tone
        self.onRetry = onRetry
        self.onDismiss = onDismiss
    }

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
            if let onRetry {
                Button(OrbitL10n.tr("Retry"), action: onRetry)
                    .controlSize(.small)
            }
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(tint.opacity(0.18), lineWidth: 0.5)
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

struct OrbitSettingsEmptyHostPlaceholder: View {
    let title: String
    let subtitle: String

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "desktopcomputer.trianglebadge.exclamationmark")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(palette.fgMuted)
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)
            Text(subtitle)
                .font(.system(size: 12))
                .foregroundStyle(palette.fgSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }
}

// MARK: - Search Jump Scroll-to-Anchor & 1.2s Target Highlight

struct OrbitSettingsScrollContainer<Content: View>: View {
    let highlightedSettingId: String?
    var jumpNonce: UInt64 = 0
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrollTask: Task<Void, Never>? = nil

    var body: some View {
        ScrollViewReader { proxy in
            content()
                .orbitGlassScrollEdgeEffect(.vertical)
                .onAppear {
                    scrollIfNeeded(using: proxy, delayNanoseconds: 40_000_000)
                }
                .onChange(of: highlightedSettingId) { _, next in
                    guard next != nil else {
                        scrollTask?.cancel()
                        scrollTask = nil
                        return
                    }
                    scrollIfNeeded(using: proxy, delayNanoseconds: 25_000_000)
                }
                .onChange(of: jumpNonce) { _, _ in
                    scrollIfNeeded(using: proxy, delayNanoseconds: 35_000_000)
                }
                .onDisappear {
                    scrollTask?.cancel()
                    scrollTask = nil
                }
        }
    }

    private func scrollIfNeeded(using proxy: ScrollViewProxy, delayNanoseconds: UInt64) {
        scrollTask?.cancel()
        scrollTask = nil
        guard let target = highlightedSettingId, !target.isEmpty else { return }
        scrollTask = Task { @MainActor in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard !Task.isCancelled else { return }
            performScroll(to: target, using: proxy)
            // Retry once after sub-tab switches finish mounting their target section/control.
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard !Task.isCancelled else { return }
            performScroll(to: target, using: proxy)
        }
    }

    private func performScroll(to target: String, using proxy: ScrollViewProxy) {
        if reduceMotion {
            proxy.scrollTo(target, anchor: .center)
        } else {
            withAnimation(OrbitMotion.ui) {
                proxy.scrollTo(target, anchor: .center)
            }
        }
    }
}

extension View {
    @ViewBuilder
    func orbitSettingsHighlight(active: Bool, accent: Color? = nil) -> some View {
        if active {
            let highlightColor = accent ?? Color(nsColor: .labelColor)
            self
                .background(highlightColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(highlightColor.opacity(0.22), lineWidth: 0.5)
                )
        } else {
            self
        }
    }

    func orbitSettingsScrollAnchor(_ id: String, highlightedId: String?, accent: Color? = nil) -> some View {
        self
            .id(id)
            .orbitSettingsHighlight(active: highlightedId == id, accent: accent)
    }

    @ViewBuilder
    func orbitSettingsOptionalScrollAnchor(_ id: String?, highlightedId: String?, accent: Color? = nil) -> some View {
        if let id {
            self.orbitSettingsScrollAnchor(id, highlightedId: highlightedId, accent: accent)
        } else {
            self
        }
    }
}
