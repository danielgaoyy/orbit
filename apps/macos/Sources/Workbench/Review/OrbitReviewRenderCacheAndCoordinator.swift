import AppKit
import Foundation
import SwiftUI

// MARK: - Bounded LRU Diff Render Cache (*Orbital Quiet Precision* Monochrome Diff Prose)

@MainActor
final class OrbitReviewDiffRenderCache {
    private static let maxFileEntries = 48
    private static let maxFileTextEntries = 24
    private static let maxStyledLineEntries = 4096

    private struct StampedAttributedLine {
        let value: AttributedString
        var stamp: UInt64
    }

    private struct StampedNSAttributedLine {
        let value: NSAttributedString
        var stamp: UInt64
    }

    private struct NSFontBundle {
        let regular: NSFont
        let bold: NSFont
        let italic: NSFont
        let boldItalic: NSFont
        let tabStyle: NSParagraphStyle
    }

    private static var nsFontBundleBySizeTenths: [Int: NSFontBundle] = [:]

    private var hunksByKey: [String: [Int: OrbitDiffHunk]] = [:]
    private var hunkOrder: [String] = []
    private var hunkListByKey: [String: [OrbitDiffHunk]] = [:]
    private var gapsByKey: [String: [Int: OrbitDiffContextGap]] = [:]

    private var sideBySideByKey: [String: [OrbitSideBySideDiffRow]] = [:]
    private var sideBySideOrder: [String] = []
    private var sideBySideLineToRowIdByKey: [String: [Int: Int]] = [:]

    private var intralineByKey: [String: [Int: [OrbitDiffIntralineSpan]]] = [:]
    private var intralineOrder: [String] = []

    private var maxLineCharsByKey: [String: Int] = [:]
    private var maxLineCharsOrder: [String] = []

    private var workspaceFileLinesByKey: [String: [String]] = [:]
    private var workspaceFileLinesOrder: [String] = []

    private var patrolByLineIndexByKey: [String: [Int: [OrbitPatrolFinding]]] = [:]
    private var patrolOrder: [String] = []

    private var attributedLineByKey: [String: StampedAttributedLine] = [:]
    private var attributedLineClock: UInt64 = 0
    private var nsAttributedLineByKey: [String: StampedNSAttributedLine] = [:]
    private var nsAttributedLineClock: UInt64 = 0
    private var inFlightArtifactKeys: Set<String> = []

    func purgeStyledLines() {
        attributedLineByKey.removeAll(keepingCapacity: false)
        nsAttributedLineByKey.removeAll(keepingCapacity: false)
    }

    var cachedNSLineCount: Int {
        nsAttributedLineByKey.count
    }

    func beginArtifactBuild(forKey key: String) -> Bool {
        inFlightArtifactKeys.insert(key).inserted
    }

    func endArtifactBuild(forKey key: String) {
        inFlightArtifactKeys.remove(key)
    }

    func cachedHunks(forKey key: String) -> [Int: OrbitDiffHunk]? {
        hunksByKey[key]
    }

    func cachedHunkList(forKey key: String) -> [OrbitDiffHunk]? {
        hunkListByKey[key]
    }

    func cachedGaps(forKey key: String) -> [Int: OrbitDiffContextGap] {
        gapsByKey[key] ?? [:]
    }

    func storeHunks(_ hunks: [OrbitDiffHunk], forKey key: String) {
        var map: [Int: OrbitDiffHunk] = [:]
        map.reserveCapacity(hunks.count)
        for hunk in hunks {
            map[hunk.headerLineIndex] = hunk
        }
        hunksByKey[key] = map
        hunkListByKey[key] = hunks
        gapsByKey[key] = OrbitDiffContextGapLogic.computeGaps(for: hunks)
        touch(key, order: &hunkOrder, limit: Self.maxFileEntries) { evicted in
            self.hunksByKey.removeValue(forKey: evicted)
            self.hunkListByKey.removeValue(forKey: evicted)
            self.gapsByKey.removeValue(forKey: evicted)
        }
    }

    func cachedSideBySideRows(forKey key: String) -> [OrbitSideBySideDiffRow]? {
        sideBySideByKey[key]
    }

    func cachedSideBySideRowId(forKey key: String, sourceLineIndex: Int) -> Int? {
        sideBySideLineToRowIdByKey[key]?[sourceLineIndex]
    }

    func cachedSideBySideLineToRowIdMap(forKey key: String) -> [Int: Int]? {
        sideBySideLineToRowIdByKey[key]
    }

    @discardableResult
    func ensureSideBySideRows(for file: FfiDiffFile, key: String) -> [OrbitSideBySideDiffRow] {
        if let existing = sideBySideByKey[key] {
            return existing
        }
        let built = OrbitSideBySideDiffBuilder.buildRows(from: file.lines)
        storeSideBySideRows(built, forKey: key)
        return built
    }

    func storeSideBySideRows(_ rows: [OrbitSideBySideDiffRow], forKey key: String) {
        sideBySideByKey[key] = rows
        sideBySideLineToRowIdByKey[key] = OrbitSideBySideDiffBuilder.sourceLineToRowIdMap(from: rows)
        touch(key, order: &sideBySideOrder, limit: Self.maxFileEntries) { evicted in
            self.sideBySideByKey.removeValue(forKey: evicted)
            self.sideBySideLineToRowIdByKey.removeValue(forKey: evicted)
        }
    }

    func cachedIntralineSpans(forKey key: String) -> [Int: [OrbitDiffIntralineSpan]]? {
        intralineByKey[key]
    }

    func storeIntralineSpans(_ spans: [Int: [OrbitDiffIntralineSpan]], forKey key: String) {
        intralineByKey[key] = spans
        touch(key, order: &intralineOrder, limit: Self.maxFileEntries) { evicted in
            self.intralineByKey.removeValue(forKey: evicted)
        }
    }

    func cachedMaxLineChars(forKey key: String) -> Int? {
        maxLineCharsByKey[key]
    }

    func storeMaxLineChars(_ count: Int, forKey key: String) {
        maxLineCharsByKey[key] = count
        touch(key, order: &maxLineCharsOrder, limit: Self.maxFileEntries) { evicted in
            self.maxLineCharsByKey.removeValue(forKey: evicted)
        }
    }

    func cachedWorkspaceFileLines(forKey key: String) -> [String]? {
        workspaceFileLinesByKey[key]
    }

    func storeWorkspaceFileLines(_ lines: [String], forKey key: String) {
        workspaceFileLinesByKey[key] = lines
        touch(key, order: &workspaceFileLinesOrder, limit: Self.maxFileTextEntries) { evicted in
            self.workspaceFileLinesByKey.removeValue(forKey: evicted)
        }
    }

    func patrolByLineIndex(
        forFileKey fileKey: String,
        findings: [OrbitPatrolFinding],
        file: FfiDiffFile
    ) -> [Int: [OrbitPatrolFinding]] {
        guard !findings.isEmpty else { return [:] }
        let fingerprint = Self.patrolFindingsFingerprint(findings)
        let cacheKey = "\(fileKey)::patrol::\(fingerprint)"
        if let cached = patrolByLineIndexByKey[cacheKey] {
            return cached
        }
        let indexed = OrbitDiffInlineIndexing.indexPatrolFindingsByLineIndex(findings, for: file)
        patrolByLineIndexByKey[cacheKey] = indexed
        touch(cacheKey, order: &patrolOrder, limit: Self.maxFileEntries) { evicted in
            self.patrolByLineIndexByKey.removeValue(forKey: evicted)
        }
        return indexed
    }

    private static func patrolFindingsFingerprint(_ findings: [OrbitPatrolFinding]) -> Int {
        var hasher = Hasher()
        hasher.combine(findings.count)
        for finding in findings {
            hasher.combine(finding.id)
            hasher.combine(finding.filePath)
            hasher.combine(finding.startLine)
            hasher.combine(finding.endLine)
        }
        return hasher.finalize()
    }

    static func paletteIdentityHash(for palette: OrbitPalette) -> Int {
        var hasher = Hasher()
        hasher.combine(palette.isDark)
        hasher.combine(palette.canvas)
        hasher.combine(palette.code)
        hasher.combine(palette.fgPrimary)
        hasher.combine(palette.fgSecondary)
        hasher.combine(palette.fgMuted)
        hasher.combine(palette.fgFaint)
        hasher.combine(palette.added)
        hasher.combine(palette.removed)
        hasher.combine(palette.warning)
        hasher.combine(palette.subtleFill)
        return hasher.finalize()
    }

    func styledAttributedLine(
        fileCacheKey: String,
        lineIndex: Int,
        line: FfiDiffLine,
        fileExtension: String,
        prefix: String,
        intralineSpans: [OrbitDiffIntralineSpan],
        findMatches: [OrbitDiffFindMatch],
        activeFindMatchId: String?,
        codeFontSize: CGFloat,
        palette: OrbitPalette
    ) -> AttributedString {
        if !findMatches.isEmpty {
            return Self.buildStyledLine(
                line: line,
                fileExtension: fileExtension,
                prefix: prefix,
                intralineSpans: intralineSpans,
                findMatches: findMatches,
                activeFindMatchId: activeFindMatchId,
                codeFontSize: codeFontSize,
                palette: palette
            )
        }

        let fontInt = Int((codeFontSize * 10).rounded())
        let paletteHash = Self.paletteIdentityHash(for: palette)
        let cacheKey = "\(fileCacheKey)::\(lineIndex)::\(paletteHash)::\(fontInt)::\(prefix.isEmpty ? 0 : 1)::\(intralineSpans.count)"
        if var cached = attributedLineByKey[cacheKey] {
            attributedLineClock &+= 1
            cached.stamp = attributedLineClock
            attributedLineByKey[cacheKey] = cached
            return cached.value
        }
        let built = Self.buildStyledLine(
            line: line,
            fileExtension: fileExtension,
            prefix: prefix,
            intralineSpans: intralineSpans,
            findMatches: [],
            activeFindMatchId: nil,
            codeFontSize: codeFontSize,
            palette: palette
        )
        if attributedLineByKey.count >= Self.maxStyledLineEntries {
            evictOldestQuarter(&attributedLineByKey, stampOf: \.stamp)
        }
        attributedLineClock &+= 1
        attributedLineByKey[cacheKey] = StampedAttributedLine(value: built, stamp: attributedLineClock)
        return built
    }

    private static func buildStyledLine(
        line: FfiDiffLine,
        fileExtension: String,
        prefix: String,
        intralineSpans: [OrbitDiffIntralineSpan],
        findMatches: [OrbitDiffFindMatch],
        activeFindMatchId: String?,
        codeFontSize: CGFloat,
        palette: OrbitPalette
    ) -> AttributedString {
        let regularFont = Font.system(size: codeFontSize, weight: .regular, design: .monospaced)
        let boldFont = Font.system(size: codeFontSize, weight: .semibold, design: .monospaced)
        let italicFont = Font.system(size: codeFontSize, weight: .regular, design: .monospaced).italic()
        let boldItalicFont = Font.system(size: codeFontSize, weight: .semibold, design: .monospaced).italic()

        var output = AttributedString()
        if !prefix.isEmpty {
            var prefixAttr = AttributedString(prefix)
            prefixAttr.swiftUI.font = regularFont
            switch line.kind {
            case .added: prefixAttr.swiftUI.foregroundColor = palette.added
            case .removed: prefixAttr.swiftUI.foregroundColor = palette.removed
            case .hunkHeader, .meta, .context: prefixAttr.swiftUI.foregroundColor = palette.fgFaint
            }
            output.append(prefixAttr)
        }

        let chars = Array(line.content)
        let count = chars.count
        guard count > 0 else { return output }

        // Orbital Quiet Precision: Monochrome cool-slate diff prose — reserve chromatic color
        // exclusively for semantic + / - diff indicators, intraline change pills, and find matches!
        let baseFg = defaultLineForeground(for: line.kind, palette: palette)
        var fgColors = Array(repeating: baseFg, count: count)
        var isBold = Array(repeating: false, count: count)
        var isItalic = Array(repeating: false, count: count)

        if line.kind != .meta && line.kind != .hunkHeader {
            let syntaxSpans = OrbitDiffLightweightSyntaxLexer.tokenize(line: line.content, fileExtension: fileExtension)
            for span in syntaxSpans {
                let lo = max(0, min(span.start, count))
                let hi = max(lo, min(span.end, count))
                guard hi > lo else { continue }
                let color: Color = span.kind == .comment ? palette.fgMuted : baseFg
                let bold = span.kind == .keyword
                let italic = span.kind == .comment
                for pos in lo..<hi {
                    fgColors[pos] = color
                    isBold[pos] = bold
                    isItalic[pos] = italic
                }
            }
        }

        var bgColors = Array<Color?>(repeating: nil, count: count)
        if !intralineSpans.isEmpty {
            let pillBg: Color = {
                switch line.kind {
                case .added:
                    return palette.added.opacity(palette.isDark ? 0.28 : 0.20)
                case .removed:
                    return palette.removed.opacity(palette.isDark ? 0.30 : 0.20)
                default:
                    return palette.subtleFill
                }
            }()
            for span in intralineSpans {
                let lo = max(0, min(span.start, count))
                let hi = max(lo, min(span.end, count))
                guard hi > lo else { continue }
                for pos in lo..<hi {
                    bgColors[pos] = pillBg
                    isBold[pos] = true
                }
            }
        }

        for match in findMatches {
            let lo = max(0, min(match.start, count))
            let hi = max(lo, min(match.end, count))
            guard hi > lo else { continue }
            let isActive = match.id == activeFindMatchId
            let matchBg = palette.warning.opacity(isActive ? 0.56 : 0.28)
            for pos in lo..<hi {
                bgColors[pos] = matchBg
                fgColors[pos] = palette.fgPrimary
                if isActive { isBold[pos] = true }
            }
        }

        var runStart = 0
        while runStart < count {
            var runEnd = runStart + 1
            let refFg = fgColors[runStart]
            let refBg = bgColors[runStart]
            let refBold = isBold[runStart]
            let refItalic = isItalic[runStart]
            while runEnd < count
                && fgColors[runEnd] == refFg
                && bgColors[runEnd] == refBg
                && isBold[runEnd] == refBold
                && isItalic[runEnd] == refItalic
            {
                runEnd += 1
            }

            var piece = AttributedString(String(chars[runStart..<runEnd]))
            piece.swiftUI.foregroundColor = refFg
            if let refBg {
                piece.swiftUI.backgroundColor = refBg
            }
            if refBold && refItalic {
                piece.swiftUI.font = boldItalicFont
            } else if refBold {
                piece.swiftUI.font = boldFont
            } else if refItalic {
                piece.swiftUI.font = italicFont
            } else {
                piece.swiftUI.font = regularFont
            }
            output.append(piece)
            runStart = runEnd
        }
        return output
    }

    func styledNSAttributedLine(
        fileCacheKey: String,
        lineIndex: Int,
        line: FfiDiffLine,
        fileExtension: String,
        prefix: String,
        intralineSpans: [OrbitDiffIntralineSpan],
        findMatches: [OrbitDiffFindMatch],
        activeFindMatchId: String?,
        codeFontSize: CGFloat,
        palette: OrbitPalette
    ) -> NSAttributedString {
        if !findMatches.isEmpty {
            return Self.buildStyledNSLine(
                line: line,
                fileExtension: fileExtension,
                prefix: prefix,
                intralineSpans: intralineSpans,
                findMatches: findMatches,
                activeFindMatchId: activeFindMatchId,
                codeFontSize: codeFontSize,
                palette: palette
            )
        }

        let fontInt = Int((codeFontSize * 10).rounded())
        let paletteHash = Self.paletteIdentityHash(for: palette)
        let cacheKey = "\(fileCacheKey)::\(lineIndex)::\(paletteHash)::\(fontInt)::\(prefix.isEmpty ? 0 : 1)::\(intralineSpans.count)"
        if var cached = nsAttributedLineByKey[cacheKey] {
            nsAttributedLineClock &+= 1
            cached.stamp = nsAttributedLineClock
            nsAttributedLineByKey[cacheKey] = cached
            return cached.value
        }
        let built = Self.buildStyledNSLine(
            line: line,
            fileExtension: fileExtension,
            prefix: prefix,
            intralineSpans: intralineSpans,
            findMatches: [],
            activeFindMatchId: nil,
            codeFontSize: codeFontSize,
            palette: palette
        )
        if nsAttributedLineByKey.count >= Self.maxStyledLineEntries {
            evictOldestQuarter(&nsAttributedLineByKey, stampOf: \.stamp)
        }
        nsAttributedLineClock &+= 1
        nsAttributedLineByKey[cacheKey] = StampedNSAttributedLine(value: built, stamp: nsAttributedLineClock)
        return built
    }

    private static func resolvedNSFontBundle(for codeFontSize: CGFloat) -> NSFontBundle {
        let key = Int((codeFontSize * 10).rounded())
        if let cached = nsFontBundleBySizeTenths[key] {
            return cached
        }
        let regularFont = OrbitPlatformDensity.resolveNSFont(family: nil, size: codeFontSize, weight: .regular, italic: false, monospaced: true)
        let boldFont = OrbitPlatformDensity.resolveNSFont(family: nil, size: codeFontSize, weight: .semibold, italic: false, monospaced: true)
        let italicFont = OrbitPlatformDensity.resolveNSFont(family: nil, size: codeFontSize, weight: .regular, italic: true, monospaced: true)
        let boldItalicFont = OrbitPlatformDensity.resolveNSFont(family: nil, size: codeFontSize, weight: .semibold, italic: true, monospaced: true)
        let tabStyle = NSMutableParagraphStyle()
        let spaceAdvance = (" " as NSString).size(withAttributes: [.font: regularFont]).width
        tabStyle.defaultTabInterval = max(16, spaceAdvance * 4)
        tabStyle.tabStops = []
        let bundle = NSFontBundle(
            regular: regularFont,
            bold: boldFont,
            italic: italicFont,
            boldItalic: boldItalicFont,
            tabStyle: (tabStyle.copy() as? NSParagraphStyle) ?? tabStyle
        )
        if nsFontBundleBySizeTenths.count >= 32 {
            nsFontBundleBySizeTenths.removeAll(keepingCapacity: true)
        }
        nsFontBundleBySizeTenths[key] = bundle
        return bundle
    }

    private static func buildStyledNSLine(
        line: FfiDiffLine,
        fileExtension: String,
        prefix: String,
        intralineSpans: [OrbitDiffIntralineSpan],
        findMatches: [OrbitDiffFindMatch],
        activeFindMatchId: String?,
        codeFontSize: CGFloat,
        palette: OrbitPalette
    ) -> NSAttributedString {
        let fonts = resolvedNSFontBundle(for: codeFontSize)
        let regularFont = fonts.regular
        let boldFont = fonts.bold
        let italicFont = fonts.italic
        let boldItalicFont = fonts.boldItalic
        let tabStyle = fonts.tabStyle

        let out = NSMutableAttributedString()
        out.beginEditing()
        if !prefix.isEmpty {
            let prefixColor: NSColor = switch line.kind {
            case .added: NSColor(palette.added)
            case .removed: NSColor(palette.removed)
            case .hunkHeader, .meta, .context: NSColor(palette.fgFaint)
            }
            out.append(NSAttributedString(string: prefix, attributes: [
                .font: regularFont,
                .foregroundColor: prefixColor,
                .paragraphStyle: tabStyle,
            ]))
        }

        let chars = Array(line.content)
        let count = chars.count
        guard count > 0 else {
            out.endEditing()
            return out
        }

        let baseFg = NSColor(defaultLineForeground(for: line.kind, palette: palette))
        let mutedFg = NSColor(palette.fgMuted)
        let primaryFg = NSColor(palette.fgPrimary)
        var fgColors = Array(repeating: baseFg, count: count)
        var isBold = Array(repeating: false, count: count)
        var isItalic = Array(repeating: false, count: count)

        if line.kind != .meta && line.kind != .hunkHeader {
            let syntaxSpans = OrbitDiffLightweightSyntaxLexer.tokenize(line: line.content, fileExtension: fileExtension)
            for span in syntaxSpans {
                let lo = max(0, min(span.start, count))
                let hi = max(lo, min(span.end, count))
                guard hi > lo else { continue }
                let color = span.kind == .comment ? mutedFg : baseFg
                let bold = span.kind == .keyword
                let italic = span.kind == .comment
                for pos in lo..<hi {
                    fgColors[pos] = color
                    isBold[pos] = bold
                    isItalic[pos] = italic
                }
            }
        }

        var bgColors = Array<NSColor?>(repeating: nil, count: count)
        if !intralineSpans.isEmpty {
            let pillBg: NSColor = {
                switch line.kind {
                case .added:
                    return NSColor(palette.added.opacity(palette.isDark ? 0.28 : 0.20))
                case .removed:
                    return NSColor(palette.removed.opacity(palette.isDark ? 0.30 : 0.20))
                default:
                    return NSColor(palette.subtleFill)
                }
            }()
            for span in intralineSpans {
                let lo = max(0, min(span.start, count))
                let hi = max(lo, min(span.end, count))
                guard hi > lo else { continue }
                for pos in lo..<hi {
                    bgColors[pos] = pillBg
                    isBold[pos] = true
                }
            }
        }

        for match in findMatches {
            let lo = max(0, min(match.start, count))
            let hi = max(lo, min(match.end, count))
            guard hi > lo else { continue }
            let isActive = match.id == activeFindMatchId
            let matchBg = NSColor(palette.warning.opacity(isActive ? 0.56 : 0.28))
            for pos in lo..<hi {
                bgColors[pos] = matchBg
                fgColors[pos] = primaryFg
                if isActive { isBold[pos] = true }
            }
        }

        var runStart = 0
        while runStart < count {
            var runEnd = runStart + 1
            let refFg = fgColors[runStart]
            let refBg = bgColors[runStart]
            let refBold = isBold[runStart]
            let refItalic = isItalic[runStart]
            while runEnd < count
                && fgColors[runEnd] === refFg
                && bgColors[runEnd] == refBg
                && isBold[runEnd] == refBold
                && isItalic[runEnd] == refItalic
            {
                runEnd += 1
            }

            let font: NSFont = if refBold && refItalic {
                boldItalicFont
            } else if refBold {
                boldFont
            } else if refItalic {
                italicFont
            } else {
                regularFont
            }
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: refFg,
                .paragraphStyle: tabStyle,
            ]
            if let refBg {
                attrs[.backgroundColor] = refBg
            }
            out.append(NSAttributedString(string: String(chars[runStart..<runEnd]), attributes: attrs))
            runStart = runEnd
        }
        out.endEditing()
        return out
    }

    private static func defaultLineForeground(for kind: FfiDiffLineKind, palette: OrbitPalette) -> Color {
        switch kind {
        case .added, .removed, .context:
            return palette.fgPrimary
        case .hunkHeader:
            return palette.fgSecondary
        case .meta:
            return palette.fgMuted
        }
    }

    private func evictOldestQuarter<Entry>(_ dict: inout [String: Entry], stampOf: (Entry) -> UInt64) {
        let evictCount = max(1, dict.count / 4)
        let victims = dict.sorted { stampOf($0.value) < stampOf($1.value) }.prefix(evictCount)
        for (k, _) in victims {
            dict.removeValue(forKey: k)
        }
    }

    private func touch(_ key: String, order: inout [String], limit: Int, evict: (String) -> Void) {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
        while order.count > limit {
            let removed = order.removeFirst()
            evict(removed)
        }
    }
}

// MARK: - Scoped Tab-Safe Git Operations Coordinator (`P1-INSP-02`)

private struct OrbitReviewDecodedBranchInfo: Decodable {
    let name: String
    let is_current: Bool?
    let upstream: String?
    let checked_out_worktree_path: String?
}

private struct OrbitReviewDecodedBranchList: Decodable {
    let branches: [OrbitReviewDecodedBranchInfo]
}

@MainActor
enum OrbitScopedGitCoordinator {
    static func refreshBothModes(store: OrbitMacAppStore, hostId: String, cwd: String) {
        store.requestGitReview(hostId: hostId, cwd: cwd, staged: false)
        store.requestGitReview(hostId: hostId, cwd: cwd, staged: true)
    }

    static func stagePaths(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String,
        paths: [String],
        all: Bool
    ) async -> Bool {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else {
            store.showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitStagePaths(hostId: hostId, cwd: cwd, paths: paths, all: all)
            }
            refreshBothModes(store: store, hostId: hostId, cwd: cwd)
            store.showToast(all ? OrbitL10n.tr("Staged all changes") : OrbitL10n.tr("Staged file"), style: .success)
            return true
        } catch {
            store.lastActionError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    static func unstagePaths(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String,
        paths: [String],
        all: Bool
    ) async -> Bool {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else {
            store.showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitUnstagePaths(hostId: hostId, cwd: cwd, paths: paths, all: all)
            }
            refreshBothModes(store: store, hostId: hostId, cwd: cwd)
            store.showToast(all ? OrbitL10n.tr("Unstaged all changes") : OrbitL10n.tr("Unstaged file"), style: .success)
            return true
        } catch {
            store.lastActionError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    static func discardFiles(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String,
        paths: [String],
        includeUntracked: Bool
    ) async -> Bool {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else {
            store.showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitDiscardFiles(
                    hostId: hostId,
                    cwd: cwd,
                    paths: paths,
                    includeUntracked: includeUntracked
                )
            }
            refreshBothModes(store: store, hostId: hostId, cwd: cwd)
            store.requestWorkspaceFiles(hostId: hostId, cwd: cwd, force: true)
            store.showToast(OrbitL10n.tr("Discarded changes"), style: .success)
            return true
        } catch {
            store.lastActionError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    static func applyHunkPatch(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String,
        filePath: String,
        hunk: OrbitDiffHunk,
        reverse: Bool,
        cached: Bool
    ) async -> Bool {
        guard let desktop = store.desktopBridge, !hostId.isEmpty, !cwd.isEmpty else {
            store.showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        do {
            let patch = try OrbitGitPatch.buildSingleHunkPatch(filePath: filePath, hunk: hunk)
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.gitApplyHunkJson(
                    hostId: hostId,
                    cwd: cwd,
                    patch: patch,
                    reverse: reverse,
                    cached: cached
                )
            }
            refreshBothModes(store: store, hostId: hostId, cwd: cwd)
            if reverse && cached {
                store.showToast(OrbitL10n.tr("Unstaged hunk"), style: .success)
            } else if reverse {
                store.showToast(OrbitL10n.tr("Discarded hunk"), style: .success)
            } else {
                store.showToast(OrbitL10n.tr("Staged hunk"), style: .success)
            }
            return true
        } catch {
            store.lastActionError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    static func generateCommitMessage(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String
    ) async -> String? {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else {
            store.showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return nil
        }
        do {
            let generated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitGenerateCommitMessage(hostId: hostId, cwd: cwd)
            }
            return generated.message
        } catch {
            store.lastActionError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    static func commitChanges(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String,
        wsKey: String,
        message: String,
        stageAllFirst: Bool,
        amend: Bool,
        pushAfter: Bool
    ) async -> Bool {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else {
            store.showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            store.showToast(OrbitL10n.tr("Commit message cannot be empty"), style: .warning)
            return false
        }
        do {
            if stageAllFirst {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.gitStagePaths(hostId: hostId, cwd: cwd, paths: [], all: true)
                }
            }
            let commitResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitCommit(hostId: hostId, cwd: cwd, message: trimmed, amend: amend)
            }
            var history = store.workbench.commitHistoryByWorkspaceKey[wsKey] ?? []
            history.removeAll { $0 == trimmed }
            history.append(trimmed)
            if history.count > 25 {
                history.removeFirst(history.count - 25)
            }
            store.workbench.setCommitHistory(history, forWorkspaceKey: wsKey)

            if pushAfter {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.gitPush(hostId: hostId, cwd: cwd, remote: nil, branch: nil, setUpstream: true)
                }
                store.showToast(
                    OrbitL10n.fmt("Committed %@ and pushed", commitResult.shortSha),
                    style: .success
                )
            } else {
                store.showToast(
                    amend
                        ? OrbitL10n.fmt("Amended commit %@", commitResult.shortSha)
                        : OrbitL10n.fmt("Committed %@", commitResult.shortSha),
                    style: .success
                )
            }
            refreshBothModes(store: store, hostId: hostId, cwd: cwd)
            return true
        } catch {
            store.lastActionError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    static func pushBranch(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String,
        setUpstream: Bool = true
    ) async -> Bool {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else {
            store.showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        do {
            let result = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitPush(hostId: hostId, cwd: cwd, remote: nil, branch: nil, setUpstream: setUpstream)
            }
            store.showToast(OrbitL10n.fmt("Pushed %@ to %@", result.branch, result.remote), style: .success)
            refreshBothModes(store: store, hostId: hostId, cwd: cwd)
            return true
        } catch {
            store.lastActionError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    static func fetchBranches(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String
    ) async -> [OrbitGitBranchRecord] {
        guard let desktop = store.desktopBridge, !hostId.isEmpty, !cwd.isEmpty else { return [] }
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: cwd)
        do {
            let json = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.gitListBranchesJson(hostId: hostId, cwd: cwd)
            }
            guard let data = json.data(using: .utf8) else { return [] }
            let decoded = try JSONDecoder().decode(OrbitReviewDecodedBranchList.self, from: data)
            let mapped = decoded.branches.map {
                OrbitGitBranchRecord(
                    name: $0.name,
                    isCurrent: $0.is_current ?? false,
                    upstream: $0.upstream,
                    worktreePath: $0.checked_out_worktree_path
                )
            }
            store.workbench.setGitBranches(mapped, forWorkspaceKey: wsKey)
            return mapped
        } catch {
            store.lastActionError = error.localizedDescription
            return store.workbench.gitBranchesByWorkspaceKey[wsKey] ?? []
        }
    }

    static func checkoutBranch(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String,
        branch: String,
        create: Bool,
        startPoint: String? = nil
    ) async -> Bool {
        guard let desktop = store.desktopBridge, !hostId.isEmpty, !cwd.isEmpty else {
            store.showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let trimmed = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.gitCheckoutBranchJson(
                    hostId: hostId,
                    cwd: cwd,
                    branch: trimmed,
                    create: create,
                    startPoint: startPoint
                )
            }
            store.showToast(
                create
                    ? OrbitL10n.fmt("Created & switched to %@", trimmed)
                    : OrbitL10n.fmt("Switched to branch %@", trimmed),
                style: .success
            )
            _ = await fetchBranches(store: store, hostId: hostId, cwd: cwd)
            refreshBothModes(store: store, hostId: hostId, cwd: cwd)
            return true
        } catch {
            store.lastActionError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    static func fetchUntrackedDiff(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String,
        wsKey: String,
        path: String
    ) async -> FfiDiffFile? {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else { return nil }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let cacheKey = "\(wsKey)::\(trimmed)"
        store.workbench.pendingUntrackedDiffPathsByWorkspaceKey[wsKey, default: []].insert(trimmed)

        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.fetchGitDiff(hostId: hostId, cwd: cwd, path: trimmed, staged: false)
        }
        let review = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.gitReviewForMode(hostId: hostId, cwd: cwd, path: trimmed, staged: false)
        }
        if let matched = review.diffFiles.first(where: { $0.path == trimmed }) ?? review.diffFiles.first,
           !matched.lines.isEmpty
        {
            store.workbench.setUntrackedFileDiff(matched, forKey: cacheKey)
            return matched
        }
        return store.workbench.untrackedFileDiffsByKey[cacheKey]
    }

    static func readWorkspaceFileText(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String,
        path: String
    ) async -> String? {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else { return nil }
        let cacheKey = OrbitMacAppStore.filePreviewCacheKey(hostId: hostId, cwd: cwd, path: path)
        if let cached = store.ui.filePreviewsByKey[cacheKey], !cached.content.isEmpty {
            return cached.content
        }
        do {
            let file: FfiWorkspaceFile = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.readWorkspaceFile(hostId: hostId, cwd: cwd, path: path)
            }
            return file.content
        } catch {
            return nil
        }
    }

    static func fetchPrStatus(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String
    ) async -> FfiPrStatusView? {
        guard !hostId.isEmpty, !cwd.isEmpty else { return nil }
        return await store.fetchGitPrStatus(hostId: hostId, cwd: cwd)
    }

    static func refreshStashesAndConflicts(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String
    ) async -> (stashes: [GitStashEntry], conflicts: [GitConflictFile], rebase: GitRebaseStatus?) {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else {
            return ([], [], nil)
        }
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: cwd)
        async let stashesTask: [GitStashEntry] = {
            (try? await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.gitStashList(hostId: hostId, cwd: cwd).entries
            }) ?? []
        }()
        async let conflictsTask: [GitConflictFile] = {
            (try? await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.gitConflicts(hostId: hostId, cwd: cwd).files
            }) ?? []
        }()
        async let rebaseTask: GitRebaseStatus? = {
            try? await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.gitRebaseStatus(hostId: hostId, cwd: cwd)
            }
        }()
        let (stashes, conflicts, rebase) = await (stashesTask, conflictsTask, rebaseTask)
        store.workbench.setGitStashes(stashes, forWorkspaceKey: wsKey)
        store.workbench.gitConflictsByWorkspaceKey[wsKey] = conflicts
        if let rebase {
            store.workbench.gitRebaseStatusByWorkspaceKey[wsKey] = rebase
        } else {
            store.workbench.gitRebaseStatusByWorkspaceKey.removeValue(forKey: wsKey)
        }
        return (stashes, conflicts, rebase)
    }
}
