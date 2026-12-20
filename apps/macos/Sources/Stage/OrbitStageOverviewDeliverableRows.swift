import AppKit
import OrbitAppleDesign
import OrbitCoreFFI
import SwiftUI

// MARK: - Tier 2 & 3 Rows (PRs, Artifacts, Links, Side Questions, Touched Files)

struct OrbitOverviewPullRequestRow: View {
    let pr: FfiSessionPullRequest
    let onOpen: () -> Void

    private var displayTitle: String {
        if let title = pr.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        return "\(pr.repo)#\(pr.number)"
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 7) {
                Image(systemName: "arrow.triangle.pull")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                    .frame(width: 15, height: 15)

                Text(displayTitle)
                    .font(.system(size: 13))
                    .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text("#\(pr.number)")
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)

                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(OrbitMacGlassVibrancy.tertiaryLabel)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitMacGlassRowButtonStyle(cornerRadius: 9))
        .help(pr.url)
    }
}

struct OrbitOverviewArtifactRow: View {
    let artifact: FfiArtifactSummary
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 7) {
                Image(systemName: symbolForKind(artifact.kind))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                    .frame(width: 15, height: 15)

                Text(artifact.title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if artifact.version > 1 {
                    Text("v\(artifact.version)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(OrbitMacGlassVibrancy.tertiaryLabel)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitMacGlassRowButtonStyle(isSelected: isSelected, cornerRadius: 9))
    }

    private func symbolForKind(_ kind: FfiArtifactKind) -> String {
        switch kind {
        case .html: return "globe"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .markdown: return "doc.richtext"
        case .svg: return "photo"
        case .mermaid: return "point.3.connected.trianglepath.dotted"
        case .mcpApp: return "app.badge"
        }
    }
}

struct OrbitOverviewLinkRow: View {
    let item: OrbitOverviewLinkItem
    let isSelected: Bool
    var metadataService: OrbitOverviewLinkMetadataService = .shared
    let onOpen: (_ resolvedTitle: String?) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let resolvedMeta = metadataService.metadata(for: item.url)
        let favicon = metadataService.favicon(for: item.url)
        let fetchedTitle: String? = resolvedMeta?.title
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let displayTitle = fetchedTitle ?? item.label
        let hasResolvedPageTitle = fetchedTitle != nil
        let tooltipText: String = {
            if let fetchedTitle, fetchedTitle != item.url {
                return "\(fetchedTitle)\n\(item.url)"
            }
            return item.url
        }()

        Button {
            onOpen(fetchedTitle)
        } label: {
            HStack(spacing: 7) {
                Group {
                    if let favicon {
                        Image(nsImage: favicon)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 15, height: 15)
                            .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                    } else {
                        Image(systemName: item.kind == .local ? "globe" : "link")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                            .frame(width: 15, height: 15)
                    }
                }
                .animation(
                    OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                    value: favicon != nil
                )

                Text(displayTitle)
                    .font(
                        item.kind == .local && !hasResolvedPageTitle
                            ? .system(size: 12.5, weight: isSelected ? .semibold : .regular, design: .monospaced)
                            : .system(size: 13, weight: isSelected ? .semibold : .regular)
                    )
                    .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if item.kind == .local && hasResolvedPageTitle, !item.host.isEmpty {
                    Text(item.host)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(OrbitMacGlassVibrancy.tertiaryLabel)
                        .lineLimit(1)
                }

                Image(systemName: item.kind == .local ? "arrow.right" : "arrow.up.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(OrbitMacGlassVibrancy.tertiaryLabel)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitMacGlassRowButtonStyle(isSelected: isSelected, cornerRadius: 9))
        .help(tooltipText)
        .task(id: item.url) {
            metadataService.prefetchIfNeeded(url: item.url, isLocal: item.kind == .local)
        }
    }
}

public struct OrbitOverviewSideQuestionEntry: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let storageKey: String
    public let threadKey: String
    public let threadLabel: String?
    public let text: String
    public let isStreaming: Bool

    public init(
        id: String,
        storageKey: String,
        threadKey: String,
        threadLabel: String?,
        text: String,
        isStreaming: Bool
    ) {
        self.id = id
        self.storageKey = storageKey
        self.threadKey = threadKey
        self.threadLabel = threadLabel
        self.text = text
        self.isStreaming = isStreaming
    }
}

public enum OrbitOverviewSideQuestionAggregationLogic {
    public static func collectEntries(
        hostId: String,
        agentId: String,
        sideQuestionsByThreadKey: [String: [OrbitSideQuestionMessage]],
        streamingByThreadKey: [String: Bool],
        legacyMessages: [OrbitSideQuestionMessage],
        legacyIsStreaming: Bool
    ) -> (entries: [OrbitOverviewSideQuestionEntry], anyStreaming: Bool) {
        let trimmedAgent = agentId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAgent = (trimmedAgent.isEmpty || trimmedAgent == OrbitSessionScopeKey.draftAgentId) ? "" : trimmedAgent
        let prefix = "\(hostId)::\(cleanAgent)::"

        struct ThreadBucket {
            let storageKey: String
            let threadKey: String
            let userMessages: [OrbitSideQuestionMessage]
            let isStreaming: Bool
        }

        var bucketsByThreadKey: [String: ThreadBucket] = [:]
        for (storageKey, messages) in sideQuestionsByThreadKey where storageKey.hasPrefix(prefix) {
            let suffix = String(storageKey.dropFirst(prefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let threadKey = suffix.isEmpty ? "default" : suffix
            let userMessages = messages.filter {
                $0.isUser && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            let isStreaming = streamingByThreadKey[storageKey] ?? false
            guard !userMessages.isEmpty || isStreaming else { continue }
            bucketsByThreadKey[threadKey] = ThreadBucket(
                storageKey: storageKey,
                threadKey: threadKey,
                userMessages: userMessages,
                isStreaming: isStreaming
            )
        }

        // Preserve backward compatibility with legacy single-thread mirror when scoped storage is empty.
        if bucketsByThreadKey["default"] == nil {
            let legacyUserMessages = legacyMessages.filter {
                $0.isUser && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if !legacyUserMessages.isEmpty {
                let defaultStorageKey = "\(prefix)default"
                bucketsByThreadKey["default"] = ThreadBucket(
                    storageKey: defaultStorageKey,
                    threadKey: "default",
                    userMessages: legacyUserMessages,
                    isStreaming: streamingByThreadKey[defaultStorageKey] ?? legacyIsStreaming
                )
            }
        }

        let orderedBuckets = bucketsByThreadKey.values.sorted { lhs, rhs in
            if lhs.isStreaming != rhs.isStreaming {
                return lhs.isStreaming && !rhs.isStreaming
            }
            if lhs.threadKey == "default" && rhs.threadKey != "default" {
                return true
            }
            if rhs.threadKey == "default" && lhs.threadKey != "default" {
                return false
            }
            return lhs.threadKey < rhs.threadKey
        }

        let showThreadBadges = orderedBuckets.count > 1
        var entries: [OrbitOverviewSideQuestionEntry] = []
        var anyStreaming = false

        for (bucketIndex, bucket) in orderedBuckets.enumerated() {
            if bucket.isStreaming {
                anyStreaming = true
            }
            let badge: String? = {
                guard showThreadBadges else { return nil }
                return bucket.threadKey == "default" ? "/btw" : "#\(bucketIndex + 1)"
            }()
            let reversedMessages = Array(bucket.userMessages.reversed())
            for (msgIdx, msg) in reversedMessages.enumerated() {
                entries.append(
                    OrbitOverviewSideQuestionEntry(
                        id: "\(bucket.storageKey)::\(msg.id)",
                        storageKey: bucket.storageKey,
                        threadKey: bucket.threadKey,
                        threadLabel: badge,
                        text: msg.text,
                        isStreaming: bucket.isStreaming && msgIdx == 0
                    )
                )
            }
        }

        return (entries, anyStreaming)
    }
}

struct OrbitOverviewSideQuestionRow: View {
    let text: String
    var threadLabel: String? = nil
    let isStreaming: Bool
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 7) {
                if isStreaming {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                        .frame(width: 15, height: 15)
                } else {
                    Image(systemName: "bubble.left.and.text.bubble.right")
                        .font(.system(size: 11))
                        .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                        .frame(width: 15, height: 15)
                }

                Text(text)
                    .font(.system(size: 13))
                    .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let threadLabel, !threadLabel.isEmpty {
                    Text(threadLabel)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(OrbitMacGlassVibrancy.subtlePillFill, in: Capsule())
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitMacGlassRowButtonStyle(isSelected: isSelected, cornerRadius: 9))
    }
}

struct OrbitOverviewTouchedFileRow: View {
    let file: OrbitOverviewTouchedFileItem
    let isSelected: Bool
    let palette: OrbitPalette
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 7) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                    .padding(.leading, 2)

                HStack(spacing: 4) {
                    Text(file.basename)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                        .lineLimit(1)

                    if let dirHint = file.dirHint, !dirHint.isEmpty {
                        Text(dirHint)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(OrbitMacGlassVibrancy.tertiaryLabel)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }

                Spacer(minLength: 4)

                if file.additions > 0 || file.deletions > 0 {
                    OrbitOverviewDiffStat(
                        additions: Int(file.additions),
                        deletions: Int(file.deletions),
                        palette: palette
                    )
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 27)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitMacGlassRowButtonStyle(isSelected: isSelected, cornerRadius: 9))
        .help(file.displayPath)
    }

    private var dotColor: Color {
        switch file.action {
        case .created: return palette.added
        case .edited: return palette.accentSky
        case .read: return OrbitMacGlassVibrancy.tertiaryLabel
        }
    }
}
