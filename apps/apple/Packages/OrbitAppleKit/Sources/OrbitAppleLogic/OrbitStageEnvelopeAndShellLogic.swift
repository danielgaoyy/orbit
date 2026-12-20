import Foundation

public struct OrbitParsedSystemEnvelope: Equatable, Hashable, Sendable {
    public let kind: String?
    public let sourceAgentId: String?
    public let sourceHostId: String?
    public let sourceTitle: String?
    public let event: String?
    public let messageId: String?
    public let body: String

    public init(
        kind: String?,
        sourceAgentId: String?,
        sourceHostId: String?,
        sourceTitle: String?,
        event: String?,
        messageId: String?,
        body: String
    ) {
        self.kind = kind
        self.sourceAgentId = sourceAgentId
        self.sourceHostId = sourceHostId
        self.sourceTitle = sourceTitle
        self.event = event
        self.messageId = messageId
        self.body = body
    }
}

public struct OrbitDirectAgentMessagePresentation: Equatable, Hashable, Sendable {
    public let cleanText: String
    public let isSystemNoise: Bool
    public let strippedEnvelope: Bool
    public let sourceAgentId: String?
    public let sourceHostId: String?
    public let sourceTitle: String?
    public let event: String?

    public init(
        cleanText: String,
        isSystemNoise: Bool,
        strippedEnvelope: Bool,
        sourceAgentId: String?,
        sourceHostId: String?,
        sourceTitle: String?,
        event: String?
    ) {
        self.cleanText = cleanText
        self.isSystemNoise = isSystemNoise
        self.strippedEnvelope = strippedEnvelope
        self.sourceAgentId = sourceAgentId
        self.sourceHostId = sourceHostId
        self.sourceTitle = sourceTitle
        self.event = event
    }
}

public struct OrbitRunnableShellSnippet: Equatable, Hashable, Sendable {
    public let runnable: Bool
    public let cleanedCommand: String
    public let isMultiline: Bool
    public let isPotentiallyDestructive: Bool
    public let safeToAutoExecute: Bool

    public init(
        runnable: Bool,
        cleanedCommand: String,
        isMultiline: Bool,
        isPotentiallyDestructive: Bool,
        safeToAutoExecute: Bool
    ) {
        self.runnable = runnable
        self.cleanedCommand = cleanedCommand
        self.isMultiline = isMultiline
        self.isPotentiallyDestructive = isPotentiallyDestructive
        self.safeToAutoExecute = safeToAutoExecute
    }
}


public extension OrbitStageParityLogic {
    // MARK: - Agent Message Cleaning (`apps/desktop/src/lib/agent-message-clean.ts`)

    private static func unescapeBasicXml(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func normalizeLineEndings(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    static func extractCleanAgentMessageBody(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var text = normalizeLineEndings(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        var unwrappedOrbitEnvelope = false
        if let regex = StageParityRegexes.fullOrbitSystemEnvelope {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if let match = regex.firstMatch(in: text, options: [], range: range),
               let innerRange = Range(match.range(at: 1), in: text)
            {
                text = unescapeBasicXml(String(text[innerRange])).trimmingCharacters(in: .whitespacesAndNewlines)
                unwrappedOrbitEnvelope = true
            }
        }
        if !unwrappedOrbitEnvelope,
           StageParityRegexes.matches(StageParityRegexes.leadingOrbitSystemOpen, in: text)
        {
            text = StageParityRegexes.replace(StageParityRegexes.leadingOrbitSystemOpenWithSpace, in: text, with: "")
            text = StageParityRegexes.replace(StageParityRegexes.trailingOrbitSystemClose, in: text, with: "")
            text = unescapeBasicXml(text).trimmingCharacters(in: .whitespacesAndNewlines)
            unwrappedOrbitEnvelope = true
        }
        if !unwrappedOrbitEnvelope,
           StageParityRegexes.matches(StageParityRegexes.anyOrbitSystemTag, in: text)
        {
            text = StageParityRegexes.replace(StageParityRegexes.orbitSystemOpenGlobal, in: text, with: "")
            text = StageParityRegexes.replace(StageParityRegexes.orbitSystemCloseGlobal, in: text, with: "")
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Remove structured `<permission-request>...</permission-request>` blocks.
        text = StageParityRegexes.replace(StageParityRegexes.permissionRequestClosed, in: text, with: "")
        text = StageParityRegexes.replace(StageParityRegexes.permissionRequestOpenTail, in: text, with: "")
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // Extract `<agent-response>` payload while preserving preceding `Error:` lines.
        if let openRegex = StageParityRegexes.agentResponseOpen {
            let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
            if let openMatch = openRegex.firstMatch(in: text, options: [], range: fullRange),
               let openRange = Range(openMatch.range, in: text)
            {
                let before = String(text[..<openRange.lowerBound])
                let afterOpen = String(text[openRange.upperBound...])
                let responseInner: String
                if let closeRegex = StageParityRegexes.agentResponseClose,
                   let closeMatch = closeRegex.firstMatch(
                       in: afterOpen,
                       options: [],
                       range: NSRange(afterOpen.startIndex..<afterOpen.endIndex, in: afterOpen)
                   ),
                   let closeRange = Range(closeMatch.range, in: afterOpen)
                {
                    responseInner = String(afterOpen[..<closeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    responseInner = afterOpen.trimmingCharacters(in: .whitespacesAndNewlines)
                }

                let errorLines = before
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { StageParityRegexes.matches(StageParityRegexes.errorLine, in: $0) }

                var parts: [String] = []
                if !errorLines.isEmpty { parts.append(errorLines.joined(separator: "\n")) }
                if !responseInner.isEmpty { parts.append(responseInner) }
                text = parts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                text = StageParityRegexes.replace(StageParityRegexes.agentResponseClose, in: text, with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                var cursor = 0
                var strippedHeader = false
                while cursor < lines.count {
                    let trimmed = lines[cursor].trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        cursor += 1
                        continue
                    }
                    if !strippedHeader && StageParityRegexes.matches(StageParityRegexes.agentHeaderLine, in: trimmed) {
                        strippedHeader = true
                        cursor += 1
                        continue
                    }
                    if strippedHeader && StageParityRegexes.matches(StageParityRegexes.hostHeaderLine, in: trimmed) {
                        cursor += 1
                        continue
                    }
                    if strippedHeader && StageParityRegexes.matches(StageParityRegexes.permissionHintLine, in: trimmed) {
                        cursor += 1
                        continue
                    }
                    break
                }
                text = lines.dropFirst(cursor).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !strippedHeader && StageParityRegexes.matches(StageParityRegexes.agentHeaderInlinePrefix, in: text) {
                    text = StageParityRegexes.replace(StageParityRegexes.agentHeaderInlinePrefix, in: text, with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        if StageParityRegexes.matches(StageParityRegexes.truncationFooter, in: text) {
            var withoutFooter = StageParityRegexes.replace(StageParityRegexes.truncationFooter, in: text, with: "")
            while withoutFooter.last?.isWhitespace == true {
                withoutFooter.removeLast()
            }
            if !withoutFooter.isEmpty && !withoutFooter.hasSuffix("...") && !withoutFooter.hasSuffix("…") {
                text = withoutFooter + "…"
            } else {
                text = withoutFooter
            }
        }

        return StageParityRegexes.replace(StageParityRegexes.tripleNewlines, in: text, with: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let leadingProtocolTagNames: [String] = [
        "orbit-context",
        "orbit-workspace",
        "orbit-workspace-delta",
        "orbit-fleet-state",
        "orbit-fleet-delta",
        "orbit-control",
        "workspace_rules",
        "workflow_instruction",
        "attached_context",
    ]

    /// Shared protocol-block stripper removing leading `<orbit-*>` / `<WORKSPACE_RULES>` /
    /// `<WORKFLOW_INSTRUCTION>` / `<ATTACHED_CONTEXT>` blocks (both closed and self-closing `/>`).
    internal static func stripLeadingProtocolTagBlocks(_ raw: String) -> (text: String, stripped: Bool) {
        var rest = normalizeLineEndings(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        var stripped = false

        while rest.hasPrefix("<") {
            let lower = rest.lowercased()
            var matched = false
            for tagName in leadingProtocolTagNames {
                let prefix = "<\(tagName)"
                guard lower.hasPrefix(prefix) else { continue }
                let afterIdx = rest.index(rest.startIndex, offsetBy: prefix.count)
                guard afterIdx < rest.endIndex else { continue }
                let afterCh = rest[afterIdx]
                guard afterCh == ">" || afterCh == "/" || afterCh.isWhitespace else {
                    continue
                }
                let closeTag = "</\(tagName)>"
                if let closeRange = rest.range(of: closeTag, options: .caseInsensitive) {
                    rest = String(rest[closeRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                } else if let selfClose = rest.range(of: "/>"),
                          let openEnd = rest.range(of: ">"),
                          selfClose.upperBound == openEnd.upperBound {
                    rest = String(rest[selfClose.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    rest = ""
                }
                stripped = true
                matched = true
                break
            }
            if !matched { break }
        }
        return (rest, stripped)
    }

    internal static func unwrapUserRequestEnvelope(_ raw: String) -> (text: String, unwrapped: Bool) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let regex = StageParityRegexes.userRequestWrapper {
            let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if let match = regex.firstMatch(in: trimmed, options: [], range: range),
               let innerRange = Range(match.range(at: 1), in: trimmed) {
                return (String(trimmed[innerRange]).trimmingCharacters(in: .whitespacesAndNewlines), true)
            }
        }
        return (trimmed, false)
    }

    static func stripLeadingOrbitProtocolBlocks(_ raw: String) -> (text: String, stripped: Bool) {
        let afterBlocks = stripLeadingProtocolTagBlocks(raw)
        let afterWrapper = unwrapUserRequestEnvelope(afterBlocks.text)
        return (afterWrapper.text, afterBlocks.stripped || afterWrapper.unwrapped)
    }

    static func parseOrbitSystemEnvelope(_ raw: String) -> OrbitParsedSystemEnvelope? {
        guard !raw.isEmpty else { return nil }
        let afterLeading = stripLeadingOrbitProtocolBlocks(raw).text
        guard let openRegex = StageParityRegexes.orbitSystemEnvelopeOpen else { return nil }
        let fullRange = NSRange(afterLeading.startIndex..<afterLeading.endIndex, in: afterLeading)
        guard let openMatch = openRegex.firstMatch(in: afterLeading, options: [], range: fullRange),
              let openRange = Range(openMatch.range, in: afterLeading)
        else {
            return nil
        }

        var attrs: [String: String] = [:]
        if openMatch.range(at: 1).location != NSNotFound,
           let attrRange = Range(openMatch.range(at: 1), in: afterLeading),
           let attrRegex = StageParityRegexes.xmlAttr
        {
            let attrText = String(afterLeading[attrRange])
            let matches = attrRegex.matches(
                in: attrText,
                options: [],
                range: NSRange(attrText.startIndex..<attrText.endIndex, in: attrText)
            )
            for m in matches {
                if let kRange = Range(m.range(at: 1), in: attrText),
                   let vRange = Range(m.range(at: 2), in: attrText)
                {
                    attrs[String(attrText[kRange])] = unescapeBasicXml(String(attrText[vRange]))
                }
            }
        }

        var inner = String(afterLeading[openRange.upperBound...])
        inner = StageParityRegexes.replace(StageParityRegexes.trailingOrbitSystemClose, in: inner, with: "")
        let unescaped = unescapeBasicXml(inner).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBody = stripLeadingOrbitProtocolBlocks(unescaped).text

        func nonEmpty(_ key: String) -> String? {
            guard let v = attrs[key], !v.isEmpty else { return nil }
            return v
        }

        return OrbitParsedSystemEnvelope(
            kind: attrs["kind"],
            sourceAgentId: nonEmpty("source-agent-id"),
            sourceHostId: nonEmpty("source-host-id"),
            sourceTitle: nonEmpty("source-agent-title"),
            event: nonEmpty("event"),
            messageId: nonEmpty("message-id"),
            body: cleanBody
        )
    }

    static func extractDirectAgentMessagePresentation(
        _ raw: String,
        sourceAgentId baseSourceAgentId: String? = nil,
        sourceHostId baseSourceHostId: String? = nil,
        sourceTitle baseSourceTitle: String? = nil,
        event baseEvent: String? = nil
    ) -> OrbitDirectAgentMessagePresentation {
        let systemNoiseEvents: Set<String> = [
            "finished", "completed", "canceled", "cancelled",
            "stopped", "heartbeat", "finish_notification",
        ]

        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return OrbitDirectAgentMessagePresentation(
                cleanText: "",
                isSystemNoise: true,
                strippedEnvelope: false,
                sourceAgentId: baseSourceAgentId,
                sourceHostId: baseSourceHostId,
                sourceTitle: baseSourceTitle,
                event: baseEvent
            )
        }

        let envelope = parseOrbitSystemEnvelope(raw)
        let sourceAgentId = (baseSourceAgentId?.isEmpty == false ? baseSourceAgentId : nil) ?? envelope?.sourceAgentId
        let sourceHostId = (baseSourceHostId?.isEmpty == false ? baseSourceHostId : nil) ?? envelope?.sourceHostId
        let sourceTitle = (baseSourceTitle?.isEmpty == false ? baseSourceTitle : nil) ?? envelope?.sourceTitle
        let event = (baseEvent?.isEmpty == false ? baseEvent : nil) ?? envelope?.event

        let normEvent = event?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if envelope?.kind == "agent-notification"
            || envelope?.kind == "heartbeat"
            || systemNoiseEvents.contains(normEvent)
        {
            return OrbitDirectAgentMessagePresentation(
                cleanText: "",
                isSystemNoise: true,
                strippedEnvelope: true,
                sourceAgentId: sourceAgentId,
                sourceHostId: sourceHostId,
                sourceTitle: sourceTitle,
                event: event
            )
        }

        var cleanText: String
        var strippedEnvelope: Bool
        if let envelope {
            cleanText = envelope.body
            strippedEnvelope = true
        } else {
            let stripped = stripLeadingOrbitProtocolBlocks(raw)
            cleanText = stripped.text
            strippedEnvelope = stripped.stripped
        }

        if StageParityRegexes.matches(StageParityRegexes.permissionRequestTagStart, in: cleanText) {
            cleanText = StageParityRegexes.replace(StageParityRegexes.permissionRequestClosed, in: cleanText, with: "")
            cleanText = StageParityRegexes.replace(StageParityRegexes.permissionRequestOpenTail, in: cleanText, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            strippedEnvelope = true
        }

        if cleanText.isEmpty {
            return OrbitDirectAgentMessagePresentation(
                cleanText: "",
                isSystemNoise: true,
                strippedEnvelope: strippedEnvelope,
                sourceAgentId: sourceAgentId,
                sourceHostId: sourceHostId,
                sourceTitle: sourceTitle,
                event: event
            )
        }

        return OrbitDirectAgentMessagePresentation(
            cleanText: cleanText,
            isSystemNoise: false,
            strippedEnvelope: strippedEnvelope,
            sourceAgentId: sourceAgentId,
            sourceHostId: sourceHostId,
            sourceTitle: sourceTitle,
            event: event
        )
    }

    static func formatCleanAgentMessagePreview(_ cleanBody: String) -> String {
        guard !cleanBody.isEmpty else { return "" }
        let lines = cleanBody.split(separator: "\n", omittingEmptySubsequences: false)
        guard let firstMeaningful = lines
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { !$0.isEmpty && !StageParityRegexes.matches(StageParityRegexes.horizontalRuleLine, in: $0) })
        else {
            return ""
        }

        var text = firstMeaningful
        text = StageParityRegexes.replace(StageParityRegexes.mdHeadingPrefix, in: text, with: "")
        text = StageParityRegexes.replace(StageParityRegexes.mdBulletPrefix, in: text, with: "")
        text = StageParityRegexes.replace(StageParityRegexes.mdNumberPrefix, in: text, with: "")
        text = StageParityRegexes.replace(StageParityRegexes.mdBold, in: text, with: "$1")
        text = StageParityRegexes.replace(StageParityRegexes.mdInlineCode, in: text, with: "$1")
        return text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    // MARK: - Runnable Shell Snippet Classifier (`apps/desktop/src/lib/markdown-helpers.ts`)

    static let runnableShellLanguages: Set<String> = [
        "sh", "bash", "zsh", "shell", "fish", "powershell", "pwsh", "cmd",
    ]

    static func classifyRunnableShellSnippet(
        language: String,
        rawCode: String
    ) -> OrbitRunnableShellSnippet {
        let trimmedLang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let strippedDot = trimmedLang.hasPrefix(".") ? String(trimmedLang.dropFirst()) : trimmedLang
        let normLang = strippedDot.split(whereSeparator: { $0.isWhitespace || $0 == "," }).first.map(String.init) ?? ""
        guard runnableShellLanguages.contains(normLang) else {
            return OrbitRunnableShellSnippet(
                runnable: false,
                cleanedCommand: "",
                isMultiline: false,
                isPotentiallyDestructive: false,
                safeToAutoExecute: false
            )
        }

        let normalized = rawCode
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")

        var lines = normalized
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { sub -> String in
                var s = String(sub)
                while let last = s.last, last == " " || last == "\t" {
                    s.removeLast()
                }
                return s
            }
        while let first = lines.first, first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.removeFirst()
        }
        while let last = lines.last, last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.removeLast()
        }
        guard !lines.isEmpty else {
            return OrbitRunnableShellSnippet(
                runnable: false,
                cleanedCommand: "",
                isMultiline: false,
                isPotentiallyDestructive: false,
                safeToAutoExecute: false
            )
        }

        if lines.count == 1 {
            lines[0] = StageParityRegexes.replace(StageParityRegexes.shellPromptPrefix, in: lines[0], with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let cleanedCommand = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanedCommand.isEmpty || cleanedCommand.hasPrefix("#") {
            return OrbitRunnableShellSnippet(
                runnable: false,
                cleanedCommand: "",
                isMultiline: false,
                isPotentiallyDestructive: false,
                safeToAutoExecute: false
            )
        }

        let isMultiline = cleanedCommand.contains("\n")
        let isDestructive = StageParityRegexes.matches(StageParityRegexes.destructiveShell, in: cleanedCommand)
        let hasControlCharsInCleaned = cleanedCommand.unicodeScalars.contains { scalar in
            let v = scalar.value
            return v <= 0x1F || (v >= 0x7F && v <= 0x9F) || v == 0x2028 || v == 0x2029
        }
        let hasUnsafeControlInRaw: Bool = {
            let scalars = Array(rawCode.unicodeScalars)
            for idx in 0..<scalars.count {
                let v = scalars[idx].value
                if v == 0x0D { // bare CR not followed by LF
                    if idx + 1 >= scalars.count || scalars[idx + 1].value != 0x0A {
                        return true
                    }
                } else if (v <= 0x09) || v == 0x0B || v == 0x0C || (v >= 0x0E && v <= 0x1F)
                    || (v >= 0x7F && v <= 0x9F) || v == 0x2028 || v == 0x2029
                {
                    return true
                }
            }
            return false
        }()

        let safeToAutoExecute = !hasControlCharsInCleaned && !isDestructive && !hasUnsafeControlInRaw
        return OrbitRunnableShellSnippet(
            runnable: true,
            cleanedCommand: cleanedCommand,
            isMultiline: isMultiline,
            isPotentiallyDestructive: isDestructive,
            safeToAutoExecute: safeToAutoExecute
        )
    }
}

enum StageParityRegexes {
    static let compactionTokenMeta = try? NSRegularExpression(
        pattern: #"^(.*?)\s*\(from\s+([^)]+)\)\s*$"#,
        options: [.caseInsensitive]
    )
    static let accountSwitchReloaded = try? NSRegularExpression(
        pattern: #"^reloaded\s+(.+?)\s+credentials\s*[·•]\s*(.+)$"#,
        options: [.caseInsensitive]
    )
    static let accountSwitchProvider = try? NSRegularExpression(
        pattern: #"^switched to\s+(.+?)\s*[·•]\s*(.+)$"#,
        options: [.caseInsensitive]
    )
    static let accountSwitchContinue = try? NSRegularExpression(
        pattern: #"^switched to\s+(.+?)\s+to continue this conversation$"#,
        options: [.caseInsensitive]
    )
    static let fullOrbitSystemEnvelope = try? NSRegularExpression(
        pattern: #"^<orbit-system\b[^>]*>\s*\n?([\s\S]*?)\n?\s*</orbit-system>$"#,
        options: [.caseInsensitive]
    )
    static let leadingOrbitSystemOpen = try? NSRegularExpression(
        pattern: #"^<orbit-system\b"#,
        options: [.caseInsensitive]
    )
    static let leadingOrbitSystemOpenWithSpace = try? NSRegularExpression(
        pattern: #"^<orbit-system\b[^>]*>\s*"#,
        options: [.caseInsensitive]
    )
    static let trailingOrbitSystemClose = try? NSRegularExpression(
        pattern: #"\s*</orbit-system>\s*$"#,
        options: [.caseInsensitive]
    )
    static let anyOrbitSystemTag = try? NSRegularExpression(
        pattern: #"</?orbit-system\b"#,
        options: [.caseInsensitive]
    )
    static let orbitSystemOpenGlobal = try? NSRegularExpression(
        pattern: #"<orbit-system\b[^>]*>"#,
        options: [.caseInsensitive]
    )
    static let orbitSystemCloseGlobal = try? NSRegularExpression(
        pattern: #"</orbit-system>"#,
        options: [.caseInsensitive]
    )
    static let permissionRequestClosed = try? NSRegularExpression(
        pattern: #"<permission-request\b[^>]*>[\s\S]*?</permission-request>"#,
        options: [.caseInsensitive]
    )
    static let permissionRequestOpenTail = try? NSRegularExpression(
        pattern: #"<permission-request\b[^>]*>[\s\S]*$"#,
        options: [.caseInsensitive]
    )
    static let permissionRequestTagStart = try? NSRegularExpression(
        pattern: #"<permission-request\b"#,
        options: [.caseInsensitive]
    )
    static let agentResponseOpen = try? NSRegularExpression(
        pattern: #"<agent-response\b[^>]*>"#,
        options: [.caseInsensitive]
    )
    static let agentResponseClose = try? NSRegularExpression(
        pattern: #"</agent-response>"#,
        options: [.caseInsensitive]
    )
    static let errorLine = try? NSRegularExpression(pattern: #"^Error:\s+\S"#, options: [.caseInsensitive])
    static let agentHeaderLine = try? NSRegularExpression(
        pattern: #"^Agent\s+\S+(?:\s+\(.*\))?\s+(?:finished|completed|failed|canceled|cancelled|stopped|errored|exited|needs\s+permission)\.?\s*$"#,
        options: [.caseInsensitive]
    )
    static let agentHeaderInlinePrefix = try? NSRegularExpression(
        pattern: #"^Agent\s+\S+(?:\s+\(.*?\))?\s+(?:finished|completed|failed|canceled|cancelled|stopped|errored|exited|needs\s+permission)\.\s*"#,
        options: [.caseInsensitive]
    )
    static let hostHeaderLine = try? NSRegularExpression(pattern: #"^Host:\s+\S+$"#, options: [.caseInsensitive])
    static let permissionHintLine = try? NSRegularExpression(
        pattern: #"^Respond\s+with\s+`?respond_to_permission`?.*$"#,
        options: [.caseInsensitive]
    )
    static let truncationFooter = try? NSRegularExpression(
        pattern: #"\n?\[truncated\s+\d+\s+chars;\s*use\s+get_agent_activity[^\]]*\]\s*$"#,
        options: [.caseInsensitive]
    )
    static let tripleNewlines = try? NSRegularExpression(pattern: #"\n{3,}"#)
    static let userRequestWrapper = try? NSRegularExpression(
        pattern: #"^<USER_REQUEST>\s*([\s\S]*?)\s*</USER_REQUEST>$"#,
        options: [.caseInsensitive]
    )
    static let orbitSystemEnvelopeOpen = try? NSRegularExpression(
        pattern: #"^<orbit-system(?:\s+([^>]*))?>"#,
        options: [.caseInsensitive]
    )
    static let xmlAttr = try? NSRegularExpression(pattern: #"([a-zA-Z0-9_-]+)\s*=\s*"([^"]*)""#)
    static let horizontalRuleLine = try? NSRegularExpression(pattern: #"^[-*_]{3,}$"#)
    static let mdHeadingPrefix = try? NSRegularExpression(pattern: #"^#{1,6}\s+"#)
    static let mdBulletPrefix = try? NSRegularExpression(pattern: #"^[-*+]\s+"#)
    static let mdNumberPrefix = try? NSRegularExpression(pattern: #"^\d+\.\s+"#)
    static let mdBold = try? NSRegularExpression(pattern: #"\*\*([^*]+)\*\*"#)
    static let mdInlineCode = try? NSRegularExpression(pattern: #"`([^`]+)`"#)
    static let shellPromptPrefix = try? NSRegularExpression(pattern: #"^\s*(?:\$|%)\s+(?=\S)"#)
    static let destructiveShell = try? NSRegularExpression(
        pattern: #"(?:^|[;&|]\s*)(?:sudo\s+|rm\s+-[a-zA-Z]*[rf]|mkfs\b|dd\s+if=|shutdown\b|reboot\b|halt\b|poweroff\b|chmod\s+-R\s+777\b|chown\s+-R\b|git\s+reset\s+--hard\b|git\s+clean\s+-[a-zA-Z]*f|git\s+push\s+(?:--force|-f)\b|:\(\)\s*\{)|>\s*/dev/(?:sd|nvme|disk|hd)"#,
        options: [.caseInsensitive]
    )

    static func matches(_ regex: NSRegularExpression?, in text: String) -> Bool {
        guard let regex, !text.isEmpty else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    static func replace(_ regex: NSRegularExpression?, in text: String, with template: String) -> String {
        guard let regex, !text.isEmpty else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}
