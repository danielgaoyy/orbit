import Foundation
import os
import OrbitAppleLogic
import OrbitCoreFFI

// MARK: - Deliverables, Touched Files & Formatting Helpers

extension OrbitMacStageOverviewLogic {
    // MARK: - Deliverables (Pull Requests, Artifacts & Links)

    /// Merges `insights.pullRequests` with optimistic `sessionCreatedPrs`, deduplicating by URL
    /// and `repo#number` while preserving richer titles and latest sequence numbers.
    public static func mergePullRequests(
        insightsPrs: [FfiSessionPullRequest],
        sessionCreatedPrs: [FfiSessionPullRequest]
    ) -> [FfiSessionPullRequest] {
        guard !insightsPrs.isEmpty || !sessionCreatedPrs.isEmpty else { return [] }
        var byKey: [String: FfiSessionPullRequest] = [:]
        var keyByRepoNum: [String: String] = [:]

        func absorb(_ pr: FfiSessionPullRequest) {
            let trimmedUrl = pr.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedUrl.isEmpty else { return }
            let urlKey = normalizeUrlKey(trimmedUrl)
            let repoNumKey: String? = (!pr.repo.isEmpty && pr.number > 0)
                ? "\(pr.repo.lowercased())#\(pr.number)"
                : nil
            let existingKey = byKey[urlKey] != nil
                ? urlKey
                : (repoNumKey.flatMap { keyByRepoNum[$0] } ?? urlKey)

            if let existing = byKey[existingKey] {
                let bestTitle: String? = {
                    if let t = pr.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                        return t
                    }
                    return existing.title
                }()
                let bestRepo = existing.repo.isEmpty ? pr.repo : existing.repo
                let bestNum = max(existing.number, pr.number)
                let bestSeq = max(existing.lastSeq, pr.lastSeq)
                byKey[existingKey] = FfiSessionPullRequest(
                    url: existing.url,
                    number: bestNum,
                    repo: bestRepo,
                    title: bestTitle,
                    lastSeq: bestSeq
                )
            } else {
                byKey[existingKey] = pr
            }
            if let repoNumKey {
                keyByRepoNum[repoNumKey] = existingKey
            }
        }

        for pr in insightsPrs { absorb(pr) }
        for pr in sessionCreatedPrs { absorb(pr) }

        return byKey.values.sorted { lhs, rhs in
            if lhs.lastSeq != rhs.lastSeq { return lhs.lastSeq > rhs.lastSeq }
            if lhs.number != rhs.number { return lhs.number > rhs.number }
            return lhs.url < rhs.url
        }
    }

    public static func collectArtifacts(
        hostArtifacts: [FfiArtifactSummary],
        workspaceId: String?,
        agentId: String?
    ) -> [FfiArtifactSummary] {
        guard !hostArtifacts.isEmpty else { return [] }
        let filtered = hostArtifacts.filter { item in
            if let agentId, !agentId.isEmpty {
                if let itemAgent = item.agentId, !itemAgent.isEmpty {
                    return itemAgent == agentId
                }
                return workspaceId.map { !$0.isEmpty ? item.workspaceId == $0 : true } ?? true
            }
            return workspaceId.map { !$0.isEmpty ? item.workspaceId == $0 : true } ?? true
        }
        // Schwartzian transform: parse RFC3339 timestamps once per item instead of O(N log N) inside `.sorted`.
        let keyed: [(item: FfiArtifactSummary, updatedMs: Int64)] = filtered.map { item in
            (item, parseRfc3339Ms(item.updatedAtRfc3339))
        }
        return keyed.sorted { lhs, rhs in
            if lhs.updatedMs != rhs.updatedMs { return lhs.updatedMs > rhs.updatedMs }
            return lhs.item.version > rhs.item.version
        }.map(\.item)
    }

    public static func buildLinks(
        localUrls: [String],
        externalLinks: [FfiSessionLink]
    ) -> [OrbitOverviewLinkItem] {
        var seen: Set<String> = []
        var out: [OrbitOverviewLinkItem] = []

        for raw in localUrls {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = normalizeUrlKey(trimmed)
            guard seen.insert(key).inserted else { continue }
            let (label, host) = formatLocalPreviewLabel(trimmed)
            out.append(OrbitOverviewLinkItem(kind: .local, url: trimmed, label: label, host: host))
        }

        for link in externalLinks {
            let trimmed = link.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = normalizeUrlKey(trimmed)
            guard seen.insert(key).inserted else { continue }
            let label = !link.label.isEmpty ? link.label : (!link.host.isEmpty ? link.host : trimmed)
            out.append(OrbitOverviewLinkItem(kind: .external, url: trimmed, label: label, host: link.host))
        }

        return out
    }

    // MARK: - Touched & Modified Files (with Minimal Disambiguating Dir Hints)

    public static func mergeAndFormatTouchedFiles(
        insightsFiles: [FfiSessionTouchedFile],
        sessionTurnDiffs: [FfiDiffFile]
    ) -> [OrbitOverviewTouchedFileItem] {
        var byPath: [String: FfiSessionTouchedFile] = [:]
        for file in insightsFiles {
            byPath[file.path] = file
        }
        for diff in sessionTurnDiffs {
            if var existing = byPath[diff.path] {
                if existing.action == .read {
                    existing.action = .edited
                }
                existing.additions = max(existing.additions, diff.additions)
                existing.deletions = max(existing.deletions, diff.deletions)
                byPath[diff.path] = existing
            } else {
                byPath[diff.path] = FfiSessionTouchedFile(
                    path: diff.path,
                    displayPath: diff.path,
                    action: .edited,
                    additions: diff.additions,
                    deletions: diff.deletions,
                    lastSeq: 0
                )
            }
        }

        let ordered = byPath.values.sorted { lhs, rhs in
            let lMod = lhs.action != .read
            let rMod = rhs.action != .read
            if lMod != rMod { return lMod }
            if lhs.lastSeq != rhs.lastSeq { return lhs.lastSeq > rhs.lastSeq }
            return lhs.displayPath.localizedStandardCompare(rhs.displayPath) == .orderedAscending
        }

        struct Parsed {
            let file: FfiSessionTouchedFile
            let basename: String
            let dirParts: [String]
        }

        let parsed: [Parsed] = ordered.map { file in
            let normalized = (file.displayPath.isEmpty ? file.path : file.displayPath)
                .replacingOccurrences(of: "\\", with: "/")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let parts = normalized.split(separator: "/").map(String.init)
            let basename = parts.last ?? file.path
            let dirParts = parts.count > 1 ? Array(parts.dropLast()) : []
            return Parsed(file: file, basename: basename, dirParts: dirParts)
        }

        var byBasename: [String: [Parsed]] = [:]
        for item in parsed {
            byBasename[item.basename.lowercased(), default: []].append(item)
        }

        var dirHintByPath: [String: String?] = [:]
        for bucket in byBasename.values {
            if bucket.count <= 1 {
                if let only = bucket.first {
                    dirHintByPath[only.file.path] = nil
                }
                continue
            }
            for item in bucket {
                if item.dirParts.isEmpty {
                    dirHintByPath[item.file.path] = nil
                    continue
                }
                var chosen = item.dirParts.joined(separator: "/")
                for depth in 1...item.dirParts.count {
                    let candidate = item.dirParts.suffix(depth).joined(separator: "/")
                    let collides = bucket.contains { other in
                        other.file.path != item.file.path
                            && other.dirParts.suffix(depth).joined(separator: "/") == candidate
                    }
                    if !collides {
                        chosen = candidate
                        break
                    }
                }
                dirHintByPath[item.file.path] = chosen
            }
        }

        return parsed.map { item in
            OrbitOverviewTouchedFileItem(
                path: item.file.path,
                displayPath: item.file.displayPath.isEmpty ? item.file.path : item.file.displayPath,
                basename: item.basename,
                dirHint: dirHintByPath[item.file.path] ?? nil,
                action: item.file.action,
                additions: item.file.additions,
                deletions: item.file.deletions,
                lastSeq: item.file.lastSeq
            )
        }
    }

    public static func splitTouchedFiles(
        _ files: [OrbitOverviewTouchedFileItem]
    ) -> (modified: [OrbitOverviewTouchedFileItem], read: [OrbitOverviewTouchedFileItem]) {
        var modified: [OrbitOverviewTouchedFileItem] = []
        var read: [OrbitOverviewTouchedFileItem] = []
        for item in files {
            if item.isModified {
                modified.append(item)
            } else {
                read.append(item)
            }
        }
        return (modified, read)
    }

    public static func aggregateTouchedFiles(
        _ files: [OrbitOverviewTouchedFileItem]
    ) -> OrbitOverviewTouchedFilesAggregate {
        var modifiedCount = 0
        var additions = 0
        var deletions = 0
        for file in files {
            if file.isModified { modifiedCount += 1 }
            additions += Int(file.additions)
            deletions += Int(file.deletions)
        }
        return OrbitOverviewTouchedFilesAggregate(
            fileCount: files.count,
            modifiedCount: modifiedCount,
            additions: additions,
            deletions: deletions
        )
    }

    /// Normalized path comparison so touched-file active highlights match regardless of workspace prefix
    /// or leading `./` / slash conventions.
    public static func doesTouchedFileMatchOpenPath(
        filePath: String,
        openPath: String?,
        cwd: String
    ) -> Bool {
        guard let openPath, !openPath.isEmpty else { return false }
        let normFile = OrbitLinkTargetParser.normalizeWorkspacePathCandidate(filePath, cwd: cwd)
        let normOpen = OrbitLinkTargetParser.normalizeWorkspacePathCandidate(openPath, cwd: cwd)
        guard !normFile.isEmpty && !normOpen.isEmpty else { return false }
        if normFile == normOpen { return true }
        return normFile.hasSuffix("/\(normOpen)") || normOpen.hasSuffix("/\(normFile)")
    }

    // MARK: - Formatting Helpers (Live Timers, Elapsed Durations & Background Logs)

    public static func formatTimerCountdown(fireAtMs: UInt64, nowMs: Int64) -> String {
        let remainingMs = max(0, Int64(fireAtMs) - nowMs)
        let totalSecs = Int((remainingMs + 999) / 1_000)
        if totalSecs <= 0 { return "0s" }
        let hours = totalSecs / 3_600
        let mins = (totalSecs % 3_600) / 60
        let secs = totalSecs % 60
        if hours > 0 {
            return String(format: "%dh %02dm", hours, mins)
        }
        if mins > 0 {
            return String(format: "%dm %02ds", mins, secs)
        }
        return "\(secs)s"
    }

    public static func formatDurationCompact(milliseconds: Int64) -> String {
        let totalSecs = max(0, Int(milliseconds / 1_000))
        if totalSecs < 60 { return "\(totalSecs)s" }
        let mins = totalSecs / 60
        let secs = totalSecs % 60
        if mins < 60 { return secs > 0 ? "\(mins)m \(secs)s" : "\(mins)m" }
        let hours = mins / 60
        let remMins = mins % 60
        return remMins > 0 ? "\(hours)h \(remMins)m" : "\(hours)h"
    }

    public static func formatGoalDuration(seconds: UInt64) -> String {
        formatDurationCompact(milliseconds: Int64(seconds) * 1_000)
    }

    public static func computeGoalElapsedSeconds(goal: FfiGoalRunRecord, nowMs: Int64) -> UInt64 {
        let isLive = goal.status == .running || goal.status == .verifying
        guard isLive else { return goal.activeDurationSecs }
        let deltaMs = max(0, nowMs - Int64(goal.updatedAtMs))
        return goal.activeDurationSecs + UInt64(deltaMs / 1_000)
    }

    public static func cleanBackgroundOutputPreview(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let ignoredPrefixes = [
            "created at:",
            "completed at:",
            "tool is running as a background task",
            "task logs are available at:",
            "task description:",
            "log output:",
        ]
        var kept: [String] = []
        for rawLine in raw.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            if ignoredPrefixes.contains(where: { lower.hasPrefix($0) }) {
                continue
            }
            if lower.hasPrefix("<truncated ") && lower.hasSuffix(" lines>") {
                continue
            }
            kept.append(rawLine)
        }
        let joined = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }

    // MARK: - Shared Internal Helpers

    static func normalizePath(_ raw: String) -> String {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    private static func normalizeUrlKey(_ raw: String) -> String {
        var key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while key.hasSuffix("/") {
            key.removeLast()
        }
        return key
    }

    private static func formatLocalPreviewLabel(_ rawUrl: String) -> (label: String, host: String) {
        guard let url = URL(string: rawUrl), let host = url.host else {
            return (rawUrl, rawUrl)
        }
        let hostPort = url.port.map { "\(host):\($0)" } ?? host
        var cleanPath = url.path == "/" ? "" : url.path
        while cleanPath.hasSuffix("/") {
            cleanPath.removeLast()
        }
        return (cleanPath.isEmpty ? hostPort : "\(hostPort)\(cleanPath)", hostPort)
    }

    private struct CachedRfc3339Formatters: @unchecked Sendable {
        let fractional: ISO8601DateFormatter
        let standard: ISO8601DateFormatter
    }

    private static let rfc3339Lock = OSAllocatedUnfairLock<CachedRfc3339Formatters>(
        initialState: {
            let frac = ISO8601DateFormatter()
            frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let std = ISO8601DateFormatter()
            std.formatOptions = [.withInternetDateTime]
            return CachedRfc3339Formatters(fractional: frac, standard: std)
        }()
    )

    static func parseRfc3339Ms(_ rfc3339: String) -> Int64 {
        guard !rfc3339.isEmpty else { return 0 }
        return rfc3339Lock.withLock { fmt in
            if let date = fmt.fractional.date(from: rfc3339) {
                return Int64(date.timeIntervalSince1970 * 1000)
            }
            if let date = fmt.standard.date(from: rfc3339) {
                return Int64(date.timeIntervalSince1970 * 1000)
            }
            return 0
        }
    }
}
