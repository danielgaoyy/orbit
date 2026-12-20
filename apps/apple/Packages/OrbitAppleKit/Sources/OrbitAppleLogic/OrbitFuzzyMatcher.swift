import Foundation

// MARK: - Fuzzy Matching (DP Subsequence Alignment + Highlight Segments)

public struct OrbitFuzzyMatchResult: Equatable, Hashable, Sendable {
    public let score: Int
    /// Sorted unique UTF-16 code unit indices into the matched target string.
    public let indices: [Int]

    public init(score: Int, indices: [Int]) {
        self.score = score
        self.indices = indices
    }
}

public struct OrbitHighlightSegment: Equatable, Hashable, Sendable {
    public let text: String
    public let matched: Bool

    public init(text: String, matched: Bool) {
        self.text = text
        self.matched = matched
    }
}

public enum OrbitFuzzyMatcher {
    public static let paletteRecentsStorageKey = "orbit:palette_recents_v1"
    public static let defaultMaxPaletteRecents = 24

    // Integer scoring weights tuned for Raycast/Linear-style precision across Latin & CJK.
    private static let scoreMatch = 32
    private static let bonusExact = 200
    private static let bonusPrefixRun = 44
    private static let bonusContiguous = 32
    private static let bonusStart = 48
    private static let bonusPathBoundary = 46
    private static let bonusWordBoundary = 40
    private static let bonusCamel = 36
    private static let bonusDigitBoundary = 18
    private static let bonusConsecutive = 44
    private static let bonusCaseMatch = 2
    private static let bonusTokenOrder = 24
    private static let bonusMultiSubstring = 40
    private static let penaltyGapStart = 14
    private static let penaltyGapExt = 3
    private static let penaltyLeadingMax = 24
    private static let penaltyUnmatchedMax = 80
    private static let maxDpTargetLength = 512
    private static let maxDpQueryLength = 128
    private static let negInf = -1_000_000_000

    private static let typographicSeparators: Set<UInt16> = [
        0x00B7, // ·
        0x2014, // —
        0x2013, // –
        0xFF1A, // ：
        0x3001, // 、
        0xFF0C, // ，
        0x3002, // 。
        0xFF08, // （
        0xFF09, // ）
        0x300C, // 「
        0x300D, // 」
        0x300E, // 『
        0x300F, // 』
        0x3010, // 【
        0x3011, // 】
        0x30FB, // ・
    ]

    private static func isPathSeparator(_ code: UInt16) -> Bool {
        code == 47 /* / */ || code == 92 /* \ */
    }

    private static func isWordSeparator(_ code: UInt16) -> Bool {
        switch code {
        case 32, 9, 45, 95, 46, 58, 40, 41, 91, 93, 123, 125, 44, 59:
            return true
        default:
            return typographicSeparators.contains(code)
        }
    }

    private static func isAsciiLower(_ code: UInt16) -> Bool {
        code >= 97 && code <= 122
    }

    private static func isAsciiUpper(_ code: UInt16) -> Bool {
        code >= 65 && code <= 90
    }

    private static func isAsciiDigit(_ code: UInt16) -> Bool {
        code >= 48 && code <= 57
    }

    private static func isAsciiLetter(_ code: UInt16) -> Bool {
        isAsciiLower(code) || isAsciiUpper(code)
    }

    /// Lowercase a single UTF-16 code unit into a single UTF-16 code unit so indices remain
    /// 1:1 aligned with original UTF-16 offsets (mirroring `fuzzy-match.ts:lowerCharAt`).
    private static func lowerCodeUnit(_ code: UInt16) -> UInt16 {
        if code >= 65 && code <= 90 {
            return code + 32
        }
        if code < 128 {
            return code
        }
        if let scalar = Unicode.Scalar(code) {
            let lowered = String(scalar).lowercased()
            if let first = lowered.utf16.first {
                return first
            }
        }
        return code
    }

    private static func computeBoundaryBonus(_ targetUnits: [UInt16], at j: Int) -> Int {
        if j == 0 { return bonusStart }
        let prevCode = targetUnits[j - 1]
        if isPathSeparator(prevCode) { return bonusPathBoundary }
        if isWordSeparator(prevCode) { return bonusWordBoundary }

        let currCode = targetUnits[j]
        if isAsciiLower(prevCode) && isAsciiUpper(currCode) {
            return bonusCamel
        }
        if (isAsciiLetter(prevCode) && isAsciiDigit(currCode))
            || (isAsciiDigit(prevCode) && isAsciiLetter(currCode))
        {
            return bonusDigitBoundary
        }
        return 0
    }

    private static func scoreSingleToken(_ tokenUnits: [UInt16], targetUnits: [UInt16]) -> OrbitFuzzyMatchResult? {
        let m = tokenUnits.count
        let n = targetUnits.count
        if m == 0 { return OrbitFuzzyMatchResult(score: 0, indices: []) }
        if n == 0 || m > n { return nil }

        var qLower = [UInt16](repeating: 0, count: m)
        for i in 0..<m {
            qLower[i] = lowerCodeUnit(tokenUnits[i])
        }

        // Fast O(n) subsequence pre-check + capture lowercase code units & greedy fallback indices.
        var tLower = [UInt16](repeating: 0, count: n)
        var firstPassIndices: [Int] = []
        firstPassIndices.reserveCapacity(m)
        var qi = 0
        for j in 0..<n {
            let lc = lowerCodeUnit(targetUnits[j])
            tLower[j] = lc
            if qi < m && lc == qLower[qi] {
                firstPassIndices.append(j)
                qi += 1
            }
        }
        if qi < m { return nil }

        // Bounded greedy fallback for extraordinarily long strings (> 512 target or > 128 query UTF-16 code units).
        if n > maxDpTargetLength || m > maxDpQueryLength {
            return finalizeSingleTokenScore(
                tokenUnits: tokenUnits,
                targetUnits: targetUnits,
                qLower: qLower,
                tLower: tLower,
                indices: firstPassIndices
            )
        }

        var boundaries = [Int](repeating: 0, count: n)
        for j in 0..<n {
            boundaries[j] = computeBoundaryBonus(targetUnits, at: j)
        }

        // O(m * n) dynamic programming for globally optimal subsequence alignment.
        var prevRow = [Int](repeating: negInf, count: n)
        var currRow = [Int](repeating: negInf, count: n)
        var parent = [Int](repeating: -1, count: m * n)

        let q0 = qLower[0]
        let q0Raw = tokenUnits[0]
        for j in 0..<n {
            if tLower[j] == q0 {
                let caseBonus = targetUnits[j] == q0Raw ? bonusCaseMatch : 0
                prevRow[j] = scoreMatch + boundaries[j] + caseBonus - min(j, penaltyLeadingMax)
            } else {
                prevRow[j] = negInf
            }
        }

        if m > 1 {
            for i in 1..<m {
                let qiLower = qLower[i]
                let qiRaw = tokenUnits[i]
                let rowOffset = i * n

                var bestGapScore = negInf
                var bestGapIdx = -1

                for j in 0..<n {
                    if bestGapIdx != -1 {
                        bestGapScore -= penaltyGapExt
                    }

                    if j >= 2 && prevRow[j - 2] > negInf / 2 {
                        let freshGap = prevRow[j - 2] - penaltyGapStart
                        if freshGap > bestGapScore {
                            bestGapScore = freshGap
                            bestGapIdx = j - 2
                        }
                    }

                    if j < i || tLower[j] != qiLower {
                        currRow[j] = negInf
                        continue
                    }

                    var bestPrev = bestGapScore
                    var bestK = bestGapIdx

                    if j >= 1 && prevRow[j - 1] > negInf / 2 {
                        let consecScore = prevRow[j - 1] + bonusConsecutive
                        if consecScore >= bestPrev {
                            bestPrev = consecScore
                            bestK = j - 1
                        }
                    }

                    if bestK == -1 {
                        currRow[j] = negInf
                        continue
                    }

                    let caseBonus = targetUnits[j] == qiRaw ? bonusCaseMatch : 0
                    currRow[j] = bestPrev + scoreMatch + boundaries[j] + caseBonus
                    parent[rowOffset + j] = bestK
                }

                swap(&prevRow, &currRow)
            }
        }

        var bestEndJ = -1
        var bestDpScore = negInf
        for j in (m - 1)..<n {
            if prevRow[j] > bestDpScore {
                bestDpScore = prevRow[j]
                bestEndJ = j
            }
        }
        if bestEndJ == -1 { return nil }

        var indices = [Int](repeating: 0, count: m)
        var curJ = bestEndJ
        for i in stride(from: m - 1, through: 0, by: -1) {
            indices[i] = curJ
            curJ = parent[i * n + curJ]
        }

        var totalScore = bestDpScore
        let span = indices[m - 1] - indices[0] + 1
        let isContiguous = span == m

        if m >= 2 && isContiguous {
            totalScore += bonusContiguous
        }
        if isContiguous && indices[0] == 0 {
            totalScore += bonusPrefixRun
            if m == n {
                totalScore += bonusExact
            }
        }

        totalScore -= min(n - m, penaltyUnmatchedMax)
        return OrbitFuzzyMatchResult(score: totalScore, indices: indices)
    }

    private static func finalizeSingleTokenScore(
        tokenUnits: [UInt16],
        targetUnits: [UInt16],
        qLower: [UInt16],
        tLower: [UInt16],
        indices: [Int]
    ) -> OrbitFuzzyMatchResult {
        let m = tokenUnits.count
        let n = targetUnits.count
        var score = -min(indices[0], penaltyLeadingMax)

        for i in 0..<m {
            let j = indices[i]
            score += scoreMatch + computeBoundaryBonus(targetUnits, at: j)
            if targetUnits[j] == tokenUnits[i] {
                score += bonusCaseMatch
            }
            if i > 0 {
                let gap = j - indices[i - 1] - 1
                if gap == 0 {
                    score += bonusConsecutive
                } else {
                    score -= penaltyGapStart + (gap - 1) * penaltyGapExt
                }
            }
        }

        let isContiguous = indices[m - 1] - indices[0] + 1 == m
        if m >= 2 && isContiguous {
            score += bonusContiguous
        }
        if isContiguous && indices[0] == 0 {
            score += bonusPrefixRun
            if m == n && qLower == tLower {
                score += bonusExact
            }
        }
        score -= min(n - m, penaltyUnmatchedMax)
        return OrbitFuzzyMatchResult(score: score, indices: indices)
    }

    /// Pure zero-dependency fuzzy scorer supporting Latin, camelCase/word/path boundaries,
    /// multi-token queries, and CJK characters.
    public static func fuzzyMatch(query: String, target: String) -> OrbitFuzzyMatchResult? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return OrbitFuzzyMatchResult(score: 0, indices: [])
        }
        let targetUnits = Array(target.utf16)
        if targetUnits.isEmpty {
            return nil
        }

        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if tokens.count == 1, let only = tokens.first {
            return scoreSingleToken(Array(only.utf16), targetUnits: targetUnits)
        }

        var totalScore = 0
        var indexSet = Set<Int>()
        var prevLastIdx = -1
        var allInOrder = true

        for tok in tokens {
            guard let res = scoreSingleToken(Array(tok.utf16), targetUnits: targetUnits) else {
                return nil
            }
            totalScore += res.score
            if let firstIdx = res.indices.first, let lastIdx = res.indices.last {
                if prevLastIdx >= 0 && firstIdx <= prevLastIdx {
                    allInOrder = false
                }
                prevLastIdx = lastIdx
                for idx in res.indices {
                    indexSet.insert(idx)
                }
            }
        }

        if allInOrder {
            totalScore += bonusTokenOrder * (tokens.count - 1)
        }

        let rawLower = trimmed.lowercased()
        let targetLower = target.lowercased()
        let trimmedUnits = Array(trimmed.utf16)
        let rawLowerUnits = Array(rawLower.utf16)
        let targetLowerUnits = Array(targetLower.utf16)

        if targetLowerUnits.count == targetUnits.count,
           rawLowerUnits.count == trimmedUnits.count,
           let directIdx = firstSubarrayIndex(of: rawLowerUnits, in: targetLowerUnits)
        {
            totalScore += bonusMultiSubstring
            if directIdx == 0 {
                totalScore += bonusPrefixRun
                if trimmedUnits.count == targetUnits.count {
                    totalScore += bonusExact
                }
            }
            var directIndices: [Int] = []
            directIndices.reserveCapacity(trimmedUnits.count)
            for i in 0..<trimmedUnits.count {
                let unit = trimmedUnits[i]
                let isSpace = Unicode.Scalar(unit).map { CharacterSet.whitespacesAndNewlines.contains($0) } ?? false
                if !isSpace {
                    directIndices.append(directIdx + i)
                }
            }
            return OrbitFuzzyMatchResult(score: totalScore, indices: directIndices)
        }

        let mergedIndices = indexSet.sorted()
        return OrbitFuzzyMatchResult(score: totalScore, indices: mergedIndices)
    }

    private static func firstSubarrayIndex(of needle: [UInt16], in haystack: [UInt16]) -> Int? {
        guard !needle.isEmpty, needle.count <= haystack.count else { return nil }
        let limit = haystack.count - needle.count
        for start in 0...limit {
            var matched = true
            for offset in 0..<needle.count {
                if haystack[start + offset] != needle[offset] {
                    matched = false
                    break
                }
            }
            if matched { return start }
        }
        return nil
    }

    /// Splits `text` into contiguous matched / unmatched segments using UTF-16 offsets.
    public static func splitHighlightSegments(_ text: String, indices: [Int]?) -> [OrbitHighlightSegment] {
        guard !text.isEmpty else { return [] }
        guard let indices, !indices.isEmpty else {
            return [OrbitHighlightSegment(text: text, matched: false)]
        }

        let units = Array(text.utf16)
        let length = units.count

        // Snap every matched UTF-16 offset onto whole UTF-16 surrogate pairs so slicing never
        // splits a non-BMP emoji and loses characters.
        var matchedMask = Array(repeating: false, count: length)
        for rawIdx in indices where rawIdx >= 0 && rawIdx < length {
            matchedMask[rawIdx] = true
            let u = units[rawIdx]
            if (0xD800...0xDBFF).contains(u), rawIdx + 1 < length, (0xDC00...0xDFFF).contains(units[rawIdx + 1]) {
                matchedMask[rawIdx + 1] = true
            } else if (0xDC00...0xDFFF).contains(u), rawIdx > 0, (0xD800...0xDBFF).contains(units[rawIdx - 1]) {
                matchedMask[rawIdx - 1] = true
            }
        }

        var segments: [OrbitHighlightSegment] = []
        var cursor = 0
        while cursor < length {
            let isMatched = matchedMask[cursor]
            var end = cursor + 1
            while end < length && matchedMask[end] == isMatched {
                end += 1
            }
            let chunk = String(decoding: units[cursor..<end], as: UTF16.self)
            if !chunk.isEmpty {
                segments.append(OrbitHighlightSegment(text: chunk, matched: isMatched))
            }
            cursor = end
        }
        return segments
    }

    /// Records an executed palette item ID at the front of the LRU recents list.
    public static func recordPaletteRecent(
        id: String,
        existing: [String],
        maxEntries: Int = defaultMaxPaletteRecents
    ) -> [String] {
        let cleanId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty, maxEntries > 0 else { return existing }
        var next = [cleanId]
        next.reserveCapacity(min(existing.count + 1, maxEntries))
        for entry in existing where entry != cleanId {
            if next.count >= maxEntries { break }
            next.append(entry)
        }
        return next
    }

    /// Subtle decaying recency boost for recently executed palette entries.
    public static func paletteRecencyBonus(
        id: String,
        recents: [String],
        maxBonus: Int = 28
    ) -> Int {
        guard !id.isEmpty, !recents.isEmpty, maxBonus > 0 else { return 0 }
        guard let idx = recents.firstIndex(of: id) else { return 0 }
        if recents.count == 1 { return maxBonus }
        let denom = Double(max(recents.count, defaultMaxPaletteRecents))
        let ratio = 1.0 - (Double(idx) / denom)
        return max(2, Int((Double(maxBonus) * ratio).rounded()))
    }
}

// MARK: - Project Scoring & Ranking (`apps/desktop/src/lib/projects.ts`)

public protocol OrbitFilterableProject: Sendable {
    var name: String { get }
    var path: String { get }
}

public struct OrbitProjectDescriptor: OrbitFilterableProject, Equatable, Hashable, Sendable {
    public let name: String
    public let path: String

    public init(name: String, path: String) {
        self.name = name
        self.path = path
    }
}

public enum OrbitProjectMatcher {
    private static func stripWindowsVerbatimPrefix(_ rawPath: String) -> String {
        if rawPath.hasPrefix(#"\\?\UNC\"#) || rawPath.hasPrefix("//?/UNC/") {
            return #"\\"# + rawPath.dropFirst(8)
        }
        if rawPath.hasPrefix(#"\\?\"#) || rawPath.hasPrefix("//?/") {
            return String(rawPath.dropFirst(4))
        }
        return rawPath
    }

    private static func isWindowsDriveOnly(_ value: String) -> Bool {
        let chars = Array(value)
        guard chars.count >= 2, chars[0].isASCII, chars[0].isLetter, chars[1] == ":" else {
            return false
        }
        return chars.dropFirst(2).allSatisfy { $0 == "/" || $0 == "\\" }
    }

    private static func hasWindowsDrivePrefix(_ value: String) -> Bool {
        let chars = Array(value)
        guard chars.count >= 3, chars[0].isASCII, chars[0].isLetter, chars[1] == ":" else {
            return false
        }
        return chars[2] == "/" || chars[2] == "\\"
    }

    public static func normalizeProjectPath(_ path: String) -> String {
        if path.isEmpty || path == "~" { return "~" }
        let clean = stripWindowsVerbatimPrefix(path.trimmingCharacters(in: .whitespacesAndNewlines))
        if clean.isEmpty { return "~" }
        if clean == "/" || clean == "\\" { return "/" }
        if isWindowsDriveOnly(clean), let first = clean.first {
            return "\(String(first).uppercased()):/"
        }
        if clean.hasPrefix(#"\\"#) || clean.hasPrefix("//") {
            let rest = trimTrailingSlashes(clean.dropFirst(2).replacingOccurrences(of: "\\", with: "/"))
            return rest.isEmpty ? "/" : "//\(rest)"
        }
        if hasWindowsDrivePrefix(clean)
            || clean.hasPrefix("~\\")
            || clean.hasPrefix("~/")
            || (clean.contains("\\") && !clean.contains("/"))
        {
            return trimTrailingSlashes(clean.replacingOccurrences(of: "\\", with: "/"))
        }
        let trimmed = trimTrailingAnySlashes(clean)
        return trimmed.isEmpty ? "/" : trimmed
    }

    public static func basenameOfProjectPath(_ path: String) -> String {
        if path.isEmpty || path == "~" { return "~" }
        let clean = normalizeProjectPath(path)
        if clean == "/" || clean == "\\" || isWindowsDriveOnly(clean) {
            return clean
        }
        let normalized = trimTrailingSlashes(clean.replacingOccurrences(of: "\\", with: "/"))
        if let idx = normalized.lastIndex(of: "/") {
            let tail = String(normalized[normalized.index(after: idx)...])
            return tail.isEmpty ? "/" : tail
        }
        return normalized
    }

    public static func formatTildeProjectPath(_ path: String) -> String {
        let normalized = normalizeProjectPath(path)
        let components = normalized.split(separator: "/", omittingEmptySubsequences: false)
        if components.count >= 3,
           components[0].count == 2,
           let drive = components[0].first,
           drive.isASCII && drive.isLetter,
           components[0].last == ":",
           components[1].lowercased() == "users",
           !components[2].isEmpty
        {
            let rest = components.dropFirst(3).joined(separator: "/")
            return rest.isEmpty ? "~" : "~/\(rest)"
        }
        if components.count >= 3,
           components[0].isEmpty,
           components[1] == "Users" || components[1] == "home",
           !components[2].isEmpty
        {
            let rest = components.dropFirst(3).joined(separator: "/")
            return rest.isEmpty ? "~" : "~/\(rest)"
        }
        return normalized
    }

    public static func isPathProjectQuery(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.contains("/") || trimmed.contains("\\")
    }

    private static func isSegmentBoundary(_ units: [UInt16], at index: Int) -> Bool {
        if index <= 0 { return true }
        let prev = units[index - 1]
        switch prev {
        case 45 /* - */, 95 /* _ */, 46 /* . */, 47 /* / */, 92 /* \ */, 58 /* : */, 32 /* space */:
            return true
        default:
            break
        }
        let curr = units[index]
        return prev >= 97 && prev <= 122 && curr >= 65 && curr <= 90
    }

    private static func scoreTokenInText(_ originalText: String, tokenLower: String) -> Int? {
        guard !tokenLower.isEmpty else { return nil }
        let lower = originalText.lowercased()
        if lower == tokenLower { return 0 }
        if lower.hasPrefix(tokenLower) { return 1 }

        let origUnits = Array(originalText.utf16)
        let lowerUnits = Array(lower.utf16)
        let tokenUnits = Array(tokenLower.utf16)
        guard tokenUnits.count <= lowerUnits.count else { return nil }

        var searchFrom = 0
        var firstMatchIdx = -1
        let limit = lowerUnits.count - tokenUnits.count

        while searchFrom <= limit {
            var foundIdx = -1
            for start in searchFrom...limit {
                var matched = true
                for k in 0..<tokenUnits.count {
                    if lowerUnits[start + k] != tokenUnits[k] {
                        matched = false
                        break
                    }
                }
                if matched {
                    foundIdx = start
                    break
                }
            }
            if foundIdx == -1 { break }
            if firstMatchIdx == -1 { firstMatchIdx = foundIdx }
            if foundIdx < origUnits.count && isSegmentBoundary(origUnits, at: foundIdx) {
                return 2
            }
            searchFrom = foundIdx + 1
        }

        return firstMatchIdx != -1 ? 3 : nil
    }

    /// Score how well a project matches a search query (lower is better, `nil` means no match).
    public static func scoreProjectMatch(name: String, path: String, query: String) -> Int? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return 0 }

        let tokens = q.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if tokens.isEmpty { return 0 }

        if q.contains("/") || q.contains("\\") {
            let normPath = normalizeProjectPath(path)
            let tildePath = formatTildeProjectPath(path)
            var worstRank = 0
            for rawToken in tokens {
                let token = rawToken.replacingOccurrences(of: "\\", with: "/")
                let tildeRank = scoreTokenInText(tildePath, tokenLower: token)
                let normRank = scoreTokenInText(normPath, tokenLower: token)
                let best: Int?
                switch (tildeRank, normRank) {
                case let (.some(a), .some(b)): best = min(a, b)
                case let (.some(a), .none): best = a
                case let (.none, .some(b)): best = b
                case (.none, .none): best = nil
                }
                guard let resolved = best else { return nil }
                if resolved > worstRank { worstRank = resolved }
            }
            return worstRank
        }

        if tokens.count == 1 {
            return scoreTokenInText(name, tokenLower: tokens[0])
        }

        var worstRank = 0
        for token in tokens {
            guard let rank = scoreTokenInText(name, tokenLower: token) else { return nil }
            if rank > worstRank { worstRank = rank }
        }
        return worstRank + 1
    }

    public static func scoreProjectMatch<P: OrbitFilterableProject>(_ project: P, query: String) -> Int? {
        scoreProjectMatch(name: project.name, path: project.path, query: query)
    }

    /// Filter projects by query and sort by match relevance while preserving original order on ties.
    public static func filterAndRankProjects<P: OrbitFilterableProject>(
        _ projects: [P],
        query: String
    ) -> [P] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return projects }

        var scored: [(item: P, rank: Int, index: Int)] = []
        scored.reserveCapacity(projects.count)
        for (idx, item) in projects.enumerated() {
            if let rank = scoreProjectMatch(item, query: q) {
                scored.append((item, rank, idx))
            }
        }
        scored.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            return lhs.index < rhs.index
        }
        return scored.map(\.item)
    }

    private static func trimTrailingSlashes(_ value: String) -> String {
        var result = value
        while result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    private static func trimTrailingAnySlashes(_ value: String) -> String {
        var result = value
        while result.hasSuffix("/") || result.hasSuffix("\\") {
            result.removeLast()
        }
        return result
    }
}

// MARK: - Name Conflict Resolution (`apps/desktop/src/lib/name-conflict.ts`)

public enum OrbitNameConflictLogic {
    private static let trailingCounterRegex = try? NSRegularExpression(pattern: #"^(.*?)-(\d+)$"#)

    /// Recognizes daemon create-only resource conflict errors.
    public static func isAlreadyExistsError(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("skill_already_exists") || lower.contains("already exists")
    }

    /// Suggests the first free `name-N` variant (`review` -> `review-2` -> `review-3`), advancing
    /// any existing trailing `-N` counter so repeated conflicts never produce `review-2-2`.
    public static func suggestAvailableName<S: Sequence>(
        base: String,
        taken: S,
        maxAttempts: Int = 999
    ) -> String where S.Element == String {
        var used = Set<String>()
        for item in taken {
            used.insert(item.lowercased())
        }

        let safeMax = max(0, maxAttempts)
        var stem = base
        var start = 2
        if let regex = trailingCounterRegex {
            let fullRange = NSRange(base.startIndex..<base.endIndex, in: base)
            if let match = regex.firstMatch(in: base, options: [], range: fullRange),
               let stemRange = Range(match.range(at: 1), in: base),
               let countRange = Range(match.range(at: 2), in: base),
               let parsed = Int(base[countRange]),
               parsed >= 0,
               parsed < Int.max - safeMax
            {
                stem = String(base[stemRange])
                start = parsed + 1
            }
        }

        for offset in 0..<safeMax {
            guard offset <= Int.max - start else { break }
            let n = start + offset
            let candidate = "\(stem)-\(n)"
            if !used.contains(candidate.lowercased()) {
                return candidate
            }
        }
        return base
    }
}

// MARK: - Sidebar Filter Query & Drag/Pan Math (`sidebar-model.ts`, `drag-constants.ts`)

public struct OrbitParsedSidebarFilterQuery: Equatable, Hashable, Sendable {
    public let hostFilters: [String]
    public let providerFilters: [String]
    public let freeQuery: String
    public let terms: [String]

    public init(hostFilters: [String], providerFilters: [String], freeQuery: String, terms: [String]) {
        self.hostFilters = hostFilters
        self.providerFilters = providerFilters
        self.freeQuery = freeQuery
        self.terms = terms
    }
}

public struct OrbitSidebarThreadMatchResult: Equatable, Hashable, Sendable {
    public let matched: Bool
    public let titleIndices: [Int]?
    public let groupTitleMatched: Bool

    public init(matched: Bool, titleIndices: [Int]? = nil, groupTitleMatched: Bool = false) {
        self.matched = matched
        self.titleIndices = titleIndices
        self.groupTitleMatched = groupTitleMatched
    }
}

public enum OrbitLinearDropPosition: String, Codable, Equatable, Hashable, Sendable {
    case before
    case after
}

public struct OrbitPanOffset: Equatable, Hashable, Sendable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public enum OrbitSidebarFilterLogic {
    /// Parses `@host:<token>`, `@provider:<token>`, and free search terms from the sidebar filter bar.
    public static func parseSidebarFilterQuery(_ raw: String) -> OrbitParsedSidebarFilterQuery {
        var hostFilters: [String] = []
        var providerFilters: [String] = []
        var terms: [String] = []

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for tokenSub in trimmed.split(whereSeparator: { $0.isWhitespace }) {
            let low = String(tokenSub).lowercased()
            if low.hasPrefix("@host:") {
                let val = String(low.dropFirst("@host:".count))
                if !val.isEmpty { hostFilters.append(val) }
            } else if low.hasPrefix("@provider:") {
                let val = String(low.dropFirst("@provider:".count))
                if !val.isEmpty { providerFilters.append(val) }
            } else {
                terms.append(low)
            }
        }

        return OrbitParsedSidebarFilterQuery(
            hostFilters: hostFilters,
            providerFilters: providerFilters,
            freeQuery: terms.joined(separator: " "),
            terms: terms
        )
    }

    public static func matchSidebarThread(
        trimmedFilter: String,
        effectiveTitle: String,
        projectName: String,
        hostDisplayName: String,
        hostId: String? = nil,
        provider: String? = nil,
        providerLabel: String? = nil,
        branch: String? = nil,
        handle: String? = nil,
        groupTitle: String? = nil
    ) -> OrbitSidebarThreadMatchResult {
        if trimmedFilter.isEmpty {
            return OrbitSidebarThreadMatchResult(matched: true)
        }
        return matchSidebarThread(
            parsed: parseSidebarFilterQuery(trimmedFilter),
            effectiveTitle: effectiveTitle,
            projectName: projectName,
            hostDisplayName: hostDisplayName,
            hostId: hostId,
            provider: provider,
            providerLabel: providerLabel,
            branch: branch,
            handle: handle,
            groupTitle: groupTitle
        )
    }

    /// Pre-parsed overload avoiding redundant query tokenization when scanning hundreds of sidebar threads.
    public static func matchSidebarThread(
        parsed: OrbitParsedSidebarFilterQuery,
        effectiveTitle: String,
        projectName: String,
        hostDisplayName: String,
        hostId: String? = nil,
        provider: String? = nil,
        providerLabel: String? = nil,
        branch: String? = nil,
        handle: String? = nil,
        groupTitle: String? = nil
    ) -> OrbitSidebarThreadMatchResult {
        if parsed.hostFilters.isEmpty && parsed.providerFilters.isEmpty && parsed.terms.isEmpty {
            return OrbitSidebarThreadMatchResult(matched: true)
        }
        if !parsed.hostFilters.isEmpty {
            let hName = hostDisplayName.lowercased()
            let hId = (hostId ?? "").lowercased()
            if !parsed.hostFilters.allSatisfy({ hName.contains($0) || hId.contains($0) }) {
                return OrbitSidebarThreadMatchResult(matched: false)
            }
        }
        if !parsed.providerFilters.isEmpty {
            let pSlug = (provider ?? "").lowercased()
            let pLabel = (providerLabel ?? "").lowercased()
            if !parsed.providerFilters.allSatisfy({ pSlug.contains($0) || pLabel.contains($0) }) {
                return OrbitSidebarThreadMatchResult(matched: false)
            }
        }
        if parsed.terms.isEmpty {
            return OrbitSidebarThreadMatchResult(matched: true)
        }

        let freeQuery = parsed.freeQuery
        if let titleHit = OrbitFuzzyMatcher.fuzzyMatch(query: freeQuery, target: effectiveTitle) {
            return OrbitSidebarThreadMatchResult(matched: true, titleIndices: titleHit.indices)
        }
        if let groupTitle, OrbitFuzzyMatcher.fuzzyMatch(query: freeQuery, target: groupTitle) != nil {
            return OrbitSidebarThreadMatchResult(matched: true, groupTitleMatched: true)
        }

        let haystack = [
            effectiveTitle,
            groupTitle ?? "",
            projectName,
            hostDisplayName,
            hostId ?? "",
            provider ?? "",
            providerLabel ?? "",
            branch ?? "",
            handle ?? "",
        ]
            .joined(separator: " ")
            .lowercased()

        if parsed.terms.allSatisfy({ haystack.contains($0) }) {
            return OrbitSidebarThreadMatchResult(matched: true)
        }
        if OrbitFuzzyMatcher.fuzzyMatch(query: freeQuery, target: projectName) != nil {
            return OrbitSidebarThreadMatchResult(matched: true)
        }
        if let handle, OrbitFuzzyMatcher.fuzzyMatch(query: freeQuery, target: handle) != nil {
            return OrbitSidebarThreadMatchResult(matched: true)
        }
        if OrbitFuzzyMatcher.fuzzyMatch(query: freeQuery, target: hostDisplayName) != nil {
            return OrbitSidebarThreadMatchResult(matched: true)
        }
        if let providerLabel, OrbitFuzzyMatcher.fuzzyMatch(query: freeQuery, target: providerLabel) != nil {
            return OrbitSidebarThreadMatchResult(matched: true)
        }
        if let branch, OrbitFuzzyMatcher.fuzzyMatch(query: freeQuery, target: branch) != nil {
            return OrbitSidebarThreadMatchResult(matched: true)
        }

        return OrbitSidebarThreadMatchResult(matched: false)
    }

    /// Merges a reordered visible subset back into a full saved order so temporarily hidden
    /// items retain their original relative slots instead of being dropped or pushed to the bottom.
    public static func mergeSubsetOrder(
        previousOrder: [String]?,
        visibleOrderedIds: [String]
    ) -> [String] {
        guard let previousOrder, !previousOrder.isEmpty else {
            return visibleOrderedIds
        }
        let visibleSet = Set(visibleOrderedIds)
        var placed = Set<String>()
        var result: [String] = []
        result.reserveCapacity(previousOrder.count + visibleOrderedIds.count)
        var visibleCursor = 0

        for id in previousOrder {
            if visibleSet.contains(id) {
                if visibleCursor < visibleOrderedIds.count {
                    let nextId = visibleOrderedIds[visibleCursor]
                    visibleCursor += 1
                    result.append(nextId)
                    placed.insert(nextId)
                }
            } else if !placed.contains(id) {
                result.append(id)
                placed.insert(id)
            }
        }

        while visibleCursor < visibleOrderedIds.count {
            let nextId = visibleOrderedIds[visibleCursor]
            visibleCursor += 1
            if !placed.contains(nextId) {
                result.append(nextId)
                placed.insert(nextId)
            }
        }

        return result
    }

    /// Returns `true` if dropping `sourceId` at `(targetId, position)` within `orderedIds`
    /// would leave the list order completely unchanged.
    public static func isNoOpLinearDrop(
        orderedIds: [String],
        sourceId: String,
        targetId: String,
        position: OrbitLinearDropPosition
    ) -> Bool {
        if sourceId.isEmpty || targetId.isEmpty || sourceId == targetId {
            return true
        }
        guard let srcIdx = orderedIds.firstIndex(of: sourceId),
              let dstIdx = orderedIds.firstIndex(of: targetId)
        else {
            return false
        }
        if position == .after && dstIdx == srcIdx - 1 { return true }
        if position == .before && dstIdx == srcIdx + 1 { return true }
        return false
    }

    /// Clamps pan offset for zoomed images/diagrams so content never drifts completely outside the viewport.
    public static func clampPanOffset(
        panX: Double,
        panY: Double,
        contentWidth: Double,
        contentHeight: Double,
        viewportWidth: Double,
        viewportHeight: Double,
        zoom: Double,
        allowPanWhenFits: Bool = false,
        edgeSlackPx: Double = 48
    ) -> OrbitPanOffset {
        guard contentWidth > 0,
              contentHeight > 0,
              viewportWidth > 0,
              viewportHeight > 0,
              zoom > 0
        else {
            return OrbitPanOffset(x: panX, y: panY)
        }

        func clampAxis(_ pan: Double, contentSpan: Double, viewportSpan: Double) -> Double {
            let scaled = contentSpan * zoom
            let maxPan: Double
            if scaled > viewportSpan {
                maxPan = (scaled - viewportSpan) * 0.5 + edgeSlackPx
            } else if allowPanWhenFits {
                let minVisible = min(120, scaled * 0.4)
                maxPan = max(0, (viewportSpan + scaled) * 0.5 - minVisible)
            } else {
                maxPan = min((viewportSpan - scaled) * 0.5, scaled * 0.35)
            }
            return min(maxPan, max(-maxPan, pan))
        }

        return OrbitPanOffset(
            x: clampAxis(panX, contentSpan: contentWidth, viewportSpan: viewportWidth),
            y: clampAxis(panY, contentSpan: contentHeight, viewportSpan: viewportHeight)
        )
    }
}
