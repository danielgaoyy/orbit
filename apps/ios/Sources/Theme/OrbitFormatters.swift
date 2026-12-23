import Foundation

public enum OrbitFormatters {
    private static func hostLabelInput(for host: FfiHostCard) -> OrbitHostLabelInput {
        let custom = host.customDirectEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines)
        let primaryEndpoint: String? = {
            if let custom, !custom.isEmpty {
                return custom
            }
            if let sanitized = OrbitEndpointLogic.sanitizeDirectEndpoints(host.directEndpoints).first {
                return sanitized
            }
            return host.relayUrl
        }()
        return OrbitHostLabelInput(
            hostId: host.hostId,
            displayName: host.displayName,
            hostname: host.hostname,
            fallbackEndpoint: primaryEndpoint
        )
    }

    public static func compactHostLabel(for host: FfiHostCard, in allHosts: [FfiHostCard] = []) -> String {
        let target = hostLabelInput(for: host)
        if allHosts.isEmpty || (allHosts.count == 1 && allHosts[0].hostId == host.hostId) {
            return OrbitHostLabelLogic.label(for: target, among: [target])
        }
        var inputs = allHosts.map(hostLabelInput(for:))
        if !inputs.contains(where: { $0.hostId == target.hostId }) {
            inputs.append(target)
        }
        return OrbitHostLabelLogic.label(for: target, among: inputs)
    }

    public static func compactHostLabel(
        hostId: String,
        displayName: String,
        hostname: String = "",
        in allHosts: [FfiHostCard] = []
    ) -> String {
        if let matched = allHosts.first(where: { $0.hostId == hostId }) {
            let effectiveDisplay = displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? matched.displayName
                : displayName
            let effectiveHostname = hostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? matched.hostname
                : hostname
            let target = OrbitHostLabelInput(
                hostId: hostId,
                displayName: effectiveDisplay,
                hostname: effectiveHostname,
                fallbackEndpoint: hostLabelInput(for: matched).fallbackEndpoint
            )
            let inputs = allHosts.map { $0.hostId == hostId ? target : hostLabelInput(for: $0) }
            return OrbitHostLabelLogic.label(for: target, among: inputs)
        }
        let target = OrbitHostLabelInput(hostId: hostId, displayName: displayName, hostname: hostname)
        if allHosts.isEmpty {
            return OrbitHostLabelLogic.label(for: target, among: [target])
        }
        return OrbitHostLabelLogic.label(for: target, among: allHosts.map(hostLabelInput(for:)) + [target])
    }

    public static func connectionLabel(_ state: FfiConnectionState) -> String {
        switch state {
        case .onlineDirect:
            return OrbitL10n.tr("LAN Direct")
        case .onlineRelay:
            return OrbitL10n.tr("E2EE Relay")
        case .connectingDirect:
            return OrbitL10n.tr("Connecting Direct…")
        case .connectingRelay:
            return OrbitL10n.tr("Connecting Relay…")
        case .disconnected:
            return OrbitL10n.tr("Offline")
        }
    }

    public static func compactTopBarConnectionLabel(for host: FfiHostCard) -> String {
        switch host.connectionState {
        case .onlineDirect:
            return (host.viaSshTunnel || host.routeMode == .sshTunnel)
                ? OrbitL10n.tr("SSH")
                : OrbitL10n.tr("Direct")
        case .onlineRelay:
            return OrbitL10n.tr("Relay")
        case .connectingDirect, .connectingRelay:
            return OrbitL10n.tr("Connecting")
        case .disconnected:
            return OrbitL10n.tr("Offline")
        }
    }

    public static func providerLabel(_ provider: FfiProviderKind) -> String {
        switch provider {
        case .antigravity:
            return "Antigravity"
        case .codex:
            return "Codex"
        case .claudeCode:
            return "Claude Code"
        case .openCode:
            return "OpenCode"
        case .geminiCli:
            return "Gemini CLI"
        case .cursorAgent:
            return "Cursor Agent"
        case .copilot:
            return "GitHub Copilot"
        case .goose:
            return "Goose"
        case .pi:
            return "Pi"
        case .kimi:
            return "Kimi"
        case .cline:
            return "Cline"
        case .mistralVibe:
            return "Mistral Vibe"
        case .augment:
            return "Augment"
        case .dsh:
            return "DeepSeek Harness"
        case .acp:
            return "ACP Agent"
        }
    }

    public static func providerShortLabel(_ provider: FfiProviderKind) -> String {
        switch provider {
        case .antigravity:
            return "Antigravity"
        case .codex:
            return "Codex"
        case .claudeCode:
            return "Claude"
        case .openCode:
            return "OpenCode"
        case .geminiCli:
            return "Gemini"
        case .cursorAgent:
            return "Cursor"
        case .copilot:
            return "Copilot"
        case .goose:
            return "Goose"
        case .pi:
            return "Pi"
        case .kimi:
            return "Kimi"
        case .cline:
            return "Cline"
        case .mistralVibe:
            return "Mistral"
        case .augment:
            return "Augment"
        case .dsh:
            return "DSH"
        case .acp:
            return "ACP"
        }
    }

    public static func compactEffortLabel(_ effort: FfiReasoningEffort) -> String {
        switch effort {
        case .off:
            return OrbitL10n.tr("composer.effortOff", defaultValue: "Off")
        case .low:
            return OrbitL10n.tr("composer.effortLow", defaultValue: "Low")
        case .medium:
            return OrbitL10n.tr("composer.effortMediumCompact", defaultValue: "Med")
        case .high:
            return OrbitL10n.tr("composer.effortHigh", defaultValue: "High")
        case .xhigh:
            return OrbitL10n.tr("composer.effortXhighCompact", defaultValue: "XHigh")
        case .max:
            return OrbitL10n.tr("composer.effortMax", defaultValue: "Max")
        case .ultra:
            return OrbitL10n.tr("composer.effortUltra", defaultValue: "Ultra")
        }
    }

    public static func normalizePermissionMode(_ mode: FfiSessionMode) -> FfiSessionMode {
        mode
    }

    public static func sessionModeLabel(_ mode: FfiSessionMode) -> String {
        switch normalizePermissionMode(mode) {
        case .default:
            return OrbitL10n.tr("Always Ask")
        case .plan:
            return OrbitL10n.tr("Plan Mode")
        case .acceptEdits:
            return OrbitL10n.tr("Accept Edits")
        case .auto:
            return OrbitL10n.tr("Auto (Guardian)")
        case .fullAccess:
            return OrbitL10n.tr("Full Access")
        case let .custom(name):
            return name
        }
    }

    public static func sessionModeIcon(_ mode: FfiSessionMode) -> String {
        switch normalizePermissionMode(mode) {
        case .default, .custom:
            return "shield"
        case .plan:
            return "list.bullet.clipboard"
        case .acceptEdits:
            return "checkmark.shield"
        case .auto:
            return "sparkles"
        case .fullAccess:
            return "shield.slash"
        }
    }

    public static func routeModeLabel(_ mode: FfiHostRouteMode) -> String {
        switch mode {
        case .auto:
            return OrbitL10n.tr("Auto")
        case .directOnly:
            return OrbitL10n.tr("Direct Only")
        case .relayOnly:
            return OrbitL10n.tr("Relay Only")
        case .sshTunnel:
            return OrbitL10n.tr("SSH Tunnel")
        }
    }

    public static func formatDurationMs(_ ms: Int64?) -> String? {
        guard let ms = ms, ms > 0 else { return nil }
        let seconds = Double(ms) / 1000.0
        if seconds < 1.0 {
            return "\(ms)ms"
        } else if seconds < 60.0 {
            let rounded = Int(seconds.rounded())
            return "\(max(1, rounded))s"
        } else {
            let mins = Int(seconds) / 60
            let secs = Int(seconds) % 60
            return secs > 0 ? "\(mins)m \(secs)s" : "\(mins)m"
        }
    }

    public static func shortPath(_ rawPath: String) -> String {
        let normalized = rawPath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        guard !normalized.isEmpty else { return "~" }
        if normalized == "~" || normalized == "/" { return normalized }
        if normalized.count <= 3,
           normalized.count >= 2,
           normalized.first?.isLetter == true,
           normalized.dropFirst().first == ":" {
            return normalized.hasSuffix("/") ? String(normalized.dropLast()) : normalized
        }
        let parts = normalized.split(separator: "/").map(String.init)
        if let last = parts.last, !last.isEmpty {
            return last
        }
        return normalized
    }

    public static func compactPath(_ rawPath: String) -> String {
        var normalized = rawPath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while normalized.contains("//") {
            normalized = normalized.replacingOccurrences(of: "//", with: "/")
        }
        guard !normalized.isEmpty else { return "~" }
        let parts = normalized.split(separator: "/").map(String.init)
        if parts.count >= 2, parts[0].caseInsensitiveCompare("Users") == .orderedSame, normalized.hasPrefix("/") {
            let rest = parts.dropFirst(2)
            return rest.isEmpty ? "~" : "~/" + rest.joined(separator: "/")
        }
        if parts.count >= 3,
           parts[0].count == 2,
           parts[0].first?.isLetter == true,
           parts[0].last == ":",
           parts[1].caseInsensitiveCompare("Users") == .orderedSame {
            let rest = parts.dropFirst(3)
            return rest.isEmpty ? "~" : "~/" + rest.joined(separator: "/")
        }
        if parts.count >= 2, parts[0] == "home", normalized.hasPrefix("/") {
            let rest = parts.dropFirst(2)
            return rest.isEmpty ? "~" : "~/" + rest.joined(separator: "/")
        }
        return normalized
    }

    public static func arePathsEquivalent(_ lhs: String, _ rhs: String) -> Bool {
        let normLhs = normalizeTildePath(lhs)
        let normRhs = normalizeTildePath(rhs)
        return !normLhs.isEmpty && normLhs == normRhs
    }

    private static func normalizeTildePath(_ rawPath: String) -> String {
        var compact = compactPath(rawPath)
        while compact.count > 1 && compact.hasSuffix("/") {
            compact.removeLast()
        }
        return compact
    }

    private final class Rfc3339Fallback: @unchecked Sendable {
        private let lock = NSLock()
        private let fractional: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()
        private let plain = ISO8601DateFormatter()
        private var dates: [String: Date] = [:]

        func parse(_ raw: String) -> Date? {
            lock.lock()
            defer { lock.unlock() }
            if let date = dates[raw] { return date }
            guard let date = fractional.date(from: raw) ?? plain.date(from: raw) else { return nil }
            if dates.count >= 512 { dates.removeAll(keepingCapacity: true) }
            dates[raw] = date
            return date
        }
    }

    private static let rfc3339Fallback = Rfc3339Fallback()

    static func parseRfc3339(_ raw: String) -> Date? {
        if let seconds = OrbitDateLogic.parseRfc3339EpochSeconds(raw) {
            return Date(timeIntervalSince1970: seconds)
        }
        return rfc3339Fallback.parse(raw)
    }

    public static func resetCountdown(rfc3339: String?) -> String? {
        guard let raw = rfc3339?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        var date = parseRfc3339(raw)
        if date == nil, let epoch = Double(raw) {
            let secs = epoch > 10_000_000_000 ? epoch / 1000.0 : epoch
            date = Date(timeIntervalSince1970: secs)
        }
        guard let target = date else { return nil }
        let delta = Int(target.timeIntervalSinceNow)
        if delta <= 0 {
            return OrbitL10n.tr("Resets soon")
        }
        let hours = delta / 3600
        let minutes = (delta % 3600) / 60
        if hours >= 24 {
            let days = hours / 24
            let remHours = hours % 24
            return remHours > 0
                ? OrbitL10n.fmt("Resets in %dd %dh", days, remHours)
                : OrbitL10n.fmt("Resets in %dd", days)
        } else if hours > 0 {
            return OrbitL10n.fmt("Resets in %dh %dm", hours, minutes)
        } else {
            return OrbitL10n.fmt("Resets in %dm", max(1, minutes))
        }
    }

    public static func relativeUpdatedTime(rfc3339: String) -> String {
        guard !rfc3339.isEmpty else { return "" }
        guard let parsed = parseRfc3339(rfc3339) else { return "" }
        let elapsed = max(0, Int(Date().timeIntervalSince(parsed)))
        if elapsed < 45 {
            return OrbitL10n.tr("now")
        } else if elapsed < 3600 {
            return OrbitL10n.fmt("%dm", elapsed / 60)
        } else if elapsed < 86400 {
            return OrbitL10n.fmt("%dh", elapsed / 3600)
        } else {
            return OrbitL10n.fmt("%dd", elapsed / 86400)
        }
    }

    private final class ShortDateFormatterCache: @unchecked Sendable {
        private let lock = NSLock()
        private var cachedLocaleId: String?
        private var sameYearFormatter: DateFormatter?
        private var withYearFormatter: DateFormatter?

        func string(from date: Date, sameYear: Bool, locale: Locale) -> String {
            let localeId = locale.identifier
            lock.lock()
            defer { lock.unlock() }
            if cachedLocaleId != localeId || sameYearFormatter == nil || withYearFormatter == nil {
                let same = DateFormatter()
                same.locale = locale
                same.setLocalizedDateFormatFromTemplate("MMMd")
                let withYear = DateFormatter()
                withYear.locale = locale
                withYear.setLocalizedDateFormatFromTemplate("MMMdyyyy")
                cachedLocaleId = localeId
                sameYearFormatter = same
                withYearFormatter = withYear
            }
            guard let formatter = sameYear ? sameYearFormatter : withYearFormatter else {
                return ""
            }
            return formatter.string(from: date)
        }
    }

    private static let shortDateCache = ShortDateFormatterCache()

    public static func relativeTimeLabel(
        timestampMs: Int64,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> String {
        let diffSec = max(0, Int((nowMs - timestampMs) / 1000))
        if diffSec < 60 {
            return OrbitL10n.tr("just now")
        }
        let mins = diffSec / 60
        if mins < 60 {
            return OrbitL10n.fmt("%dm ago", mins)
        }
        let hours = mins / 60
        if hours < 24 {
            return OrbitL10n.fmt("%dh ago", hours)
        }
        let days = hours / 24
        if days < 30 {
            return OrbitL10n.fmt("%dd ago", days)
        }
        let date = Date(timeIntervalSince1970: Double(timestampMs) / 1000.0)
        let nowDate = Date(timeIntervalSince1970: Double(nowMs) / 1000.0)
        let cal = Calendar.current
        let sameYear = cal.component(.year, from: date) == cal.component(.year, from: nowDate)
        return shortDateCache.string(from: date, sameYear: sameYear, locale: OrbitL10n.effectiveLocale)
    }

    public static func stripWorkspacePrefix(_ rawPath: String, cwd: String) -> String {
        OrbitPathLogic.stripWorkspacePrefix(rawPath, cwd: cwd)
    }

    public static func decisionLabel(_ raw: String) -> String {
        OrbitL10n.tr(OrbitDecisionLogic.decisionLabel(raw))
    }

    /// Localizes raw daemon/provider agent status strings (`Working`, `Idle`, `Thinking`, `Running`, etc.)
    /// uniformly across Overview, Peer Strip, and Subagent Track views.
    public static func localizedStatusLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return OrbitL10n.tr("Idle") }
        switch trimmed.lowercased() {
        case "working", "working…", "working...":
            return OrbitL10n.tr("Working")
        case "thinking", "thinking…", "thinking...":
            return OrbitL10n.tr("Thinking")
        case "running", "running…", "running...", "in progress":
            return OrbitL10n.tr("Running")
        case "idle", "ready":
            return OrbitL10n.tr("Idle")
        case "completed", "done", "finished", "succeeded":
            return OrbitL10n.tr("Completed")
        case "waiting", "awaiting approval", "awaiting permission", "needs permission", "needs approval":
            return OrbitL10n.tr("Waiting")
        case "waiting for background task", "waiting for background tasks", "waiting for background task…", "waiting for background tasks…":
            return OrbitL10n.tr("Waiting for background task")
        case "waiting for subagent", "waiting for subagents":
            return OrbitL10n.tr("Waiting for subagent")
        case "paused":
            return OrbitL10n.tr("Paused")
        case "queued":
            return OrbitL10n.tr("Queued")
        case "failed", "error":
            return OrbitL10n.tr("Failed")
        case "canceled", "cancelled", "stopped", "interrupted", "closed":
            return OrbitL10n.tr("Canceled")
        case "offline", "disconnected":
            return OrbitL10n.tr("Offline")
        case "starting", "hydrating", "connecting":
            return OrbitL10n.tr("Connecting")
        default:
            return OrbitL10n.tr(trimmed)
        }
    }

    private static let lockfileNames: Set<String> = [
        "cargo.lock", "package-lock.json", "pnpm-lock.yaml", "yarn.lock",
        "bun.lock", "bun.lockb", "flake.lock", "poetry.lock", "uv.lock"
    ]

    private static let codeExtensions: Set<String> = [
        "rs", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "go", "swift",
        "kt", "kts", "java", "c", "h", "cc", "cpp", "hpp", "cs", "rb",
        "php", "lua", "zig", "nix", "proto", "graphql", "gql", "css",
        "scss", "less", "html", "vue", "svelte", "astro"
    ]

    /// Semantic monochrome SF Symbol aligned 1:1 with Desktop Lucide file icons.
    public static func semanticFileIcon(for basename: String) -> String {
        let lower = basename.lowercased()
        if lockfileNames.contains(lower) || lower.hasSuffix(".lock") {
            return "lock.doc"
        }
        if lower == "dockerfile" || lower.hasPrefix("dockerfile.")
            || lower.hasPrefix(".env") || lower.contains(".config.") {
            return "doc.badge.gearshape"
        }
        if lower == "makefile" || lower == "justfile" {
            return "terminal"
        }
        if lower == "license" || lower.hasPrefix("readme") || lower.hasPrefix("changelog") {
            return "doc.text"
        }
        let ext = (lower as NSString).pathExtension
        switch ext {
        case "json", "jsonc", "jsonl":
            return "curlybraces"
        case "toml", "yaml", "yml", "ini", "conf", "plist":
            return "doc.badge.gearshape"
        case "sh", "zsh", "bash", "fish", "ps1":
            return "terminal"
        case "md", "mdx", "txt", "rst", "adoc":
            return "doc.text"
        case "png", "jpg", "jpeg", "webp", "gif", "svg", "ico", "icns", "bmp", "heic":
            return "photo"
        case "sql", "sqlite", "db", "prisma":
            return "cylinder.split.1x2"
        default:
            return codeExtensions.contains(ext) ? "chevron.left.forwardslash.chevron.right" : "doc"
        }
    }

    public static func connectionPhase(_ state: FfiConnectionState) -> OrbitHostConnectionPhase {
        switch state {
        case .onlineDirect:
            return .onlineDirect
        case .onlineRelay:
            return .onlineRelay
        case .connectingDirect:
            return .connectingDirect
        case .connectingRelay:
            return .connectingRelay
        case .disconnected:
            return .disconnected
        }
    }

    public static func isHostOnline(_ state: FfiConnectionState) -> Bool {
        OrbitHostConnectionLogic.isOnline(connectionPhase(state))
    }

    public static func isHostConnecting(_ state: FfiConnectionState) -> Bool {
        OrbitHostConnectionLogic.isConnecting(connectionPhase(state))
    }

    public static func shouldConnectHostOnRefresh(_ state: FfiConnectionState?) -> Bool {
        OrbitHostConnectionLogic.shouldConnectOnRefresh(state.map(connectionPhase))
    }

    public static func isGenericHarnessHandle(_ raw: String?) -> Bool {
        OrbitAgentLogic.isGenericHarnessHandle(raw)
    }

    public static func semanticAgentTabLabel(
        handle: String?,
        title: String,
        taskSummary: String?,
        agentId: String
    ) -> String {
        let genericTitles: Set<String> = [
            "new thread",
            "new session",
            "new conversation",
            "conversation",
            "新会话",
            "新对话",
            "新しい会話",
            "新しいセッション",
        ]
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTitle.isEmpty,
           !genericTitles.contains(cleanTitle.lowercased()),
           !isGenericHarnessHandle(cleanTitle) {
            return cleanTitle.count > 26 ? String(cleanTitle.prefix(25)) + "…" : cleanTitle
        }
        if let rawHandle = handle?.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "@")),
           !rawHandle.isEmpty,
           !isGenericHarnessHandle(rawHandle) {
            return rawHandle
        }
        if let summary = taskSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            return summary.count > 26 ? String(summary.prefix(25)) + "…" : summary
        }
        if !cleanTitle.isEmpty {
            return cleanTitle.count > 26 ? String(cleanTitle.prefix(25)) + "…" : cleanTitle
        }
        if let rawHandle = handle?.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "@")),
           !rawHandle.isEmpty {
            return rawHandle
        }
        return String(agentId.prefix(10))
    }

    public static func normalizeSemver(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.hasPrefix("v") || trimmed.hasPrefix("V")
            ? String(trimmed.dropFirst())
            : trimmed
        let corePart = stripped.split(separator: "-").first.map(String.init) ?? stripped
        let parts = corePart.split(separator: ".")
        guard parts.count >= 2, parts.allSatisfy({ Int($0) != nil }) else { return nil }
        return corePart
    }

    public static func compareSemver(_ lhs: String, _ rhs: String) -> Int {
        let a = lhs.split(separator: ".").compactMap { Int($0) }
        let b = rhs.split(separator: ".").compactMap { Int($0) }
        let maxCount = max(a.count, b.count)
        for idx in 0..<maxCount {
            let av = idx < a.count ? a[idx] : 0
            let bv = idx < b.count ? b[idx] : 0
            if av < bv { return -1 }
            if av > bv { return 1 }
        }
        return 0
    }

    public static func shortFileLabel(_ path: String, rootCwd: String) -> String {
        OrbitPathLogic.shortFileLabel(path, rootCwd: rootCwd)
    }

    public static func formatDurationCompact(_ milliseconds: UInt64) -> String {
        OrbitTimeLogic.formatDurationCompact(milliseconds)
    }

    /// Locale-aware Stage elapsed duration mirroring Desktop `formatDurationCompact(ms, locale)`
    /// (`12s` / `12秒`, `1m 12s` / `1分12秒`, `1h 5m` / `1小时5分`).
    public static func formatStageDuration(_ milliseconds: Int64) -> String {
        let parts = OrbitStageParityLogic.resolvedStageDurationParts(milliseconds)
        if parts.hours > 0 {
            return parts.minutes > 0
                ? OrbitL10n.fmtKey("stage.elapsedHoursMinutes", defaultValue: "%dh %dm", parts.hours, parts.minutes)
                : OrbitL10n.fmtKey("stage.elapsedHours", defaultValue: "%dh", parts.hours)
        }
        if parts.minutes > 0 {
            return parts.seconds > 0
                ? OrbitL10n.fmtKey("stage.elapsedMinutesSeconds", defaultValue: "%dm %ds", parts.minutes, parts.seconds)
                : OrbitL10n.fmtKey("stage.elapsedMinutes", defaultValue: "%dm", parts.minutes)
        }
        return OrbitL10n.fmtKey("stage.elapsedSeconds", defaultValue: "%ds", parts.seconds)
    }

    /// Mirrors Desktop `formatThoughtSummaryLabel`:
    /// - `Thought for {duration}` (`思考用时 6秒`) when rounded duration >= 1s
    /// - `Thought process` (`思考过程`) when multiple blocks and duration unavailable
    /// - `Thought about it` (`已思考`) for single block without duration
    public static func formatThoughtSummaryLabel(
        durationMs: Int64?,
        thoughtCount: Int = 1
    ) -> (label: String, includesDuration: Bool) {
        if let durationMs, durationMs > 0 {
            let roundedSec = Int((Double(durationMs) / 1000.0).rounded())
            if roundedSec >= 1 {
                return (OrbitL10n.fmt("Thought for %@", formatStageDuration(durationMs)), true)
            }
        }
        let fallback = thoughtCount > 1
            ? OrbitL10n.tr("Thought process")
            : OrbitL10n.tr("Thought about it")
        return (fallback, false)
    }

    public static func isAgentForegroundRunning(statusRaw: String?, hasActiveTurn: Bool) -> Bool {
        OrbitAgentLogic.isAgentForegroundRunning(statusRaw: statusRaw, hasActiveTurn: hasActiveTurn)
    }

    public static func isAgentBackgroundWaiting(statusRaw: String?, hasActiveTurn: Bool, hasBackgroundTasks: Bool) -> Bool {
        OrbitAgentLogic.isAgentBackgroundWaiting(
            statusRaw: statusRaw,
            hasActiveTurn: hasActiveTurn,
            hasBackgroundTasks: hasBackgroundTasks
        )
    }

    public static func iconName(forSlashCommandId id: String) -> String {
        OrbitComposerLogic.iconName(forSlashCommandId: id)
    }

    public static func relativeTimeFromRfc3339(_ rfc3339: String?) -> String {
        guard let raw = rfc3339?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return ""
        }
        guard let date = parseRfc3339(raw) else { return "" }
        let ms = OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: date.timeIntervalSince1970)
        return relativeTimeLabel(timestampMs: ms)
    }

    private static func stripLeadingClaudePrefix(_ value: String) -> String {
        let prefix = "claude"
        guard value.count > prefix.count else {
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let prefixEnd = value.index(value.startIndex, offsetBy: prefix.count)
        guard value[..<prefixEnd].caseInsensitiveCompare(prefix) == .orderedSame,
              value[prefixEnd].isWhitespace else {
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value[prefixEnd...]
            .drop(while: \.isWhitespace)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Compact model label aligned with HarmonyOS `resolveCompactAgentModelLabel` (H-01).
    public static func compactAgentModelLabel(
        agent: FfiAgentCard?,
        catalogs: [FfiProviderModelCatalog]
    ) -> String {
        guard let agent else { return "" }
        let rawModel = (agent.model ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawModel.isEmpty, rawModel.lowercased() != "default" else { return "" }
        if agent.provider == .acp {
            return rawModel
        }
        var formatted = rawModel
        if let catalog = catalogs.first(where: { $0.provider == agent.provider }),
           let spec = catalog.models.first(where: { $0.id == rawModel }) {
            formatted = spec.label
        }
        let compact: String
        if agent.provider == .claudeCode {
            compact = stripLeadingClaudePrefix(formatted)
        } else {
            compact = formatted.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (!compact.isEmpty && compact.lowercased() != "default") ? compact : ""
    }

    /// Fallback label when model is unset/default (H-01).
    public static func agentFallbackProviderLabel(for agent: FfiAgentCard) -> String {
        if agent.provider == .acp {
            if let direct = agent.acpAgentId?.trimmingCharacters(in: .whitespacesAndNewlines), !direct.isEmpty {
                return direct
            }
            if let labeled = (agent.labels["orbit.acp_agent_id"] ?? agent.labels["acp_agent_id"])?
                .trimmingCharacters(in: .whitespacesAndNewlines), !labeled.isEmpty {
                return labeled
            }
            return providerShortLabel(.acp)
        }
        return providerShortLabel(agent.provider)
    }

    public struct CompactAgentStatusBadge: Equatable, Sendable {
        public let label: String
        public let isWarning: Bool
        public let isDanger: Bool
    }

    /// Non-idle status badge for Line 2 of strict 2-line conversation rows (H-01).
    public static func compactAgentStatusSummary(for agent: FfiAgentCard) -> CompactAgentStatusBadge? {
        if agent.isAwaitingPermission {
            return CompactAgentStatusBadge(
                label: OrbitL10n.tr("Approval required"),
                isWarning: true,
                isDanger: false
            )
        }
        let lower = agent.statusLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("error") || lower.contains("fail") {
            return CompactAgentStatusBadge(
                label: OrbitL10n.tr("Failed"),
                isWarning: false,
                isDanger: true
            )
        }
        if agent.isForegroundRunning || agent.isAsyncWorkRunning {
            return CompactAgentStatusBadge(
                label: OrbitL10n.tr("Working"),
                isWarning: false,
                isDanger: false
            )
        }
        if lower.contains("cancel") || lower.contains("interrupt") || lower.contains("stopped") {
            return CompactAgentStatusBadge(
                label: OrbitL10n.tr("Stopped"),
                isWarning: false,
                isDanger: false
            )
        }
        return nil
    }

    /// Compact elapsed label from epoch ms (`now` / `3m` / `2h` / `4d`) for Briefing & Overview rows.
    public static func briefingElapsedLabel(
        timestampMs: Int64,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> String {
        guard timestampMs > 0 else { return "" }
        let diffSec = max(0, Int((nowMs - timestampMs) / 1000))
        if diffSec < 45 {
            return OrbitL10n.tr("now")
        } else if diffSec < 3600 {
            return OrbitL10n.fmt("%dm", diffSec / 60)
        } else if diffSec < 86400 {
            return OrbitL10n.fmt("%dh", diffSec / 3600)
        } else {
            return OrbitL10n.fmt("%dd", diffSec / 86400)
        }
    }

    /// Compact countdown label for armed timers / waits in Briefing Rail.
    public static func waitCountdownLabel(
        dueAtMs: Int64,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> String {
        let diffSec = Int((dueAtMs - nowMs) / 1000)
        if diffSec <= 0 {
            return OrbitL10n.tr("due")
        }
        if diffSec < 60 {
            return "\(diffSec)s"
        }
        let mins = diffSec / 60
        if mins < 60 {
            return "\(mins)m"
        }
        let hours = mins / 60
        let remMins = mins % 60
        return remMins > 0 ? "\(hours)h \(remMins)m" : "\(hours)h"
    }
}
