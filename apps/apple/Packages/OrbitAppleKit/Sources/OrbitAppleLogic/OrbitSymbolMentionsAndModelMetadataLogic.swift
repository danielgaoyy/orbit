import Foundation

// MARK: - Symbol Mentions (`apps/desktop/src/lib/symbol-mentions.ts`)

public struct OrbitParsedSymbolMentionQuery: Equatable, Hashable, Sendable {
    public let symbolOnly: Bool
    public let query: String

    public init(symbolOnly: Bool, query: String) {
        self.symbolOnly = symbolOnly
        self.query = query
    }
}

public struct OrbitSymbolKindGlyphMeta: Equatable, Hashable, Sendable {
    public let glyph: String
    public let label: String

    public init(glyph: String, label: String) {
        self.glyph = glyph
        self.label = label
    }
}

public struct OrbitSymbolMentionTarget: Equatable, Hashable, Sendable {
    public let symbolName: String
    public let path: String
    public let startLine: Int
    public let container: String?

    public init(symbolName: String, path: String, startLine: Int, container: String? = nil) {
        self.symbolName = symbolName
        self.path = path
        self.startLine = startLine
        self.container = container
    }
}

public struct OrbitMentionCandidateItem: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { key }
    public let key: String
    public let kind: String
    public let tokenLabel: String
    public let title: String
    public let subtitle: String
    public let filePath: String
    public let score: Int

    public init(
        key: String,
        kind: String,
        tokenLabel: String,
        title: String,
        subtitle: String,
        filePath: String,
        score: Int
    ) {
        self.key = key
        self.kind = kind
        self.tokenLabel = tokenLabel
        self.title = title
        self.subtitle = subtitle
        self.filePath = filePath
        self.score = score
    }
}

public enum OrbitSymbolMentionsLogic {
    public static func parseSymbolMentionQuery(_ rawQuery: String) -> OrbitParsedSymbolMentionQuery {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        let lower = trimmed.lowercased()
        if lower.hasPrefix("sym:") {
            return OrbitParsedSymbolMentionQuery(
                symbolOnly: true,
                query: String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        if trimmed.hasPrefix("#") {
            return OrbitParsedSymbolMentionQuery(
                symbolOnly: true,
                query: String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return OrbitParsedSymbolMentionQuery(symbolOnly: false, query: trimmed)
    }

    public static func symbolKindGlyph(_ kind: String) -> OrbitSymbolKindGlyphMeta {
        switch kind.lowercased() {
        case "fn", "function":
            return OrbitSymbolKindGlyphMeta(glyph: "ƒ", label: "fn")
        case "method":
            return OrbitSymbolKindGlyphMeta(glyph: "ƒ", label: "method")
        case "struct":
            return OrbitSymbolKindGlyphMeta(glyph: "S", label: "struct")
        case "class":
            return OrbitSymbolKindGlyphMeta(glyph: "C", label: "class")
        case "enum":
            return OrbitSymbolKindGlyphMeta(glyph: "E", label: "enum")
        case "trait", "interface", "protocol":
            return OrbitSymbolKindGlyphMeta(glyph: "T", label: kind.lowercased())
        case "type":
            return OrbitSymbolKindGlyphMeta(glyph: "T", label: "type")
        case "const", "static":
            return OrbitSymbolKindGlyphMeta(glyph: "K", label: "const")
        case "module", "namespace":
            return OrbitSymbolKindGlyphMeta(glyph: "M", label: "mod")
        default:
            return OrbitSymbolKindGlyphMeta(glyph: "#", label: kind.isEmpty ? "symbol" : kind)
        }
    }

    public static func formatSymbolMentionToken(_ name: String) -> String {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .filter { !$0.isWhitespace }
        return "@\(clean)"
    }

    public static func containsInlineMentionToken(draft: String, token: String) -> Bool {
        guard !draft.isEmpty, !token.isEmpty else { return false }
        let target = OrbitInlineMentionTarget(token: token, kind: "code_symbol")
        return !OrbitInlineMentionsLogic.findSpans(in: draft, mentions: [target]).isEmpty
    }

    /// Computes a disambiguated inline symbol token:
    /// `@SymbolName` -> `@Container::SymbolName` -> `@SymbolName:L<startLine>` -> `@basename:SymbolName:L<startLine>`.
    public static func resolveDisambiguatedSymbolToken(
        target: OrbitSymbolMentionTarget,
        existingInline: [OrbitInlineMentionTarget],
        currentDraft: String
    ) -> String {
        func isSameSymbol(_ m: OrbitInlineMentionTarget) -> Bool {
            m.kind == "code_symbol"
                && m.path == target.path
                && m.symbolName == target.symbolName
                && m.startLine == target.startLine
        }

        if let existingSame = existingInline.first(where: isSameSymbol),
           containsInlineMentionToken(draft: currentDraft, token: existingSame.token)
        {
            return existingSame.token
        }

        func collides(_ candidate: String) -> Bool {
            existingInline.contains { m in
                !isSameSymbol(m)
                    && m.token == candidate
                    && containsInlineMentionToken(draft: currentDraft, token: m.token)
            }
        }

        let cleanSymbol = target.symbolName.trimmingCharacters(in: .whitespacesAndNewlines)
            .filter { !$0.isWhitespace }
        let base = "@\(cleanSymbol)"
        if !collides(base) {
            return base
        }

        if let container = target.container?.trimmingCharacters(in: .whitespacesAndNewlines)
            .filter({ !$0.isWhitespace }),
           !container.isEmpty
        {
            let qualified = "@\(container)::\(cleanSymbol)"
            if !collides(qualified) {
                return qualified
            }
        }

        let safeLine = max(1, target.startLine)
        let lineQualified = "\(base):L\(safeLine)"
        if !collides(lineQualified) {
            return lineQualified
        }

        let basename = OrbitProjectMatcher.basenameOfProjectPath(target.path)
            .filter { !$0.isWhitespace }
        return "@\(basename):\(cleanSymbol):L\(safeLine)"
    }

    public static func mergeMentionCandidates(
        baseCandidates: [OrbitMentionCandidateItem],
        symbolCandidates: [OrbitMentionCandidateItem],
        symbolOnly: Bool,
        maxTotal: Int = 16
    ) -> [OrbitMentionCandidateItem] {
        var seen = Set<String>()
        var out: [OrbitMentionCandidateItem] = []

        if symbolOnly {
            for sym in symbolCandidates {
                if out.count >= maxTotal { break }
                if seen.insert(sym.key).inserted { out.append(sym) }
            }
            return out
        }

        let maxBase = symbolCandidates.isEmpty ? maxTotal : min(8, maxTotal)
        for item in baseCandidates {
            if out.count >= maxBase { break }
            if seen.insert(item.key).inserted { out.append(item) }
        }
        for sym in symbolCandidates {
            if out.count >= maxTotal { break }
            if seen.insert(sym.key).inserted { out.append(sym) }
        }
        return out
    }

    public static func extractLineSnippet(
        fileContent: String,
        startLine: Int,
        endLine: Int,
        maxChars: Int = 6_000
    ) -> String {
        guard !fileContent.isEmpty else { return "" }
        let lines = fileContent
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        let safeStart = max(1, startLine)
        guard safeStart <= lines.count else { return "" }
        let safeEnd = min(lines.count, max(safeStart, endLine), safeStart + 180)
        var formatted: [String] = []
        var charCount = 0
        for lineNo in safeStart...safeEnd {
            let row = "\(lineNo) | \(lines[lineNo - 1])"
            if charCount + row.count + 1 > maxChars {
                if formatted.isEmpty {
                    formatted.append(String(row.prefix(max(0, maxChars))))
                }
                formatted.append("… (truncated)")
                break
            }
            formatted.append(row)
            charCount += row.count + 1
        }
        return formatted.joined(separator: "\n")
    }
}

// MARK: - Model Metadata & 3-Level Antigravity Grouping (`apps/desktop/src/lib/model-metadata.ts`)

public enum OrbitReasoningEffort: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case off
    case low
    case medium
    case high
    case xhigh
    case max
    case ultra

    public var defaultLabel: String {
        switch self {
        case .off: return "Off"
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .xhigh: return "Extra High"
        case .max: return "Max"
        case .ultra: return "Ultra"
        }
    }

    public var defaultDescription: String {
        switch self {
        case .off: return "Thinking disabled"
        case .low: return "Fast & concise"
        case .medium: return "Balanced speed & depth"
        case .high: return "Greater reasoning depth"
        case .xhigh: return "Extra deep reasoning"
        case .max: return "Maximum reasoning budget"
        case .ultra: return "Max reasoning + delegation"
        }
    }
}

public struct OrbitThinkingOptionItem: Codable, Equatable, Hashable, Sendable {
    public let effort: OrbitReasoningEffort
    public let label: String
    public let description: String

    public init(effort: OrbitReasoningEffort, label: String, description: String = "") {
        self.effort = effort
        self.label = label
        self.description = description
    }
}

public struct OrbitModelSpecItem: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let isDefault: Bool

    public init(id: String, label: String, isDefault: Bool = false) {
        self.id = id
        self.label = label
        self.isDefault = isDefault
    }
}

public struct OrbitBrowsedModelLeaf: Identifiable, Equatable, Hashable, Sendable {
    public let key: String
    public let id: String
    public let label: String
    public let description: String
    public let defaultEffort: OrbitReasoningEffort?
    public let thinkingOptions: [OrbitThinkingOptionItem]
    public let supportsFastMode: Bool

    public init(
        key: String,
        id: String,
        label: String,
        description: String = "",
        defaultEffort: OrbitReasoningEffort? = nil,
        thinkingOptions: [OrbitThinkingOptionItem] = [],
        supportsFastMode: Bool = false
    ) {
        self.key = key
        self.id = id
        self.label = label
        self.description = description
        self.defaultEffort = defaultEffort
        self.thinkingOptions = thinkingOptions
        self.supportsFastMode = supportsFastMode
    }
}

public enum OrbitBrowsedModelEntry: Equatable, Hashable, Sendable {
    case model(OrbitBrowsedModelLeaf)
    case group(key: String, label: String, children: [OrbitBrowsedModelLeaf])
}

public enum OrbitModelMetadataLogic {
    private static let agyEffortRegex = try? NSRegularExpression(
        pattern: #"^(.*)-(xhigh|ultra|medium|high|low|max)$"#,
        options: [.caseInsensitive]
    )
    private static let date8SuffixRegex = try? NSRegularExpression(pattern: #"-\d{8}$"#)
    private static let dateIsoSuffixRegex = try? NSRegularExpression(pattern: #"-\d{4}-\d{2}-\d{2}$"#)
    private static let tagSuffixRegex = try? NSRegularExpression(
        pattern: #"-(?:latest|preview(?:-[a-z0-9-]+)?|exp(?:-[a-z0-9-]+)?)$"#,
        options: [.caseInsensitive]
    )
    private static let gptRegex = try? NSRegularExpression(
        pattern: #"^gpt-(\d+(?:[.-]\d+)?)(?:-(.+))?$"#,
        options: [.caseInsensitive]
    )
    private static let oSeriesRegex = try? NSRegularExpression(
        pattern: #"^(o\d+)(?:-(.+))?$"#,
        options: [.caseInsensitive]
    )
    private static let versionDashRegex = try? NSRegularExpression(pattern: #"(\d+)-(\d+)(?=-|$)"#)
    private static let orchestratorParenRegex = try? NSRegularExpression(
        pattern: #"^orchestrator\s*\(([^)]+)\)\s*$"#,
        options: [.caseInsensitive]
    )
    private static let orchestratorIdRegex = try? NSRegularExpression(
        pattern: #"orchestrator[-_](.+)$"#,
        options: [.caseInsensitive]
    )

    public static let providerDisplayLabels: [String: String] = [
        "claude_code": "Claude Code",
        "codex": "Codex",
        "antigravity": "Antigravity",
        "opencode": "OpenCode",
        "gemini_cli": "Gemini CLI",
        "cursor_agent": "Cursor Agent",
        "copilot": "GitHub Copilot",
        "goose": "Goose",
        "pi": "Pi",
        "kimi": "Kimi CLI",
        "cline": "Cline",
        "mistral_vibe": "Mistral Vibe",
        "augment": "Augment",
        "dsh": "DeepSeek Harness",
        "acp": "ACP Agent",
    ]

    public static func formatProviderDisplayName(_ provider: String) -> String {
        if let label = providerDisplayLabels[provider] {
            return label
        }
        return provider.replacingOccurrences(of: "_", with: " ")
    }

    public static func stripAgyEffortSuffix(
        _ modelId: String
    ) -> (baseId: String, inferredEffort: OrbitReasoningEffort?) {
        let trimmed = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased() == "gpt-oss-120b-medium" {
            return (trimmed, nil)
        }
        guard let regex = agyEffortRegex else { return (trimmed, nil) }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard let match = regex.firstMatch(in: trimmed, options: [], range: range),
              let baseRange = Range(match.range(at: 1), in: trimmed),
              let effortRange = Range(match.range(at: 2), in: trimmed),
              let effort = OrbitReasoningEffort(rawValue: trimmed[effortRange].lowercased())
        else {
            return (trimmed, nil)
        }
        return (String(trimmed[baseRange]), effort)
    }

    private static func replaceRegex(_ text: String, _ regex: NSRegularExpression?, with template: String) -> String {
        guard let regex else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    private static func capitalizeFirst(_ word: String) -> String {
        guard let first = word.first else { return word }
        return String(first).uppercased() + word.dropFirst()
    }

    /// Unwrap opaque JSON `[provider, model]` tuple selectors (used by DeepSeek Harness ACP)
    /// into the human-readable `model` segment while leaving plain model slugs untouched.
    public static func unwrapModelSlugTuple(_ rawId: String) -> String {
        let trimmed = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["),
           let data = trimmed.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String],
           parsed.count == 2
        {
            let model = parsed[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !model.isEmpty {
                return model
            }
        }
        return trimmed
    }

    public static func prettifyModelSlug(_ rawId: String, provider: String? = nil) -> String {
        var cleaned = unwrapModelSlugTuple(rawId)
        cleaned = replaceRegex(cleaned, date8SuffixRegex, with: "")
        cleaned = replaceRegex(cleaned, dateIsoSuffixRegex, with: "")
        cleaned = replaceRegex(cleaned, tagSuffixRegex, with: "")

        if provider == "antigravity" {
            cleaned = stripAgyEffortSuffix(cleaned).baseId
        } else if provider == "claude_code" && cleaned.lowercased().hasPrefix("claude-") {
            cleaned = String(cleaned.dropFirst(7))
        }

        if let regex = gptRegex {
            let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            if let match = regex.firstMatch(in: cleaned, options: [], range: range),
               let verRange = Range(match.range(at: 1), in: cleaned)
            {
                let ver = cleaned[verRange].replacingOccurrences(of: "-", with: ".")
                if match.range(at: 2).location != NSNotFound,
                   let restRange = Range(match.range(at: 2), in: cleaned)
                {
                    let rest = cleaned[restRange]
                        .split(separator: "-")
                        .map { capitalizeFirst(String($0)) }
                        .joined(separator: " ")
                    return "GPT \(ver) \(rest)"
                }
                return "GPT \(ver)"
            }
        }

        if let regex = oSeriesRegex {
            let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            if let match = regex.firstMatch(in: cleaned, options: [], range: range),
               let baseRange = Range(match.range(at: 1), in: cleaned)
            {
                let base = cleaned[baseRange].lowercased()
                if match.range(at: 2).location != NSNotFound,
                   let restRange = Range(match.range(at: 2), in: cleaned)
                {
                    let rest = cleaned[restRange]
                        .split(separator: "-")
                        .map { capitalizeFirst(String($0)) }
                        .joined(separator: " ")
                    return "\(base) \(rest)"
                }
                return base
            }
        }

        cleaned = replaceRegex(cleaned, versionDashRegex, with: "$1.$2")
        return cleaned
            .split(separator: "-")
            .map { sub -> String in
                let word = String(sub)
                if let first = word.first, first.isASCII && first.isNumber {
                    return word
                }
                return capitalizeFirst(word)
            }
            .joined(separator: " ")
    }

    public static func resolveActiveModelSpec(
        provider: String,
        models: [OrbitModelSpecItem],
        rawModelId: String?
    ) -> OrbitModelSpecItem? {
        guard !models.isEmpty else { return nil }
        guard let rawModelId, !rawModelId.isEmpty else {
            return models.first(where: \.isDefault) ?? models.first
        }
        let lowered = rawModelId.lowercased()
        if let exact = models.first(where: { $0.id.lowercased() == lowered }) {
            return exact
        }
        if provider == "antigravity" {
            let stripped = stripAgyEffortSuffix(rawModelId).baseId.lowercased()
            if let byBase = models.first(where: { $0.id.lowercased() == stripped }) {
                return byBase
            }
        }
        if provider == "dsh" {
            if let byTuple = models.first(where: { spec in
                let trimmed = spec.id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("["),
                      let data = trimmed.data(using: .utf8),
                      let parsed = try? JSONSerialization.jsonObject(with: data) as? [String],
                      parsed.count == 2
                else {
                    return false
                }
                let prov = parsed[0].lowercased()
                let mod = parsed[1].lowercased()
                return mod == lowered || "\(prov)/\(mod)" == lowered || "\(prov):\(mod)" == lowered
            }) {
                return byTuple
            }
        }
        if provider == "claude_code" {
            if let byFamily = models.first(where: { $0.id.lowercased().contains("-\(lowered)-") }) {
                return byFamily
            }
        }
        return nil
    }

    public static func isAntigravityOrchestratorModel(modelId: String, label: String = "") -> Bool {
        let idLower = modelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if idLower.contains("orchestrator") { return true }
        let labelTrimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if let regex = orchestratorParenRegex {
            let range = NSRange(labelTrimmed.startIndex..<labelTrimmed.endIndex, in: labelTrimmed)
            if regex.firstMatch(in: labelTrimmed, options: [], range: range) != nil {
                return true
            }
        }
        return false
    }

    private static func resolveOrchestratorSubModelLabel(
        _ leaf: OrbitBrowsedModelLeaf,
        siblings: [OrbitBrowsedModelLeaf]
    ) -> String {
        var token = ""
        let trimmedLabel = leaf.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if let regex = orchestratorParenRegex {
            let range = NSRange(trimmedLabel.startIndex..<trimmedLabel.endIndex, in: trimmedLabel)
            if let match = regex.firstMatch(in: trimmedLabel, options: [], range: range),
               let tokenRange = Range(match.range(at: 1), in: trimmedLabel)
            {
                token = trimmedLabel[tokenRange].trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if token.isEmpty {
            let trimmedId = leaf.id.trimmingCharacters(in: .whitespacesAndNewlines)
            if let regex = orchestratorIdRegex {
                let range = NSRange(trimmedId.startIndex..<trimmedId.endIndex, in: trimmedId)
                if let match = regex.firstMatch(in: trimmedId, options: [], range: range),
                   let tokenRange = Range(match.range(at: 1), in: trimmedId)
                {
                    token = trimmedId[tokenRange]
                        .replacingOccurrences(of: "-", with: " ")
                        .replacingOccurrences(of: "_", with: " ")
                        .split(whereSeparator: { $0.isWhitespace })
                        .joined(separator: " ")
                }
            }
        }
        if token.isEmpty { return leaf.label }
        let tokenLower = token.lowercased()
        if let sibling = siblings.first(where: { m in
            let ml = m.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return ml == tokenLower
                || ml.hasSuffix(" \(tokenLower)")
                || m.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasSuffix("-\(tokenLower)")
        }) {
            return sibling.label
        }
        return token
    }

    /// 3-level Antigravity orchestrator grouping mirroring `model-metadata.ts:groupAntigravityOrchestratorModels`.
    public static func groupAntigravityOrchestratorModels(
        provider: String,
        leaves: [OrbitBrowsedModelLeaf]
    ) -> [OrbitBrowsedModelEntry] {
        guard provider == "antigravity" else {
            return leaves.map { .model($0) }
        }
        let orchestrators = leaves.filter { isAntigravityOrchestratorModel(modelId: $0.id, label: $0.label) }
        guard orchestrators.count >= 2 else {
            return leaves.map { .model($0) }
        }

        let siblings = leaves.filter { !isAntigravityOrchestratorModel(modelId: $0.id, label: $0.label) }
        let groupedChildren = orchestrators.map { leaf in
            OrbitBrowsedModelLeaf(
                key: leaf.key,
                id: leaf.id,
                label: resolveOrchestratorSubModelLabel(leaf, siblings: siblings),
                description: leaf.description,
                defaultEffort: leaf.defaultEffort,
                thinkingOptions: leaf.thinkingOptions,
                supportsFastMode: leaf.supportsFastMode
            )
        }

        var result: [OrbitBrowsedModelEntry] = []
        var insertedGroup = false
        for leaf in leaves {
            if isAntigravityOrchestratorModel(modelId: leaf.id, label: leaf.label) {
                if !insertedGroup {
                    insertedGroup = true
                    result.append(.group(key: "group:orchestrator", label: "Orchestrator", children: groupedChildren))
                }
                continue
            }
            result.append(.model(leaf))
        }
        return result
    }

    public static func estimateContextWindowLabel(provider: String, modelId: String?) -> String? {
        if provider == "acp" { return nil }
        let m = (modelId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let is1m = m.contains("1m") || m.contains("[1m]")
        if m.contains("opus") || m.contains("sonnet") { return is1m ? "1M" : "200K" }
        if m.contains("haiku") { return "200K" }
        if m.contains("gpt-5") && (m.contains("mini") || m.contains("nano")) { return "400K" }
        if m.contains("gpt-5") || m.contains("codex") { return "272K" }
        if m.contains("o4-mini") || m.contains("o3") { return "200K" }
        if m.contains("gpt-4.1") { return "1M" }
        if m.contains("gpt-4o") { return "128K" }
        if m.contains("gemini") { return "1M" }
        if m.contains("deepseek") {
            return (m.contains("v4") || m.contains("1214")) ? "1M" : "128K"
        }
        if m.contains("kimi") || m.contains("moonshot") || m.contains("qwen") { return "256K" }

        switch provider {
        case "claude_code": return "200K"
        case "codex": return "272K"
        case "antigravity", "gemini_cli", "dsh": return "1M"
        case "kimi": return "256K"
        default: return nil
        }
    }
}
