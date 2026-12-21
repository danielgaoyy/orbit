import AppKit
import Observation
import SwiftUI

// MARK: - Native Right-Aligned User Prompt Bubble

private struct OrbitPromptClampMaskModifier: ViewModifier {
    let shouldClamp: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if shouldClamp {
            // Only active when a >6-line prompt is collapsed; true alpha fade dissolves cleanly
            // into translucent macOS 26+ Liquid Glass while non-clamped prompts pay 0 mask passes.
            content
                .frame(maxHeight: OrbitMacStageLogic.promptPreviewMaxHeight, alignment: .topLeading)
                .clipped()
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0.0),
                            .init(color: .black, location: 0.78),
                            .init(color: .clear, location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
        } else {
            content
        }
    }
}

struct OrbitMacUserPromptBubble: View, Equatable {
    let item: FfiTimelineItem
    let presentation: OrbitStagePromptPresentation
    let cwd: String
    let density: OrbitPlatformDensity
    let highlightQuery: String
    let allowRewind: Bool
    let router: OrbitMacStageActionRouter

    @Environment(\.orbitPalette) private var palette
    @State private var hoverState = OrbitTurnHoverState()

    private struct SettledPromptIdentity: Equatable {
        let seq: UInt64
        let id: String
        let textBytes: Int
        let displayBytes: Int
        let badgeCount: Int
        let blockCount: Int
    }

    private static func settledIdentity(_ item: FfiTimelineItem) -> SettledPromptIdentity? {
        switch item {
        case let .userPrompt(seq, messageId, text, displayText, _, badges, _, blocks, _) where seq > 0:
            return SettledPromptIdentity(
                seq: seq,
                id: messageId ?? "",
                textBytes: text.utf8.count,
                displayBytes: displayText.utf8.count,
                badgeCount: badges.count,
                blockCount: blocks.count
            )
        case let .agentMessage(seq, itemId, _, _, _, _, _, _, _, _, _, text, _, _, _, _, _, _, _, _, cleanText, blocks, _) where seq > 0:
            return SettledPromptIdentity(
                seq: seq,
                id: itemId,
                textBytes: text.utf8.count,
                displayBytes: (cleanText ?? "").utf8.count,
                badgeCount: 0,
                blockCount: blocks.count
            )
        default:
            return nil
        }
    }

    static func == (lhs: OrbitMacUserPromptBubble, rhs: OrbitMacUserPromptBubble) -> Bool {
        guard lhs.router === rhs.router
            && lhs.allowRewind == rhs.allowRewind
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.cwd == rhs.cwd
            && lhs.density == rhs.density else {
            return false
        }
        if let lId = Self.settledIdentity(lhs.item),
           let rId = Self.settledIdentity(rhs.item) {
            return lId == rId
                && lhs.presentation.cleanText.utf8.count == rhs.presentation.cleanText.utf8.count
                && lhs.presentation.deliveryStatus == rhs.presentation.deliveryStatus
        }
        return lhs.presentation == rhs.presentation && lhs.item == rhs.item
    }

    private var promptSeq: UInt64? {
        if case let .userPrompt(seq, _, _, _, _, _, _, _, _) = item, seq > 0 {
            return seq
        }
        return nil
    }

    private var precomputedBlocks: [FfiRichBlock] {
        switch item {
        case let .userPrompt(_, _, _, _, _, _, _, blocks, _): return blocks
        case let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, blocks, _): return blocks
        default: return []
        }
    }

    private var rawPromptContainsWireScaffolding: Bool {
        switch item {
        case let .userPrompt(_, _, text, displayText, _, _, _, _, _):
            let source = displayText.isEmpty ? text : displayText
            return source.contains("<ATTACHED_CONTEXT>") || source.contains("<USER_REQUEST>")
        case let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, text, _, _, _, _, _, _, _, _, cleanText, _, _):
            let source = cleanText ?? text
            return source.contains("<ATTACHED_CONTEXT>") || source.contains("<USER_REQUEST>")
        default:
            return false
        }
    }

    private var hasTextBubbleContent: Bool {
        !presentation.cleanText.isEmpty
            || presentation.slashDirective != nil
            || !presentation.attachmentBadges.isEmpty
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 5) {
            if let sourceTitle = presentation.sourceTitle {
                sourceProvenanceRow(sourceTitle: sourceTitle)
            }

            if !presentation.imageBadges.isEmpty {
                HStack(spacing: 6) {
                    ForEach(presentation.imageBadges.indices, id: \.self) { idx in
                        OrbitMacPromptImageThumb(
                            badge: presentation.imageBadges[idx],
                            galleryBadges: presentation.imageBadges,
                            indexInGallery: idx,
                            router: router
                        )
                    }
                }
                .frame(maxWidth: density.stageMaxReadingWidth * 0.80, alignment: .trailing)
            }

            if !presentation.videoBadges.isEmpty {
                HStack(spacing: 6) {
                    ForEach(presentation.videoBadges.indices, id: \.self) { idx in
                        promptBadgeChip(presentation.videoBadges[idx])
                    }
                }
                .frame(maxWidth: density.stageMaxReadingWidth * 0.80, alignment: .trailing)
            }

            if hasTextBubbleContent {
                bubbleBody
            }

            OrbitMacPromptHoverToolbar(
                presentation: presentation,
                promptSeq: allowRewind ? promptSeq : nil,
                hoverState: hoverState,
                router: router
            )
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if hoverState.isHovered != hovering {
                hoverState.isHovered = hovering
            }
        }
    }

    @ViewBuilder
    private func sourceProvenanceRow(sourceTitle: String) -> some View {
        HStack(spacing: 5) {
            if let onSelectSourceSession = router.onSelectSourceSession,
               let hostId = presentation.sourceHostId,
               let agentId = presentation.sourceAgentId {
                Button {
                    onSelectSourceSession(hostId, agentId)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.turn.down.right")
                            .font(.system(size: 10, weight: .medium))
                        Text(OrbitL10n.fmt("From %@", sourceTitle))
                            .font(.system(size: 11, weight: .medium))
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .orbitPointingHandCursor()
            } else {
                Text(OrbitL10n.fmt("From %@", sourceTitle))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgFaint)
            }

            if let delivery = presentation.deliveryStatus, delivery == .queued || delivery == .dropped {
                Text(delivery == .dropped ? OrbitL10n.tr("Dropped") : OrbitL10n.tr("Queued"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(
                        delivery == .dropped ? palette.danger : palette.warning
                    )
            }
        }
        .padding(.trailing, 8)
    }

    private var bubbleBody: some View {
        OrbitMacUserPromptPillView(
            presentation: presentation,
            precomputedBlocks: precomputedBlocks,
            rawPromptContainsWireScaffolding: rawPromptContainsWireScaffolding,
            density: density,
            highlightQuery: highlightQuery,
            router: router,
            badgeChip: { promptBadgeChip($0) }
        )
        .frame(maxWidth: density.stageMaxReadingWidth * 0.80, alignment: .trailing)
    }

    @ViewBuilder
    private func promptBadgeChip(_ badge: FfiPromptBadge) -> some View {
        let kind = OrbitStagePromptBadgeKind(rawKind: badge.kind)
        let target = badge.path?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? (badge.path ?? badge.label)
            : badge.label
        let isClickableFile = (kind == .file || kind == .quote) && !target.isEmpty
        let isClickableMedia = (kind == .pdf || kind == .audio || kind == .video) && !target.isEmpty

        let chipLabel = HStack(spacing: 5) {
            OrbitLucideIcon(OrbitMacStageLogic.lucideGlyph(for: kind, label: badge.label), size: 12)
                .foregroundStyle(palette.fgMuted)
            Text(badge.label)
                .font(.system(size: 12, weight: .medium, design: (kind == .file || kind == .folder) ? .monospaced : .default))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            OrbitMacGlassVibrancy.elevatedSubcardFill(isDark: palette.isDark),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(OrbitMacGlassVibrancy.subtleBorder, lineWidth: 0.5)
        )

        if isClickableMedia {
            Button {
                router.onOpenMedia(target, badge.label, kind.rawValue)
            } label: {
                chipLabel
            }
            .buttonStyle(OrbitMacTactilePlainButtonStyle())
            .orbitPointingHandCursor()
        } else if isClickableFile {
            Button {
                router.onOpenFile(target)
            } label: {
                chipLabel
            }
            .buttonStyle(OrbitMacTactilePlainButtonStyle())
            .orbitPointingHandCursor()
            .help(OrbitL10n.fmt("Open %@", badge.label))
        } else {
            chipLabel
        }
    }
}

/// Content-hugging painted pill for `OrbitMacUserPromptBubble`.
/// Isolates expand/collapse state and paints strictly around its intrinsic width while the parent
/// `.frame(maxWidth: ..., alignment: .trailing)` enforces the 80% reading-column cap for multi-line messages.
struct OrbitMacUserPromptPillView<BadgeView: View>: View {
    let presentation: OrbitStagePromptPresentation
    let precomputedBlocks: [FfiRichBlock]
    let rawPromptContainsWireScaffolding: Bool
    let density: OrbitPlatformDensity
    let highlightQuery: String
    let router: OrbitMacStageActionRouter
    @ViewBuilder let badgeChip: (FfiPromptBadge) -> BadgeView

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded: Bool = false
    @State private var isExpandToggleHovered: Bool = false

    var body: some View {
        let shouldClamp = presentation.shouldAllowCollapse && !isExpanded
        VStack(alignment: .leading, spacing: 7) {
            VStack(alignment: .leading, spacing: 7) {
                if !presentation.attachmentBadges.isEmpty {
                    OrbitMacPromptBadgeWrapRow(
                        badges: presentation.attachmentBadges,
                        badgeView: badgeChip
                    )
                }

                if let slash = presentation.slashDirective {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(slash)
                            .font(.system(size: max(12, round(density.scaledReadingFontSize - 2)), weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.link)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.link.opacity(palette.isDark ? 0.16 : 0.10), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        if !presentation.cleanText.isEmpty {
                            plainSelectablePromptText(presentation.cleanText)
                        }
                    }
                } else if !presentation.cleanText.isEmpty {
                    if !precomputedBlocks.isEmpty
                        && !rawPromptContainsWireScaffolding
                        && !presentation.cleanText.hasPrefix("<") {
                        OrbitMacStageMarkdownView(
                            blocks: precomputedBlocks,
                            fallbackText: presentation.cleanText,
                            density: density,
                            isBubble: true,
                            highlightQuery: highlightQuery,
                            router: router
                        )
                        .equatable()
                    } else {
                        plainSelectablePromptText(presentation.cleanText)
                    }
                }
            }
            .modifier(OrbitPromptClampMaskModifier(shouldClamp: shouldClamp))

            if presentation.shouldAllowCollapse {
                Button {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        isExpanded.toggle()
                    }
                } label: {
                    Text(isExpanded ? OrbitL10n.tr("Show less") : OrbitL10n.tr("Show more"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isExpandToggleHovered ? palette.fgPrimary : palette.fgMuted)
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .orbitPointingHandCursor()
                .onHover { hovering in
                    if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                        return
                    }
                    isExpandToggleHovered = hovering
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        // Authentic macOS 26+ Liquid Glass (`interactive: false` preserves full refraction & rim
        // optics while skipping per-pointer specular ripple tracking during 120Hz scrolling).
        .orbitLiquidGlassSurface(cornerRadius: 20, interactive: false)
    }

    @ViewBuilder
    private func plainSelectablePromptText(_ text: String) -> some View {
        let fontSize = density.scaledReadingFontSize
        let ink = NSColor(palette.fgPrimary.opacity(palette.isDark ? 0.94 : 0.95))
        let nsAttr = OrbitMacStageMarkdownView.buildPlainProseNSAttributedString(
            text,
            fontSize: fontSize,
            lineSpacing: 5.5,
            inkColor: ink,
            highlightQuery: highlightQuery
        )
        let sig: Int = {
            var h = Hasher()
            h.combine(text)
            h.combine(fontSize)
            h.combine(palette.isDark)
            h.combine(highlightQuery)
            return h.finalize()
        }()
        OrbitMacInteractiveInlineTextView(
            attributed: nsAttr,
            signature: sig,
            isDark: palette.isDark,
            textAlignment: .leading,
            minLineHeight: ceil(fontSize + 2),
            selectionRole: .prose,
            onOpenURL: { url in
                router.onOpenLink(url.absoluteString)
            }
        )
    }
}

/// Isolated hover toolbar for `OrbitMacUserPromptBubble` so pointer hover never re-evaluates
/// prompt markdown or bubble layout.
private struct OrbitMacPromptHoverToolbar: View {
    let presentation: OrbitStagePromptPresentation
    let promptSeq: UInt64?
    @Bindable var hoverState: OrbitTurnHoverState
    let router: OrbitMacStageActionRouter

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        let isHovered = hoverState.isHovered
        // Reserve exact fixed height (`0pt` layout shift) while lazily mounting hover-only action
        // controls so resting & scrolling prompt bubbles avoid idle subviews and tracking areas.
        ZStack(alignment: .trailing) {
            Color.clear
                .frame(height: OrbitStageFooterStyle.buttonSize)
            if isHovered {
                HStack(spacing: 4) {
                    if let ts = presentation.timestampMs, ts > 0 {
                        OrbitMacRelativeTimestampLabel(timestampMs: ts, isVisible: true)
                    }
                    if !presentation.copyPayload.isEmpty {
                        OrbitMacStageCopyButton(text: presentation.copyPayload)
                    }
                    if let onRequestRewind = router.onRequestRewind, let seq = promptSeq {
                        OrbitMacGhostActionButton(
                            cornerRadius: OrbitStageFooterStyle.buttonCornerRadius,
                            horizontalPadding: 0,
                            minSize: CGSize(
                                width: OrbitStageFooterStyle.buttonSize,
                                height: OrbitStageFooterStyle.buttonSize
                            )
                        ) {
                            onRequestRewind(seq, presentation.cleanText)
                        } label: { isRewindHovered in
                            OrbitLucideIcon(
                                .undo2,
                                size: OrbitStageFooterStyle.iconSize,
                                strokeWidth: OrbitStageFooterStyle.iconStrokeWidth
                            )
                            .foregroundStyle(
                                isRewindHovered
                                    ? OrbitStageFooterStyle.hoveredActionForeground(in: palette)
                                    : OrbitStageFooterStyle.restingForeground(in: palette)
                            )
                        }
                        .help(OrbitL10n.tr("Undo to this turn"))
                    }
                }
                .padding(.trailing, 8)
                .transition(.opacity)
            }
        }
        .frame(height: OrbitStageFooterStyle.buttonSize)
        .animation(.easeOut(duration: 0.14), value: isHovered)
    }
}

private struct OrbitMacPromptBadgeWrapRow<BadgeView: View>: View {
    let badges: [FfiPromptBadge]
    @ViewBuilder let badgeView: (FfiPromptBadge) -> BadgeView

    var body: some View {
        // Hug intrinsic width when badges fit in one line; scroll horizontally only on overflow.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 5) {
                ForEach(badges.indices, id: \.self) { idx in
                    badgeView(badges[idx])
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(badges.indices, id: \.self) { idx in
                        badgeView(badges[idx])
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
    }
}

private struct OrbitMacPromptImageThumb: View {
    let badge: FfiPromptBadge
    var galleryBadges: [FfiPromptBadge] = []
    var indexInGallery: Int = 0
    let router: OrbitMacStageActionRouter

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var loadedImage: NSImage?
    @State private var isHovered: Bool = false

    private static func resolvedTarget(for badge: FfiPromptBadge) -> String {
        badge.path?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? (badge.path ?? badge.label)
            : badge.label
    }

    private var targetPath: String {
        Self.resolvedTarget(for: badge)
    }

    var body: some View {
        Button {
            if galleryBadges.count > 1, let store = router.resolvedStore {
                let entries = galleryBadges.map { item in
                    (pathOrUrl: Self.resolvedTarget(for: item), alt: item.label, mediaKind: "image")
                }
                store.openMediaGallery(entries: entries, initialIndex: indexInGallery)
            } else {
                router.onOpenMedia(targetPath, badge.label, "image")
            }
        } label: {
            Group {
                if let loadedImage {
                    Image(nsImage: loadedImage)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    placeholderThumb
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(isHovered ? palette.borderStrong : palette.borderDefault, lineWidth: 0.5)
            )
            .scaleEffect(isHovered ? 1.03 : 1.0)
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
        }
        .help(OrbitL10n.fmt("Preview %@", badge.label))
        .task(id: targetPath) {
            let resolvedURL: URL?
            if let direct = OrbitMacAppStore.isAllowedDirectRemoteMediaURL(targetPath) {
                resolvedURL = direct
            } else if let onResolveMediaURL = router.onResolveMediaURL {
                resolvedURL = await onResolveMediaURL(targetPath)
            } else {
                resolvedURL = nil
            }
            guard !Task.isCancelled, let resolvedURL else {
                loadedImage = nil
                return
            }
            let previewURL = OrbitMacMediaURLHelper.imagePreviewURL(from: resolvedURL, maxEdge: 192, quality: 80) ?? resolvedURL
            if let cached = OrbitStageImageCache.shared.cachedImage(for: previewURL, maxPixelDimension: 168) {
                loadedImage = cached
                return
            }
            let img = await OrbitStageImageCache.shared.loadImage(url: previewURL, maxPixelDimension: 168)
            if !Task.isCancelled {
                loadedImage = img
            }
        }
    }

    private var placeholderThumb: some View {
        ZStack {
            palette.subtleFill
            Image(systemName: "photo")
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(palette.fgMuted)
        }
    }
}
