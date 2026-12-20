import Foundation
import OrbitAppleLogic

// MARK: - Document Symbol Outline Logic (LSP + Pure-Swift Regex Fallback)

public enum OrbitCodeEditorSymbolOutlineLogic {
    public static func parseLspSymbols(fromJson json: String, currentPath: String) -> [OrbitDocumentSymbolItem] {
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "null", let data = trimmed.data(using: .utf8) else { return [] }
        let raw: Any
        do {
            raw = try JSONSerialization.jsonObject(with: data)
        } catch {
            return []
        }

        let items: [[String: Any]]
        if let arr = raw as? [[String: Any]] {
            items = arr
        } else if let obj = raw as? [String: Any], let arr = obj["symbols"] as? [[String: Any]] {
            items = arr
        } else {
            return []
        }

        let normalizedCur = currentPath.replacingOccurrences(of: "\\", with: "/")
        var matched: [OrbitDocumentSymbolItem] = []
        var fallbackAll: [OrbitDocumentSymbolItem] = []

        for (idx, entry) in items.enumerated() {
            guard let name = entry["name"] as? String, !name.isEmpty else { continue }
            let kind = (entry["kind"] as? String) ?? "symbol"
            let container = (entry["container_name"] as? String) ?? (entry["containerName"] as? String)
            let line = max(1, (entry["line"] as? Int) ?? 1)
            let col = max(1, (entry["col"] as? Int) ?? 1)
            let endLine = max(line, (entry["end_line"] as? Int) ?? (entry["endLine"] as? Int) ?? line)
            let symPath = ((entry["path"] as? String) ?? "").replacingOccurrences(of: "\\", with: "/")
            let item = OrbitDocumentSymbolItem(
                id: "lsp-sym-\(idx)-\(line)-\(name)",
                name: name,
                kind: kind,
                containerName: container?.isEmpty == false ? container : nil,
                line: line,
                col: col,
                endLine: endLine
            )
            fallbackAll.append(item)
            if symPath.isEmpty || symPath == normalizedCur || symPath.hasSuffix("/" + normalizedCur) || normalizedCur.hasSuffix("/" + symPath) {
                matched.append(item)
            }
        }
        let result = matched.isEmpty ? fallbackAll : matched
        return result.sorted { lhs, rhs in
            if lhs.line != rhs.line { return lhs.line < rhs.line }
            return lhs.col < rhs.col
        }
    }

    private struct PatternRule: Sendable {
        let regex: NSRegularExpression
        let kind: String
        let nameGroup: Int
    }

    private static func compileRules(_ specs: [(pattern: String, kind: String, group: Int)]) -> [PatternRule] {
        specs.compactMap { spec in
            guard let regex = try? NSRegularExpression(pattern: spec.pattern, options: []) else { return nil }
            return PatternRule(regex: regex, kind: spec.kind, nameGroup: spec.group)
        }
    }

    private static let swiftRules = compileRules([
        (#"^\s*(?:(?:public|private|fileprivate|internal|open|final|indirect|nonisolated|@MainActor)\s+)*(struct|class|enum|protocol|actor|extension)\s+([A-Za-z_][A-Za-z0-9_\.]*)"#, "type", 2),
        (#"^\s*(?:(?:public|private|fileprivate|internal|open|override|mutating|nonmutating|static|class|async|nonisolated|@discardableResult|@MainActor)\s+)*func\s+([A-Za-z_][A-Za-z0-9_]*)"#, "function", 1),
        (#"^\s*(?:(?:public|private|fileprivate|internal)\s+)*typealias\s+([A-Za-z_][A-Za-z0-9_]*)"#, "type", 1),
    ])

    private static let rustRules = compileRules([
        (#"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:unsafe\s+)?(?:const\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)"#, "function", 1),
        (#"^\s*(?:pub(?:\([^)]*\))?\s+)?struct\s+([A-Za-z_][A-Za-z0-9_]*)"#, "struct", 1),
        (#"^\s*(?:pub(?:\([^)]*\))?\s+)?enum\s+([A-Za-z_][A-Za-z0-9_]*)"#, "enum", 1),
        (#"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:unsafe\s+)?trait\s+([A-Za-z_][A-Za-z0-9_]*)"#, "trait", 1),
        (#"^\s*(?:unsafe\s+)?impl(?:<[^>]*>)?\s+([A-Za-z_][A-Za-z0-9_:<> ]*)"#, "impl", 1),
        (#"^\s*(?:pub(?:\([^)]*\))?\s+)?mod\s+([A-Za-z_][A-Za-z0-9_]*)"#, "module", 1),
        (#"^\s*(?:pub(?:\([^)]*\))?\s+)?type\s+([A-Za-z_][A-Za-z0-9_]*)"#, "type", 1),
    ])

    private static let tsJsRules = compileRules([
        (#"^\s*(?:export\s+(?:default\s+)?)?(?:async\s+)?function\*?\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, "function", 1),
        (#"^\s*(?:export\s+(?:default\s+)?)?(?:abstract\s+)?class\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, "class", 1),
        (#"^\s*(?:export\s+)?interface\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, "interface", 1),
        (#"^\s*(?:export\s+)?type\s+([A-Za-z_$][A-Za-z0-9_$]*)\s*(?:<|=)"#, "type", 1),
        (#"^\s*(?:export\s+)?(?:const\s+)?enum\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, "enum", 1),
        (#"^\s*(?:export\s+)?(?:const|let)\s+([A-Za-z_$][A-Za-z0-9_$]*)\s*=\s*(?:async\s*)?(?:\([^)]*\)|[A-Za-z_$][A-Za-z0-9_$]*)\s*=>"#, "function", 1),
    ])

    private static let pythonRules = compileRules([
        (#"^\s*class\s+([A-Za-z_][A-Za-z0-9_]*)"#, "class", 1),
        (#"^\s*(?:async\s+)?def\s+([A-Za-z_][A-Za-z0-9_]*)"#, "function", 1),
    ])

    private static let goRules = compileRules([
        (#"^\s*func\s+(?:\([^)]*\)\s*)?([A-Za-z_][A-Za-z0-9_]*)"#, "function", 1),
        (#"^\s*type\s+([A-Za-z_][A-Za-z0-9_]*)\s+(struct|interface)\b"#, "struct", 1),
        (#"^\s*type\s+([A-Za-z_][A-Za-z0-9_]*)\s+"#, "type", 1),
    ])

    private static let markdownHeadingRegex = try? NSRegularExpression(pattern: #"^(#{1,6})\s+(.+?)\s*#*$"#, options: [])

    public static func extractFallbackSymbols(
        from text: String,
        path: String,
        language: String
    ) -> [OrbitDocumentSymbolItem] {
        guard !text.isEmpty else { return [] }
        let ext = OrbitPathLogic.pathExtension(path).lowercased()
        let lang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        if ext == "md" || ext == "mdx" || ext == "markdown" || lang == "markdown" || lang == "md" {
            guard let regex = markdownHeadingRegex else { return [] }
            var out: [OrbitDocumentSymbolItem] = []
            var inCodeFence = false
            for (idx, line) in lines.enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                    inCodeFence.toggle()
                    continue
                }
                guard !inCodeFence else { continue }
                let ns = line as NSString
                let range = NSRange(location: 0, length: ns.length)
                if let match = regex.firstMatch(in: line, options: [], range: range), match.numberOfRanges >= 3 {
                    let hashes = ns.substring(with: match.range(at: 1))
                    let headingText = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
                    guard !headingText.isEmpty else { continue }
                    out.append(
                        OrbitDocumentSymbolItem(
                            id: "md-h-\(idx + 1)-\(headingText)",
                            name: headingText,
                            kind: "H\(hashes.count)",
                            containerName: nil,
                            line: idx + 1,
                            col: 1,
                            endLine: idx + 1
                        )
                    )
                }
            }
            return out
        }

        let rules: [PatternRule]
        if ext == "swift" || lang == "swift" {
            rules = swiftRules
        } else if ext == "rs" || lang == "rust" || lang == "rs" {
            rules = rustRules
        } else if ["ts", "tsx", "js", "jsx", "mjs", "cjs"].contains(ext)
            || ["typescript", "tsx", "javascript", "jsx", "ts", "js"].contains(lang) {
            rules = tsJsRules
        } else if ext == "py" || lang == "python" || lang == "py" {
            rules = pythonRules
        } else if ext == "go" || lang == "go" {
            rules = goRules
        } else {
            rules = swiftRules + rustRules + tsJsRules + pythonRules + goRules
        }

        var symbols: [OrbitDocumentSymbolItem] = []
        symbols.reserveCapacity(min(128, lines.count / 8))
        let maxLinesToScan = min(lines.count, 10_000)

        for idx in 0..<maxLinesToScan {
            let line = lines[idx]
            guard line.count <= 320 else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("//") || trimmed.hasPrefix("#") || trimmed.hasPrefix("*") || trimmed.hasPrefix("/*") {
                continue
            }
            let ns = line as NSString
            let fullRange = NSRange(location: 0, length: ns.length)

            for rule in rules {
                guard let match = rule.regex.firstMatch(in: line, options: [], range: fullRange),
                      rule.nameGroup < match.numberOfRanges else { continue }
                let nameRange = match.range(at: rule.nameGroup)
                guard nameRange.location != NSNotFound, nameRange.length > 0 else { continue }
                var name = ns.substring(with: nameRange).trimmingCharacters(in: .whitespaces)
                if rule.kind == "impl" {
                    if let braceIdx = name.firstIndex(of: "{") {
                        name = String(name[..<braceIdx]).trimmingCharacters(in: .whitespaces)
                    }
                    if let whereRange = name.range(of: " where ") {
                        name = String(name[..<whereRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                    }
                }
                guard !name.isEmpty else { continue }

                var resolvedKind = rule.kind
                if ext == "swift" || lang == "swift", rule.nameGroup == 2, match.numberOfRanges > 1 {
                    let kwRange = match.range(at: 1)
                    if kwRange.location != NSNotFound {
                        resolvedKind = ns.substring(with: kwRange)
                    }
                } else if ext == "go" || lang == "go", match.numberOfRanges > 2 {
                    let kwRange = match.range(at: 2)
                    if kwRange.location != NSNotFound {
                        resolvedKind = ns.substring(with: kwRange)
                    }
                }

                symbols.append(
                    OrbitDocumentSymbolItem(
                        id: "fb-sym-\(idx + 1)-\(nameRange.location)-\(name)",
                        name: name,
                        kind: resolvedKind,
                        containerName: nil,
                        line: idx + 1,
                        col: nameRange.location + 1,
                        endLine: idx + 1
                    )
                )
                break
            }
        }
        return symbols
    }

    public static func filterSymbols(_ symbols: [OrbitDocumentSymbolItem], query: String) -> [OrbitDocumentSymbolItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return symbols }
        let lower = trimmed.lowercased()
        return symbols.compactMap { sym -> (OrbitDocumentSymbolItem, Int)? in
            if let match = OrbitFuzzyMatcher.fuzzyMatch(query: trimmed, target: sym.name) {
                return (sym, match.score + 20)
            }
            if let container = sym.containerName, container.lowercased().contains(lower) {
                return (sym, 10)
            }
            if sym.name.lowercased().contains(lower) {
                return (sym, 15)
            }
            return nil
        }
        .sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
            return lhs.0.line < rhs.0.line
        }
        .map(\.0)
    }
}

// MARK: - Pure Code Editing Ergonomics Logic (Auto-Indent, Pairs, Line Comments, Move Lines)

public enum OrbitCodeEditorEditingLogic {
    public struct CommentSyntax: Equatable, Sendable {
        public let linePrefix: String?
        public let blockOpen: String?
        public let blockClose: String?

        public init(linePrefix: String? = nil, blockOpen: String? = nil, blockClose: String? = nil) {
            self.linePrefix = linePrefix
            self.blockOpen = blockOpen
            self.blockClose = blockClose
        }
    }

    public static func commentSyntax(forLanguage language: String, path: String) -> CommentSyntax {
        let lang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ext = OrbitPathLogic.pathExtension(path).lowercased()
        let base = OrbitPathLogic.basename(path).lowercased()

        let slashLangs: Set<String> = [
            "swift", "rust", "rs", "typescript", "ts", "tsx", "javascript", "js", "jsx", "mjs", "cjs",
            "go", "c", "h", "cpp", "cc", "cxx", "hpp", "mm", "m", "java", "kotlin", "kt", "kts",
            "csharp", "cs", "zig", "proto", "scala", "dart", "php", "jsonc", "scss", "less",
        ]
        if slashLangs.contains(lang) || slashLangs.contains(ext) {
            return CommentSyntax(linePrefix: "//")
        }

        let hashLangs: Set<String> = [
            "python", "py", "shell", "sh", "bash", "zsh", "fish", "ruby", "rb", "yaml", "yml",
            "toml", "dockerfile", "makefile", "justfile", "perl", "pl", "r", "terraform", "tf",
            "hcl", "conf", "ini", "nix", "graphql", "gql", "prisma", "env",
        ]
        if hashLangs.contains(lang) || hashLangs.contains(ext)
            || base == "dockerfile" || base == "makefile" || base == "justfile" || base.hasPrefix(".env") {
            return CommentSyntax(linePrefix: "#")
        }

        let dashLangs: Set<String> = ["sql", "lua", "haskell", "hs", "elm", "ada"]
        if dashLangs.contains(lang) || dashLangs.contains(ext) {
            return CommentSyntax(linePrefix: "--")
        }

        let htmlLangs: Set<String> = ["html", "htm", "xml", "svg", "markdown", "md", "mdx", "vue", "svelte"]
        if htmlLangs.contains(lang) || htmlLangs.contains(ext) {
            return CommentSyntax(blockOpen: "<!--", blockClose: "-->")
        }

        let cssLangs: Set<String> = ["css"]
        if cssLangs.contains(lang) || cssLangs.contains(ext) {
            return CommentSyntax(blockOpen: "/*", blockClose: "*/")
        }

        return CommentSyntax(linePrefix: "//")
    }

    public static func autoIndentInsertion(
        in text: NSString,
        at utf16Offset: Int,
        indentUnit: String = "    "
    ) -> (insertText: String, cursorAdvance: Int) {
        let len = text.length
        let pos = min(max(0, utf16Offset), len)

        var lineStart = pos
        while lineStart > 0 && text.character(at: lineStart - 1) != 0x0A {
            lineStart -= 1
        }

        var wsEnd = lineStart
        var usesTabs = false
        while wsEnd < pos {
            let ch = text.character(at: wsEnd)
            if ch == 0x20 {
                wsEnd += 1
            } else if ch == 0x09 {
                usesTabs = true
                wsEnd += 1
            } else {
                break
            }
        }
        let baseIndent = text.substring(with: NSRange(location: lineStart, length: wsEnd - lineStart))
        let unit = usesTabs ? "\t" : indentUnit

        var prevNonWsIdx = pos - 1
        while prevNonWsIdx >= lineStart {
            let ch = text.character(at: prevNonWsIdx)
            if ch != 0x20 && ch != 0x09 && ch != 0x0D { break }
            prevNonWsIdx -= 1
        }
        let prevChar: unichar? = (prevNonWsIdx >= lineStart) ? text.character(at: prevNonWsIdx) : nil
        let nextChar: unichar? = (pos < len) ? text.character(at: pos) : nil

        let increasesIndent = prevChar == 0x7B
            || prevChar == 0x3A
            || prevChar == 0x5B
            || prevChar == 0x28

        let betweenMatchingBraces = (prevChar == 0x7B && nextChar == 0x7D)
            || (prevChar == 0x5B && nextChar == 0x5D)
            || (prevChar == 0x28 && nextChar == 0x29)

        if betweenMatchingBraces {
            let inner = "\n\(baseIndent)\(unit)"
            let full = "\(inner)\n\(baseIndent)"
            return (insertText: full, cursorAdvance: (inner as NSString).length)
        }

        let nextIndent = increasesIndent ? (baseIndent + unit) : baseIndent
        let insertion = "\n\(nextIndent)"
        return (insertText: insertion, cursorAdvance: (insertion as NSString).length)
    }

    public static func closingPair(for opening: String) -> String? {
        switch opening {
        case "(": return ")"
        case "[": return "]"
        case "{": return "}"
        case "\"": return "\""
        case "'": return "'"
        case "`": return "`"
        default: return nil
        }
    }

    private static let closingDelimiters: Set<String> = [")", "]", "}", "\"", "'", "`"]

    public static func shouldSkipClosingDelimiter(_ typed: String, in text: NSString, at utf16Offset: Int) -> Bool {
        guard closingDelimiters.contains(typed), utf16Offset >= 0, utf16Offset < text.length else {
            return false
        }
        guard let expectedUnit = typed.utf16.first else { return false }
        return text.character(at: utf16Offset) == expectedUnit
    }

    public static func shouldAutoClose(opening: String, in text: NSString, selectedRange: NSRange) -> Bool {
        guard closingPair(for: opening) != nil else { return false }
        if selectedRange.length > 0 {
            return true
        }
        let pos = min(max(0, selectedRange.location), text.length)
        let isQuote = (opening == "\"" || opening == "'" || opening == "`")
        let isWordUnit: (unichar) -> Bool = { u in
            (u >= 0x30 && u <= 0x39)
                || (u >= 0x41 && u <= 0x5A)
                || (u >= 0x61 && u <= 0x7A)
                || u == 0x5F
        }

        if isQuote && pos > 0 {
            let prev = text.character(at: pos - 1)
            if isWordUnit(prev) || prev == 0x5C {
                return false
            }
        }
        if pos < text.length {
            let next = text.character(at: pos)
            if isWordUnit(next) {
                return false
            }
            if isQuote && (next == 0x22 || next == 0x27 || next == 0x60) {
                return false
            }
        }
        return true
    }

    public static func isEmptyAutoClosePair(in text: NSString, at utf16Offset: Int) -> Bool {
        guard utf16Offset > 0, utf16Offset < text.length else { return false }
        let left = text.substring(with: NSRange(location: utf16Offset - 1, length: 1))
        let right = text.substring(with: NSRange(location: utf16Offset, length: 1))
        return closingPair(for: left) == right
    }

    public static func toggleLineComment(
        in text: String,
        selectedRange: NSRange,
        language: String,
        path: String
    ) -> (text: String, selectedRange: NSRange)? {
        let syntax = commentSyntax(forLanguage: language, path: path)
        let ns = text as NSString
        let totalLen = ns.length
        let clampedStart = min(max(0, selectedRange.location), totalLen)
        let clampedEnd = min(max(clampedStart, clampedStart + selectedRange.length), totalLen)

        let lineStarts = OrbitCodeEditorLogic.computeLineStartOffsets(in: ns)
        let startLineIdx = OrbitCodeEditorLogic.oneBasedLine(forUtf16Offset: clampedStart, lineStarts: lineStarts) - 1
        var endLineIdx = OrbitCodeEditorLogic.oneBasedLine(forUtf16Offset: clampedEnd, lineStarts: lineStarts) - 1
        if selectedRange.length > 0 && endLineIdx > startLineIdx && clampedEnd == lineStarts[endLineIdx] {
            endLineIdx -= 1
        }
        guard startLineIdx >= 0, endLineIdx >= startLineIdx, endLineIdx < lineStarts.count else { return nil }

        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.isEmpty { lines = [""] }
        let safeEnd = min(endLineIdx, lines.count - 1)
        let safeStart = min(startLineIdx, safeEnd)

        let targetIndices = safeStart...safeEnd
        var firstLineDelta = 0
        var totalDelta = 0

        if let prefix = syntax.linePrefix {
            let nonEmptyIndices = targetIndices.filter { !lines[$0].trimmingCharacters(in: .whitespaces).isEmpty }
            let indicesToCheck = nonEmptyIndices.isEmpty ? Array(targetIndices) : nonEmptyIndices
            let allCommented = indicesToCheck.allSatisfy { idx in
                lines[idx].trimmingCharacters(in: .whitespaces).hasPrefix(prefix)
            }

            if allCommented {
                for idx in indicesToCheck {
                    let line = lines[idx]
                    let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" })
                    let afterWs = line.dropFirst(leadingSpaces.count)
                    guard afterWs.hasPrefix(prefix) else { continue }
                    var remainder = afterWs.dropFirst(prefix.count)
                    let removedSpace = remainder.hasPrefix(" ")
                    if removedSpace {
                        remainder = remainder.dropFirst()
                    }
                    let delta = -(prefix.utf16.count + (removedSpace ? 1 : 0))
                    lines[idx] = String(leadingSpaces) + String(remainder)
                    if idx == safeStart { firstLineDelta = delta }
                    totalDelta += delta
                }
            } else {
                let minIndent = nonEmptyIndices.map { idx in
                    lines[idx].prefix(while: { $0 == " " || $0 == "\t" }).count
                }.min() ?? 0
                let insertToken = "\(prefix) "
                let insertUtf16Len = insertToken.utf16.count
                for idx in indicesToCheck {
                    let line = lines[idx]
                    let splitCount = min(minIndent, line.count)
                    let splitIdx = line.index(line.startIndex, offsetBy: splitCount)
                    lines[idx] = String(line[..<splitIdx]) + insertToken + String(line[splitIdx...])
                    if idx == safeStart { firstLineDelta = insertUtf16Len }
                    totalDelta += insertUtf16Len
                }
            }
        } else if let open = syntax.blockOpen, let close = syntax.blockClose {
            let nonEmptyIndices = targetIndices.filter { !lines[$0].trimmingCharacters(in: .whitespaces).isEmpty }
            let indicesToCheck = nonEmptyIndices.isEmpty ? Array(targetIndices) : nonEmptyIndices
            let allCommented = indicesToCheck.allSatisfy { idx in
                let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
                return trimmed.hasPrefix(open) && trimmed.hasSuffix(close) && trimmed.count >= open.count + close.count
            }

            if allCommented {
                for idx in indicesToCheck {
                    let line = lines[idx]
                    let leadingWs = line.prefix(while: { $0 == " " || $0 == "\t" })
                    var body = String(line.dropFirst(leadingWs.count))
                    while body.hasSuffix(" ") || body.hasSuffix("\t") { body.removeLast() }
                    guard body.hasPrefix(open), body.hasSuffix(close) else { continue }
                    body.removeFirst(open.count)
                    body.removeLast(close.count)
                    if body.hasPrefix(" ") { body.removeFirst() }
                    if body.hasSuffix(" ") { body.removeLast() }
                    let replacement = String(leadingWs) + body
                    let delta = replacement.utf16.count - line.utf16.count
                    lines[idx] = replacement
                    if idx == safeStart { firstLineDelta = delta }
                    totalDelta += delta
                }
            } else {
                for idx in indicesToCheck {
                    let line = lines[idx]
                    let leadingWs = line.prefix(while: { $0 == " " || $0 == "\t" })
                    let body = line.dropFirst(leadingWs.count)
                    let replacement = "\(leadingWs)\(open) \(body) \(close)"
                    let delta = replacement.utf16.count - line.utf16.count
                    lines[idx] = replacement
                    if idx == safeStart { firstLineDelta = (open.utf16.count + 1) }
                    totalDelta += delta
                }
            }
        } else {
            return nil
        }

        let updated = lines.joined(separator: "\n")
        let updatedLen = (updated as NSString).length
        let nextStart: Int
        let nextLength: Int
        if selectedRange.length == 0 {
            nextStart = min(max(0, clampedStart + firstLineDelta), updatedLen)
            nextLength = 0
        } else {
            nextStart = min(max(0, clampedStart + firstLineDelta), updatedLen)
            let rawEnd = clampedEnd + totalDelta
            nextLength = min(max(0, rawEnd - nextStart), max(0, updatedLen - nextStart))
        }
        return (text: updated, selectedRange: NSRange(location: nextStart, length: nextLength))
    }

    public static func moveLines(
        in text: String,
        selectedRange: NSRange,
        direction: Int
    ) -> (text: String, selectedRange: NSRange)? {
        guard direction != 0 else { return nil }
        let ns = text as NSString
        let totalLen = ns.length
        let clampedStart = min(max(0, selectedRange.location), totalLen)
        let clampedEnd = min(max(clampedStart, clampedStart + selectedRange.length), totalLen)

        let lineStarts = OrbitCodeEditorLogic.computeLineStartOffsets(in: ns)
        let startLineIdx = OrbitCodeEditorLogic.oneBasedLine(forUtf16Offset: clampedStart, lineStarts: lineStarts) - 1
        var endLineIdx = OrbitCodeEditorLogic.oneBasedLine(forUtf16Offset: clampedEnd, lineStarts: lineStarts) - 1
        if selectedRange.length > 0 && endLineIdx > startLineIdx && clampedEnd == lineStarts[endLineIdx] {
            endLineIdx -= 1
        }

        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count > 1, startLineIdx >= 0, endLineIdx < lines.count else { return nil }

        let shift: Int
        if direction < 0 {
            guard startLineIdx > 0 else { return nil }
            let displaced = lines.remove(at: startLineIdx - 1)
            lines.insert(displaced, at: endLineIdx)
            shift = -((displaced as NSString).length + 1)
        } else {
            guard endLineIdx < lines.count - 1 else { return nil }
            let displaced = lines.remove(at: endLineIdx + 1)
            lines.insert(displaced, at: startLineIdx)
            shift = (displaced as NSString).length + 1
        }

        let updated = lines.joined(separator: "\n")
        let updatedLen = (updated as NSString).length
        let nextStart = min(max(0, clampedStart + shift), updatedLen)
        let nextLen = min(max(0, selectedRange.length), max(0, updatedLen - nextStart))
        return (text: updated, selectedRange: NSRange(location: nextStart, length: nextLen))
    }
}

// MARK: - Pure Code Editor Logic (O(log N) UTF-16 Math, Incremental Offsets, Viewport Windowing, Lazy 250-Line Chunks)

public enum OrbitCodeEditorLogic {
    public static let largeFileLineThreshold = 250
    public static let highlightViewportOverscanLines = 120
    public static let syntaxHighlightChunkSize = 250

    public static func lineAndColumn(
        utf16Offset: Int,
        lineStarts: [Int],
        textLength: Int
    ) -> (line: Int, column: Int) {
        let clamped = min(max(0, utf16Offset), max(0, textLength))
        guard !lineStarts.isEmpty else {
            return (line: 1, column: clamped + 1)
        }
        let line = oneBasedLine(forUtf16Offset: clamped, lineStarts: lineStarts)
        let start = lineStarts[min(max(0, line - 1), lineStarts.count - 1)]
        return (line: line, column: max(1, (clamped - start) + 1))
    }

    public static func lineAndColumn(in text: NSString, utf16Offset: Int) -> (line: Int, column: Int) {
        let clamped = min(max(0, utf16Offset), text.length)
        var line = 1
        var lastNewlineEnd = 0
        var i = 0
        while i < clamped {
            if text.character(at: i) == 0x0A {
                line += 1
                lastNewlineEnd = i + 1
            }
            i += 1
        }
        return (line: line, column: (clamped - lastNewlineEnd) + 1)
    }

    public static func utf16Offset(
        line: Int,
        column: Int,
        lineStarts: [Int],
        textLength: Int
    ) -> Int {
        guard !lineStarts.isEmpty else { return min(max(0, column - 1), max(0, textLength)) }
        let idx = min(max(0, line - 1), lineStarts.count - 1)
        let lineStart = lineStarts[idx]
        let lineEnd: Int = (idx + 1 < lineStarts.count)
            ? max(lineStart, lineStarts[idx + 1] - 1)
            : max(lineStart, textLength)
        let target = lineStart + max(0, column - 1)
        return min(max(lineStart, target), min(lineEnd, max(0, textLength)))
    }

    public static func utf16Offset(in text: NSString, line: Int, column: Int) -> Int {
        let targetLine = max(1, line)
        let targetCol = max(1, column)
        let length = text.length
        var curLine = 1
        var i = 0
        while i < length && curLine < targetLine {
            if text.character(at: i) == 0x0A {
                curLine += 1
            }
            i += 1
        }
        var col = 1
        while i < length && col < targetCol && text.character(at: i) != 0x0A {
            i += 1
            col += 1
        }
        return min(max(0, i), length)
    }

    public static func utf16LineRange(in text: NSString, startLine: Int, endLine: Int) -> NSRange {
        let loLine = max(1, min(startLine, endLine))
        let hiLine = max(loLine, endLine)
        let startOffset = utf16Offset(in: text, line: loLine, column: 1)
        let length = text.length
        var curLine = loLine
        var i = startOffset
        while i < length {
            if text.character(at: i) == 0x0A {
                if curLine >= hiLine {
                    break
                }
                curLine += 1
            }
            i += 1
        }
        return NSRange(location: startOffset, length: max(0, i - startOffset))
    }

    /// Extracts the substring covering 1-based `startLine...endLine` using precomputed `lineStarts` in O(1).
    public static func sliceLines(
        in text: NSString,
        lineStarts: [Int],
        startLine: Int,
        endLine: Int
    ) -> String {
        guard !lineStarts.isEmpty, text.length > 0 else { return "" }
        let loIdx = min(max(0, startLine - 1), lineStarts.count - 1)
        let hiIdx = min(max(loIdx, endLine - 1), lineStarts.count - 1)
        let startOff = lineStarts[loIdx]
        let endOff: Int = (hiIdx + 1 < lineStarts.count)
            ? max(startOff, lineStarts[hiIdx + 1] - 1)
            : text.length
        let clampedStart = min(max(0, startOff), text.length)
        let clampedLen = max(0, min(endOff, text.length) - clampedStart)
        return text.substring(with: NSRange(location: clampedStart, length: clampedLen))
    }

    public static func computeLineStartOffsets(in text: NSString) -> [Int] {
        var starts: [Int] = [0]
        let length = text.length
        starts.reserveCapacity(max(16, length / 32))
        var i = 0
        while i < length {
            if text.character(at: i) == 0x0A {
                starts.append(i + 1)
            }
            i += 1
        }
        return starts
    }

    public static func updateLineStartOffsets(
        _ lineStarts: [Int],
        editedRange: NSRange,
        replacement: NSString,
        newTextLength: Int
    ) -> [Int] {
        guard !lineStarts.isEmpty else { return [0] }
        let editStart = max(0, editedRange.location)
        let editEnd = editStart + max(0, editedRange.length)
        let repLen = replacement.length
        let delta = repLen - max(0, editedRange.length)

        let firstAffectedLineIdx = oneBasedLine(forUtf16Offset: editStart, lineStarts: lineStarts)
        let firstTrailingLineIdx = oneBasedLine(forUtf16Offset: editEnd, lineStarts: lineStarts)

        var insertedStarts: [Int] = []
        var i = 0
        while i < repLen {
            if replacement.character(at: i) == 0x0A {
                insertedStarts.append(editStart + i + 1)
            }
            i += 1
        }

        if insertedStarts.isEmpty && firstAffectedLineIdx == firstTrailingLineIdx {
            if delta == 0 { return lineStarts }
            var updated = lineStarts
            if firstAffectedLineIdx < updated.count {
                for idx in firstAffectedLineIdx..<updated.count {
                    updated[idx] = min(max(0, updated[idx] + delta), newTextLength)
                }
            }
            return updated
        }

        var updated: [Int] = []
        let trailingCount = max(0, lineStarts.count - firstTrailingLineIdx)
        updated.reserveCapacity(firstAffectedLineIdx + insertedStarts.count + trailingCount)
        if firstAffectedLineIdx > 0 {
            updated.append(contentsOf: lineStarts[0..<min(firstAffectedLineIdx, lineStarts.count)])
        } else {
            updated.append(0)
        }
        updated.append(contentsOf: insertedStarts)
        if firstTrailingLineIdx < lineStarts.count {
            for idx in firstTrailingLineIdx..<lineStarts.count {
                updated.append(min(max(0, lineStarts[idx] + delta), newTextLength))
            }
        }
        return updated
    }

    public static func highlightLineWindow(
        visibleLines: ClosedRange<Int>,
        totalLineCount: Int,
        overscan: Int = highlightViewportOverscanLines
    ) -> ClosedRange<Int> {
        let clampedTotal = max(1, totalLineCount)
        let lo = max(1, visibleLines.lowerBound - max(0, overscan))
        let hi = min(clampedTotal, max(lo, visibleLines.upperBound + max(0, overscan)))
        return lo...hi
    }

    public static func breadcrumbSegments(for path: String) -> [OrbitPathBreadcrumbSegment] {
        var clean = path
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while clean.hasPrefix("/") { clean.removeFirst() }
        while clean.hasSuffix("/") { clean.removeLast() }
        let parts = clean.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty else { return [] }
        var out: [OrbitPathBreadcrumbSegment] = []
        out.reserveCapacity(parts.count)
        var acc = ""
        for (idx, part) in parts.enumerated() {
            acc = acc.isEmpty ? part : "\(acc)/\(part)"
            out.append(
                OrbitPathBreadcrumbSegment(
                    name: part,
                    fullPath: acc,
                    isDirectory: idx < parts.count - 1
                )
            )
        }
        return out
    }

    public static func parseGoToLineSpec(_ raw: String, maxLine: Int) -> (line: Int, column: Int)? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.hasPrefix(":") || s.hasPrefix("L") || s.hasPrefix("l") {
            s.removeFirst()
        }
        let separators = CharacterSet(charactersIn: ":,")
        let parts = s.components(separatedBy: separators).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let firstStr = parts.first, let rawLine = Int(firstStr), rawLine >= 1 else {
            return nil
        }
        let clampedLine = min(max(1, rawLine), max(1, maxLine))
        let col: Int
        if parts.count >= 2, let parsedCol = Int(parts[1]), parsedCol >= 1 {
            col = parsedCol
        } else {
            col = 1
        }
        return (line: clampedLine, column: col)
    }

    public static func countOccurrences(of query: String, in text: String) -> Int {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, !text.isEmpty else { return 0 }
        let haystack = text.lowercased()
        let lowerNeedle = needle.lowercased()
        var count = 0
        var searchRange = haystack.startIndex..<haystack.endIndex
        while let found = haystack.range(of: lowerNeedle, options: [], range: searchRange) {
            count += 1
            searchRange = found.upperBound..<haystack.endIndex
        }
        return count
    }

    public static func sideQuestionContextSnippet(
        path: String,
        text: String,
        selectionStart: Int,
        selectionLength: Int,
        lineStarts: [Int]
    ) -> String {
        let ns = text as NSString
        let totalLen = ns.length
        let clampedStart = min(max(0, selectionStart), totalLen)
        let clampedLen = min(max(0, selectionLength), max(0, totalLen - clampedStart))
        let lang = OrbitFimProtocol.inferLanguage(forPath: path)

        if clampedLen > 0 {
            let selectedRaw = ns.substring(with: NSRange(location: clampedStart, length: clampedLen))
            let trimmedSel = selectedRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedSel.isEmpty {
                let startLoc = lineAndColumn(utf16Offset: clampedStart, lineStarts: lineStarts, textLength: totalLen)
                let endOffset = max(clampedStart, clampedStart + clampedLen - 1)
                let endLoc = lineAndColumn(utf16Offset: endOffset, lineStarts: lineStarts, textLength: totalLen)
                let lineLabel = startLoc.line == endLoc.line
                    ? "L\(startLoc.line)"
                    : "L\(startLoc.line)-L\(endLoc.line)"
                let capped = selectedRaw.count > 4_000
                    ? String(selectedRaw.prefix(4_000)) + "\n…"
                    : selectedRaw
                return """
                `\(path):\(lineLabel)`
                ```\(lang)
                \(capped)
                ```
                """
            }
        }

        let totalLines = max(1, lineStarts.count)
        let cursorLoc = lineAndColumn(utf16Offset: clampedStart, lineStarts: lineStarts, textLength: totalLen)
        return "`\(path)` (line \(cursorLoc.line) of \(totalLines))"
    }

    public static func oneBasedLine(forUtf16Offset offset: Int, lineStarts: [Int]) -> Int {
        guard !lineStarts.isEmpty else { return 1 }
        var lo = 0
        var hi = lineStarts.count - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            if lineStarts[mid] <= offset {
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return max(1, hi + 1)
    }

    public static func detectLineEnding(in rawText: String, serverHint: String?) -> OrbitLineEnding {
        if let hint = serverHint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if hint == "crlf" || hint == "\r\n" { return .crlf }
            if hint == "lf" || hint == "\n" { return .lf }
        }
        return rawText.contains("\r\n") ? .crlf : .lf
    }

    public static func normalizeToLF(_ rawText: String) -> String {
        guard rawText.contains("\r") else { return rawText }
        return rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    public static func applyLineEnding(_ lfText: String, lineEnding: OrbitLineEnding) -> String {
        switch lineEnding {
        case .lf:
            return lfText
        case .crlf:
            return normalizeToLF(lfText).replacingOccurrences(of: "\n", with: "\r\n")
        }
    }

    public static func nextWordPrefix(of ghostText: String) -> String {
        guard !ghostText.isEmpty else { return "" }
        if ghostText.hasPrefix("\n") { return "\n" }
        var idx = ghostText.startIndex
        while idx < ghostText.endIndex && (ghostText[idx] == " " || ghostText[idx] == "\t") {
            idx = ghostText.index(after: idx)
        }
        if idx < ghostText.endIndex {
            let first = ghostText[idx]
            if first == "\n" {
                return String(ghostText[..<idx])
            }
            let isWordChar: (Character) -> Bool = { ch in
                ch.isLetter || ch.isNumber || ch == "_"
            }
            if isWordChar(first) {
                while idx < ghostText.endIndex && isWordChar(ghostText[idx]) {
                    idx = ghostText.index(after: idx)
                }
            } else {
                idx = ghostText.index(after: idx)
            }
        }
        return String(ghostText[..<idx])
    }

    public static func unwrapInlineAiCodeResponse(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return raw }
        let lines = trimmed
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        guard lines.count >= 2, lines.last?.trimmingCharacters(in: .whitespaces) == "```" else {
            return raw
        }
        return lines.dropFirst().dropLast().joined(separator: "\n")
    }

    public static func identifierRange(in text: NSString, around utf16Offset: Int) -> NSRange {
        let len = text.length
        guard len > 0 else { return NSRange(location: 0, length: 0) }
        let pos = min(max(0, utf16Offset), len)

        func isIdent(_ unit: unichar) -> Bool {
            (unit >= 0x30 && unit <= 0x39)
                || (unit >= 0x41 && unit <= 0x5A)
                || (unit >= 0x61 && unit <= 0x7A)
                || unit == 0x5F
                || unit == 0x24
        }

        var start = pos
        while start > 0 && isIdent(text.character(at: start - 1)) {
            start -= 1
        }
        var end = pos
        while end < len && isIdent(text.character(at: end)) {
            end += 1
        }
        return NSRange(location: start, length: max(0, end - start))
    }

    public static func classifyModality(path: String, file: FfiWorkspaceFile?) -> OrbitFileViewerModality {
        let kind = file?.contentKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let mime = file?.mimeType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let ext = OrbitPathLogic.pathExtension(path).lowercased()

        if kind == "pdf" || mime == "application/pdf" || ext == "pdf" {
            return .pdf
        }
        // Keep SVG editable/inspectable in text/SVG viewer unless server explicitly classifies binary image
        if ext == "svg" && file?.content.isEmpty == false {
            return .code
        }
        if kind == "image" || mime.hasPrefix("image/")
            || ["png", "jpg", "jpeg", "webp", "gif", "svg", "heic", "heif", "bmp", "ico", "tiff", "tif"].contains(ext) {
            return .image
        }
        if kind == "video" || mime.hasPrefix("video/")
            || ["mp4", "mov", "m4v", "webm", "mkv", "avi"].contains(ext) {
            return .video
        }
        if kind == "audio" || mime.hasPrefix("audio/")
            || ["mp3", "wav", "m4a", "aac", "ogg", "flac", "opus"].contains(ext) {
            return .audio
        }
        if kind == "binary" {
            return .binary
        }
        if ext == "md" || ext == "mdx" || ext == "markdown" {
            return .markdown
        }
        if ext == "log" || (file?.content.contains("\u{001B}[") == true) {
            return .ansiLog
        }
        return .code
    }

    public static func extractGitGutterMarkers(
        path: String,
        cwd: String? = nil,
        review: FfiGitReview?
    ) -> [Int: OrbitGutterGitMarker] {
        guard let review else { return [:] }
        guard let diffFile = review.diffFiles.first(where: {
            OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(
                requestedPath: path,
                candidatePath: $0.path,
                cwd: cwd
            )
        }) else {
            return [:]
        }

        var markers: [Int: OrbitGutterGitMarker] = [:]
        var prevWasRemoved = false
        for line in diffFile.lines {
            switch line.kind {
            case .added:
                if let newLine = line.newLine, newLine > 0 {
                    markers[Int(newLine)] = prevWasRemoved ? .modified : .added
                }
                prevWasRemoved = false
            case .removed:
                prevWasRemoved = true
            case .context, .hunkHeader, .meta:
                prevWasRemoved = false
            }
        }
        return markers
    }

    public static func formatByteCount(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
}
