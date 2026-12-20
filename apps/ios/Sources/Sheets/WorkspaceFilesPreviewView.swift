import SwiftUI

// MARK: - Pure Read-Only Mobile File Preview (H-38, H-39)

extension WorkspaceFilesPanel {
    @ViewBuilder
    func readOnlyFilePreviewView(path: String) -> some View {
        let file = activeFile
        let isImage = file?.contentKind == "image" || OrbitPathLogic.isPreviewableImagePath(path)
        let isSvg = path.lowercased().hasSuffix(".svg") && (file?.content.contains("<svg") ?? false)
        let isBinary = file?.contentKind == "binary"
        let isMarkdown = !isImage && !isSvg && !isBinary && (
            file?.language.lowercased() == "markdown" || OrbitPathLogic.isMarkdownPath(path)
        )
        let basename = OrbitPathLogic.basename(path)
        let hasParentDir = path.contains("/")
        let isReady = !isLoadingFile && file != nil

        VStack(spacing: 0) {
            // Minimalist read-only file identity header:
            // optional `<` ONLY when drilled down from Files explorer, filename, metadata + deduplicated
            // relative directory subtitle, and Close `×`. Zero edit/copy/wrap/follow/quote/refresh clutter!
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: OrbitSpacing.sm) {
                    if openedFromExplorer {
                        Button {
                            OrbitHaptics.trigger(.selection)
                            openedFromExplorer = false
                            setPreviewPath(nil)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .frame(width: 32, height: 32)
                                .background(palette.subtleFill, in: Circle())
                                .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Back to Files"))
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(basename.isEmpty ? path : basename)
                            .font(OrbitTypography.subhead(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if isReady, let file {
                            Text(headerMetaBadge(for: file))
                                .font(OrbitTypography.code(.regular).monospacedDigit())
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        } else if hasParentDir || compactTargetHostLabel != nil {
                            let parentDir = Self.parentDirectoryPath(path)
                            HStack(spacing: 5) {
                                if let hostLabel = compactTargetHostLabel {
                                    if let state = targetHost?.connectionState {
                                        Circle()
                                            .fill(palette.connectionColor(state))
                                            .frame(width: 6, height: 6)
                                            .accessibilityHidden(true)
                                    }
                                    Text(hasParentDir ? "\(hostLabel) · \(parentDir)" : hostLabel)
                                        .font(OrbitTypography.code(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                } else if hasParentDir {
                                    Text(parentDir)
                                        .font(OrbitTypography.code(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                        }
                    }

                    Spacer(minLength: OrbitSpacing.xs)

                    if let onClose {
                        Button {
                            OrbitHaptics.trigger(.selection)
                            onClose()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.fgSecondary)
                                .frame(width: 32, height: 32)
                                .background(palette.subtleFill, in: Circle())
                                .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Close"))
                    }
                }

                // Deduplicated relative directory & multi-host subtitle shown only alongside metadata badge
                if isReady && (hasParentDir || compactTargetHostLabel != nil) {
                    let parentDir = Self.parentDirectoryPath(path)
                    HStack(spacing: 5) {
                        if let hostLabel = compactTargetHostLabel {
                            if let state = targetHost?.connectionState {
                                Circle()
                                    .fill(palette.connectionColor(state))
                                    .frame(width: 6, height: 6)
                                    .accessibilityHidden(true)
                            }
                            Text(hasParentDir ? "\(hostLabel) · \(parentDir)" : hostLabel)
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else if hasParentDir {
                            Text(parentDir)
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .padding(.leading, openedFromExplorer ? (OrbitSpacing.hitTarget + OrbitSpacing.sm) : 0)
                }

                // Optional Preview / Source segmented toggle SOLELY for Markdown and SVG (H-38)
                if isReady && (isMarkdown || isSvg) {
                    Picker(
                        OrbitL10n.tr("View Mode"),
                        selection: Binding<PreviewContentMode>(
                            get: {
                                let previewOn = isMarkdown ? showMarkdownPreview : showSvgPreview
                                return previewOn ? .preview : .source
                            },
                            set: { next in
                                OrbitHaptics.trigger(.selection)
                                if isMarkdown {
                                    showMarkdownPreview = (next == .preview)
                                } else {
                                    showSvgPreview = (next == .preview)
                                }
                            }
                        )
                    ) {
                        Text(OrbitL10n.tr("Preview")).tag(PreviewContentMode.preview)
                        Text(OrbitL10n.tr("Source")).tag(PreviewContentMode.source)
                    }
                    .pickerStyle(.segmented)
                    .padding(.top, OrbitSpacing.xs)
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, OrbitSpacing.sm)
            .padding(.bottom, OrbitSpacing.sm)
            .background(palette.canvas)

            OrbitHairline()

            if let file, file.contentKind == "text", file.truncated {
                let reachedCap = loadedByteOffset >= Self.maxChunkedCapBytes
                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    Text(OrbitL10n.fmt(
                        "Loaded bytes 0–%@ of %@",
                        (max(1, loadedByteOffset) - 1).formatted(), file.sizeBytes.formatted()
                    ))
                    .monospacedDigit()
                    .foregroundStyle(palette.fgMuted)
                    if reachedCap {
                        Label(OrbitL10n.tr("Preview limit reached (16 MiB)."), systemImage: "exclamationmark.triangle")
                            .foregroundStyle(palette.warning)
                    }
                    if let error = chunkErrorMessage {
                        HStack {
                            Text(error).foregroundStyle(palette.danger)
                            Spacer()
                            Button {
                                OrbitHaptics.trigger(.selection)
                                if chunkSequenceLocked {
                                    triggerFreshOpen(path: path)
                                } else {
                                    Task { await loadNextFileChunk() }
                                }
                            } label: {
                                Text(OrbitL10n.tr("Retry"))
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(palette.primary)
                                    .padding(.horizontal, OrbitSpacing.sm)
                                    .orbitHitTarget()
                            }
                            .buttonStyle(.plain)
                            .disabled(isLoadingNextChunk)
                        }
                    }
                    if hasTerminalPreview, let target = activeFocusStartLine, target > codeModel.lineCount {
                        Text(OrbitL10n.fmt("Line %d is outside the loaded preview.", target))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgSecondary)
                    }
                }
                .font(OrbitTypography.meta(.regular))
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, OrbitSpacing.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.subtleFill)
            }

            // Main content surface
            if isLoadingFile && file == nil {
                VStack(spacing: OrbitSpacing.sm) {
                    OrbitSpinnerRingView(color: palette.fgSecondary, size: 18)
                    Text(OrbitL10n.fmt("Loading %@…", basename.isEmpty ? path : basename))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let err = fileErrorMessage, file == nil {
                VStack(spacing: OrbitSpacing.sm) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 22))
                        .foregroundStyle(palette.danger)
                    Text(err)
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgSecondary)
                        .multilineTextAlignment(.center)
                    Button {
                        OrbitHaptics.trigger(.selection)
                        triggerFreshOpen(path: path)
                    } label: {
                        Text(OrbitL10n.tr("Retry"))
                            .font(OrbitTypography.subhead(.semibold))
                            .foregroundStyle(palette.primary)
                            .padding(.horizontal, OrbitSpacing.md)
                            .orbitHitTarget()
                    }
                    .buttonStyle(.plain)
                }
                .padding(OrbitSpacing.xl)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let file {
                if file.contentKind == "image" {
                    if let uiImage = decodedPreviewImage {
                        ScrollView(.vertical, showsIndicators: true) {
                            VStack(spacing: OrbitSpacing.md) {
                                Button {
                                    OrbitHaptics.trigger(.light)
                                    let item = OrbitPromptImageGalleryItem(
                                        index: 0,
                                        path: file.path,
                                        label: basename.isEmpty ? path : basename,
                                        hostId: effectiveHostId,
                                        cwd: effectiveCwd
                                    )
                                    imageGalleryPreview = PromptImageGalleryPresentation(items: [item], initialIndex: 0)
                                } label: {
                                    Image(uiImage: uiImage)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(maxWidth: .infinity)
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                                        )
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(basename.isEmpty ? path : basename)
                            }
                            .padding(OrbitSpacing.lg)
                        }
                    } else if isDecodingPreviewImage {
                        VStack(spacing: OrbitSpacing.sm) {
                            OrbitSpinnerRingView(color: palette.fgSecondary, size: 18)
                            Text(OrbitL10n.fmt("Loading %@…", basename.isEmpty ? path : basename))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        VStack(spacing: OrbitSpacing.sm) {
                            Image(systemName: "photo")
                                .font(.system(size: 28, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                            Text(OrbitL10n.tr("Image preview unavailable"))
                                .font(OrbitTypography.subhead(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                            Text("\(OrbitPathLogic.basename(file.path)) · \(Self.formatBytes(file.sizeBytes))")
                                .font(OrbitTypography.meta(.regular))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgMuted)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(OrbitSpacing.xl)
                    }
                } else if isSvg && showSvgPreview {
                    OrbitFileSvgPreviewCanvas(
                        svg: file.content,
                        isDark: palette.isDark,
                        foregroundHex: Self.resolvedHexString(
                            for: palette.fgPrimary,
                            isDark: palette.isDark,
                            fallback: palette.isDark ? "#F1F2F7" : "#14161D"
                        )
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if file.contentKind == "video" || file.contentKind == "audio" || file.contentKind == "pdf" {
                    let mediaKind: OrbitNativeMediaKind = file.contentKind == "video"
                        ? .video
                        : (file.contentKind == "audio" ? .audio : .pdf)
                    VStack(spacing: OrbitSpacing.md) {
                        Image(systemName: mediaKind == .video ? "play.rectangle.fill" : (mediaKind == .audio ? "waveform" : "doc.richtext"))
                            .font(.system(size: 32, weight: .medium))
                            .foregroundStyle(palette.primary)
                            .accessibilityHidden(true)
                        Text(OrbitPathLogic.basename(file.path))
                            .font(OrbitTypography.subhead(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                        Text(Self.formatBytes(file.sizeBytes))
                            .font(OrbitTypography.meta(.regular))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted)
                        if let rawStreamUrl = OrbitPromptImageCache.shared.resolvedMediaUrl(hostId: effectiveHostId, cwd: effectiveCwd, path: file.path) {
                            let streamUrl = mediaKind == .video
                                ? OrbitPromptImageCache.loopbackMediaVariantUrl(
                                    rawStreamUrl,
                                    queryItems: [URLQueryItem(name: "stream", value: "preview")]
                                )
                                : rawStreamUrl
                            Button {
                                OrbitHaptics.trigger(.light)
                                nativeMediaPreview = OrbitNativeMediaPresentation(
                                    kind: mediaKind,
                                    hostId: effectiveHostId,
                                    cwd: effectiveCwd,
                                    path: file.path,
                                    title: OrbitPathLogic.basename(file.path),
                                    streamUrl: streamUrl
                                )
                            } label: {
                                Text(mediaKind == .pdf ? OrbitL10n.tr("Open PDF") : OrbitL10n.tr("Play"))
                                    .font(OrbitTypography.subhead(.semibold))
                                    .foregroundStyle(palette.onPrimary)
                                    .padding(.horizontal, 20)
                                    .frame(height: 38)
                                    .background(palette.primary, in: Capsule())
                                    .frame(minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(OrbitSpacing.xl)
                } else if file.contentKind == "binary" || file.contentKind != "text" {
                    VStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "doc.zipper")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Binary file preview unavailable"))
                            .font(OrbitTypography.subhead(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                        Text("\(OrbitPathLogic.basename(file.path)) · \(Self.formatBytes(file.sizeBytes))")
                            .font(OrbitTypography.meta(.regular))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(OrbitSpacing.xl)
                } else if isMarkdown && showMarkdownPreview {
                    let hasCachedForCurrentGen = cachedMarkdownKey?.generation == loadGeneration
                    let resolvedBlocks: [FfiRichBlock] = (hasCachedForCurrentGen && !cachedMarkdownBlocks.isEmpty)
                        ? cachedMarkdownBlocks
                        : file.markdownBlocks
                    let waitingInitialParse = resolvedBlocks.isEmpty
                        && !file.content.isEmpty
                        && cachedMarkdownKey != activeMarkdownParseKey
                        && (isParsingMarkdown || activeMarkdownParseKey?.needsParse == true)

                    if waitingInitialParse {
                        VStack(spacing: OrbitSpacing.sm) {
                            OrbitSpinnerRingView(color: palette.fgSecondary, size: 18)
                            Text(OrbitL10n.fmt("Loading %@…", basename.isEmpty ? path : basename))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollView(.vertical, showsIndicators: true) {
                            VStack(alignment: .leading, spacing: OrbitSpacing.md) {
                                RichMarkdownView(
                                    blocks: resolvedBlocks,
                                    fallbackText: file.content,
                                    workspaceCwd: file.cwd,
                                    rowKey: "\(file.hostId)|\(file.cwd)|\(file.path)",
                                    blockVersion: "\(loadGeneration):\(loadedByteOffset):\(resolvedBlocks.count)",
                                    onOpenFileLink: { target in
                                        let resolved = OrbitPathLogic.resolveWorkspaceFilePath(target.path, rootCwd: file.cwd)
                                        setPreviewPath(resolved, line: target.line, endLine: target.endLine)
                                        triggerFreshOpen(path: resolved, preferSourceForLineTarget: target.line != nil)
                                    }
                                )
                                if canLoadNextChunk && chunkErrorMessage == nil {
                                    Color.clear
                                        .frame(height: 1)
                                        .onAppear {
                                            Task { await loadNextFileChunk() }
                                        }
                                }
                                if isLoadingNextChunk || isParsingMarkdown {
                                    HStack {
                                        Spacer()
                                        OrbitSpinnerRingView(color: palette.fgSecondary, size: 14)
                                        Spacer()
                                    }
                                    .padding(.vertical, OrbitSpacing.sm)
                                }
                            }
                            .padding(.horizontal, OrbitSpacing.lg)
                            .padding(.vertical, OrbitSpacing.md)
                        }
                        .scrollDismissesKeyboard(.interactively)
                    }
                } else {
                    // Virtualized full-file code viewer: ZERO "Load Full" / "Truncated" buttons!
                    WorkspaceFilesSheet.makeCodeTable(
                        model: codeModel,
                        modelVersion: codeModelVersion,
                        path: file.path,
                        language: file.language,
                        targetStartLine: activeFocusStartLine,
                        targetEndLine: activeFocusEndLine ?? activeFocusStartLine,
                        isLoadingNextChunk: isLoadingNextChunk,
                        canLoadNextChunk: canLoadNextChunk && chunkErrorMessage == nil,
                        hasTerminalPreview: hasTerminalPreview,
                        palette: palette,
                        dynamicTypeSize: dynamicTypeSize,
                        onRequestHighlightPage: { pageIdx, codeSlice, generation in
                            Task {
                                await highlightPageOnDemand(
                                    pageIndex: pageIdx,
                                    language: file.language,
                                    codeSlice: codeSlice,
                                    expectedGeneration: generation
                                )
                            }
                        },
                        onRequestNextChunk: {
                            Task {
                                await loadNextFileChunk()
                            }
                        },
                        highlightGeneration: activeHighlightGeneration
                    )
                    .background(palette.code)
                }
            }
        }
    }

    func headerMetaBadge(for file: FfiWorkspaceFile) -> String {
        let sizeStr = Self.formatBytes(file.sizeBytes)
        if file.contentKind == "image" {
            let ext = OrbitPathLogic.pathExtension(file.path).uppercased()
            let label = ext.isEmpty ? "IMAGE" : ext
            return "\(label) · \(sizeStr)"
        }
        if file.contentKind != "text" {
            let label = (file.mimeType ?? file.contentKind).uppercased()
            return "\(label) · \(sizeStr)"
        }
        let linesCount = codeModel.lineCount
        if linesCount > 0 {
            return "\(file.language) · \(sizeStr) · \(OrbitL10n.fmt("%d lines", linesCount))"
        }
        return "\(file.language) · \(sizeStr)"
    }
}
