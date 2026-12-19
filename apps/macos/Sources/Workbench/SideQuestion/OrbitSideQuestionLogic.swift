import Foundation
import OrbitAppleLogic

// MARK: - Side Question Suggestions, Trace Path Extraction & Stream Adapter (Unit Tested)

public enum OrbitSideQuestionSuggestionsLogic {
    public enum SessionContextState: Equatable, Hashable, Sendable {
        case running
        case error
        case dirtyGit
        case idle
    }

    public static func resolveState(
        isRunning: Bool,
        hasError: Bool,
        hasDirtyGit: Bool
    ) -> SessionContextState {
        if hasError && !isRunning {
            return .error
        }
        if isRunning {
            return .running
        }
        if hasDirtyGit {
            return .dirtyGit
        }
        return .idle
    }

    public static func prompts(
        isRunning: Bool,
        hasError: Bool,
        hasDirtyGit: Bool,
        activeFile: String? = nil
    ) -> [String] {
        let state = resolveState(isRunning: isRunning, hasError: hasError, hasDirtyGit: hasDirtyGit)
        let basename = activeFile
            .map { OrbitPathLogic.basename($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }

        switch state {
        case .running:
            return [
                OrbitL10n.tr("Explain what the agent is currently changing and why"),
                basename.map { OrbitL10n.fmt("What risks or edge cases should we watch for in %@?", $0) }
                    ?? OrbitL10n.tr("What trade-offs or edge cases exist in this in-flight approach?"),
                OrbitL10n.tr("Which files and tests will be affected by this turn?"),
            ]
        case .error:
            return [
                OrbitL10n.tr("Diagnose the root cause of the latest error"),
                OrbitL10n.tr("What is the minimal safe fix without touching unrelated code?"),
                basename.map { OrbitL10n.fmt("Walk through the failing path in %@", $0) }
                    ?? OrbitL10n.tr("Which assumptions or preconditions failed here?"),
            ]
        case .dirtyGit:
            return [
                OrbitL10n.tr("Review the uncommitted diff for regressions or edge cases"),
                basename.map { OrbitL10n.fmt("Check %@ for missing error handling or tests", $0) }
                    ?? OrbitL10n.tr("Suggest missing test cases for the current changes"),
                OrbitL10n.tr("Draft a concise summary of these uncommitted changes"),
            ]
        case .idle:
            return [
                basename.map { OrbitL10n.fmt("Explain how %@ fits into the surrounding module", $0) }
                    ?? OrbitL10n.tr("Summarize the architecture of this module"),
                OrbitL10n.tr("Identify the key invariants and contracts to preserve here"),
                OrbitL10n.tr("What are the cleanest next steps for this workspace?"),
            ]
        }
    }
}

public enum OrbitSideQuestionTracePathLogic {
    public struct ParsedFileLocation: Equatable, Hashable, Sendable {
        public let path: String
        public let line: Int?
        public let displayText: String

        public init(path: String, line: Int?, displayText: String) {
            self.path = path
            self.line = line
            self.displayText = displayText
        }
    }

    private static let knownExtensions: Set<String> = [
        "swift", "rs", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "go",
        "json", "jsonc", "toml", "yaml", "yml", "md", "mdx", "sh", "zsh",
        "bash", "css", "scss", "html", "htm", "sql", "c", "h", "cc", "cpp",
        "hpp", "mm", "m", "java", "kt", "kts", "rb", "xml", "plist", "pbxproj",
        "txt", "lock", "env", "dockerfile",
    ]

    public static func extractLocations(from text: String) -> [ParsedFileLocation] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let rawTokens = trimmed.split(whereSeparator: { ch in
            ch.isWhitespace || ch == "`" || ch == "\"" || ch == "'" || ch == "(" || ch == ")"
                || ch == "[" || ch == "]" || ch == "<" || ch == ">" || ch == "," || ch == ";"
        })

        var results: [ParsedFileLocation] = []
        var seen = Set<String>()

        for rawToken in rawTokens {
            var token = String(rawToken)
            while let last = token.last, last == "." || last == ":" || last == "!" || last == "?" {
                token.removeLast()
            }
            guard !token.isEmpty else { continue }
            if token.contains("://") || token.hasPrefix("http:") || token.hasPrefix("https:") {
                continue
            }
            if token.hasPrefix("-"), !token.contains("/") {
                continue
            }

            var candidatePath = token
            var parsedLine: Int? = nil

            let colonParts = token.split(separator: ":", omittingEmptySubsequences: false)
            if colonParts.count >= 2 {
                let firstPart = String(colonParts[0])
                let secondPart = String(colonParts[1])
                let lineDigits = secondPart.prefix(while: { $0.isNumber })
                if !firstPart.isEmpty,
                   !lineDigits.isEmpty,
                   let lineNum = Int(lineDigits),
                   lineNum > 0 {
                    candidatePath = firstPart
                    parsedLine = lineNum
                }
            }

            let normalizedPath = candidatePath.hasPrefix("./")
                ? String(candidatePath.dropFirst(2))
                : candidatePath
            guard !normalizedPath.isEmpty,
                  !normalizedPath.hasSuffix("/"),
                  normalizedPath != "." && normalizedPath != ".." else {
                continue
            }

            let hasSlash = normalizedPath.contains("/")
            let ext = (normalizedPath as NSString).pathExtension.lowercased()
            let base = (normalizedPath as NSString).lastPathComponent
            let isKnownExt = !ext.isEmpty && knownExtensions.contains(ext)
            let isWellKnownName = base == "Makefile" || base == "Dockerfile" || base == "Podfile" || base == "Gemfile"

            guard (hasSlash && !base.isEmpty && base.contains(".")) || isKnownExt || isWellKnownName else {
                continue
            }
            if !hasSlash,
               normalizedPath.allSatisfy({ $0.isNumber || $0 == "." || $0 == "v" || $0 == "V" }) {
                continue
            }

            let display = parsedLine.map { "\(normalizedPath):\($0)" } ?? normalizedPath
            let dedupKey = "\(normalizedPath)::\(parsedLine ?? 0)"
            if seen.insert(dedupKey).inserted {
                results.append(ParsedFileLocation(path: normalizedPath, line: parsedLine, displayText: display))
                if results.count >= 8 { break }
            }
        }
        return results
    }
}

public final class OrbitSideQuestionStreamAdapter: SideQuestionListener, @unchecked Sendable {
    private let onEvent: @Sendable (FfiSideQuestionEvent) -> Void

    public init(onEvent: @escaping @Sendable (FfiSideQuestionEvent) -> Void) {
        self.onEvent = onEvent
    }

    public func onSideQuestionEvent(event: FfiSideQuestionEvent) {
        onEvent(event)
    }
}
