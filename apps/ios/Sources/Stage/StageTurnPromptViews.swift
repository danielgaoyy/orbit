import SwiftUI
import UIKit

// MARK: - User Prompt Bubble (Soft Surface, Inline Slash Prefix, Wrapping Chips, Fade Collapse)

struct PromptPresentation {
    let cleanText: String
    let badges: [FfiPromptBadge]
    let sanitizedLegacy: Bool
}

private let legacyPlanPrefix =
    "Analyze the relevant codebase and propose a concise step-by-step plan before making edits:"
private let legacyReviewPrompt =
    "Review the uncommitted working tree changes for bugs, edge cases, and architectural consistency."

private enum PromptRegexCache {
    static let attachedImage = try? NSRegularExpression(
        pattern: #"^Attached image file:\s*`([^`]+)`\s*$"#,
        options: [.anchorsMatchLines]
    )
    static let referencedFiles = try? NSRegularExpression(
        pattern: #"^Referenced workspace files:\s*(.+)$"#,
        options: [.anchorsMatchLines]
    )
    static let backtickItem = try? NSRegularExpression(pattern: #"`@?([^`]+)`"#)
    static let gitDiffBlock = try? NSRegularExpression(
        pattern: #"^>\s*(Working Tree Diff|Staged Diff):\r?\n```diff\r?\n[\s\S]*?\r?\n```\s*$"#,
        options: [.anchorsMatchLines]
    )
    static let gitDiffContext = try? NSRegularExpression(
        pattern: #"^>\s*Context:\s*Inspect (staged|working tree) git changes\.\s*$"#,
        options: [.anchorsMatchLines, .caseInsensitive]
    )
    static let terminalBlock = try? NSRegularExpression(
        pattern: #"^>\s*([^:\r\n]*lines):\r?\n```text\r?\n[\s\S]*?\r?\n```\s*$"#,
        options: [.anchorsMatchLines]
    )
    static let referenceQuote = try? NSRegularExpression(
        pattern: #"^>\s*Reference\s*`([^`]+)`:\r?\n```[\s\S]*?\r?\n```\s*$"#,
        options: [.anchorsMatchLines]
    )
}

final class PromptPresentationBox: NSObject {
    let rawSource: String
    let value: PromptPresentation
    init(rawSource: String, value: PromptPresentation) {
        self.rawSource = rawSource
        self.value = value
    }
}

final class UserPromptAttributedBox: NSObject {
    let rawClean: String
    let slashKey: String
    let attributed: NSAttributedString
    init(rawClean: String, slashKey: String, attributed: NSAttributedString) {
        self.rawClean = rawClean
        self.slashKey = slashKey
        self.attributed = attributed
    }
}

enum UserPromptRenderCache {
    static let presentations: NSCache<NSString, PromptPresentationBox> = {
        StageTurnRenderCacheEvictor.install()
        let c = NSCache<NSString, PromptPresentationBox>()
        c.countLimit = 512
        c.totalCostLimit = 4 * 1024 * 1024
        return c
    }()
    static let attributedStrings: NSCache<NSString, UserPromptAttributedBox> = {
        StageTurnRenderCacheEvictor.install()
        let c = NSCache<NSString, UserPromptAttributedBox>()
        c.countLimit = 512
        c.totalCostLimit = 4 * 1024 * 1024
        return c
    }()
}

final class ParsedMarkdownBlocksBox: NSObject {
    let rawSource: String
    let blocks: [FfiRichBlock]
    init(rawSource: String, blocks: [FfiRichBlock]) {
        self.rawSource = rawSource
        self.blocks = blocks
    }
}

enum AgentMessageMarkdownCache {
    static let blocks: NSCache<NSString, ParsedMarkdownBlocksBox> = {
        StageTurnRenderCacheEvictor.install()
        let c = NSCache<NSString, ParsedMarkdownBlocksBox>()
        c.countLimit = 128
        c.totalCostLimit = 4 * 1024 * 1024
        return c
    }()

    static func cacheKey(for text: String) -> String {
        "agmd:\(text.utf8.count):\(text.hashValue):\(text.prefix(16)):\(text.suffix(12))"
    }
}

enum TurnNoticeRenderCache {
    static let attributedStrings: NSCache<NSString, NSAttributedString> = {
        StageTurnRenderCacheEvictor.install()
        let c = NSCache<NSString, NSAttributedString>()
        c.countLimit = 256
        c.totalCostLimit = 2 * 1024 * 1024
        return c
    }()
}

final class ReportMarkdownBox: NSObject {
    let rawSource: String
    let cleanBody: String
    let attributed: AttributedString?
    init(rawSource: String, cleanBody: String, attributed: AttributedString?) {
        self.rawSource = rawSource
        self.cleanBody = cleanBody
        self.attributed = attributed
    }
}

enum PersonalAgentReportRenderCache {
    static let details: NSCache<NSString, ReportMarkdownBox> = {
        StageTurnRenderCacheEvictor.install()
        let c = NSCache<NSString, ReportMarkdownBox>()
        c.countLimit = 128
        c.totalCostLimit = 2 * 1024 * 1024
        return c
    }()
}

private func extractUserPromptPresentation(
    text: String,
    badges: [FfiPromptBadge]
) -> PromptPresentation {
    if !badges.isEmpty {
        return PromptPresentation(
            cleanText: text.trimmingCharacters(in: .whitespacesAndNewlines),
            badges: badges,
            sanitizedLegacy: false
        )
    }

    let cacheKey = "\(text.hashValue):\(text.utf8.count):\(text.prefix(24)):\(text.suffix(16))" as NSString
    if let hit = UserPromptRenderCache.presentations.object(forKey: cacheKey), hit.rawSource == text {
        return hit.value
    }

    var working = text
    var inferred: [FfiPromptBadge] = []
    var sanitized = false

    func stripRegex(_ regex: NSRegularExpression?, handler: ([String]) -> Void) {
        guard let regex else { return }
        let full = NSRange(working.startIndex..<working.endIndex, in: working)
        let matches = regex.matches(in: working, options: [], range: full)
        guard !matches.isEmpty else { return }
        sanitized = true
        for match in matches {
            var groups: [String] = []
            for idx in 1..<match.numberOfRanges {
                if let r = Range(match.range(at: idx), in: working) {
                    groups.append(String(working[r]))
                }
            }
            handler(groups)
        }
        for match in matches.reversed() {
            if let r = Range(match.range, in: working) {
                working.removeSubrange(r)
            }
        }
    }

    stripRegex(PromptRegexCache.attachedImage) { groups in
        if let raw = groups.first {
            let name = raw.split(separator: "/").last.map(String.init) ?? raw
            inferred.append(FfiPromptBadge(kind: "image", label: name, path: raw))
        }
    }

    stripRegex(PromptRegexCache.referencedFiles) { groups in
        if let listStr = groups.first,
           let itemRegex = PromptRegexCache.backtickItem {
            let range = NSRange(listStr.startIndex..<listStr.endIndex, in: listStr)
            for match in itemRegex.matches(in: listStr, range: range) {
                if let r = Range(match.range(at: 1), in: listStr) {
                    let raw = String(listStr[r])
                    let name = raw.split(separator: "/").last.map(String.init) ?? raw
                    inferred.append(FfiPromptBadge(kind: "file", label: name, path: raw))
                }
            }
        }
    }

    stripRegex(PromptRegexCache.gitDiffBlock) { groups in
        if let label = groups.first {
            inferred.append(FfiPromptBadge(kind: "git_diff", label: label, path: nil))
        }
    }

    stripRegex(PromptRegexCache.gitDiffContext) { groups in
        let isStaged = groups.first?.lowercased() == "staged"
        inferred.append(FfiPromptBadge(kind: "git_diff", label: isStaged ? "Staged Diff" : "Working Tree Diff", path: nil))
    }

    stripRegex(PromptRegexCache.terminalBlock) { groups in
        if let label = groups.first {
            inferred.append(FfiPromptBadge(kind: "terminal", label: label.trimmingCharacters(in: .whitespaces), path: nil))
        }
    }

    stripRegex(PromptRegexCache.referenceQuote) { groups in
        if let loc = groups.first {
            let shortLoc = loc.split(separator: "/").last.map(String.init) ?? loc
            inferred.append(FfiPromptBadge(kind: "quote", label: shortLoc, path: loc))
        }
    }

    working = working.trimmingCharacters(in: .whitespacesAndNewlines)

    if working.hasPrefix(legacyPlanPrefix) {
        sanitized = true
        inferred.insert(FfiPromptBadge(kind: "slash", label: "/plan", path: nil), at: 0)
        working = String(working.dropFirst(legacyPlanPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    } else if working == legacyReviewPrompt {
        sanitized = true
        inferred.insert(FfiPromptBadge(kind: "slash", label: "/review", path: nil), at: 0)
        working = ""
    }

    let result = PromptPresentation(cleanText: working, badges: inferred, sanitizedLegacy: sanitized)
    UserPromptRenderCache.presentations.setObject(
        PromptPresentationBox(rawSource: text, value: result),
        forKey: cacheKey
    )
    return result
}

private struct WrappingHStackLayout: Layout {
    var spacing: CGFloat = 6

    struct Cache {
        var lastMaxWidth: CGFloat?
        var sizes: [CGSize] = []
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.lastMaxWidth = nil
        cache.sizes.removeAll(keepingCapacity: true)
    }

    private func measure(maxWidth: CGFloat, subviews: Subviews, cache: inout Cache) -> [CGSize] {
        let widthKey = maxWidth.isFinite ? (maxWidth * 2).rounded() / 2 : CGFloat.infinity
        if cache.lastMaxWidth == widthKey && cache.sizes.count == subviews.count {
            return cache.sizes
        }
        let proposal = ProposedViewSize(width: maxWidth.isFinite ? maxWidth : nil, height: nil)
        var measured: [CGSize] = []
        measured.reserveCapacity(subviews.count)
        for subview in subviews {
            var size = subview.sizeThatFits(proposal)
            if maxWidth.isFinite, size.width > maxWidth {
                size.width = maxWidth
            }
            measured.append(size)
        }
        cache.lastMaxWidth = widthKey
        cache.sizes = measured
        return measured
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let sizes = measure(maxWidth: maxWidth, subviews: subviews, cache: &cache)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for size in sizes {
            if x > 0 && x + size.width > maxWidth {
                usedWidth = max(usedWidth, max(0, x - spacing))
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        usedWidth = max(usedWidth, max(0, x - spacing))
        return CGSize(width: min(usedWidth, maxWidth), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let maxWidth = max(1, bounds.width)
        let sizes = measure(maxWidth: maxWidth, subviews: subviews, cache: &cache)
        var rows: [[(subview: LayoutSubview, size: CGSize)]] = []
        var currentRow: [(subview: LayoutSubview, size: CGSize)] = []
        var currentWidth: CGFloat = 0

        for (idx, subview) in subviews.enumerated() {
            let size = sizes[idx]
            let needed = currentRow.isEmpty ? size.width : currentWidth + spacing + size.width
            if !currentRow.isEmpty && needed > maxWidth {
                rows.append(currentRow)
                currentRow = [(subview, size)]
                currentWidth = size.width
            } else {
                currentRow.append((subview, size))
                currentWidth = needed
            }
        }
        if !currentRow.isEmpty {
            rows.append(currentRow)
        }

        var y = bounds.minY
        for row in rows {
            let rowHeight = row.map(\.size.height).max() ?? 0
            var x = bounds.minX
            for item in row {
                item.subview.place(
                    at: CGPoint(x: x, y: y + (rowHeight - item.size.height) / 2),
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + spacing
            }
            y += rowHeight + spacing
        }
    }
}

struct UserPromptBubbleView: View {
    let text: String
    let badges: [FfiPromptBadge]
    var displayText: String? = nil
    var slashDirective: String? = nil
    var inferredBadges: [FfiPromptBadge] = []
    var blocks: [FfiRichBlock] = []
    var timestampMs: Int64? = nil
    var hostId: String? = nil
    var cwd: String = ""
    var isBusy: Bool = false
    var onCopy: (() -> Void)? = nil
    var onRewind: (() -> Void)? = nil
    var onOpenFileLink: ((String, Int?, Int?) -> Void)? = nil
    var onOpenImageGallery: ((PromptImageGalleryPresentation) -> Void)? = nil
    var imageReader: (@Sendable (_ hostId: String, _ cwd: String, _ path: String) async -> FfiWorkspaceFile?)? = nil
    var onOpenProvenanceSource: (() -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.orbitManualDisclosureHandler) private var manualDisclosureHandler
    @State private var isExpanded = false
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>? = nil

    private var presentation: PromptPresentation {
        if let rustDisplay = displayText {
            var resolvedBadges = badges.isEmpty ? inferredBadges : badges
            if let dir = slashDirective?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty,
               !resolvedBadges.contains(where: { $0.kind == "slash" && $0.label.caseInsensitiveCompare(dir) == .orderedSame }) {
                resolvedBadges.insert(FfiPromptBadge(kind: "slash", label: dir, path: nil), at: 0)
            }
            let sanitized = rustDisplay != text.trimmingCharacters(in: .whitespacesAndNewlines)
                || (badges.isEmpty && !resolvedBadges.isEmpty)
            return PromptPresentation(cleanText: rustDisplay, badges: resolvedBadges, sanitizedLegacy: sanitized)
        }
        return extractUserPromptPresentation(text: text, badges: badges)
    }

    private var slashBadge: FfiPromptBadge? {
        presentation.badges.first(where: { $0.kind == "slash" })
    }

    private var provenanceBadge: FfiPromptBadge? {
        presentation.badges.first(where: {
            $0.kind == "source" || $0.kind == "provenance" || $0.kind == "channel"
        })
    }

    private var imageBadges: [FfiPromptBadge] {
        presentation.badges.filter { $0.kind == "image" && ($0.path?.isEmpty == false) }
    }

    private var attachmentBadges: [FfiPromptBadge] {
        presentation.badges.filter { badge in
            if badge.kind == "slash" || badge.kind == "source" || badge.kind == "provenance" || badge.kind == "channel" {
                return false
            }
            if badge.kind == "image" && (badge.path?.isEmpty == false) && imageReader != nil {
                return false
            }
            return true
        }
    }

    private var galleryItems: [OrbitPromptImageGalleryItem] {
        let resolvedHostId = hostId ?? ""
        return imageBadges.enumerated().compactMap { idx, badge in
            guard let path = badge.path, !path.isEmpty else { return nil }
            let label = badge.label.isEmpty ? OrbitFormatters.shortPath(path) : badge.label
            return OrbitPromptImageGalleryItem(
                index: idx,
                path: path,
                label: label,
                hostId: resolvedHostId,
                cwd: cwd
            )
        }
    }

    private var shouldCollapse: Bool {
        let clean = presentation.cleanText
        return clean.count > 420 || orbitExceedsLineLimit(clean, maxLines: 8)
    }

    private var bubbleFill: Color {
        palette.elevated
    }

    private var hasRichMarkdownBlocks: Bool {
        guard !presentation.sanitizedLegacy && !blocks.isEmpty else { return false }
        if blocks.count > 1 { return true }
        guard let first = blocks.first else { return false }
        switch first {
        case let .paragraph(spans):
            return spans.contains { $0.bold || $0.italic || $0.strikethrough || $0.inlineCode || $0.linkUrl != nil }
        case .heading, .listItem, .blockQuote, .codeBlock, .table, .horizontalRule, .mathBlock, .media:
            return true
        }
    }

    private var hasBubbleContent: Bool {
        !attachmentBadges.isEmpty || slashBadge != nil || !presentation.cleanText.isEmpty
    }

    private var hasActionBar: Bool {
        timestampMs != nil || onCopy != nil || (!isBusy && onRewind != nil)
    }

    var body: some View {
        HStack {
            Spacer(minLength: 52)

            VStack(alignment: .trailing, spacing: 6) {
                // Optional subtle provenance badge (`From <source>`, H-15)
                if let source = provenanceBadge, !source.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let caption = Text(OrbitL10n.fmt("From %@", source.label))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .padding(.trailing, 4)
                    if let onOpenProvenanceSource {
                        Button(action: onOpenProvenanceSource) {
                            caption
                                .padding(.vertical, 6)
                                .frame(minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else {
                        caption
                    }
                }

                // Right-aligned 56x56pt image thumbnails above the bubble (H-16).
                // Short strips stay flush-trailing matching the user bubble; long strips scroll with trailing anchor on iOS 17+.
                if !galleryItems.isEmpty, let reader = imageReader {
                    let thumbnailRow = HStack(spacing: 8) {
                        ForEach(Array(galleryItems.enumerated()), id: \.element.id) { idx, item in
                            OrbitPromptImageThumbnailView(
                                hostId: item.hostId,
                                cwd: item.cwd,
                                path: item.path,
                                label: item.label,
                                reader: reader
                            ) {
                                onOpenImageGallery?(
                                    PromptImageGalleryPresentation(items: galleryItems, initialIndex: idx)
                                )
                            }
                        }
                    }
                    ViewThatFits(in: .horizontal) {
                        thumbnailRow
                        OrbitHorizontalOverflowScrollView(fadeEdge: orbitPromptStripOverflowFadeEdge) {
                            thumbnailRow
                        }
                        .orbitDefaultTrailingScrollAnchor()
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }

                if hasBubbleContent {
                    VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
                        if !attachmentBadges.isEmpty {
                            WrappingHStackLayout(spacing: 6) {
                                ForEach(Array(attachmentBadges.enumerated()), id: \.offset) { _, badge in
                                    attachmentChip(badge)
                                }
                            }
                        }

                        promptBodyView
                            .overlay(alignment: .bottom) {
                                if shouldCollapse && !isExpanded {
                                    LinearGradient(
                                        colors: [bubbleFill.opacity(0), bubbleFill],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                    .frame(height: 36)
                                    .allowsHitTesting(false)
                                }
                            }

                        if shouldCollapse {
                            Button {
                                OrbitHaptics.trigger(.light)
                                let nextExpanded = !isExpanded
                                manualDisclosureHandler.notify(expanding: nextExpanded)
                                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                    isExpanded = nextExpanded
                                }
                            } label: {
                                Text(isExpanded ? OrbitL10n.tr("Show less") : OrbitL10n.tr("Show more"))
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.fgSecondary)
                                    .padding(.vertical, 6)
                                    .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityValue(isExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background {
                        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
                        shape
                            .fill(bubbleFill)
                            .overlay {
                                if palette.isDark {
                                    shape.strokeBorder(
                                        LinearGradient(
                                            colors: [palette.hairline, .clear, .clear],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        ),
                                        lineWidth: 0.5
                                    )
                                }
                            }
                            .overlay(
                                shape.strokeBorder(
                                    palette.isDark ? palette.borderDefault : palette.hairline,
                                    lineWidth: 0.5
                                )
                            )
                            .shadow(
                                color: Color.black.opacity(palette.isDark ? 0.10 : 0.028),
                                radius: 3,
                                x: 0,
                                y: 1
                            )
                    }
                    .contextMenu {
                        if let onCopy {
                            Button {
                                triggerCopy(onCopy)
                            } label: {
                                Label(OrbitL10n.tr("Copy Prompt"), systemImage: "square.on.square")
                            }
                        }
                        if !isBusy, let onRewind {
                            Button {
                                onRewind()
                            } label: {
                                Label(OrbitL10n.tr("Undo to Here"), systemImage: "arrow.uturn.backward")
                            }
                        }
                    }
                }

                // Quiet right-aligned action bar below bubble: Timestamp + Copy + Undo/Rewind (H-15)
                if hasActionBar {
                    let hasTrailingButtons = onCopy != nil || (!isBusy && onRewind != nil)
                    HStack(spacing: 0) {
                        if let ts = timestampMs {
                            RelativeTimestampText(timestampMs: ts)
                                .padding(.trailing, hasTrailingButtons ? 2 : 0)
                        }

                        if let onCopy {
                            Button {
                                triggerCopy(onCopy)
                            } label: {
                                Image(systemName: copied ? "checkmark" : "square.on.square")
                                    .font(OrbitTypography.iconSmall)
                                    .foregroundStyle(copied ? palette.direct : palette.fgMuted.opacity(0.85))
                                    .orbitSymbolReplaceTransition()
                                    .orbitHitTarget()
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(copied ? OrbitL10n.tr("Copied Prompt") : OrbitL10n.tr("Copy Prompt"))
                        }

                        if !isBusy, let onRewind {
                            Button {
                                OrbitHaptics.trigger(.light)
                                onRewind()
                            } label: {
                                Image(systemName: "arrow.uturn.backward")
                                    .font(OrbitTypography.iconSmall)
                                    .foregroundStyle(palette.fgMuted.opacity(0.85))
                                    .orbitHitTarget()
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(OrbitL10n.tr("Undo to this message"))
                        }
                    }
                    .padding(.trailing, hasTrailingButtons ? -14 : 0)
                }
            }
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private func triggerCopy(_ action: () -> Void) {
        action()
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            copied = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                copied = false
            }
        }
    }

    @ViewBuilder
    private var promptBodyView: some View {
        let resolved = presentation
        let clean = resolved.cleanText
        let resolvedSlash = resolved.badges.first(where: { $0.kind == "slash" })
        let built = buildUserPromptAttributedString(clean: clean, slashBadge: resolvedSlash)
        if resolvedSlash != nil {
            OrbitSelectableTextView(
                attributedText: built.text,
                stretchesToProposedWidth: false,
                maxLines: shouldCollapse && !isExpanded ? 8 : 0,
                isDarkAppearance: palette.isDark,
                linkColor: UIColor(palette.primary),
                cacheKey: built.cacheKey
            )
        } else if !clean.isEmpty {
            if hasRichMarkdownBlocks && (!shouldCollapse || isExpanded) {
                RichMarkdownView(
                    blocks: blocks,
                    fallbackText: clean,
                    workspaceCwd: cwd,
                    mediaHostId: hostId,
                    onOpenFileLink: { target in
                        onOpenFileLink?(target.path, target.line, target.endLine)
                    }
                )
            } else {
                OrbitSelectableTextView(
                    attributedText: built.text,
                    stretchesToProposedWidth: false,
                    maxLines: shouldCollapse && !isExpanded ? 8 : 0,
                    isDarkAppearance: palette.isDark,
                    linkColor: UIColor(palette.primary),
                    cacheKey: built.cacheKey
                )
            }
        }
    }

    private func buildUserPromptAttributedString(
        clean: String,
        slashBadge: FfiPromptBadge?
    ) -> (text: NSAttributedString, cacheKey: String) {
        let slashKey = slashBadge.map { "\($0.kind):\($0.label)" } ?? ""
        let dtToken = OrbitDynamicType.cacheToken(for: dynamicTypeSize)
        let keyStr = "up:\(palette.isDark ? 1 : 0):\(dtToken):\(slashKey):\(clean.hashValue):\(clean.utf8.count)"
        let cacheKey = keyStr as NSString
        if let hit = UserPromptRenderCache.attributedStrings.object(forKey: cacheKey),
           hit.rawClean == clean,
           hit.slashKey == slashKey {
            return (hit.attributed, keyStr)
        }
        let uiPrimary = UIColor(palette.fgPrimary)
        let uiSecondary = UIColor(palette.fgSecondary)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = OrbitTypography.bodyLineSpacing
        let bodyFont = OrbitDynamicType.scaledFont(
            size: 15,
            weight: .regular,
            textStyle: .body,
            dynamicTypeSize: dynamicTypeSize,
            maximumPointSize: 28
        )
        let mediumBodyFont = OrbitDynamicType.scaledFont(
            size: 15,
            weight: .medium,
            textStyle: .body,
            dynamicTypeSize: dynamicTypeSize,
            maximumPointSize: 28
        )

        let result = NSMutableAttributedString()
        if let slash = slashBadge {
            let slashIcon = badgeIcon(for: slash)
            let slashLabel = slash.label.hasPrefix("/") ? String(slash.label.dropFirst()) : slash.label
            let symSize = OrbitDynamicType.scaledValue(13, textStyle: .footnote, dynamicTypeSize: dynamicTypeSize, maximum: 22)
            let config = UIImage.SymbolConfiguration(pointSize: symSize, weight: .medium)
            if let sym = UIImage(systemName: slashIcon, withConfiguration: config)?
                .withTintColor(uiSecondary, renderingMode: .alwaysOriginal) {
                let attachment = NSTextAttachment()
                attachment.image = sym
                let yOffset = (bodyFont.capHeight - sym.size.height) / 2.0
                attachment.bounds = CGRect(x: 0, y: yOffset, width: sym.size.width, height: sym.size.height)
                result.append(NSAttributedString(attachment: attachment))
            }
            result.append(NSAttributedString(
                string: " \(slashLabel)",
                attributes: [
                    .font: mediumBodyFont,
                    .foregroundColor: uiPrimary,
                    .paragraphStyle: paragraph
                ]
            ))
            if !clean.isEmpty {
                result.append(NSAttributedString(
                    string: " \(clean)",
                    attributes: [
                        .font: bodyFont,
                        .foregroundColor: uiPrimary,
                        .paragraphStyle: paragraph
                    ]
                ))
            }
        } else {
            result.append(NSAttributedString(
                string: clean,
                attributes: [
                    .font: bodyFont,
                    .foregroundColor: uiPrimary,
                    .paragraphStyle: paragraph
                ]
            ))
        }
        UserPromptRenderCache.attributedStrings.setObject(
            UserPromptAttributedBox(rawClean: clean, slashKey: slashKey, attributed: result),
            forKey: cacheKey,
            cost: max(64, clean.utf8.count * 2)
        )
        return (result, keyStr)
    }

    @ViewBuilder
    private func attachmentChip(_ badge: FfiPromptBadge) -> some View {
        let isMono = badge.kind == "file" || badge.kind == "quote"
        let chipContent = HStack(spacing: 6) {
            Image(systemName: badgeIcon(for: badge))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.fgMuted)
                .accessibilityHidden(true)
            Text(badge.label)
                .font(isMono ? OrbitTypography.code(.medium) : OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(palette.subtleFill)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )

        if let rawPath = badge.path, !rawPath.isEmpty,
           (badge.kind == "file" || badge.kind == "quote" || badge.kind == "video" || badge.kind == "audio" || badge.kind == "pdf"),
           let onOpenFileLink {
            Button {
                OrbitHaptics.trigger(.light)
                if let target = OrbitStageLinkLogic.parseFilePathAndLocation(rawPath, workspaceCwd: cwd) {
                    onOpenFileLink(target.path, target.line, target.endLine)
                } else {
                    onOpenFileLink(rawPath, nil, nil)
                }
            } label: {
                chipContent
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(badge.label)
        } else {
            chipContent
        }
    }

    private func badgeIcon(for badge: FfiPromptBadge) -> String {
        switch badge.kind {
        case "slash":
            switch badge.label {
            case "/plan": return "checklist"
            case "/review": return "doc.text.magnifyingglass"
            case "/compact": return "rectangle.compress.vertical"
            default: return "sparkles"
            }
        case "file":
            return OrbitFormatters.semanticFileIcon(for: badge.label)
        case "git_diff":
            return badge.label.localizedCaseInsensitiveContains("staged") ? "arrow.left.arrow.right" : "doc.badge.plus"
        case "terminal":
            return "terminal"
        case "quote":
            return "text.quote"
        case "image":
            return "photo"
        case "paste":
            let prefix = badge.label.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? ""
            return prefix.contains(".") ? OrbitFormatters.semanticFileIcon(for: prefix) : "doc.text"
        default:
            return "doc.text"
        }
    }
}
