import Foundation

// MARK: - Subagent Tree Ordering, Lineages, CJK-Safe Matcher & Plan Notice/Title Helpers

public struct OrbitSubagentLineageStep: Codable, Equatable, Hashable, Sendable {
    public let hostId: String
    public let hostName: String
    public let agentId: String
    public let title: String

    public init(hostId: String, hostName: String, agentId: String, title: String) {
        self.hostId = hostId
        self.hostName = hostName
        self.agentId = agentId
        self.title = title
    }
}

public enum OrbitSubagentStatusKind: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case awaitingPermission = "awaiting_permission"
    case running
    case failed
    case canceled
    case completed

    public var sortPriority: Int {
        switch self {
        case .awaitingPermission: return 0
        case .running: return 1
        case .failed, .canceled, .completed: return 2
        }
    }

    public var isActive: Bool {
        self == .running || self == .awaitingPermission
    }
}

public struct OrbitSubagentTreeNode: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { key }
    public let key: String
    public let callId: String
    public let title: String
    public let status: OrbitSubagentStatusKind
    public let childHostId: String
    public let childAgentId: String?
    public let parentHostId: String?
    public let parentAgentId: String?
    public let depth: Int
    public let sortOrder: Int64
    public let lineage: [OrbitSubagentLineageStep]

    public init(
        key: String,
        callId: String,
        title: String,
        status: OrbitSubagentStatusKind,
        childHostId: String,
        childAgentId: String? = nil,
        parentHostId: String? = nil,
        parentAgentId: String? = nil,
        depth: Int = 1,
        sortOrder: Int64 = 0,
        lineage: [OrbitSubagentLineageStep] = []
    ) {
        self.key = key
        self.callId = callId
        self.title = title
        self.status = status
        self.childHostId = childHostId
        self.childAgentId = childAgentId
        self.parentHostId = parentHostId
        self.parentAgentId = parentAgentId
        self.depth = max(1, min(OrbitSubagentTreeLogic.maxLineageDepth, depth))
        self.sortOrder = sortOrder
        self.lineage = lineage
    }
}

public struct OrbitSubagentAgentLink: Equatable, Hashable, Sendable {
    public let hostId: String
    public let agentId: String
    public let title: String
    public let parentHostId: String?
    public let parentAgentId: String?

    public init(
        hostId: String,
        agentId: String,
        title: String,
        parentHostId: String? = nil,
        parentAgentId: String? = nil
    ) {
        self.hostId = hostId
        self.agentId = agentId
        self.title = title
        self.parentHostId = parentHostId
        self.parentAgentId = parentAgentId
    }
}

public enum OrbitSubagentTextSegment: Equatable, Hashable, Sendable {
    case text(String)
    case subagent(text: String, node: OrbitSubagentTreeNode)
}

/// Compiled CJK-safe longest-first subagent name matcher (`subagents.ts:1391-1473`).
/// Precompiles its immutable `NSRegularExpression` once at initialization so inline Markdown span
/// rendering never recompiles ICU regexes on `@MainActor`.
public struct OrbitSubagentNameMatcher: @unchecked Sendable {
    private let byLower: [String: OrbitSubagentTreeNode]
    private let compiledRegex: NSRegularExpression?
    public let signature: Int

    fileprivate init(byLower: [String: OrbitSubagentTreeNode], pattern: String) {
        self.byLower = byLower
        self.compiledRegex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        var hasher = Hasher()
        hasher.combine(pattern)
        hasher.combine(byLower.count)
        self.signature = hasher.finalize()
    }

    public func matchExact(_ raw: String) -> OrbitSubagentTreeNode? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasPrefix("@") {
            trimmed.removeFirst()
        }
        let lower = trimmed.lowercased()
        guard !lower.isEmpty else { return nil }
        return byLower[lower]
    }

    private static func isAsciiWordUnit(_ unit: UInt16?) -> Bool {
        guard let u = unit else { return false }
        return (u >= 65 && u <= 90)
            || (u >= 97 && u <= 122)
            || (u >= 48 && u <= 57)
            || u == 95 // _
    }

    public func splitText(_ text: String) -> [OrbitSubagentTextSegment] {
        guard !text.isEmpty, let regex = compiledRegex else { return [.text(text)] }
        let fullNsRange = NSRange(location: 0, length: (text as NSString).length)
        let matches = regex.matches(in: text, options: [], range: fullNsRange)
        guard !matches.isEmpty else { return [.text(text)] }

        let units = Array(text.utf16)
        let utf16 = text.utf16
        func sliceUtf16(_ start: Int, _ end: Int) -> String {
            let s = utf16.index(utf16.startIndex, offsetBy: max(0, min(units.count, start)))
            let e = utf16.index(utf16.startIndex, offsetBy: max(0, min(units.count, end)))
            return String(utf16[s..<e]) ?? ""
        }

        var out: [OrbitSubagentTextSegment] = []
        var cursor = 0

        for match in matches {
            let start = match.range.location
            let end = start + match.range.length
            guard start >= cursor, start < end, end <= units.count else { continue }

            let firstUnit = units[start]
            let lastUnit = units[end - 1]
            let prevUnit: UInt16? = start > 0 ? units[start - 1] : nil
            let nextUnit: UInt16? = end < units.count ? units[end] : nil
            let afterNextUnit: UInt16? = end + 1 < units.count ? units[end + 1] : nil

            if Self.isAsciiWordUnit(firstUnit)
                && (Self.isAsciiWordUnit(prevUnit) || prevUnit == 47 || prevUnit == 45 || prevUnit == 46)
            {
                continue
            }
            if Self.isAsciiWordUnit(lastUnit)
                && (Self.isAsciiWordUnit(nextUnit)
                    || nextUnit == 47
                    || nextUnit == 45
                    || (nextUnit == 46 && Self.isAsciiWordUnit(afterNextUnit)))
            {
                continue
            }

            let matchedText = sliceUtf16(start, end)
            guard let node = byLower[matchedText.lowercased()] else { continue }

            if start > cursor {
                out.append(.text(sliceUtf16(cursor, start)))
            }
            out.append(.subagent(text: matchedText, node: node))
            cursor = end
        }

        if out.isEmpty {
            return [.text(text)]
        }
        if cursor < units.count {
            out.append(.text(sliceUtf16(cursor, units.count)))
        }
        return out
    }
}

public enum OrbitSubagentTreeLogic {
    public static let maxLineageDepth = 8

    public static let genericSubagentTitles: Set<String> = [
        "subagent", "agent", "research", "self", "task",
        "worker", "assistant", "default", "helper", "peer",
    ]

    private static let genericPlanTitles: Set<String> = [
        "exitplanmode",
        "exit_plan_mode",
        "plan approval",
        "review implementation plan",
        "approve tool execution",
    ]

    private static let planNoticeRegex = try? NSRegularExpression(pattern: #"^Plan:\n\[[x~ !-]\] "#)

    /// Deterministic depth-8 cycle-safe DFS pre-order tree ordering (`subagents.ts:779-829`).
    public static func orderSubagentTree(_ items: [OrbitSubagentTreeNode]) -> [OrbitSubagentTreeNode] {
        func compareNodes(_ a: OrbitSubagentTreeNode, _ b: OrbitSubagentTreeNode) -> Bool {
            if a.status.sortPriority != b.status.sortPriority {
                return a.status.sortPriority < b.status.sortPriority
            }
            if a.sortOrder != b.sortOrder {
                return a.sortOrder > b.sortOrder
            }
            return a.key < b.key
        }

        let hasNested = items.contains { $0.depth > 1 }
        if !hasNested {
            return items.sorted(by: compareNodes)
        }

        let knownNodeIds = Set(items.compactMap(\.childAgentId))
        var grouped: [String: [OrbitSubagentTreeNode]] = [:]
        var roots: [OrbitSubagentTreeNode] = []

        for item in items {
            if item.depth > 1, let pId = item.parentAgentId, knownNodeIds.contains(pId) {
                grouped[pId, default: []].append(item)
            } else {
                roots.append(item)
            }
        }

        roots.sort(by: compareNodes)
        for key in grouped.keys {
            grouped[key]?.sort(by: compareNodes)
        }

        var ordered: [OrbitSubagentTreeNode] = []
        ordered.reserveCapacity(items.count)
        var emitted = Set<String>()

        func emitSubtree(_ item: OrbitSubagentTreeNode, depth: Int) {
            guard depth <= maxLineageDepth else { return }
            guard emitted.insert(item.key).inserted else { return }
            ordered.append(item)
            if let childId = item.childAgentId, let children = grouped[childId] {
                for child in children {
                    emitSubtree(child, depth: depth + 1)
                }
            }
        }

        for root in roots {
            emitSubtree(root, depth: 1)
        }
        for item in items where !emitted.contains(item.key) {
            ordered.append(item)
        }
        return ordered
    }

    /// Cycle-safe depth-bounded (`<= 8`) ancestor breadcrumb chain (`Root -> ... -> Current`).
    public static func resolveAncestorLineage(
        hostId: String,
        agentId: String,
        agents: [OrbitSubagentAgentLink],
        hostNames: [String: String] = [:]
    ) -> [OrbitSubagentLineageStep] {
        guard !hostId.isEmpty, !agentId.isEmpty else { return [] }

        var byComposite: [String: OrbitSubagentAgentLink] = [:]
        var byAgentId: [String: OrbitSubagentAgentLink] = [:]
        for ag in agents {
            byComposite["\(ag.hostId)::\(ag.agentId)"] = ag
            if byAgentId[ag.agentId] == nil {
                byAgentId[ag.agentId] = ag
            }
        }

        var chain: [OrbitSubagentLineageStep] = []
        var visited = Set<String>()
        var curHostId = hostId
        var curAgentId = agentId

        for _ in 0...maxLineageDepth {
            let key = "\(curHostId)::\(curAgentId)"
            guard visited.insert(key).inserted else { break }
            guard let found = byComposite[key] ?? byAgentId[curAgentId] else { break }

            chain.append(
                OrbitSubagentLineageStep(
                    hostId: found.hostId,
                    hostName: hostNames[found.hostId] ?? found.hostId,
                    agentId: found.agentId,
                    title: found.title.isEmpty ? found.agentId : found.title
                )
            )
            guard let nextParentId = found.parentAgentId, !nextParentId.isEmpty else { break }
            curHostId = (found.parentHostId?.isEmpty == false ? found.parentHostId : nil) ?? found.hostId
            curAgentId = nextParentId
        }

        return chain.reversed()
    }

    public static func buildSubagentNameMatcher(
        subagents: [OrbitSubagentTreeNode]
    ) -> OrbitSubagentNameMatcher? {
        guard !subagents.isEmpty else { return nil }
        var byLower: [String: OrbitSubagentTreeNode] = [:]
        for sa in subagents {
            let trimmed = sa.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 3 else { continue }
            let lower = trimmed.lowercased()
            guard !genericSubagentTitles.contains(lower) else { continue }
            if byLower[lower] == nil {
                byLower[lower] = sa
            }
        }
        guard !byLower.isEmpty else { return nil }

        let entries = byLower.keys.sorted { $0.utf16.count > $1.utf16.count }
        let pattern = entries.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        return OrbitSubagentNameMatcher(byLower: byLower, pattern: pattern)
    }

    /// Scheme B rule distinguishing delegated prompts from ordinary human prompts (`subagents-track.tsx:429-437`).
    public static func shouldRenderUserPromptAsDelegatedDirective(
        isProviderSubagent: Bool,
        turnIndex: Int,
        hasParentAgent: Bool,
        badgeCount: Int
    ) -> Bool {
        if isProviderSubagent { return true }
        return turnIndex == 0 && hasParentAgent && badgeCount == 0
    }

    /// Matches redundant `Plan:\n[x] ...` notices suppressed when structured plan steps exist.
    public static func isPlanNoticeMessage(_ message: String) -> Bool {
        guard let regex = planNoticeRegex, !message.isEmpty else { return false }
        let range = NSRange(message.startIndex..<message.endIndex, in: message)
        return regex.firstMatch(in: message, options: [], range: range) != nil
    }

    /// Filters out redundant plan notice segments when structured plan steps are active (`stage-turn-card.tsx:80-88`).
    public static func filterPlanNoticeSegments<T>(
        _ segments: [T],
        hasPlanSteps: Bool,
        noticeMessage: (T) -> String?
    ) -> [T] {
        guard hasPlanSteps else { return segments }
        return segments.filter { seg in
            guard let msg = noticeMessage(seg) else { return true }
            return !isPlanNoticeMessage(msg)
        }
    }

    /// Resolves a clean plan review header title, skipping generic ExitPlanMode boilerplate (`plan-review-card-model.ts:95-110`).
    public static func resolvePlanReviewHeaderTitle(
        planTitle: String?,
        title: String?,
        fallbackTitle: String
    ) -> String {
        for raw in [planTitle, title] {
            let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            if genericPlanTitles.contains(lower) || lower.hasPrefix("claude wants to use exitplanmode") {
                continue
            }
            return trimmed
        }
        return fallbackTitle
    }
}
