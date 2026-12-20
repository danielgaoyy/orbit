import SwiftUI

// MARK: - Heuristics & Strict Typed-Filename Discard Gate

enum GitDiffHeuristics {
    static let lockfileNames: Set<String> = [
        "cargo.lock",
        "package-lock.json",
        "pnpm-lock.yaml",
        "yarn.lock",
        "podfile.lock",
        "bun.lock",
        "bun.lockb",
        "gemfile.lock",
        "composer.lock"
    ]

    static func shouldAutoCollapse(path: String) -> Bool {
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        let lowerPath = normalized.lowercased()
        let baseName = OrbitPathLogic.basename(normalized).lowercased()

        if lockfileNames.contains(baseName) {
            return true
        }
        if lowerPath.contains("uniffi") {
            return true
        }
        if lowerPath.hasPrefix("generated/") || lowerPath.contains("/generated/") {
            return true
        }
        if lowerPath.hasSuffix(".pbxproj") {
            return true
        }
        return false
    }

    /// Strict typed-filename confirmation gate for destructive `git discard` (H-41):
    /// requires typing either the exact target path or its exact basename, strictly preserving
    /// literal trailing whitespace (never trimming user input).
    static func matchesDiscardConfirmation(targetPath: String, userInput: String) -> Bool {
        guard !targetPath.isEmpty,
              !userInput.isEmpty,
              !targetPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        if userInput == targetPath {
            return true
        }
        let base = exactBasename(targetPath)
        return !base.isEmpty && userInput == base
    }

    static func exactBasename(_ path: String) -> String {
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        if let slashIdx = normalized.lastIndex(of: "/") {
            return String(normalized[normalized.index(after: slashIdx)...])
        }
        return normalized
    }
}

// MARK: - Lightweight Diff Projection Cache Types

struct DiffFileDigest: Equatable, Sendable {
    let path: String
    let additions: UInt32
    let deletions: UInt32
    let lineCount: Int
    let diffRevision: UInt64
    let linesContentHash: UInt64

    init(file: FfiDiffFile, diffRevision: UInt64 = 0) {
        self.path = file.path
        self.additions = file.additions
        self.deletions = file.deletions
        self.lineCount = file.lines.count
        self.diffRevision = diffRevision
        var h: UInt64 = 14_695_981_039_346_656_037
        let prime: UInt64 = 1_099_511_628_211
        for line in file.lines {
            let kindTag: UInt64 = {
                switch line.kind {
                case .added: return 1
                case .removed: return 2
                case .context: return 3
                case .hunkHeader: return 4
                case .meta: return 5
                }
            }()
            h = (h ^ kindTag) &* prime
            h = (h ^ UInt64(line.oldLine ?? 0)) &* prime
            h = (h ^ UInt64(line.newLine ?? 0)) &* prime
            for byte in line.content.utf8 {
                h = (h ^ UInt64(byte)) &* prime
            }
            h = (h ^ 0xFF) &* prime
        }
        self.linesContentHash = h
    }
}

struct ReviewRevisionKey: Equatable, Sendable {
    let hostId: String
    let cwd: String
    let revision: UInt64
    let statusRevision: UInt64
    let diffRevision: UInt64
    let cwdIdentityEpoch: UInt64
    let diffFileCount: Int
    let changedFileCount: Int
    let staged: Bool

    init(_ review: FfiGitReview) {
        self.hostId = review.hostId
        self.cwd = review.cwd
        self.revision = review.revision
        self.statusRevision = review.statusRevision
        self.diffRevision = review.diffRevision
        self.cwdIdentityEpoch = review.cwdIdentityEpoch
        self.diffFileCount = review.diffFiles.count
        self.changedFileCount = review.changedFiles.count
        self.staged = review.staged
    }
}

struct DiffProjectionKey: Equatable, Sendable {
    let scope: OrbitGitReviewScope
    let targetHostId: String
    let targetCwd: String
    let matchesStoreTarget: Bool
    let localReviewVersion: UInt64
    let unstagedKey: ReviewRevisionKey?
    let stagedKey: ReviewRevisionKey?
    let storeReviewKey: ReviewRevisionKey?
    let storeStagedMode: Bool
    let storeStagedCacheDigest: [DiffFileDigest]
    let storeUnstagedCacheDigest: [DiffFileDigest]
    let trimmedLowerFilter: String
    let fallbackDigest: [DiffFileDigest]
}

struct CachedDiffProjection: Sendable {
    var key: DiffProjectionKey? = nil
    var contentRevision: UInt64 = 0
    var baseDiffFiles: [FfiDiffFile] = []
    var effectiveDiffFiles: [FfiDiffFile] = []
    var filteredDiffFiles: [FfiDiffFile] = []
    var totalChangedCount: Int = 0
    var totalAdditions: Int = 0
    var totalDeletions: Int = 0
    var untrackedPaths: Set<String> = []
    var stagedPaths: Set<String> = []
    var unstagedPaths: Set<String> = []
    var autoCollapsedByPath: [String: Bool] = [:]
    var hunkOffsetsByPath: [String: [Int]] = [:]
    var gutterDigitsByPath: [String: Int] = [:]
}

struct DiffProjectionBuildInput: Sendable {
    let key: DiffProjectionKey
    let contentRevision: UInt64
    let unstaged: FfiGitReview?
    let staged: FfiGitReview?
    let storeFallbackFiles: [FfiDiffFile]
    let activeChangedFiles: [FfiGitFileEntry]
    let sessionFallbackFiles: [FfiDiffFile]
    let untrackedLabel: String
    let changedFileFormat: String
    let unstagedSeparatorLabel: String
    let stagedSeparatorLabel: String

    var totalLineCount: Int {
        var total = 0
        if let u = unstaged {
            for f in u.diffFiles { total += f.lines.count }
        }
        if let s = staged {
            for f in s.diffFiles { total += f.lines.count }
        }
        for f in storeFallbackFiles { total += f.lines.count }
        for f in sessionFallbackFiles { total += f.lines.count }
        return total
    }
}

enum GitDiffProjectionBuilder {
    static let backgroundOffloadLineThreshold = 2_000

    static func build(from input: DiffProjectionBuildInput) -> CachedDiffProjection {
        let key = input.key
        let unstaged = input.unstaged
        let staged = input.staged

        func syntheticEntry(for entry: FfiGitFileEntry) -> FfiDiffFile {
            let label = entry.untracked
                ? input.untrackedLabel
                : String(format: input.changedFileFormat, entry.status)
            return FfiDiffFile(
                path: entry.path,
                additions: entry.untracked ? 1 : 0,
                deletions: 0,
                lines: [
                    FfiDiffLine(
                        kind: .hunkHeader,
                        oldLine: nil,
                        newLine: nil,
                        content: label
                    )
                ]
            )
        }

        var stagedSet = Set<String>()
        var unstagedSet = Set<String>()
        for f in (staged?.diffFiles ?? []) {
            stagedSet.insert(f.path)
        }
        for f in (unstaged?.diffFiles ?? []) {
            unstagedSet.insert(f.path)
        }
        for entry in (unstaged?.changedFiles ?? staged?.changedFiles ?? input.activeChangedFiles) {
            if entry.staged {
                stagedSet.insert(entry.path)
            }
            if !entry.staged || entry.untracked {
                unstagedSet.insert(entry.path)
            }
        }

        let baseFiles: [FfiDiffFile]
        if unstaged == nil && staged == nil {
            baseFiles = input.storeFallbackFiles
        } else {
            switch key.scope {
            case .staged:
                let base = staged?.diffFiles ?? []
                var seen = Set(base.map(\.path))
                var merged = base
                for entry in (staged?.changedFiles ?? unstaged?.changedFiles ?? []) where entry.staged && !seen.contains(entry.path) {
                    seen.insert(entry.path)
                    merged.append(syntheticEntry(for: entry))
                }
                baseFiles = merged

            case .workingTree:
                let base = unstaged?.diffFiles ?? []
                var seen = Set(base.map(\.path))
                var merged = base
                for entry in (unstaged?.changedFiles ?? staged?.changedFiles ?? []) where (!entry.staged || entry.untracked) && !seen.contains(entry.path) {
                    seen.insert(entry.path)
                    merged.append(syntheticEntry(for: entry))
                }
                baseFiles = merged

            case .all:
                var mergedByPath: [String: FfiDiffFile] = [:]
                var orderedPaths: [String] = []
                for file in (unstaged?.diffFiles ?? []) {
                    mergedByPath[file.path] = file
                    orderedPaths.append(file.path)
                }
                for file in (staged?.diffFiles ?? []) {
                    if let existing = mergedByPath[file.path] {
                        let unstagedDivider = FfiDiffLine(
                            kind: .meta,
                            oldLine: nil,
                            newLine: nil,
                            content: "── \(input.unstagedSeparatorLabel) ──"
                        )
                        let stagedDivider = FfiDiffLine(
                            kind: .meta,
                            oldLine: nil,
                            newLine: nil,
                            content: "── \(input.stagedSeparatorLabel) ──"
                        )
                        var combinedLines: [FfiDiffLine] = []
                        combinedLines.reserveCapacity(existing.lines.count + file.lines.count + 2)
                        combinedLines.append(unstagedDivider)
                        combinedLines.append(contentsOf: existing.lines)
                        combinedLines.append(stagedDivider)
                        combinedLines.append(contentsOf: file.lines)
                        mergedByPath[file.path] = FfiDiffFile(
                            path: file.path,
                            additions: existing.additions + file.additions,
                            deletions: existing.deletions + file.deletions,
                            lines: combinedLines
                        )
                    } else {
                        mergedByPath[file.path] = file
                        orderedPaths.append(file.path)
                    }
                }
                for entry in (unstaged?.changedFiles ?? staged?.changedFiles ?? []) where mergedByPath[entry.path] == nil {
                    mergedByPath[entry.path] = syntheticEntry(for: entry)
                    orderedPaths.append(entry.path)
                }
                baseFiles = orderedPaths.compactMap { mergedByPath[$0] }
            }
        }

        let effectiveFiles: [FfiDiffFile]
        if key.scope == .all && baseFiles.isEmpty && key.matchesStoreTarget {
            effectiveFiles = input.sessionFallbackFiles
        } else {
            effectiveFiles = baseFiles
        }

        let filteredFiles: [FfiDiffFile]
        if key.trimmedLowerFilter.isEmpty {
            filteredFiles = effectiveFiles
        } else {
            let q = key.trimmedLowerFilter
            filteredFiles = effectiveFiles.filter { file in
                file.path.lowercased().contains(q)
                    || OrbitPathLogic.basename(file.path).lowercased().contains(q)
            }
        }

        var totalAdds = 0
        var totalDels = 0
        var autoCollapsed: [String: Bool] = [:]
        var hunkOffsets: [String: [Int]] = [:]
        var gutterDigits: [String: Int] = [:]
        autoCollapsed.reserveCapacity(effectiveFiles.count)
        hunkOffsets.reserveCapacity(effectiveFiles.count)
        gutterDigits.reserveCapacity(effectiveFiles.count)

        for file in effectiveFiles {
            totalAdds += Int(file.additions)
            totalDels += Int(file.deletions)
            autoCollapsed[file.path] = GitDiffHeuristics.shouldAutoCollapse(path: file.path)

            var offsets: [Int] = []
            var maxLineNo: UInt32 = 0
            for (idx, line) in file.lines.enumerated() {
                if line.kind == .hunkHeader {
                    offsets.append(idx)
                }
                if let oldLine = line.oldLine, oldLine > maxLineNo {
                    maxLineNo = oldLine
                }
                if let newLine = line.newLine, newLine > maxLineNo {
                    maxLineNo = newLine
                }
            }
            hunkOffsets[file.path] = offsets
            gutterDigits[file.path] = max(2, String(max(1, maxLineNo)).count)
        }

        var untracked: Set<String> = []
        for entry in input.activeChangedFiles where entry.untracked || entry.status.contains("?") {
            untracked.insert(entry.path)
        }

        return CachedDiffProjection(
            key: key,
            contentRevision: input.contentRevision,
            baseDiffFiles: baseFiles,
            effectiveDiffFiles: effectiveFiles,
            filteredDiffFiles: filteredFiles,
            totalChangedCount: max(effectiveFiles.count, input.activeChangedFiles.count),
            totalAdditions: totalAdds,
            totalDeletions: totalDels,
            untrackedPaths: untracked,
            stagedPaths: stagedSet,
            unstagedPaths: unstagedSet,
            autoCollapsedByPath: autoCollapsed,
            hunkOffsetsByPath: hunkOffsets,
            gutterDigitsByPath: gutterDigits
        )
    }
}

/// Isolated observer for `.all` empty-review fallback so `GitDiffWorkspacePanel` never re-renders
/// at 20–40 Hz on streaming assistant token deltas (I21-01).
struct SessionTurnDiffsFallbackBridge: View {
    @ObservedObject var stageState: OrbitStageStreamState
    let onUpdate: ([FfiDiffFile]) -> Void

    private var digest: [DiffFileDigest] {
        (stageState.agentStage?.sessionTurnDiffs ?? []).map { DiffFileDigest(file: $0) }
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                onUpdate(stageState.agentStage?.sessionTurnDiffs ?? [])
            }
            .onChange(of: digest) {
                onUpdate(stageState.agentStage?.sessionTurnDiffs ?? [])
            }
    }
}
