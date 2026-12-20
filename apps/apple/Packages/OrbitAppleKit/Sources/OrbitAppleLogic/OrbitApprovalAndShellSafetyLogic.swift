import Foundation

// MARK: - Local Database Backup Exclusion & Data Protection

public enum OrbitStorageError: LocalizedError {
    case applicationSupportUnavailable

    public var errorDescription: String? {
        switch self {
        case .applicationSupportUnavailable:
            return "Application Support directory is unavailable."
        }
    }
}

public enum OrbitStorageProtection {
    /// Creates a dedicated directory under `baseDirectory` (e.g. `Application Support/Orbit`),
    /// excludes it from iCloud/iTunes backup, and sets hardware-backed file protection on iOS.
    /// SQLite database and `-wal`/`-shm` sidecars created inside inherit these protections automatically.
    public static func prepareProtectedDatabaseURL(
        in baseDirectory: URL,
        subdirectory: String = "Orbit",
        fileName: String = "orbit_ios_v3.sqlite"
    ) throws -> URL {
        let fm = FileManager.default
        var storageDir = baseDirectory.appendingPathComponent(subdirectory, isDirectory: true)
        try fm.createDirectory(
            at: storageDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: storageDir.path)
        #if os(iOS)
        try fm.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: storageDir.path
        )
        #endif
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try storageDir.setResourceValues(values)
        let targetURL = storageDir.appendingPathComponent(fileName, isDirectory: false)
        #if os(iOS)
        for path in [targetURL.path, "\(targetURL.path)-wal", "\(targetURL.path)-shm"] where fm.fileExists(atPath: path) {
            try? fm.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: path
            )
        }
        #endif
        return targetURL
    }
}

// MARK: - Plan Approval Extraction & Safety Logic (Desktop Parity)

public struct OrbitParsedPlanApproval: Equatable, Sendable {
    public let requestId: String
    public let title: String
    public let planMarkdown: String
    public let planFilePath: String?
    public let allowedPrompts: [String]

    public init(
        requestId: String,
        title: String,
        planMarkdown: String,
        planFilePath: String?,
        allowedPrompts: [String]
    ) {
        self.requestId = requestId
        self.title = title
        self.planMarkdown = planMarkdown
        self.planFilePath = planFilePath
        self.allowedPrompts = allowedPrompts
    }
}

public enum OrbitPlanApprovalLogic {
    private static let planApprovalToolLeaves: Set<String> = [
        "exitplanmode",
        "approveplan",
        "planapproval",
        "submitplan",
        "proposeplan",
        "reviewplan",
        "requestplanapproval"
    ]

    public static func normalizeToolLeaf(_ rawToolName: String) -> String {
        let leaf = rawToolName
            .split(whereSeparator: { $0 == ":" || $0 == "." || $0 == "/" })
            .last
            .map(String.init) ?? rawToolName
        return leaf
            .lowercased()
            .filter { $0.isLetter || $0.isNumber }
    }

    /// Mirrors Rust `orbit_protocol::is_plan_approval_tool_name`.
    public static func isPlanApprovalToolName(_ toolName: String?) -> Bool {
        guard let toolName, !toolName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return planApprovalToolLeaves.contains(normalizeToolLeaf(toolName))
    }

    public static func isPlanApprovalPermission(
        title: String,
        commandOrPath: String,
        toolName: String?,
        argumentsJson: String?
    ) -> Bool {
        if isPlanApprovalToolName(toolName) {
            return true
        }
        let combinedTitle = "\(title) \(commandOrPath)".lowercased()
        if combinedTitle.contains("exitplanmode")
            || combinedTitle.contains("plan approval")
            || combinedTitle.contains("approve plan")
            || combinedTitle.contains("review plan") {
            return true
        }
        if let json = argumentsJson, extractPlanMarkdown(fromArgumentsJson: json) != nil {
            if combinedTitle.contains("plan") {
                return true
            }
        }
        return false
    }

    public static func extractPlanMarkdown(fromArgumentsJson rawJson: String?) -> String? {
        guard let rawJson,
              let data = rawJson.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let keys = ["plan", "plan_markdown", "planMarkdown", "markdown", "proposal", "content"]
        for key in keys {
            if let str = dict[key] as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return extractCodexProposedPlan(from: trimmed) ?? trimmed
                }
            }
        }
        return nil
    }

    public static func extractCodexProposedPlan(from text: String) -> String? {
        guard let openRange = text.range(of: "<proposed_plan", options: .caseInsensitive),
              let openEnd = text[openRange.upperBound..<text.endIndex].firstIndex(of: ">") else {
            return nil
        }
        let bodyStart = text.index(after: openEnd)
        guard bodyStart <= text.endIndex,
              let closeTagStart = text.range(
                  of: "</proposed_plan>",
                  options: .caseInsensitive,
                  range: bodyStart..<text.endIndex
              ) else {
            return nil
        }
        let body = String(text[bodyStart..<closeTagStart.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? nil : body
    }

    public static func extractPlanTitle(fromMarkdown markdown: String) -> String? {
        for line in markdown.split(separator: "\n", omittingEmptySubsequences: false).prefix(24) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("#") {
                var slice = trimmed.drop(while: { $0 == "#" })
                while let first = slice.first, first.isWhitespace {
                    slice = slice.dropFirst()
                }
                while let last = slice.last, last.isWhitespace {
                    slice = slice.dropLast()
                }
                while let last = slice.last, last == "#" {
                    slice = slice.dropLast()
                }
                while let last = slice.last, last.isWhitespace {
                    slice = slice.dropLast()
                }
                let heading = String(slice)
                if !heading.isEmpty {
                    return heading.count > 96 ? String(heading.prefix(95)) + "…" : heading
                }
            }
        }
        return nil
    }

    public static func parsePlanApproval(
        requestId: String,
        title: String,
        commandOrPath: String,
        toolName: String?,
        argumentsJson: String?
    ) -> OrbitParsedPlanApproval? {
        guard isPlanApprovalPermission(
            title: title,
            commandOrPath: commandOrPath,
            toolName: toolName,
            argumentsJson: argumentsJson
        ) else {
            return nil
        }
        var planFilePath: String? = nil
        var allowedPrompts: [String] = []
        if let rawJson = argumentsJson,
           let data = rawJson.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["plan_file_path", "planFilePath", "file_path", "path"] {
                if let path = dict[key] as? String, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    planFilePath = path.trimmingCharacters(in: .whitespacesAndNewlines)
                    break
                }
            }
            if let arr = (dict["allowedPrompts"] ?? dict["allowed_prompts"]) as? [Any] {
                for entry in arr {
                    if let s = entry as? String {
                        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !t.isEmpty { allowedPrompts.append(t) }
                    } else if let obj = entry as? [String: Any] {
                        let tool = (obj["tool"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let prompt = (obj["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        if !tool.isEmpty && !prompt.isEmpty {
                            allowedPrompts.append("\(tool): \(prompt)")
                        } else if !prompt.isEmpty {
                            allowedPrompts.append(prompt)
                        } else if !tool.isEmpty {
                            allowedPrompts.append(tool)
                        }
                    }
                }
            }
        }

        let extractedMarkdown = extractPlanMarkdown(fromArgumentsJson: argumentsJson)
            ?? extractCodexProposedPlan(from: commandOrPath)
            ?? (commandOrPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? title : commandOrPath)
        let resolvedTitle = extractPlanTitle(fromMarkdown: extractedMarkdown)
            ?? (title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Implementation Plan" : title)
        return OrbitParsedPlanApproval(
            requestId: requestId,
            title: resolvedTitle,
            planMarkdown: extractedMarkdown,
            planFilePath: planFilePath,
            allowedPrompts: allowedPrompts
        )
    }
}

// MARK: - Raw VT100 / PTY Key Encoder Logic

public enum OrbitPtySpecialKey: Equatable, Sendable {
    case escape
    case tab
    case backTab
    case enter
    case backspace
    case deleteForward
    case arrowUp
    case arrowDown
    case arrowLeft
    case arrowRight
    case home
    case end
    case pageUp
    case pageDown
}

public enum OrbitPtyInputLogic {
    /// Encodes a special terminal key into standard VT100 / xterm UTF-8 byte sequence.
    public static func encodeSpecialKey(_ key: OrbitPtySpecialKey) -> Data {
        switch key {
        case .escape:        return Data([0x1B])
        case .tab:           return Data([0x09])
        case .backTab:       return Data("\u{001B}[Z".utf8)
        case .enter:         return Data([0x0D])
        case .backspace:     return Data([0x7F])
        case .deleteForward: return Data("\u{001B}[3~".utf8)
        case .arrowUp:       return Data("\u{001B}[A".utf8)
        case .arrowDown:     return Data("\u{001B}[B".utf8)
        case .arrowRight:    return Data("\u{001B}[C".utf8)
        case .arrowLeft:     return Data("\u{001B}[D".utf8)
        case .home:          return Data("\u{001B}[H".utf8)
        case .end:           return Data("\u{001B}[F".utf8)
        case .pageUp:        return Data("\u{001B}[5~".utf8)
        case .pageDown:      return Data("\u{001B}[6~".utf8)
        }
    }

    /// Encodes printable text or a modified keystroke (Ctrl / Alt) directly into raw PTY bytes.
    public static func encodeText(_ text: String, ctrl: Bool = false, alt: Bool = false) -> Data {
        guard !text.isEmpty else { return Data() }
        if ctrl, let first = text.first {
            if let ctrlByte = controlByte(for: first) {
                var out = Data()
                if alt { out.append(0x1B) }
                out.append(ctrlByte)
                return out
            }
        }
        // Normalize soft-keyboard newline to carriage return for raw PTY lines.
        let normalized = text == "\n" ? "\r" : text
        if alt {
            var out = Data([0x1B])
            out.append(contentsOf: normalized.utf8)
            return out
        }
        return Data(normalized.utf8)
    }

    /// Converts ASCII characters (`a`-`z`, `A`-`Z`, `@`, `[`, `\`, `]`, `^`, `_`, `?`) into their Ctrl byte.
    public static func controlByte(for character: Character) -> UInt8? {
        guard let ascii = character.asciiValue else { return nil }
        switch ascii {
        case 0x40...0x5F: // '@' .. '_'
            return ascii & 0x1F
        case 0x61...0x7A: // 'a' .. 'z'
            return (ascii - 0x20) & 0x1F
        case 0x3F: // '?'
            return 0x7F
        case 0x20: // Ctrl+Space -> NUL
            return 0x00
        default:
            return nil
        }
    }
}

// MARK: - APNs Notification & Deep Link Routing Logic

public enum OrbitDeepLinkAction: Equatable, Sendable {
    case openSession(hostId: String, agentId: String?)
    case pairHost(uri: String)
    case syncLogin(uri: String)
}

public enum OrbitPushDeepLinkLogic {
    /// Parses `orbit://open?host=<id>&agent=<id>`, `orbit://pair/...`, or `orbit://sync-login?...`.
    public static func parseDeepLink(_ rawUrl: String) -> OrbitDeepLinkAction? {
        let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("orbit://pair/") {
            return .pairHost(uri: trimmed)
        }
        if lower.hasPrefix("orbit://sync-login") {
            return .syncLogin(uri: trimmed)
        }
        guard let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "orbit",
              comps.host?.lowercased() == "open" else {
            return nil
        }
        let items = comps.queryItems ?? []
        let hostId = items.first(where: { $0.name == "host" || $0.name == "host_id" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let agentId = items.first(where: { $0.name == "agent" || $0.name == "agent_id" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let hostId, !hostId.isEmpty else { return nil }
        return .openSession(hostId: hostId, agentId: (agentId?.isEmpty == false) ? agentId : nil)
    }

    /// Parses an APNs `userInfo` dictionary (`deep_link`, `host_id`, `agent_id`, `event_kind`).
    public static func parseNotificationUserInfo(_ userInfo: [AnyHashable: Any]) -> OrbitDeepLinkAction? {
        if let deepLink = userInfo["deep_link"] as? String,
           let parsed = parseDeepLink(deepLink) {
            return parsed
        }
        if let hostId = (userInfo["host_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !hostId.isEmpty {
            let agentId = (userInfo["agent_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .openSession(hostId: hostId, agentId: (agentId?.isEmpty == false) ? agentId : nil)
        }
        return nil
    }
}

// MARK: - Codex-Style Voice Dictation Intent Logic

public enum OrbitVoiceTranscriptAction: Equatable, Sendable {
    case appendText(String)
    case clearDraft
    case focusOverview
}

public enum OrbitVoiceCommandLogic {
    /// Merges newly dictated text into an existing draft without duplicating leading whitespace or trailing periods.
    public static func mergeDictatedText(existingDraft: String, spokenSegment: String) -> String {
        let spoken = spokenSegment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty else { return existingDraft }
        let base = existingDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty {
            return spoken
        }
        let separator = existingDraft.hasSuffix("\n") || existingDraft.hasSuffix(" ") ? "" : " "
        return existingDraft + separator + spoken
    }

    /// Classifies safe non-destructive voice transcript intents.
    /// Never auto-approves high-risk actions or auto-sends without explicit user action.
    public static func classifyTranscript(_ raw: String) -> OrbitVoiceTranscriptAction {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower == "clear draft" || lower == "清空草稿" || lower == "下書きをクリア" {
            return .clearDraft
        }
        return .appendText(trimmed)
    }
}

// MARK: - Humanized Error Formatting

public enum OrbitErrorFormattingLogic {
    public static func humanize(_ error: Error) -> String {
        let reflected = String(reflecting: error)
        if let extracted = extractCoreDetail(from: reflected) {
            return humanize(extracted)
        }
        let localized = error.localizedDescription
        if let extracted = extractCoreDetail(from: localized) {
            return humanize(extracted)
        }
        return humanize(localized)
    }

    public static func humanize(_ raw: String) -> String {
        let stripped = extractCoreDetail(from: raw) ?? raw
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "An unexpected error occurred."
        }
        let lower = trimmed.lowercased()
        if lower.contains("invalid pairing") || lower.contains("base64 decode") || lower.contains("qr") && lower.contains("uri") {
            return "Invalid pairing URI. Check the link and try again."
        }
        if lower.contains("connection refused") || lower.contains("unreachable") {
            return "Host unreachable. Check that the Orbit daemon is running and reachable."
        }
        if lower.contains("timed out") || lower.contains("timeout") {
            return "Request timed out. Please check your connection and try again."
        }
        if lower.contains("always allow") || lower.contains("compound") || lower.contains("destructive") {
            return trimmed
        }
        let prefixes = [
            "core error: ",
            "crypto error: ",
            "handshake failed: ",
            "handshake error: ",
            "rpc error: "
        ]
        var result = trimmed
        for prefix in prefixes where result.lowercased().hasPrefix(prefix) {
            result = String(result.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        if let first = result.first, first.isLowercase {
            result = first.uppercased() + result.dropFirst()
        }
        return result
    }

    private static func extractCoreDetail(from text: String) -> String? {
        guard let marker = text.range(of: "FfiOrbitError.Core(detail: ") else {
            return nil
        }
        let after = text[marker.upperBound...]
        if after.hasPrefix("\""), let endQuote = after.dropFirst().lastIndex(of: "\"") {
            let inner = String(after[after.index(after: after.startIndex)..<endQuote])
            return inner
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\n", with: "\n")
        }
        if let close = after.lastIndex(of: ")") {
            return String(after[..<close])
        }
        return String(after)
    }
}

// MARK: - Permission Safety & Endpoint / Highlight / Cron Logic

public enum OrbitPermissionSafetyLogic {
    /// Matches Desktop `StickyDecisionDock` safety rules: never allow "Always Allow" for
    /// compound/piped/redirected shell commands, destructive binaries, force pushes, `/dev/`
    /// redirections, or explicit plan approvals.
    public static func shouldAllowAlwaysPermission(
        title: String,
        commandOrPath: String,
        toolName: String?,
        argumentsJson: String?,
        allowedDecisions: [String]
    ) -> Bool {
        guard allowedDecisions.contains(where: { OrbitDecisionLogic.classify($0) == .allowAlways }) else {
            return false
        }
        if OrbitPlanApprovalLogic.isPlanApprovalPermission(
            title: title,
            commandOrPath: commandOrPath,
            toolName: toolName,
            argumentsJson: argumentsJson
        ) {
            return false
        }
        let risk = OrbitShellRiskAnalyzer.assessRisk(
            title: title,
            commandOrPath: commandOrPath,
            toolName: toolName,
            argumentsJson: argumentsJson
        )
        if risk == .high || risk == .critical {
            return false
        }
        let commandSurfaces = OrbitShellRiskAnalyzer.extractCommandSurfaces(
            title: title,
            commandOrPath: commandOrPath,
            toolName: toolName,
            argumentsJson: argumentsJson
        )
        for surface in commandSurfaces {
            if OrbitShellRiskAnalyzer.containsCompoundOrRedirectionOperator(surface)
                || OrbitShellRiskAnalyzer.hasAlwaysAllowBlockedToken(surface) {
                return false
            }
        }
        if OrbitShellRiskAnalyzer.hasAlwaysAllowBlockedToken(title) {
            return false
        }
        return true
    }
}

public enum OrbitCronLogic {
    private static let standardMacros: Set<String> = [
        "@yearly", "@annually", "@monthly", "@weekly", "@daily", "@midnight", "@hourly"
    ]

    /// Validates standard 5-field cron expressions (`min hour dom month dow`) or macros.
    /// Returns a human-readable validation error when invalid, or `nil` when valid.
    public static func validate(_ rawExpr: String) -> String? {
        let trimmed = rawExpr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "Cron expression is required."
        }
        let lower = trimmed.lowercased()
        if standardMacros.contains(lower) {
            return nil
        }
        // Accept Orbit schedule preset shorthands: "<N>[smhd]" / "daily HH:MM" / "weekdays HH:MM"
        if isIntervalShorthand(lower) || isDailyClockShorthand(lower) {
            return nil
        }
        let fields = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard fields.count == 5 else {
            return "Use 5 cron fields (e.g. */30 * * * *) or shorthand (e.g. 15m, daily 09:00)."
        }
        let ranges: [(ClosedRange<Int>, String)] = [
            (0...59, "minute (0–59)"),
            (0...23, "hour (0–23)"),
            (1...31, "day of month (1–31)"),
            (1...12, "month (1–12)"),
            (0...7, "day of week (0–7)")
        ]
        for (idx, field) in fields.enumerated() {
            if !isValidCronField(field, bounds: ranges[idx].0) {
                return "Invalid \(ranges[idx].1) value: \(field)."
            }
        }
        return nil
    }

    private static func isIntervalShorthand(_ lower: String) -> Bool {
        guard lower.count >= 2, let unit = lower.last, "smhd".contains(unit) else {
            return false
        }
        guard let amount = Int(lower.dropLast()), amount >= 1 else {
            return false
        }
        return true
    }

    private static func isDailyClockShorthand(_ lower: String) -> Bool {
        let parts = lower.split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count == 2, parts[0] == "daily" || parts[0] == "weekdays" else {
            return false
        }
        let hm = parts[1].split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard hm.count == 2,
              let hour = Int(hm[0]), (0...23).contains(hour),
              let minute = Int(hm[1]), (0...59).contains(minute) else {
            return false
        }
        return true
    }

    private static func isValidCronField(_ field: String, bounds: ClosedRange<Int>) -> Bool {
        guard !field.isEmpty else { return false }
        let parts = field.split(separator: ",", omittingEmptySubsequences: false)
        for partSub in parts {
            let part = String(partSub)
            guard !part.isEmpty else { return false }
            let stepSplit = part.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard stepSplit.count <= 2 else { return false }
            if stepSplit.count == 2 {
                guard let step = Int(stepSplit[1]), step >= 1 else { return false }
            }
            let base = stepSplit[0]
            if base == "*" { continue }
            let rangeSplit = base.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if rangeSplit.count == 1 {
                guard let val = Int(rangeSplit[0]), bounds.contains(val) else { return false }
            } else if rangeSplit.count == 2 {
                guard let lo = Int(rangeSplit[0]), let hi = Int(rangeSplit[1]),
                      bounds.contains(lo), bounds.contains(hi), lo <= hi else {
                    return false
                }
            } else {
                return false
            }
        }
        return true
    }
}
