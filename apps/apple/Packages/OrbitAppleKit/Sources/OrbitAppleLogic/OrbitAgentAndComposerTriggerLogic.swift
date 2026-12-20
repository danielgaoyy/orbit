import Foundation

// MARK: - Agent Status, Scope, Models, and Badges Logic

public enum OrbitBadgeTone: String, Equatable, Sendable {
    case none
    case muted
    case accent
    case critical
}

public enum OrbitAgentLogic {
    private static let genericHandles: Set<String> = [
        "codex", "claude", "claude_code", "claude code", "agy", "antigravity",
        "gemini", "opencode", "cursor", "agent", "assistant", "session",
        "peer", "worker", "default", "orbit"
    ]

    /// True if a handle is a generic provider/harness placeholder that should not hide a richer title.
    public static func isGenericHarnessHandle(_ raw: String?) -> Bool {
        guard let raw else { return true }
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .lowercased()
        if trimmed.isEmpty { return true }
        if genericHandles.contains(trimmed) { return true }

        let prefixes = [
            "claude-code", "claude_code", "claude code",
            "antigravity", "opencode", "assistant",
            "codex", "claude", "gemini", "cursor",
            "session", "worker", "agent", "peer", "agy"
        ]
        for prefix in prefixes where trimmed.hasPrefix(prefix) {
            let suffix = trimmed.dropFirst(prefix.count)
            let stripped = suffix.drop(while: { $0 == "-" || $0 == "_" || $0 == " " })
            if stripped.isEmpty || stripped.allSatisfy({ $0.isNumber }) {
                return true
            }
        }
        return false
    }

    private static let foregroundRunningStatuses: Set<String> = [
        "running", "working", "thinking", "streaming", "starting",
        "busy", "executing", "initializing", "connecting", "resuming"
    ]

    /// True when a status label describes a background-only waiting state (matching Desktop `isAgentBackgroundWaiting`).
    public static func isBackgroundWaitingStatusLabel(_ statusRaw: String?) -> Bool {
        let lower = (statusRaw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.isEmpty { return false }
        if lower.hasPrefix("waiting") || lower == "background task" {
            return true
        }
        guard lower.hasPrefix("running") else { return false }
        let rest = lower.dropFirst("running".count).drop(while: { $0.isWhitespace })
        guard rest.hasPrefix("(") else { return false }
        let firstLine = rest.prefix(while: { $0 != "\n" && $0 != "\r" })
        return firstLine.contains("background task")
    }

    /// True only when the agent has an active foreground turn/execution, excluding idle background-waiting states.
    public static func isAgentForegroundRunning(
        statusRaw: String?,
        hasActiveTurn: Bool
    ) -> Bool {
        let normalized = (statusRaw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if isBackgroundWaitingStatusLabel(normalized) {
            return false
        }
        if normalized == "idle" || normalized == "completed" || normalized == "failed" || normalized == "error" || normalized == "stopped" || normalized == "closed" {
            return hasActiveTurn
        }
        if hasActiveTurn { return true }
        return foregroundRunningStatuses.contains(normalized)
    }

    /// True when the agent is not actively streaming in the foreground, yet still has live background tasks.
    public static func isAgentBackgroundWaiting(
        statusRaw: String?,
        hasActiveTurn: Bool,
        hasBackgroundTasks: Bool
    ) -> Bool {
        if isBackgroundWaitingStatusLabel(statusRaw) {
            return hasBackgroundTasks || !hasActiveTurn
        }
        guard hasBackgroundTasks else { return false }
        return !isAgentForegroundRunning(statusRaw: statusRaw, hasActiveTurn: hasActiveTurn)
    }

    /// Resolves clean user-visible prompt text from Rust `displayText` / `slashDirective`,
    /// avoiding leaking raw Orbit protocol envelopes when `displayText` is intentionally empty.
    public static func resolvedUserPromptText(
        displayText: String,
        slashDirective: String?,
        rawText: String
    ) -> String {
        let cleanDisplay = displayText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSlash = slashDirective?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleanDisplay.isEmpty {
            return cleanSlash.isEmpty ? cleanDisplay : "\(cleanSlash) \(cleanDisplay)"
        }
        if !cleanSlash.isEmpty {
            return cleanSlash
        }
        let cleanRaw = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if OrbitSubagentDisplayLogic.isInternalDirectiveWrapperPrefix(cleanRaw) {
            return ""
        }
        return cleanRaw
    }

    private static func hasCaseInsensitiveWordPrefix(_ text: String, prefix: String) -> Bool {
        guard let range = text.range(of: prefix, options: [.caseInsensitive, .anchored]) else {
            return false
        }
        if range.upperBound == text.endIndex {
            return true
        }
        let next = text[range.upperBound]
        return !(next.isLetter || next.isNumber || next == "_")
    }

    /// Returns true when a wakeup segment represents a transient `Waiting for ...` state.
    public static func isWaitingWakeupLabel(_ label: String?) -> Bool {
        guard let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return false
        }
        return hasCaseInsensitiveWordPrefix(trimmed, prefix: "waiting for")
    }

    /// Returns true when a wakeup segment should be hidden from the main conversation stream
    /// (matching Desktop `isHiddenWakeupLabel`: hides `Waiting for ...` and `Resumed from background task`).
    public static func isHiddenWakeupLabel(_ label: String?) -> Bool {
        guard let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return true
        }
        return isWaitingWakeupLabel(trimmed)
            || hasCaseInsensitiveWordPrefix(trimmed, prefix: "resumed from background task")
            || trimmed.hasPrefix("已从后台任务恢复")
            || trimmed.hasPrefix("バックグラウンドタスクから再開")
    }

    /// Single source of truth for whether a step group is actively executing in the foreground
    /// (matching Desktop `TurnStageSection`: once prose/notice follows, or the foreground turn settles,
    /// the group folds cleanly even if it spawned a background `Schedule` / `Shell` task).
    public static func isStepGroupLiveActive(
        isTurnActive: Bool,
        hasFollowingContent: Bool,
        hasRunningStep: Bool,
        isLastVisibleSegment: Bool,
        unrecoveredFailureCount: UInt32
    ) -> Bool {
        guard isTurnActive && !hasFollowingContent else { return false }
        let isTrailingFailedGroup = !hasRunningStep && unrecoveredFailureCount > 0
        return hasRunningStep || (isLastVisibleSegment && !isTrailingFailedGroup)
    }

    /// Single source of truth for whether a `markAgentSeen` RPC should be dispatched.
    /// When `force` is true (e.g. explicitly opening a thread or clearing `AttentionState::Finished` / `ManualUnread`),
    /// always dispatch even if `nextSeq <= lastMarkedSeq` or `nextSeq == 0`.
    public static func shouldDispatchMarkAgentSeen(
        lastMarkedSeq: UInt64?,
        nextSeq: UInt64,
        force: Bool
    ) -> Bool {
        if force { return true }
        guard let prev = lastMarkedSeq else { return true }
        return nextSeq > prev
    }

    /// Provider switching is permitted only for brand-new drafts (no bound `selectedAgentId`)
    /// or when the active agent record is present and explicitly supports provider switching.
    public static func canSwitchProvider(
        selectedAgentId: String?,
        activeAgentExists: Bool,
        supportsProviderSwitch: Bool
    ) -> Bool {
        if let aid = selectedAgentId, !aid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return activeAgentExists && supportsProviderSwitch
        }
        return true
    }

    /// Canonical deduplication key for model rows across provider aliases and punctuation variants.
    public static func modelDedupeKey(providerId: String, rawModelId: String) -> String {
        let p = normalizedProviderId(providerId)
        var m = rawModelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if m.hasPrefix("\(p)/") {
            m = String(m.dropFirst(p.count + 1))
        } else if m.hasPrefix("antigravity/") {
            m = String(m.dropFirst("antigravity/".count))
        } else if m.hasPrefix("agy/") {
            m = String(m.dropFirst("agy/".count))
        }
        // Normalize version separators (e.g. 4.6 -> 4-6) so alias entries collapse cleanly.
        m = m.replacingOccurrences(of: ".", with: "-")
        return "\(p)::\(m)"
    }

    public static func normalizedProviderId(_ providerId: String) -> String {
        let lower = providerId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "agy":
            return "antigravity"
        case "claude-code", "claude":
            return "claude_code"
        default:
            return lower
        }
    }

    public static func stageScopeKey(hostId: String?, agentId: String?) -> String? {
        guard let h = hostId?.trimmingCharacters(in: .whitespacesAndNewlines), !h.isEmpty,
              let a = agentId?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty else {
            return nil
        }
        return "\(h)::\(a)"
    }

    public static func dismissedVersionKey(hostId: String, daemonVersion: String?) -> String {
        let v = (daemonVersion ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(hostId)::\(v)"
    }

    public static func overviewBadgeTone(
        hasPendingApproval: Bool,
        hasSubagentApproval: Bool,
        isError: Bool,
        hasUnread: Bool,
        hasBackgroundTasks: Bool,
        isRunning: Bool
    ) -> OrbitBadgeTone {
        if hasPendingApproval || hasSubagentApproval || isError {
            return .critical
        }
        if isRunning || hasUnread {
            return .accent
        }
        if hasBackgroundTasks {
            return .muted
        }
        return .none
    }

    /// Desktop TopBar-aligned Overview / Personal Agent Briefing indicator dot semantics (`#184`).
    /// Never fires when the overview/briefing surface is already visible, and ignores plain
    /// foreground streaming or unread state (which are already visible on the Stage / tabs).
    public static func topBarOverviewBadgeTone(
        isOverviewVisible: Bool,
        isPersonalAgent: Bool,
        briefingNeedsYouCount: Int = 0,
        briefingRunningCount: Int = 0,
        hasPendingApproval: Bool = false,
        hasSubagentApproval: Bool = false,
        isError: Bool = false,
        hasRunningSubagents: Bool = false,
        hasBackgroundTasks: Bool = false,
        hasActiveGoal: Bool = false,
        hasArmedTimers: Bool = false
    ) -> OrbitBadgeTone {
        if isOverviewVisible {
            return .none
        }
        if isPersonalAgent {
            if briefingNeedsYouCount > 0 || hasPendingApproval || hasSubagentApproval {
                return .critical
            }
            if briefingRunningCount > 0 {
                return .accent
            }
            return .none
        }
        if hasPendingApproval || hasSubagentApproval || isError {
            return .critical
        }
        if hasRunningSubagents || hasBackgroundTasks {
            return .accent
        }
        if hasActiveGoal || hasArmedTimers {
            return .muted
        }
        return .none
    }

    /// Distinguishes intentional cleared fields vs unchanged `nil` fields when saving host overrides.
    public static func hostConfigFieldValue(edited: String, original: String?) -> String? {
        let trimmed = edited.trimmingCharacters(in: .whitespacesAndNewlines)
        let origTrimmed = (original ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return origTrimmed.isEmpty ? nil : ""
        }
        return trimmed
    }

    /// Reorders project keys for `targetHostId` while preserving keys belonging to all other hosts.
    public static func reorderProjectKeys(
        existingOrder: [String],
        targetHostProjectKeys: [String],
        movedFromIndex: Int,
        movedToOffset: Int
    ) -> [String] {
        guard targetHostProjectKeys.indices.contains(movedFromIndex) else { return existingOrder }
        var reorderedTarget = targetHostProjectKeys
        let item = reorderedTarget.remove(at: movedFromIndex)
        let boundedDest = max(0, min(reorderedTarget.count, movedToOffset > movedFromIndex ? movedToOffset - 1 : movedToOffset))
        reorderedTarget.insert(item, at: boundedDest)

        let targetSet = Set(targetHostProjectKeys)
        var targetIter = reorderedTarget.makeIterator()
        var merged: [String] = []
        merged.reserveCapacity(max(existingOrder.count, reorderedTarget.count))

        for key in existingOrder {
            if targetSet.contains(key) {
                if let next = targetIter.next() {
                    merged.append(next)
                }
            } else {
                merged.append(key)
            }
        }
        while let remaining = targetIter.next() {
            if !merged.contains(remaining) {
                merged.append(remaining)
            }
        }
        return merged
    }
}

// MARK: - Approval & Decision Logic

public enum OrbitDecisionKind: String, Equatable, Sendable {
    case allowOnce
    case allowSession
    case allowAlways
    case decline
    case cancel
    case custom
}

public struct OrbitInspectableDecisionPayload: Equatable, Sendable {
    public let command: String?
    public let diff: String?
    public let path: String?
    public let formattedArgsJson: String?

    public var hasInspectableContent: Bool {
        command != nil || diff != nil || path != nil || formattedArgsJson != nil
    }
}

public enum OrbitDecisionLogic {
    /// Classifies approval decision identifiers safely so deny/decline/cancel never fall through to allow styling.
    public static func classify(_ raw: String) -> OrbitDecisionKind {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")

        if lower == "cancel" || lower == "dismiss" || lower == "skip" || lower.contains("cancel") {
            return .cancel
        }
        if lower == "decline" || lower == "deny" || lower == "reject" || lower == "refuse"
            || lower == "block" || lower == "abort" || lower == "no"
            || lower.contains("decline") || lower.contains("deny") || lower.contains("reject") {
            return .decline
        }
        if lower == "allow_always" || lower == "always_allow" || lower == "always" || lower == "allow_all"
            || lower.contains("always") {
            return .allowAlways
        }
        if lower == "allow_for_session" || lower == "allow_session" || lower == "session" || lower.contains("session") {
            return .allowSession
        }
        if lower == "allow" || lower == "allow_once" || lower == "once" || lower == "approve"
            || lower == "accept" || lower == "confirm" || lower == "proceed" || lower == "continue" || lower == "yes"
            || lower.contains("allow") || lower.contains("approve") {
            return .allowOnce
        }
        return .custom
    }

    public static func decisionLabel(_ raw: String) -> String {
        switch classify(raw) {
        case .allowOnce:
            let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower == "approve" { return "Approve" }
            if lower == "accept" { return "Accept" }
            if lower == "allow" { return "Allow" }
            return "Allow Once"
        case .allowSession:
            return "Allow for Session"
        case .allowAlways:
            return "Always Allow"
        case .decline:
            let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.contains("deny") { return "Deny" }
            if lower.contains("reject") { return "Reject" }
            return "Decline"
        case .cancel:
            return "Cancel"
        case .custom:
            let cleaned = raw
                .replacingOccurrences(of: "_", with: " ")
                .replacingOccurrences(of: "-", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? "Submit" : cleaned.capitalized
        }
    }

    public static func isDestructiveOrDenial(_ raw: String) -> Bool {
        let kind = classify(raw)
        return kind == .decline || kind == .cancel
    }

    public static func clampedDecisionIndex(current: Int, count: Int, delta: Int) -> Int {
        guard count > 0 else { return 0 }
        return max(0, min(count - 1, current + delta))
    }

    public static func inspectablePayload(
        rawArgsJson: String?,
        command: String?,
        diff: String?,
        path: String?
    ) -> OrbitInspectableDecisionPayload {
        let cleanCmd = nonEmptyTrimmed(command)
        let cleanDiff = nonEmptyTrimmed(diff)
        let cleanPath = nonEmptyTrimmed(path)
        var prettyJson: String?
        if let rawJson = nonEmptyTrimmed(rawArgsJson),
           let data = rawJson.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data, options: []),
           JSONSerialization.isValidJSONObject(obj),
           let prettyData = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: prettyData, encoding: .utf8) {
            if let dict = obj as? [String: Any], dict.isEmpty {
                prettyJson = nil
            } else if let arr = obj as? [Any], arr.isEmpty {
                prettyJson = nil
            } else {
                prettyJson = str
            }
        } else if let rawJson = nonEmptyTrimmed(rawArgsJson), rawJson != "{}" && rawJson != "[]" {
            prettyJson = rawJson
        }
        return OrbitInspectableDecisionPayload(
            command: cleanCmd,
            diff: cleanDiff,
            path: cleanPath,
            formattedArgsJson: prettyJson
        )
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - Composer, Mentions, Queue & Draft Scoping Logic

public enum OrbitComposerTriggerKind: String, Equatable, Sendable {
    case slash
    case mention
}

public struct OrbitComposerTrigger: Equatable, Sendable {
    public let kind: OrbitComposerTriggerKind
    public let query: String
    /// UTF-16 range covering the trigger character (`/` or `@`) plus the typed query up to the cursor.
    public let rangeLocationUtf16: Int
    public let rangeLengthUtf16: Int
}

public enum OrbitComposerLogic {
    public static let maxAttachmentBytes: Int = 25 * 1024 * 1024
    public static let largePasteCharThreshold: Int = 4_000
    public static let largePasteLineThreshold: Int = 100

    /// Maps Rust composer slash command IDs (`supervised`, `auto`, `full`, `plan`, etc.) to SF Symbols.
    public static func iconName(forSlashCommandId id: String) -> String {
        switch id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "supervised", "ask":
            return "shield"
        case "auto", "edits":
            return "checkmark.shield"
        case "full", "full_access", "bypass", "yolo":
            return "flame"
        case "plan":
            return "list.bullet.clipboard"
        case "compact":
            return "arrow.down.right.and.arrow.up.left"
        case "new":
            return "plus.bubble"
        case "clear":
            return "trash"
        case "review", "diff":
            return "doc.text.magnifyingglass"
        case "files", "file":
            return "folder"
        case "board":
            return "rectangle.3.group"
        case "pty", "terminal":
            return "terminal"
        case "subagents":
            return "person.2"
        case "model":
            return "cpu"
        case "effort":
            return "dial.medium"
        default:
            return "command"
        }
    }

    /// Matches Rust `composer.rs` workspace peer candidates (`workspace_peer`, plus legacy `peer`/`all`).
    public static func isPeerMentionCandidate(kind: String, key: String) -> Bool {
        let k = kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let keyLower = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return k == "workspace_peer" || k == "peer" || k == "all" || keyLower.hasPrefix("peer::")
    }

    public static func isAllPeerMention(key: String, handle: String) -> Bool {
        let keyLower = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let handleLower = handle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return keyLower == "peer::all" || handleLower == "all" || handleLower == "@all"
    }

    /// True only when `text` starts (after optional leading whitespace) with the exact slash
    /// command token `command` (case-insensitive) followed by end-of-string or whitespace.
    /// Prevents prefix collisions like `/reviewers` or escaped `\/review` from matching `/review`.
    public static func matchesLeadingSlashCommand(_ text: String, command: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let cmdLower = command.lowercased()
        guard !cmdLower.isEmpty, lower.hasPrefix(cmdLower) else { return false }
        let afterIdx = lower.index(lower.startIndex, offsetBy: cmdLower.count)
        return afterIdx == lower.endIndex || lower[afterIdx].isWhitespace
    }

    /// Finds an active `@mention` or `/slash` trigger immediately before `cursorUtf16Offset`,
    /// respecting word boundaries and ignoring emails (`user@domain`) or paths (`/Users/name`).
    public static func findActiveTrigger(in text: String, cursorUtf16Offset: Int) -> OrbitComposerTrigger? {
        let nsText = text as NSString
        let clampedCursor = max(0, min(cursorUtf16Offset, nsText.length))
        guard clampedCursor > 0 else { return nil }

        var idx = clampedCursor - 1
        while idx >= 0 {
            let code = nsText.character(at: idx)
            if isWhitespaceUtf16(code) {
                return nil
            }
            if code == 0x40 /* '@' */ || code == 0x2F /* '/' */ {
                let kind: OrbitComposerTriggerKind = (code == 0x40) ? .mention : .slash
                let validBoundary: Bool
                if idx == 0 {
                    validBoundary = true
                } else if kind == .slash {
                    // Slash commands only activate at start-of-input (ignoring leading whitespace)
                    // so mid-sentence references (`/goal`) and escaped slashes (`\/goal`) never hijack typing.
                    var allLeadingWhitespace = true
                    var j = 0
                    while j < idx {
                        if !isWhitespaceUtf16(nsText.character(at: j)) {
                            allLeadingWhitespace = false
                            break
                        }
                        j += 1
                    }
                    validBoundary = allLeadingWhitespace
                } else {
                    let prev = nsText.character(at: idx - 1)
                    validBoundary = isWhitespaceUtf16(prev)
                        || prev == 0x28 /* '(' */
                        || prev == 0x5B /* '[' */
                        || prev == 0x7B /* '{' */
                }
                if !validBoundary {
                    // A path separator may belong to a mention such as @Sources/App.swift.
                    if kind == .slash {
                        idx -= 1
                        continue
                    }
                    return nil
                }

                let queryRange = NSRange(location: idx + 1, length: clampedCursor - (idx + 1))
                let query = nsText.substring(with: queryRange)
                if kind == .slash && (query.contains("/") || query.contains(":")) {
                    return nil
                }
                return OrbitComposerTrigger(
                    kind: kind,
                    query: query,
                    rangeLocationUtf16: idx,
                    rangeLengthUtf16: clampedCursor - idx
                )
            }
            if idx == 0 { break }
            idx -= 1
        }
        return nil
    }

    /// Replaces the trigger UTF-16 range and returns the updated string plus the new UTF-16 caret position.
    public static func applyAutocompleteInsertion(
        text: String,
        trigger: OrbitComposerTrigger,
        replacement: String
    ) -> (newText: String, newCursorUtf16: Int) {
        let nsText = text as NSString
        let range = NSRange(
            location: max(0, min(trigger.rangeLocationUtf16, nsText.length)),
            length: max(0, min(trigger.rangeLengthUtf16, nsText.length - max(0, min(trigger.rangeLocationUtf16, nsText.length))))
        )
        let afterEnd = range.location + range.length
        let needsTrailingSpace = !replacement.hasSuffix(" ")
            && (afterEnd >= nsText.length || !isWhitespaceUtf16(nsText.character(at: afterEnd)))
        let inserted = needsTrailingSpace ? replacement + " " : replacement
        let updated = nsText.replacingCharacters(in: range, with: inserted)
        let newCursor = range.location + (inserted as NSString).length
        return (updated, newCursor)
    }

    /// Replaces any selected UTF-16 range (safe with emoji surrogate pairs and CRLF) and returns updated text + cursor.
    public static func insertText(
        into text: String,
        selectedRangeUtf16: NSRange,
        insertion: String
    ) -> (newText: String, newCursorUtf16: Int) {
        let nsText = text as NSString
        let loc = max(0, min(selectedRangeUtf16.location, nsText.length))
        let len = max(0, min(selectedRangeUtf16.length, nsText.length - loc))
        let safeRange = NSRange(location: loc, length: len)
        let updated = nsText.replacingCharacters(in: safeRange, with: insertion)
        let newCursor = loc + (insertion as NSString).length
        return (updated, newCursor)
    }

    public static func isLargeTextPaste(_ text: String) -> Bool {
        if text.count >= largePasteCharThreshold { return true }
        var lines = 1
        for ch in text where ch == "\n" {
            lines += 1
            if lines >= largePasteLineThreshold { return true }
        }
        return false
    }

    public static func shouldSubmitOnReturnKey(
        replacementText: String,
        enterToSend: Bool,
        hasMarkedText: Bool
    ) -> Bool {
        enterToSend && !hasMarkedText && replacementText == "\n"
    }

    public static func attachmentExceedsLimit(_ byteCount: Int, maxBytes: Int = maxAttachmentBytes) -> Bool {
        byteCount > maxBytes
    }

    public static func scopedDraftKey(
        hostId: String?,
        agentId: String?,
        draftWorkspaceId: String?,
        draftCwd: String?
    ) -> String {
        let h = (hostId ?? "no-host").trimmingCharacters(in: .whitespacesAndNewlines)
        if let aid = agentId?.trimmingCharacters(in: .whitespacesAndNewlines), !aid.isEmpty {
            return "agent::\(h)::\(aid)"
        }
        if let wid = draftWorkspaceId?.trimmingCharacters(in: .whitespacesAndNewlines), !wid.isEmpty {
            return "workspace::\(h)::\(wid)"
        }
        let normCwd = OrbitPathLogic.normalizePath(draftCwd ?? "")
        return "draft::\(h)::\(normCwd)"
    }

    public static func canCreateWorktreeSession(isWorktreeMode: Bool, isGitRepo: Bool) -> Bool {
        !isWorktreeMode || isGitRepo
    }

    public static func nextUniqueQuoteId(existingIds: [String], baseTurnKey: String) -> String {
        let existing = Set(existingIds)
        if !existing.contains(baseTurnKey) {
            return baseTurnKey
        }
        var suffix = 2
        while existing.contains("\(baseTurnKey)#\(suffix)") {
            suffix += 1
        }
        return "\(baseTurnKey)#\(suffix)"
    }

    public static func mergeQueuedPrompts(_ first: String, _ second: String) -> String {
        let a = first.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = second.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a + "\n\n" + b
    }

    public static func reorderQueueIds(_ ids: [String], fromIndex: Int, toOffset: Int) -> [String] {
        guard ids.indices.contains(fromIndex) else { return ids }
        var copy = ids
        let item = copy.remove(at: fromIndex)
        let dest = max(0, min(copy.count, toOffset > fromIndex ? toOffset - 1 : toOffset))
        copy.insert(item, at: dest)
        return copy
    }

    /// Reorders `ids` by moving `fromIndex` directly to final 0-based `toIndex`
    /// (matching HarmonyOS `List.onMove` and Desktop `useInlineSortable` semantics).
    public static func moveQueueIds(_ ids: [String], fromIndex: Int, toIndex: Int) -> [String] {
        guard ids.indices.contains(fromIndex), ids.indices.contains(toIndex), fromIndex != toIndex else {
            return ids
        }
        var copy = ids
        let item = copy.remove(at: fromIndex)
        copy.insert(item, at: toIndex)
        return copy
    }
}

/// Pure vertical inline-sortable geometry helpers for the queued prompts tray.
public enum OrbitQueueReorderLogic {
    /// Computes the destination 0-based index while dragging the row at `fromIndex`
    /// vertically by `translationY` points using midpoint-crossing across neighbor rows.
    public static func targetIndex(
        fromIndex: Int,
        translationY: Double,
        rowHeights: [Double],
        rowSpacing: Double = 2,
        fallbackRowHeight: Double = 36
    ) -> Int {
        let count = rowHeights.count
        guard count > 1, fromIndex >= 0, fromIndex < count else {
            return max(0, min(max(0, count - 1), fromIndex))
        }
        let safeSpacing = max(0, rowSpacing)
        let safeFallback = max(1, fallbackRowHeight)
        let heights = rowHeights.map { $0 > 1 ? $0 : safeFallback }

        var cursor = fromIndex
        var remaining = translationY
        if remaining > 0 {
            while cursor < count - 1 {
                let nextHeight = heights[cursor + 1]
                let step = nextHeight + safeSpacing
                let threshold = step * 0.5
                if remaining >= threshold {
                    remaining -= step
                    cursor += 1
                } else {
                    break
                }
            }
        } else if remaining < 0 {
            while cursor > 0 {
                let prevHeight = heights[cursor - 1]
                let step = prevHeight + safeSpacing
                let threshold = step * 0.5
                if -remaining >= threshold {
                    remaining += step
                    cursor -= 1
                } else {
                    break
                }
            }
        }
        return cursor
    }

    /// Computes vertical displacement applied to a non-dragged row at `index`
    /// while the dragged row moves from `fromIndex` toward `targetIndex`.
    public static func neighborOffsetY(
        forIndex index: Int,
        fromIndex: Int,
        targetIndex: Int,
        draggedRowHeight: Double,
        rowSpacing: Double = 2
    ) -> Double {
        guard fromIndex != targetIndex, index != fromIndex, draggedRowHeight > 0 else { return 0 }
        let shift = draggedRowHeight + max(0, rowSpacing)
        if fromIndex < targetIndex, index > fromIndex, index <= targetIndex {
            return -shift
        }
        if fromIndex > targetIndex, index >= targetIndex, index < fromIndex {
            return shift
        }
        return 0
    }

    /// Computes the signed vertical distance between `fromIndex` and `targetIndex` slots
    /// so the dropped row settles smoothly into its final slot without snapping backward.
    public static func slotDeltaY(
        fromIndex: Int,
        targetIndex: Int,
        rowHeights: [Double],
        rowSpacing: Double = 2,
        fallbackRowHeight: Double = 36
    ) -> Double {
        let count = rowHeights.count
        guard count > 1,
              fromIndex >= 0, fromIndex < count,
              targetIndex >= 0, targetIndex < count,
              fromIndex != targetIndex else {
            return 0
        }
        let safeSpacing = max(0, rowSpacing)
        let safeFallback = max(1, fallbackRowHeight)
        let heights = rowHeights.map { $0 > 1 ? $0 : safeFallback }
        if targetIndex > fromIndex {
            return (fromIndex + 1 ... targetIndex).reduce(0) { $0 + heights[$1] + safeSpacing }
        }
        return -(targetIndex ..< fromIndex).reduce(0) { $0 + heights[$1] + safeSpacing }
    }

    /// Clamps the dragged row's visual vertical translation inside the queue list bounds
    /// plus a small soft overscroll margin.
    public static func clampedTranslationY(
        fromIndex: Int,
        rawTranslationY: Double,
        rowHeights: [Double],
        rowSpacing: Double = 2,
        fallbackRowHeight: Double = 36,
        overscrollAllowance: Double = 4
    ) -> Double {
        let count = rowHeights.count
        guard count > 1, fromIndex >= 0, fromIndex < count else { return 0 }
        let safeSpacing = max(0, rowSpacing)
        let safeFallback = max(1, fallbackRowHeight)
        let heights = rowHeights.map { $0 > 1 ? $0 : safeFallback }
        let allowance = max(0, overscrollAllowance)

        let maxUp = fromIndex > 0
            ? (0 ..< fromIndex).reduce(0) { $0 + heights[$1] + safeSpacing }
            : 0
        let maxDown = fromIndex + 1 < count
            ? (fromIndex + 1 ..< count).reduce(0) { $0 + heights[$1] + safeSpacing }
            : 0
        return min(maxDown + allowance, max(-(maxUp + allowance), rawTranslationY))
    }
}

extension OrbitComposerLogic {

    /// True if `token` appears in `text` delimited on both sides by start/end, whitespace, or punctuation
    /// (prevents `@app` from matching inside `@apple` or `foo@app.com`).
    public static func containsWholeToken(_ text: String, token: String) -> Bool {
        guard !token.isEmpty else { return false }
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: token, range: searchStart..<text.endIndex) {
            let leadingOk: Bool
            if range.lowerBound == text.startIndex {
                leadingOk = true
            } else {
                let prev = text[text.index(before: range.lowerBound)]
                leadingOk = prev.isWhitespace || "([{\"'`,:;!?".contains(prev)
            }
            let trailingOk: Bool
            if range.upperBound == text.endIndex {
                trailingOk = true
            } else {
                let next = text[range.upperBound]
                trailingOk = next.isWhitespace || ")]}\"'`,.;:!?".contains(next)
            }
            if leadingOk && trailingOk {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    private static func isWhitespaceUtf16(_ code: unichar) -> Bool {
        code == 0x20 || code == 0x09 || code == 0x0A || code == 0x0D
    }
}
