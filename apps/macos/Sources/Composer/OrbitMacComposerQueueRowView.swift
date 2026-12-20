import AppKit
import Foundation
import SwiftUI

// MARK: - Queued Prompt Row, Inline Image Thumbnails & Drag Gesture Modifier

struct OrbitMacQueuedImageThumbView: View {
    let badge: FfiPromptBadge
    let hostId: String
    let cwd: String
    let isLocalHost: Bool
    let core: OrbitMobileCore?
    let overflowCount: Int
    let tooltip: String
    let palette: OrbitPalette
    let onTap: (() -> Void)?

    @State private var loadedImage: NSImage? = nil

    private var rawBadgePath: String {
        badge.path ?? ""
    }

    private var hasBadgePath: Bool {
        !rawBadgePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var resolvedLocalPath: String? {
        guard isLocalHost else { return nil }
        return OrbitMacComposerThumbnailCache.resolveLocalFilePath(rawBadgePath, baseCwd: cwd)
    }

    private var cacheKey: String {
        "\(hostId)::\(resolvedLocalPath ?? rawBadgePath)"
    }

    private var resolvedImage: NSImage? {
        if let loadedImage { return loadedImage }
        guard hasBadgePath else { return nil }
        return OrbitMacComposerThumbnailCache.shared.image(forKey: cacheKey)
    }

    var body: some View {
        let content = ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(palette.recessed)

            if let image = resolvedImage {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 20, height: 20)
                    .clipped()
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
            }

            if overflowCount > 0 {
                Color.black.opacity(0.55)
                Text("+\(overflowCount)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.white)
            }
        }
        .frame(width: 20, height: 20)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
        )
        .help(tooltip)
        .task(id: "\(hostId)::\(cwd)::\(rawBadgePath)") {
            await loadThumbnailIfNeeded()
        }

        if let onTap, hasBadgePath {
            Button(action: onTap) {
                content
            }
            .buttonStyle(.plain)
            .orbitPointingHandCursor()
        } else {
            content
        }
    }

    private func loadThumbnailIfNeeded() async {
        let path = rawBadgePath
        guard hasBadgePath else {
            loadedImage = nil
            return
        }
        let localPath = resolvedLocalPath
        let key = "\(hostId)::\(localPath ?? path)"
        if let cached = OrbitMacComposerThumbnailCache.shared.image(forKey: key) {
            loadedImage = cached
            return
        }
        if isLocalHost,
           let localPath,
           FileManager.default.fileExists(atPath: localPath) {
            let localImg: NSImage? = await Task.detached(priority: .utility) {
                OrbitMacComposerThumbnailCache.downsampleThumbnail(
                    fromFileURL: URL(fileURLWithPath: localPath),
                    maxPixelSize: 64
                )
            }.value
            guard !Task.isCancelled else { return }
            if let localImg {
                OrbitMacComposerThumbnailCache.shared.store(localImg, forKey: key)
                loadedImage = localImg
                return
            }
        }
        guard let core, !hostId.isEmpty else { return }
        let resolvedCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "~" : cwd
        let targetHostId = hostId
        do {
            let resolved: FfiMediaUrl = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.resolveMediaUrl(hostId: targetHostId, cwd: resolvedCwd, path: path)
            }
            guard !Task.isCancelled, let url = URL(string: resolved.url) else { return }
            let (data, _) = try await URLSession.shared.data(from: url)
            let remoteImg: NSImage? = await Task.detached(priority: .utility) {
                OrbitMacComposerThumbnailCache.downsampleThumbnail(from: data, maxPixelSize: 64)
            }.value
            guard !Task.isCancelled else { return }
            if let remoteImg {
                OrbitMacComposerThumbnailCache.shared.store(remoteImg, forKey: key)
                loadedImage = remoteImg
            }
        } catch {
            // Keep placeholder icon gracefully on transient network/media failures.
        }
    }
}

struct OrbitQueuedTextActionButton: View {
    let title: String
    let tooltip: String
    let baseColor: Color
    let hoverColor: Color
    let hoverBackground: Color
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isHovered ? hoverColor : baseColor)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(
                    isHovered ? hoverBackground : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .orbitPointingHandCursor()
        .onHover { isHovered = $0 }
        .help(tooltip)
    }
}

struct OrbitMacQueuedPromptRowView: View {
    let item: FfiQueuedPrompt
    let hostId: String
    let cwd: String
    let isLocalHost: Bool
    let core: OrbitMobileCore?
    let canDrag: Bool
    let canMoveUp: Bool
    let canMoveDown: Bool
    let hideSteer: Bool
    let isDragged: Bool
    let isSettling: Bool
    let isAnyDragging: Bool
    let palette: OrbitPalette
    let dragCoordinateSpaceName: String
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: (CGFloat) -> Void
    let onOpenImageGallery: ([(pathOrUrl: String, alt: String, mediaKind: String)], Int) -> Void
    let onSteer: () -> Void
    let onEdit: () -> Void
    let onRemove: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        let imageBadges = item.badges.filter { $0.kind == "image" }
        let otherBadges = item.badges.filter { $0.kind != "image" }
        let visibleImages = Array(imageBadges.prefix(3))
        let extraImages = max(0, imageBadges.count - visibleImages.count)
        let visibleBadges = Array(otherBadges.prefix(2))
        let extraBadges = max(0, otherBadges.count - visibleBadges.count)
        let trimmedText = item.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
        let showGrip = canDrag && (isDragged || (isHovered && !isAnyDragging))
        let galleryEntries: [(pathOrUrl: String, alt: String, mediaKind: String)] = imageBadges.compactMap { badge in
            let path = (badge.path ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { return nil }
            return (pathOrUrl: path, alt: badge.label, mediaKind: "image")
        }

        HStack(spacing: 6) {
            // Draggable leading & content region (single-item queues disable drag completely)
            leadingContent(
                imageBadges: imageBadges,
                visibleImages: visibleImages,
                extraImages: extraImages,
                visibleBadges: visibleBadges,
                extraBadges: extraBadges,
                trimmedText: trimmedText,
                showGrip: showGrip,
                galleryEntries: galleryEntries
            )
            .orbitGrabCursor(enabled: canDrag, isDragging: isDragged && !isSettling)
            .modifier(
                OrbitOptionalVerticalDragModifier(
                    enabled: canDrag,
                    coordinateSpaceName: dragCoordinateSpaceName,
                    onChanged: onDragChanged,
                    onEnded: onDragEnded
                )
            )

            // Right Action Cluster: plain-text [Steer] [Edit] + compact [✕]
            HStack(spacing: 2) {
                if !hideSteer {
                    OrbitQueuedTextActionButton(
                        title: OrbitL10n.tr("composer.steerAction", defaultValue: "Steer"),
                        tooltip: OrbitL10n.tr("Steer active agent immediately with this queued prompt"),
                        baseColor: palette.fgSecondary,
                        hoverColor: palette.fgPrimary,
                        hoverBackground: palette.subtleFill,
                        action: onSteer
                    )
                }

                OrbitQueuedTextActionButton(
                    title: OrbitL10n.tr("Edit"),
                    tooltip: OrbitL10n.tr("Edit queued prompt in composer"),
                    baseColor: palette.fgMuted,
                    hoverColor: palette.fgPrimary,
                    hoverBackground: palette.subtleFill,
                    action: onEdit
                )

                OrbitShelfIconButton(
                    symbol: "xmark",
                    tooltip: OrbitL10n.tr("Remove from queue"),
                    disabled: false,
                    action: onRemove
                )
                .orbitPointingHandCursor()
            }
            .opacity(isAnyDragging ? 0.45 : 1.0)
            .allowsHitTesting(!isAnyDragging)
        }
        .padding(.horizontal, 7)
        .frame(height: OrbitMacQueuedReorderMath.rowHeight)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(
                    isDragged
                        ? palette.elevated
                        : ((isHovered && !isAnyDragging) ? palette.subtleFill.opacity(0.85) : Color.clear)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isDragged ? palette.borderDefault : Color.clear,
                    lineWidth: 0.5
                )
        )
        .scaleEffect(isDragged && !isSettling ? 1.01 : 1.0)
        .shadow(
            color: isDragged
                ? Color.black.opacity(palette.isDark ? 0.34 : 0.14)
                : Color.clear,
            radius: isDragged ? 8 : 0,
            x: 0,
            y: isDragged ? 3 : 0
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .contextMenu {
            if !hideSteer {
                Button {
                    onSteer()
                } label: {
                    Label(OrbitL10n.tr("composer.steerAction", defaultValue: "Steer"), systemImage: "bolt.fill")
                }
            }
            Button {
                onEdit()
            } label: {
                Label(OrbitL10n.tr("Edit in Composer"), systemImage: "pencil")
            }
            if canDrag {
                Divider()
                Button {
                    onMoveUp()
                } label: {
                    Label(OrbitL10n.tr("Move Up"), systemImage: "arrow.up")
                }
                .disabled(!canMoveUp)
                Button {
                    onMoveDown()
                } label: {
                    Label(OrbitL10n.tr("Move Down"), systemImage: "arrow.down")
                }
                .disabled(!canMoveDown)
            }
            Divider()
            Button(role: .destructive) {
                onRemove()
            } label: {
                Label(OrbitL10n.tr("Remove"), systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func leadingContent(
        imageBadges: [FfiPromptBadge],
        visibleImages: [FfiPromptBadge],
        extraImages: Int,
        visibleBadges: [FfiPromptBadge],
        extraBadges: Int,
        trimmedText: String,
        showGrip: Bool,
        galleryEntries: [(pathOrUrl: String, alt: String, mediaKind: String)]
    ) -> some View {
        HStack(spacing: 6) {
            // Static arrow when single-item; crossfade to drag grip on hover/drag when multi-item
            ZStack {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgFaint)
                    .opacity(showGrip ? 0 : 1)
                if canDrag {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isDragged ? palette.fgPrimary : palette.fgSecondary)
                        .opacity(showGrip ? 1 : 0)
                }
            }
            .frame(width: 14, height: 14)

            // Real 20×20 inline image thumbnails (up to 3 + overflow badge, click to Lightbox preview)
            if !visibleImages.isEmpty {
                HStack(spacing: 4) {
                    ForEach(Array(visibleImages.enumerated()), id: \.offset) { idx, badge in
                        let isLastOverflow = idx == visibleImages.count - 1 && extraImages > 0
                        let badgePath = (badge.path ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let galleryIdx = galleryEntries.firstIndex(where: { $0.pathOrUrl == badgePath }) ?? 0
                        OrbitMacQueuedImageThumbView(
                            badge: badge,
                            hostId: hostId,
                            cwd: cwd,
                            isLocalHost: isLocalHost,
                            core: core,
                            overflowCount: isLastOverflow ? extraImages : 0,
                            tooltip: isLastOverflow
                                ? OrbitL10n.fmt("%d images", imageBadges.count)
                                : badge.label,
                            palette: palette,
                            onTap: galleryEntries.isEmpty
                                ? nil
                                : { onOpenImageGallery(galleryEntries, galleryIdx) }
                        )
                    }
                }
            }

            // Directive & context badges (up to 2 + overflow)
            ForEach(Array(visibleBadges.enumerated()), id: \.offset) { _, badge in
                HStack(spacing: 3) {
                    if let symbol = badgeSymbol(for: badge) {
                        Image(systemName: symbol)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                    }
                    Text(badge.label)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 5.5)
                .padding(.vertical, 2)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .frame(maxWidth: trimmedText.isEmpty ? 156 : 112)
            }

            if extraBadges > 0 {
                Text("+\(extraBadges)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }

            // Truncated queued prompt text
            if !trimmedText.isEmpty {
                Text(trimmedText)
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(trimmedText)
            } else if !imageBadges.isEmpty {
                Text(
                    imageBadges.count == 1
                        ? OrbitL10n.tr("1 image")
                        : OrbitL10n.fmt("%d images", imageBadges.count)
                )
                .font(.system(size: 12))
                .foregroundStyle(palette.fgSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func badgeSymbol(for badge: FfiPromptBadge) -> String? {
        switch badge.kind {
        case "slash":
            return OrbitSlashCommandLogic.sfSymbolName(id: OrbitSlashCommandLogic.normalizeDirectiveLabel(badge.label))
        case "skill": return "sparkles"
        case "command": return "terminal"
        case "folder": return "folder"
        case "pr": return "arrow.triangle.pull"
        case "web": return "globe"
        case "file": return "doc.text"
        default: return nil
        }
    }
}

struct OrbitOptionalVerticalDragModifier: ViewModifier {
    let enabled: Bool
    let coordinateSpaceName: String
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat) -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.gesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .named(coordinateSpaceName))
                    .onChanged { value in
                        onChanged(value.translation.height)
                    }
                    .onEnded { value in
                        onEnded(value.translation.height)
                    }
            )
        } else {
            content
        }
    }
}
