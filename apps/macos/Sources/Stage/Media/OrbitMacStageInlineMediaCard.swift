import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Native Inline Image / PDF Attachment Preview Card

struct OrbitMacStageInlineMediaCard: View {
    let pathOrUrl: String
    let alt: String
    let mediaKind: String
    let palette: OrbitPalette
    let router: OrbitMacStageActionRouter

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var loadedImage: NSImage?
    @State private var didFailLoading: Bool = false
    @State private var didFinishResolving: Bool = false
    @State private var isHovered: Bool = false
    @State private var retryNonce: UInt64 = 0

    private var modality: OrbitMacMediaModality {
        OrbitMacMediaModality.classify(mediaKind: mediaKind, mimeType: "", pathOrUrl: pathOrUrl)
    }

    private var displayTitle: String {
        if !alt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return alt
        }
        let name = (pathOrUrl as NSString).lastPathComponent
        return name.isEmpty ? pathOrUrl : name
    }

    private var captionText: String? {
        let trimmedAlt = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAlt.isEmpty else { return nil }
        let fileName = (pathOrUrl as NSString).lastPathComponent
        return trimmedAlt == fileName ? nil : trimmedAlt
    }

    var body: some View {
        Group {
            if modality == .image, let loadedImage {
                VStack(alignment: .leading, spacing: 5) {
                    ZStack(alignment: .topTrailing) {
                        Button {
                            router.onOpenMedia(pathOrUrl, displayTitle, mediaKind)
                        } label: {
                            Image(nsImage: loadedImage)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxWidth: 460, maxHeight: 280)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                                )
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.fmt("Preview %@", displayTitle))

                        HStack(spacing: 4) {
                            Button {
                                router.onOpenMedia(pathOrUrl, displayTitle, mediaKind)
                            } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                    .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.tr("Expand"))
                        }
                        .padding(3)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(palette.elevated.opacity(0.92))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                        .padding(8)
                        .opacity(isHovered ? 1.0 : 0.0)
                        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
                    }
                    .onHover { hovering in
                        if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                            return
                        }
                        isHovered = hovering
                    }

                    if let captionText {
                        Text(captionText)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(2)
                    }
                }
            } else if modality == .image && didFailLoading {
                imageFailureCard
            } else if modality == .image && !didFinishResolving {
                imageLoadingPlaceholder
            } else {
                attachmentCardFallback
            }
        }
        .task(id: "\(pathOrUrl)::\(retryNonce)") {
            guard modality == .image else { return }
            didFailLoading = false
            didFinishResolving = false
            let resolvedURL: URL?
            if let direct = OrbitMacAppStore.isAllowedDirectRemoteMediaURL(pathOrUrl) {
                resolvedURL = direct
            } else if let onResolveMediaURL = router.onResolveMediaURL {
                resolvedURL = await onResolveMediaURL(pathOrUrl)
            } else if let store = router.resolvedStore {
                resolvedURL = await store.resolveMediaURLAsync(pathOrUrl: pathOrUrl)
            } else {
                resolvedURL = nil
            }
            guard !Task.isCancelled else { return }
            guard let resolvedURL else {
                loadedImage = nil
                didFinishResolving = true
                return
            }
            let previewURL = OrbitMacMediaURLHelper.imagePreviewURL(from: resolvedURL, maxEdge: 1280, quality: 82) ?? resolvedURL
            if let cached = OrbitStageImageCache.shared.cachedImage(for: previewURL, maxPixelDimension: 1024) {
                loadedImage = cached
                didFinishResolving = true
                return
            }
            let image = await OrbitStageImageCache.shared.loadImage(url: previewURL, maxPixelDimension: 1024)
            guard !Task.isCancelled else { return }
            loadedImage = image
            didFailLoading = (image == nil)
            didFinishResolving = true
        }
    }

    private var imageLoadingPlaceholder: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(palette.subtleFill)
            .frame(width: 220, height: 140)
            .overlay(OrbitMacActivitySpinner(.compact))
    }

    private var imageFailureCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 14))
                .foregroundStyle(palette.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text(displayTitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                Text(OrbitL10n.tr("Image failed to load"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
            }
            Spacer(minLength: 8)
            Button(OrbitL10n.tr("Retry")) {
                retryNonce &+= 1
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: 420, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.elevated)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
        )
    }

    private var attachmentCardFallback: some View {
        Button {
            router.onOpenMedia(pathOrUrl, displayTitle, mediaKind)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: modalityIcon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28, height: 28)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(displayTitle)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    Text(pathOrUrl)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Text(modality.badgeLabel)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgSecondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(palette.subtleFill, in: Capsule())
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .frame(maxWidth: 420, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.elevated)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.borderDefault, lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    private var modalityIcon: String {
        switch modality {
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "waveform"
        case .pdf: return "doc.richtext"
        case .unknown: return "doc"
        }
    }
}
