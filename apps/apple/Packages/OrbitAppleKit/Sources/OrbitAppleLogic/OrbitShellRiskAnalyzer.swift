import Foundation

// MARK: - Batch Approval Safety Filter (Desktop `selectSafeBatchPermissions` Parity)

public enum OrbitPermissionRiskLevel: String, Equatable, Sendable {
    case low
    case medium
    case high
    case critical
}

public struct OrbitBatchApprovalCandidate: Equatable, Sendable {
    public let hostId: String
    public let agentId: String
    public let requestId: String
    public let title: String
    public let commandOrPath: String
    public let toolName: String?
    public let argumentsJson: String?
    public let allowedDecisions: [String]
    public let isQuestion: Bool

    public init(
        hostId: String,
        agentId: String,
        requestId: String,
        title: String,
        commandOrPath: String,
        toolName: String? = nil,
        argumentsJson: String? = nil,
        allowedDecisions: [String],
        isQuestion: Bool = false
    ) {
        self.hostId = hostId
        self.agentId = agentId
        self.requestId = requestId
        self.title = title
        self.commandOrPath = commandOrPath
        self.toolName = toolName
        self.argumentsJson = argumentsJson
        self.allowedDecisions = allowedDecisions
        self.isQuestion = isQuestion
    }
}

/// Shared shell & permission risk analyzer backing `OrbitBatchApprovalLogic`,
/// `OrbitPermissionSafetyLogic`, and `OrbitStageParityLogic.classifyRunnableShellSnippet`
/// across iOS, iPadOS, iPhone Duo, and macOS.
public enum OrbitShellRiskAnalyzer {
    /// Compound, piping, redirection, backgrounding, subshell, process-substitution, and multi-line
    /// operators that immediately elevate a shell command to at least `.high` risk and disqualify
    /// batch / always-allow shortcuts.
    public static let compoundAndRedirectionOperators: [String] = [
        "&&", "||", "|", "&", ";", "`", "$(", "<(", ">(", "(", "\n", "\r", ">", "<"
    ]

    private static let criticalSubstrings: [String] = [
        "rm -rf", "rm -fr", "mkfs", "dd if=", "chmod 777", "chmod -r 777",
        "chown -r",
        "git reset --hard", "git clean -fd",
        "drop table", "drop database", "truncate table", "delete from",
        "kubectl delete", "terraform destroy",
        "docker system prune", "shutdown", "reboot", "launchctl unload", ":(){"
    ]

    private static let criticalCommandWordRegex = try? NSRegularExpression(
        pattern: #"(?:^|[\s;|&(`\"'\n\r])(?:/(?:[^\s/|;&]+/)*)?(?:sudo|su|halt|poweroff)(?=$|[\s;|&)\"'`])"#,
        options: [.caseInsensitive]
    )

    private static let gitCleanForceRegex = try? NSRegularExpression(
        pattern: #"(?:^|[\s;|&(`\"'\n\r])(?:/(?:[^\s/|;&]+/)*)?git\s+clean\b[^\n\r;|&]*\s-[a-zA-Z]*f"#,
        options: [.caseInsensitive]
    )

    private static let highRiskCommandRegex = try? NSRegularExpression(
        pattern: #"(?:^|[\s;|&(`\"'\n\r])(?:/(?:[^\s/|;&]+/)*)?(?:git\s+push|npm\s+publish|cargo\s+publish|ssh|scp|rm)(?=\s)"#,
        options: [.caseInsensitive]
    )

    private static let alwaysAllowBlockedTokens: [String] = [
        "rm ", "sudo ", "mkfs", "dd ", "chmod ", "chown ",
        "git reset --hard", "shutdown", "reboot", ":(){"
    ]

    private static let shellCommandJsonKeys: Set<String> = [
        "command", "cmd", "command_line", "commandline", "script",
        "shell_command", "shellcommand", "raw_command", "rawcommand", "bash_command"
    ]

    private static let horizontalWhitespaceRegex = try? NSRegularExpression(pattern: #"[ \t]+"#)

    private static let leadingBackslashEscapeRegex = try? NSRegularExpression(
        pattern: #"(^|[\s;|&(`\"'\n\r])\\(?=[A-Za-z])"#
    )

    /// Matches output redirects to `/dev/...` while explicitly exempting `/dev/null`.
    private static let devRedirectRegex = try? NSRegularExpression(
        pattern: #">\s*[\"']?/dev/(?!null(?:[\"']?(?:$|[\s;&|)])))[^\s;&|)]+"#,
        options: [.caseInsensitive]
    )

    /// Matches piping into any shell interpreter across standard, Homebrew, `/usr/local`, or `env` paths.
    private static let pipeToShellRegex = try? NSRegularExpression(
        pattern: #"\|\s*(?:(?:(?:/(?:[^\s/|;&]+/)*)?(?:sudo|env|command|exec)\s+(?:-[^\s]+\s+)*)*)(?:/(?:[^\s/|;&]+/)*)?(?:(?:ba|z|da|k|a|c|tc)?sh|fish|pwsh|powershell)(?=$|[\s;|&)\"'`])"#,
        options: [.caseInsensitive]
    )

    /// Matches `chmod` with world-writable `777` / `0777` modes with optional flags (`-R`, `-Rv`, etc.).
    private static let dangerousChmodRegex = try? NSRegularExpression(
        pattern: #"(?:^|[\s;|&(`\"'\n\r])(?:/(?:[^\s/|;&]+/)*)?chmod(?:\s+(?:--?[a-zA-Z0-9-]+))*\s+[0-7]?777(?=$|[\s;|&)\"'`])"#,
        options: [.caseInsensitive]
    )

    private static let gitGlobalOptionsWithValue: Set<String> = [
        "-C", "-c", "--git-dir", "--work-tree", "--namespace", "--super-prefix", "--config-env"
    ]

    private static let gitPushOptionsWithValue: Set<String> = [
        "-o", "--push-option", "--repo", "--receive-pack", "--exec"
    ]

    private static let shellWrapperCommands: Set<String> = [
        "sudo", "env", "command", "nohup", "nice", "time", "exec"
    ]

    private static let shellInterpreterNames: Set<String> = [
        "sh", "bash", "zsh", "dash", "ksh", "ash", "csh", "tcsh", "fish"
    ]

    private static func isShellLikeTool(toolName: String?, title: String) -> Bool {
        let combined = "\(toolName ?? "") \(title)".lowercased()
        return combined.contains("bash")
            || combined.contains("shell")
            || combined.contains("terminal")
            || combined.contains("command")
            || combined.contains("exec")
    }

    /// Normalizes tabs/repeated horizontal spaces to a single space and strips leading backslash
    /// alias-bypass escapes (`\rm`, `\chmod`, `\git`, `\bash`) while preserving newlines.
    public static func normalizeCommandSurface(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var normalized = text
        if let wsRegex = horizontalWhitespaceRegex {
            let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
            normalized = wsRegex.stringByReplacingMatches(in: normalized, options: [], range: range, withTemplate: " ")
        }
        if let escRegex = leadingBackslashEscapeRegex {
            let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
            normalized = escRegex.stringByReplacingMatches(in: normalized, options: [], range: range, withTemplate: "$1")
        }
        return normalized
    }

    private static func extractNestedStrings(
        from value: Any,
        depth: Int,
        into out: inout [String]
    ) {
        guard depth <= 8 else { return }
        if let str = value as? String {
            if !str.isEmpty {
                out.append(str)
            }
        } else if let arr = value as? [Any] {
            var directStrings: [String] = []
            for item in arr {
                if let s = item as? String {
                    if !s.isEmpty {
                        directStrings.append(s)
                    }
                } else {
                    extractNestedStrings(from: item, depth: depth + 1, into: &out)
                }
            }
            if !directStrings.isEmpty {
                out.append(directStrings.joined(separator: " "))
            }
        } else if let dict = value as? [String: Any] {
            for val in dict.values {
                extractNestedStrings(from: val, depth: depth + 1, into: &out)
            }
        }
    }

    private static func collectShellCommandKeys(
        in value: Any,
        depth: Int,
        into out: inout [String]
    ) -> Bool {
        guard depth <= 8 else { return false }
        var matched = false
        if let dict = value as? [String: Any] {
            for (key, val) in dict {
                if shellCommandJsonKeys.contains(key.lowercased()) {
                    let countBefore = out.count
                    extractNestedStrings(from: val, depth: depth + 1, into: &out)
                    if out.count > countBefore {
                        matched = true
                    }
                } else if collectShellCommandKeys(in: val, depth: depth + 1, into: &out) {
                    matched = true
                }
            }
        } else if let arr = value as? [Any] {
            for item in arr {
                if collectShellCommandKeys(in: item, depth: depth + 1, into: &out) {
                    matched = true
                }
            }
        }
        return matched
    }

    /// Extracts command surfaces from `commandOrPath`, nested shell-command keys inside
    /// `argumentsJson`, and `title` (when `commandOrPath` is blank or the tool is shell-like)
    /// without false-matching multi-line file contents inside `file_edit` / `file_write` JSON payloads.
    public static func extractCommandSurfaces(
        title: String,
        commandOrPath: String,
        toolName: String?,
        argumentsJson: String?
    ) -> [String] {
        var surfaces: [String] = []
        if !commandOrPath.isEmpty {
            surfaces.append(commandOrPath)
        }
        let shellTool = isShellLikeTool(toolName: toolName, title: title)
        if let rawJson = argumentsJson, !rawJson.isEmpty {
            let trimmed = rawJson.trimmingCharacters(in: .whitespacesAndNewlines)
            if (trimmed.hasPrefix("{") || trimmed.hasPrefix("[")),
               let data = trimmed.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) {
                let matchedKey = collectShellCommandKeys(in: parsed, depth: 0, into: &surfaces)
                if !matchedKey && shellTool {
                    extractNestedStrings(from: parsed, depth: 0, into: &surfaces)
                }
            } else if shellTool || commandOrPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                surfaces.append(rawJson)
            }
        }
        if commandOrPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || shellTool {
            if !title.isEmpty {
                surfaces.append(title)
            }
        }
        return surfaces
    }

    /// True if any extracted command surface contains compound, piping, redirection, background,
    /// subshell, process-substitution, or newline operators.
    public static func containsCompoundOrRedirectionOperator(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        for op in compoundAndRedirectionOperators where text.contains(op) {
            return true
        }
        return false
    }

    /// True if `text` redirects output to `/dev/...` (excluding `/dev/null`), e.g. `> /dev/disk0`, `>/dev/sda`.
    public static func containsDevRedirect(_ text: String) -> Bool {
        guard let regex = devRedirectRegex, !text.isEmpty else { return false }
        let normalized = normalizeCommandSurface(text)
        let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        return regex.firstMatch(in: normalized, options: [], range: range) != nil
    }

    /// True if `text` pipes into a shell interpreter (e.g. `curl -fsSL https://... | bash`, `| /opt/homebrew/bin/bash`, `| fish`).
    public static func containsPipeToShell(_ text: String) -> Bool {
        guard let regex = pipeToShellRegex, !text.isEmpty else { return false }
        let normalized = normalizeCommandSurface(text)
        let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        return regex.firstMatch(in: normalized, options: [], range: range) != nil
    }

    /// True if `text` invokes `chmod` with a `777`/`0777` mode (with optional flags like `-R`).
    public static func containsDangerousChmod(_ text: String) -> Bool {
        guard let regex = dangerousChmodRegex, !text.isEmpty else { return false }
        let normalized = normalizeCommandSurface(text)
        let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        return regex.firstMatch(in: normalized, options: [], range: range) != nil
    }

    /// True if `text` invokes `rm` with both recursive (`-r`/`-R`/`--recursive`) and force
    /// (`-f`/`--force`) flags in any order or split form (e.g. `\rm -r -f`, `rm --recursive --force`).
    public static func containsDestructiveRm(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let normalized = normalizeCommandSurface(text)
        let segments = normalized.split { ch in
            ch == ";" || ch == "|" || ch == "&" || ch == "\n" || ch == "\r"
                || ch == "(" || ch == ")" || ch == "`"
        }
        for segment in segments {
            let tokens = segment
                .split(whereSeparator: \.isWhitespace)
                .map { tok -> String in
                    var cleaned = tok.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`"))
                    while cleaned.hasPrefix("\\") { cleaned.removeFirst() }
                    return cleaned
                }
                .filter { !$0.isEmpty }
            for idx in tokens.indices {
                let lower = tokens[idx].lowercased()
                guard lower == "rm" || lower.hasSuffix("/rm") else { continue }
                var hasRecursive = false
                var hasForce = false
                var j = idx + 1
                while j < tokens.count {
                    let arg = tokens[j]
                    if arg == "--" { break }
                    let argLower = arg.lowercased()
                    if argLower == "--recursive" {
                        hasRecursive = true
                    } else if argLower == "--force" {
                        hasForce = true
                    } else if arg.hasPrefix("-"), !arg.hasPrefix("--"), arg.count > 1 {
                        let flags = arg.dropFirst()
                        if flags.contains("r") || flags.contains("R") { hasRecursive = true }
                        if flags.contains("f") { hasForce = true }
                    }
                    if hasRecursive && hasForce {
                        return true
                    }
                    j += 1
                }
            }
        }
        return false
    }

    /// Splits a shell string into command segments outside quotes and tokenizes each segment
    /// respecting single/double quotes and backslash escapes.
    private static func splitAndTokenizeShellSegments(_ text: String) -> [[String]] {
        var segments: [[String]] = []
        var currentTokens: [String] = []
        var currentToken = ""
        var inToken = false
        var activeQuote: Character? = nil
        var escaped = false

        func flushToken() {
            if inToken || !currentToken.isEmpty {
                currentTokens.append(currentToken)
                currentToken = ""
                inToken = false
            }
        }
        func flushSegment() {
            flushToken()
            if !currentTokens.isEmpty {
                segments.append(currentTokens)
                currentTokens = []
            }
        }

        for ch in text {
            if escaped {
                currentToken.append(ch)
                inToken = true
                escaped = false
                continue
            }
            if let q = activeQuote {
                if ch == "\\" && q == "\"" {
                    escaped = true
                } else if ch == q {
                    activeQuote = nil
                } else {
                    currentToken.append(ch)
                }
                continue
            }
            if ch == "\\" {
                escaped = true
                inToken = true
                continue
            }
            if ch == "'" || ch == "\"" {
                activeQuote = ch
                inToken = true
                continue
            }
            if ch == ";" || ch == "|" || ch == "&" || ch == "\n" || ch == "\r"
                || ch == "(" || ch == ")" || ch == "`" {
                flushSegment()
                continue
            }
            if ch.isWhitespace {
                flushToken()
                continue
            }
            currentToken.append(ch)
            inToken = true
        }
        if escaped {
            currentToken.append("\\")
        }
        flushSegment()
        return segments
    }

    private static func isEnvAssignmentToken(_ token: String) -> Bool {
        guard let eqIdx = token.firstIndex(of: "="), eqIdx > token.startIndex else { return false }
        let name = token[..<eqIdx]
        guard let first = name.first, first.isASCII && (first.isLetter || first == "_") else { return false }
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    private static func containsGitForcePushInternal(_ text: String, depth: Int) -> Bool {
        guard !text.isEmpty, depth <= 2 else { return false }
        let normalized = normalizeCommandSurface(text)
        let segments = splitAndTokenizeShellSegments(normalized)

        for tokens in segments {
            var cmdIdx = 0
            while cmdIdx < tokens.count {
                let tok = tokens[cmdIdx]
                if isEnvAssignmentToken(tok) {
                    cmdIdx += 1
                    continue
                }
                let base = (tok.split(separator: "/").last.map(String.init) ?? tok).lowercased()
                if shellWrapperCommands.contains(base) {
                    cmdIdx += 1
                    while cmdIdx < tokens.count {
                        let next = tokens[cmdIdx]
                        if next == "--" {
                            cmdIdx += 1
                            break
                        }
                        if next.hasPrefix("-") {
                            cmdIdx += 1
                            if base == "sudo",
                               ["-u", "-g", "-h", "-p", "-C", "-T", "-r", "-t"].contains(next),
                               cmdIdx < tokens.count {
                                cmdIdx += 1
                            }
                            continue
                        }
                        if base == "env" && isEnvAssignmentToken(next) {
                            cmdIdx += 1
                            continue
                        }
                        break
                    }
                    continue
                }
                break
            }

            guard cmdIdx < tokens.count else { continue }
            let cmdBase = (tokens[cmdIdx].split(separator: "/").last.map(String.init) ?? tokens[cmdIdx]).lowercased()

            // Recurse into `bash -c "..."` / `sh -c "..."` payloads.
            if shellInterpreterNames.contains(cmdBase) {
                var i = cmdIdx + 1
                while i < tokens.count {
                    let arg = tokens[i]
                    if arg == "-c" || (arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.dropFirst().contains("c")) {
                        if i + 1 < tokens.count && containsGitForcePushInternal(tokens[i + 1], depth: depth + 1) {
                            return true
                        }
                        break
                    }
                    i += 1
                }
                continue
            }

            guard cmdBase == "git" else { continue }

            // Walk global git options (`-C`, `-c`, `--git-dir`, `--work-tree`, `--namespace`, ...)
            // to locate the real git subcommand so `git commit -m "push -f"` is never misclassified.
            var idx = cmdIdx + 1
            while idx < tokens.count {
                let tok = tokens[idx]
                if tok == "--" {
                    idx += 1
                    break
                }
                if gitGlobalOptionsWithValue.contains(tok) {
                    idx += 2
                    continue
                }
                if tok.hasPrefix("-") {
                    idx += 1
                    continue
                }
                break
            }

            guard idx < tokens.count, tokens[idx].lowercased() == "push" else {
                continue
            }

            // Inspect arguments strictly to `git push`.
            var pushIdx = idx + 1
            var afterDoubleDash = false
            while pushIdx < tokens.count {
                let rawTok = tokens[pushIdx]
                let tok = rawTok.lowercased()
                if !afterDoubleDash {
                    if tok == "--" {
                        afterDoubleDash = true
                        pushIdx += 1
                        continue
                    }
                    if gitPushOptionsWithValue.contains(tok) {
                        pushIdx += 2
                        continue
                    }
                    if tok == "-f"
                        || tok == "--force"
                        || tok.hasPrefix("--force=")
                        || tok == "--force-with-lease"
                        || tok.hasPrefix("--force-with-lease=") {
                        return true
                    }
                    if rawTok.hasPrefix("-"), !rawTok.hasPrefix("--"), rawTok.dropFirst().contains("f") {
                        return true
                    }
                }
                // Force refspec syntax: `git push origin +main`, `git push origin +HEAD:main`
                if (afterDoubleDash || !rawTok.hasPrefix("-")), rawTok.hasPrefix("+"), rawTok.count > 1 {
                    return true
                }
                pushIdx += 1
            }
        }
        return false
    }

    /// True if `text` invokes `git push` with `-f`, `--force`, `--force-with-lease`, or a `+`
    /// force refspec (`git push origin +main`), while respecting git global options (`-C`, `-c`,
    /// `--git-dir`, `--work-tree`, `--namespace`) so `git commit -m "push -f"` is NOT flagged.
    public static func containsGitForcePush(_ text: String) -> Bool {
        containsGitForcePushInternal(text, depth: 0)
    }

    public static func hasAlwaysAllowBlockedToken(_ text: String) -> Bool {
        let lower = " " + normalizeCommandSurface(text).lowercased()
        for tok in alwaysAllowBlockedTokens where lower.contains(" " + tok) || lower.contains("/" + tok) {
            return true
        }
        return false
    }

    private static func matchesRegex(_ regex: NSRegularExpression?, in text: String) -> Bool {
        guard let regex, !text.isEmpty else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    /// True if `text` contains a critical destructive shell command or construct.
    public static func containsCriticalCommand(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let normalized = normalizeCommandSurface(text)
        if containsDevRedirect(normalized)
            || containsGitForcePush(normalized)
            || containsPipeToShell(normalized)
            || containsDestructiveRm(normalized)
            || containsDangerousChmod(normalized)
            || matchesRegex(criticalCommandWordRegex, in: normalized)
            || matchesRegex(gitCleanForceRegex, in: normalized) {
            return true
        }
        let lower = normalized.lowercased()
        for danger in criticalSubstrings where lower.contains(danger) {
            return true
        }
        return false
    }

    /// True if `text` invokes a high-risk command (`git push`, `npm publish`, `cargo publish`,
    /// `ssh`, `scp`, `rm`) on a token boundary.
    public static func containsHighRiskCommand(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let normalized = normalizeCommandSurface(text)
        return matchesRegex(highRiskCommandRegex, in: normalized)
    }

    /// Unified destructive-snippet check for `OrbitStageParityLogic.classifyRunnableShellSnippet`,
    /// flagging critical commands, high-risk commands (`rm /etc/hosts`, `git push`, etc.), and
    /// embedded command substitutions (`$(...)`, `` `...` ``) while keeping benign multi-line
    /// scripts classified as non-destructive (still gated from auto-execute by `isMultiline`).
    public static func isPotentiallyDestructiveShellSnippet(_ command: String) -> Bool {
        guard !command.isEmpty else { return false }
        if containsCriticalCommand(command) || containsHighRiskCommand(command) {
            return true
        }
        if command.contains("$(") || command.contains("`") {
            return true
        }
        return false
    }

    public static func assessRisk(
        title: String,
        commandOrPath: String,
        toolName: String?,
        argumentsJson: String? = nil
    ) -> OrbitPermissionRiskLevel {
        if OrbitPlanApprovalLogic.isPlanApprovalPermission(
            title: title,
            commandOrPath: commandOrPath,
            toolName: toolName,
            argumentsJson: argumentsJson
        ) {
            return .high
        }

        let commandSurfaces = extractCommandSurfaces(
            title: title,
            commandOrPath: commandOrPath,
            toolName: toolName,
            argumentsJson: argumentsJson
        )
        let allSurfaces = commandSurfaces + [title, toolName ?? ""]

        for surface in allSurfaces where !surface.isEmpty {
            if containsCriticalCommand(surface) {
                return .critical
            }
        }

        for surface in commandSurfaces where containsCompoundOrRedirectionOperator(surface) {
            return .high
        }

        for surface in allSurfaces where !surface.isEmpty {
            if containsHighRiskCommand(surface) {
                return .high
            }
        }

        let combinedLower = allSurfaces.joined(separator: " ").lowercased()
        if combinedLower.contains("write")
            || combinedLower.contains("edit")
            || combinedLower.contains("bash")
            || combinedLower.contains("shell") {
            return .medium
        }
        return .low
    }
}

public enum OrbitBatchApprovalLogic {
    public static func permitsSingleAllowDecision(_ allowedDecisions: [String]) -> Bool {
        guard !allowedDecisions.isEmpty else { return false }
        return allowedDecisions.contains { raw in
            let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return norm == "allow" || norm == "allow_once" || norm == "accept"
        }
    }

    public static func assessRisk(title: String, commandOrPath: String, toolName: String?) -> OrbitPermissionRiskLevel {
        OrbitShellRiskAnalyzer.assessRisk(
            title: title,
            commandOrPath: commandOrPath,
            toolName: toolName,
            argumentsJson: nil
        )
    }

    public static func assessRisk(
        title: String,
        commandOrPath: String,
        toolName: String?,
        argumentsJson: String?
    ) -> OrbitPermissionRiskLevel {
        OrbitShellRiskAnalyzer.assessRisk(
            title: title,
            commandOrPath: commandOrPath,
            toolName: toolName,
            argumentsJson: argumentsJson
        )
    }

    /// Returns strictly non-plan, non-question, non-High/Critical permissions that explicitly allow single-shot approval.
    public static func selectSafeBatchPermissions(_ queue: [OrbitBatchApprovalCandidate]) -> [OrbitBatchApprovalCandidate] {
        queue.filter { item in
            guard !item.isQuestion else { return false }
            guard !OrbitPlanApprovalLogic.isPlanApprovalPermission(
                title: item.title,
                commandOrPath: item.commandOrPath,
                toolName: item.toolName,
                argumentsJson: item.argumentsJson
            ) else {
                return false
            }
            let risk = assessRisk(
                title: item.title,
                commandOrPath: item.commandOrPath,
                toolName: item.toolName,
                argumentsJson: item.argumentsJson
            )
            guard risk == .low || risk == .medium else { return false }
            return permitsSingleAllowDecision(item.allowedDecisions)
        }
    }
}
