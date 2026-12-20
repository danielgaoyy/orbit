import SwiftUI

// MARK: - Virtualized & Collapsible File Diff Card (Sibling Clickable Actions, Zero Store Subscription)

struct DiffFileSectionCard: View {
    let file: FfiDiffFile
    let contentRevision: UInt64
    let hunkOffsets: [Int]
    let gutterDigits: Int
    let availableWidth: CGFloat
    let isExpanded: Bool
    let isAutoCollapsedKind: Bool
    let isStagedFile: Bool
    let hasBothStagedAndUnstaged: Bool
    let onToggleExpand: () -> Void
    let onJumpToHunk: (_ hunkOffset: Int, _ didExpandCap: Bool, _ isVirtualized: Bool) -> Void
    let onOpenInFiles: () -> Void
    let onCopyPath: () -> Void
    let onStageToggle: () -> Void
    var onUnstageSecondary: (() -> Void)? = nil
    let onQuoteLine: (FfiDiffLine) -> Void
    var onRequestDiscard: (() -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showAllLines = false
    @State private var currentHunkCursor = -1
    @State private var virtualJumpRow: Int? = nil
    @State private var virtualJumpNonce: UInt64 = 0

    private let initialLineCap = 120

    private var displayedLines: ArraySlice<FfiDiffLine> {
        if showAllLines || file.lines.count <= initialLineCap {
            return file.lines[...]
        }
        return file.lines.prefix(initialLineCap)
    }

    private var hasCappedRemainingLines: Bool {
        !showAllLines && file.lines.count > initialLineCap
    }

    private var gutterColumnWidth: CGFloat {
        let cellW = OrbitTypography.terminalCellMetrics().width
        return ceil(CGFloat(max(2, gutterDigits)) * cellW) + 2
    }

    private var basename: String {
        OrbitPathLogic.basename(file.path)
    }

    var body: some View {
        let statAddedColor = palette.isDark ? palette.added : Color(hex: "#0B5D40")
        let statRemovedColor = palette.isDark ? palette.removed : Color(hex: "#9E1F2E")
        let gutterW = gutterColumnWidth

        VStack(alignment: .leading, spacing: 0) {
            // Strict sibling clickable header + Stage/Unstage + restrained overflow Menu (zero button-in-button)
            HStack(spacing: 0) {
                Button(action: onToggleExpand) {
                    HStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "chevron.right")
                            .font(OrbitTypography.iconMicro)
                            .foregroundStyle(palette.fgMuted)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .accessibilityHidden(true)

                        Text(file.path)
                            .font(OrbitTypography.code(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Spacer(minLength: OrbitSpacing.xs)

                        if !isExpanded && isAutoCollapsedKind {
                            Text(OrbitL10n.tr("Generated"))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .padding(.horizontal, OrbitSpacing.xs + 2)
                                .padding(.vertical, 1)
                                .background(palette.subtleFill)
                                .clipShape(Capsule())
                                .layoutPriority(1)
                        }

                        if file.additions > 0 || file.deletions > 0 {
                            HStack(spacing: OrbitSpacing.xs) {
                                if file.additions > 0 {
                                    Text("+\(file.additions)")
                                        .font(OrbitTypography.meta(.medium))
                                        .monospacedDigit()
                                        .foregroundStyle(statAddedColor)
                                }
                                if file.deletions > 0 {
                                    Text("-\(file.deletions)")
                                        .font(OrbitTypography.meta(.medium))
                                        .monospacedDigit()
                                        .foregroundStyle(statRemovedColor)
                                }
                            }
                            .layoutPriority(1)
                        }
                    }
                    .padding(.leading, OrbitSpacing.md)
                    .padding(.trailing, OrbitSpacing.xs)
                    .padding(.vertical, 6)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    "\(file.path), \(OrbitL10n.fmt("%d additions, %d deletions", Int(file.additions), Int(file.deletions)))"
                )
                .accessibilityHint(isExpanded ? OrbitL10n.tr("Collapse") : OrbitL10n.tr("Expand"))

                Button(action: onStageToggle) {
                    Image(systemName: isStagedFile ? "minus.circle" : "plus.circle")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(isStagedFile ? palette.warning : palette.direct)
                        .orbitHitTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    isStagedFile
                        ? "\(OrbitL10n.tr("Unstage")) \(basename)"
                        : "\(OrbitL10n.tr("Stage")) \(basename)"
                )

                Menu {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        onOpenInFiles()
                    } label: {
                        Label(OrbitL10n.tr("Open in Files"), systemImage: "doc.text")
                    }

                    if hunkOffsets.count > 1 {
                        Button {
                            let nextCursor = (currentHunkCursor < 0 || currentHunkCursor + 1 >= hunkOffsets.count)
                                ? 0
                                : (currentHunkCursor + 1)
                            currentHunkCursor = nextCursor
                            let targetOffset = hunkOffsets[nextCursor]
                            let didExpandCap = !showAllLines && targetOffset >= initialLineCap
                            if didExpandCap {
                                showAllLines = true
                            }
                            let willVirtualize = (showAllLines || didExpandCap)
                                && file.lines.count > OrbitVirtualizedDiffTableView.virtualizationThreshold
                            if willVirtualize {
                                virtualJumpRow = targetOffset
                                virtualJumpNonce &+= 1
                            }
                            onJumpToHunk(targetOffset, didExpandCap, willVirtualize)
                        } label: {
                            Label(
                                OrbitL10n.fmt("Jump Next Hunk (%d hunks)", hunkOffsets.count),
                                systemImage: "arrow.down"
                            )
                        }
                    }

                    if hasBothStagedAndUnstaged, let onUnstageSecondary {
                        Button(action: onUnstageSecondary) {
                            Label(OrbitL10n.tr("Unstage Staged Hunks"), systemImage: "minus.circle")
                        }
                    }

                    Button {
                        onCopyPath()
                    } label: {
                        Label(OrbitL10n.tr("Copy Path"), systemImage: "doc.on.doc")
                    }

                    if let onRequestDiscard, !isStagedFile {
                        Section {
                            Button(role: .destructive, action: onRequestDiscard) {
                                Label(OrbitL10n.tr("Discard Changes…"), systemImage: "arrow.uturn.backward")
                            }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .orbitHitTarget()
                }
                .accessibilityLabel(OrbitL10n.tr("More actions"))
            }
            .background(palette.elevated)

            if isExpanded {
                OrbitHairline()

                if displayedLines.count > OrbitVirtualizedDiffTableView.virtualizationThreshold {
                    let boundedHeight = min(max(360, CGFloat(displayedLines.count) * 21), 540)
                    GitDiffSheet.makeVirtualizedDiffTable(
                        path: file.path,
                        lines: Array(displayedLines),
                        contentRevision: contentRevision,
                        gutterDigits: gutterDigits,
                        jumpToRow: virtualJumpRow,
                        jumpNonce: virtualJumpNonce,
                        palette: palette,
                        dynamicTypeSize: dynamicTypeSize,
                        onQuoteLine: onQuoteLine
                    )
                    .frame(height: boundedHeight)
                    .background(palette.code)
                } else {
                    ScrollView(.horizontal, showsIndicators: true) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(displayedLines.enumerated()), id: \.offset) { offset, line in
                                diffLineRow(line, gutterWidth: gutterW, minRowWidth: availableWidth)
                                    .id("diff-hunk-\(file.path)-\(offset)")
                            }
                        }
                        .frame(minWidth: availableWidth, alignment: .leading)
                    }
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .background(palette.code)
                }

                if hasCappedRemainingLines {
                    OrbitHairline()
                    Button {
                        OrbitHaptics.trigger(.selection)
                        showAllLines = true
                    } label: {
                        HStack(spacing: OrbitSpacing.xs) {
                            Image(systemName: "arrow.down.to.line")
                                .font(OrbitTypography.iconMicro)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.fmt("Show all %d lines", file.lines.count))
                                .font(OrbitTypography.subhead(.medium))
                                .monospacedDigit()
                        }
                        .foregroundStyle(palette.primary)
                        .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                        .background(palette.elevated)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func diffLineRow(_ line: FfiDiffLine, gutterWidth: CGFloat, minRowWidth: CGFloat) -> some View {
        let canQuote = (line.kind == .added || line.kind == .removed || line.kind == .context)

        if line.kind == .hunkHeader {
            HStack(spacing: 0) {
                Text(line.content)
                    .font(OrbitTypography.code(.medium))
                    .foregroundStyle(palette.accentSky)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.leading, OrbitSpacing.sm + 4)
                    .padding(.trailing, OrbitSpacing.sm + 2)
                    .padding(.vertical, 5)
                Spacer(minLength: 0)
            }
            .frame(minWidth: minRowWidth, maxWidth: .infinity, alignment: .leading)
            .background(lineBackground(.hunkHeader))
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(palette.accentSky.opacity(palette.isDark ? 0.72 : 0.65))
                    .frame(width: 2)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(line.content)
        } else {
            Button {
                guard canQuote else { return }
                onQuoteLine(line)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: OrbitSpacing.xs + 2) {
                    Text(line.oldLine.map(String.init) ?? "")
                        .font(OrbitTypography.code(.regular).monospacedDigit())
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .frame(width: gutterWidth, alignment: .trailing)

                    Text(line.newLine.map(String.init) ?? "")
                        .font(OrbitTypography.code(.regular).monospacedDigit())
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .frame(width: gutterWidth, alignment: .trailing)

                    Text(linePrefix(line.kind))
                        .font(OrbitTypography.code(.semibold))
                        .foregroundStyle(prefixColor(line.kind))
                        .frame(width: 10, alignment: .center)

                    Text(line.content.isEmpty ? " " : line.content)
                        .font(OrbitTypography.code(.regular))
                        .foregroundStyle(contentColor(line.kind))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    Spacer(minLength: OrbitSpacing.md)

                    if canQuote {
                        Image(systemName: "text.quote")
                            .font(OrbitTypography.iconMicro)
                            .foregroundStyle(palette.fgMuted.opacity(0.45))
                            .accessibilityHidden(true)
                    }
                }
                .padding(.leading, OrbitSpacing.sm + 2)
                .padding(.trailing, OrbitSpacing.sm)
                .padding(.vertical, 3.5)
                .frame(minWidth: minRowWidth, maxWidth: .infinity, alignment: .leading)
                .background(lineBackground(line.kind))
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(leadingStripeColor(line.kind))
                        .frame(width: 2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canQuote)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel(for: line))
            .accessibilityHint(canQuote ? OrbitL10n.tr("Double tap to quote line into composer") : "")
        }
    }

    private func accessibilityLabel(for line: FfiDiffLine) -> String {
        let lineNumber = line.newLine ?? line.oldLine
        let numText = lineNumber.map { " \($0)" } ?? ""
        switch line.kind {
        case .added:
            return "+\(numText): \(line.content)"
        case .removed:
            return "-\(numText): \(line.content)"
        case .context:
            return "\(numText.trimmingCharacters(in: .whitespaces)): \(line.content)"
        case .hunkHeader, .meta:
            return line.content
        }
    }

    private func linePrefix(_ kind: FfiDiffLineKind) -> String {
        switch kind {
        case .added: return "+"
        case .removed: return "-"
        case .hunkHeader, .meta: return ""
        case .context: return " "
        }
    }

    private func prefixColor(_ kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added:
            return palette.isDark ? palette.added : Color(hex: "#0B5D40")
        case .removed:
            return palette.isDark ? palette.removed : Color(hex: "#9E1F2E")
        case .hunkHeader:
            return palette.accentSky
        case .meta, .context:
            return palette.fgMuted
        }
    }

    private func leadingStripeColor(_ kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added:
            return palette.added.opacity(palette.isDark ? 0.65 : 0.70)
        case .removed:
            return palette.removed.opacity(palette.isDark ? 0.65 : 0.70)
        case .hunkHeader:
            return palette.accentSky.opacity(palette.isDark ? 0.72 : 0.65)
        case .meta, .context:
            return Color.clear
        }
    }

    private func contentColor(_ kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added, .removed, .context:
            return palette.fgPrimary
        case .hunkHeader:
            return palette.accentSky
        case .meta:
            return palette.fgMuted
        }
    }

    private func lineBackground(_ kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added:
            return palette.added.opacity(palette.isDark ? 0.16 : 0.10)
        case .removed:
            return palette.removed.opacity(palette.isDark ? 0.16 : 0.09)
        case .hunkHeader:
            return palette.accentSky.opacity(palette.isDark ? 0.14 : 0.08)
        case .meta:
            return palette.subtleFill.opacity(0.5)
        case .context:
            return Color.clear
        }
    }
}

// MARK: - Virtualized Diff Stream & Zero States

extension GitDiffWorkspacePanel {
    func diffScrollBody(projection: CachedDiffProjection) -> some View {
        let effectiveFiles = projection.effectiveDiffFiles
        let filteredFiles = projection.filteredDiffFiles

        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                if !filteredFiles.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: OrbitSpacing.xs) {
                            ForEach(filteredFiles, id: \.path) { file in
                                let base = OrbitPathLogic.basename(file.path)
                                Button {
                                    OrbitHaptics.trigger(.selection)
                                    let wasCollapsed = !isFileExpanded(file.path, projection: projection)
                                    expandedOverrides[file.path] = true
                                    scheduleScroll(
                                        proxy: proxy,
                                        targetId: "diff-file-\(file.path)",
                                        anchor: .top,
                                        needsLayoutDelay: wasCollapsed
                                    )
                                } label: {
                                    HStack(spacing: OrbitSpacing.xs) {
                                        Text(base)
                                            .font(OrbitTypography.code(.medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)

                                        if file.additions > 0 {
                                            Text("+\(file.additions)")
                                                .font(OrbitTypography.meta(.medium))
                                                .monospacedDigit()
                                                .foregroundStyle(diffStatInk(added: true))
                                        }
                                        if file.deletions > 0 {
                                            Text("-\(file.deletions)")
                                                .font(OrbitTypography.meta(.medium))
                                                .monospacedDigit()
                                                .foregroundStyle(diffStatInk(added: false))
                                        }
                                    }
                                    .padding(.horizontal, OrbitSpacing.sm + 2)
                                    .padding(.vertical, 6)
                                    .background(palette.elevated)
                                    .clipShape(Capsule())
                                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                                    .frame(minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(
                                    "\(base), \(OrbitL10n.fmt("%d additions, %d deletions", Int(file.additions), Int(file.deletions)))"
                                )
                            }
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, OrbitSpacing.xs)
                    }
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    OrbitHairline()
                }

                if isLoadingDiff && effectiveFiles.isEmpty {
                    VStack(spacing: OrbitSpacing.sm) {
                        OrbitSpinnerRingView(color: palette.fgSecondary, size: 18)
                        Text(OrbitL10n.tr("Loading diff…"))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if effectiveFiles.isEmpty {
                    if diffUnverified || !hasConfirmedDiff {
                        unverifiedDiffState
                    } else {
                        cleanTreeZeroState
                    }
                } else if filteredFiles.isEmpty {
                    filteredZeroState
                } else {
                    GeometryReader { geo in
                        let cardAvailableWidth = max(1, geo.size.width - OrbitSpacing.lg * 2)
                        ScrollView(.vertical, showsIndicators: true) {
                            LazyVStack(alignment: .leading, spacing: OrbitSpacing.md) {
                                ForEach(filteredFiles, id: \.path) { file in
                                    let isExpanded = isFileExpanded(file.path, projection: projection)
                                    let isAutoCollapsed = projection.autoCollapsedByPath[file.path]
                                        ?? GitDiffHeuristics.shouldAutoCollapse(path: file.path)
                                    let offsets = projection.hunkOffsetsByPath[file.path] ?? []
                                    let digits = projection.gutterDigitsByPath[file.path] ?? 2
                                    let fileIsStaged = projection.stagedPaths.contains(file.path)
                                    let fileIsUnstaged = projection.unstagedPaths.contains(file.path)
                                    let actAsStaged: Bool = {
                                        switch store.gitReviewScope {
                                        case .staged: return true
                                        case .workingTree: return false
                                        case .all: return fileIsStaged && !fileIsUnstaged
                                        }
                                    }()
                                    let hasBoth = store.gitReviewScope == .all && fileIsStaged && fileIsUnstaged

                                    DiffFileSectionCard(
                                        file: file,
                                        contentRevision: projection.contentRevision,
                                        hunkOffsets: offsets,
                                        gutterDigits: digits,
                                        availableWidth: cardAvailableWidth,
                                        isExpanded: isExpanded,
                                        isAutoCollapsedKind: isAutoCollapsed,
                                        isStagedFile: actAsStaged,
                                        hasBothStagedAndUnstaged: hasBoth,
                                        onToggleExpand: {
                                            OrbitHaptics.trigger(.selection)
                                            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                                expandedOverrides[file.path] = !isExpanded
                                            }
                                        },
                                        onJumpToHunk: { hunkOffset, didExpandCap, isVirtualized in
                                            OrbitHaptics.trigger(.selection)
                                            let wasCollapsed = !isExpanded
                                            expandedOverrides[file.path] = true
                                            scheduleScroll(
                                                proxy: proxy,
                                                targetId: isVirtualized
                                                    ? "diff-file-\(file.path)"
                                                    : "diff-hunk-\(file.path)-\(hunkOffset)",
                                                anchor: isVirtualized ? .top : .topLeading,
                                                needsLayoutDelay: wasCollapsed || didExpandCap
                                            )
                                        },
                                        onOpenInFiles: {
                                            store.openWorkspaceFiles(
                                                initialPath: file.path,
                                                hostId: currentTargetHostId,
                                                rootCwd: currentTargetCwd
                                            )
                                        },
                                        onCopyPath: {
                                            UIPasteboard.general.string = file.path
                                            OrbitHaptics.trigger(.selection)
                                            store.showToast(OrbitL10n.tr("Path copied"))
                                        },
                                        onStageToggle: {
                                            Task {
                                                await stageOrUnstageScoped(
                                                    paths: [file.path],
                                                    all: false,
                                                    unstage: actAsStaged
                                                )
                                            }
                                        },
                                        onUnstageSecondary: hasBoth ? {
                                            Task {
                                                await stageOrUnstageScoped(
                                                    paths: [file.path],
                                                    all: false,
                                                    unstage: true
                                                )
                                            }
                                        } : nil,
                                        onQuoteLine: { line in
                                            store.quoteDiffLine(path: file.path, line: line)
                                        },
                                        onRequestDiscard: !actAsStaged ? {
                                            OrbitHaptics.trigger(.warning)
                                            discardConfirmInput = ""
                                            discardIncludeUntracked = projection.untrackedPaths.contains(file.path)
                                            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                                activePanel = .discard(path: file.path)
                                            }
                                        } : nil
                                    )
                                    .id("diff-file-\(file.path)")
                                }
                            }
                            .padding(OrbitSpacing.lg)
                        }
                        .scrollDismissesKeyboard(.interactively)
                        .refreshable {
                            OrbitHaptics.trigger(.selection)
                            await refreshScopedGitReview(triggerRemote: true)
                            await refreshScopedCollabMetadata()
                        }
                        .onAppear {
                            jumpToRequestedDiffFileIfNeeded(proxy: proxy)
                        }
                        .onChange(of: store.jumpToDiffFilePath) {
                            jumpToRequestedDiffFileIfNeeded(proxy: proxy)
                        }
                    }
                }
            }
        }
    }

    private func scheduleScroll(
        proxy: ScrollViewProxy,
        targetId: String,
        anchor: UnitPoint,
        needsLayoutDelay: Bool
    ) {
        pendingJumpTask?.cancel()
        if !needsLayoutDelay {
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                proxy.scrollTo(targetId, anchor: anchor)
            }
            return
        }
        pendingJumpTask = Task { @MainActor in
            await Task.yield()
            do { try await Task.sleep(nanoseconds: 65_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                proxy.scrollTo(targetId, anchor: anchor)
            }
        }
    }

    private func jumpToRequestedDiffFileIfNeeded(proxy: ScrollViewProxy) {
        guard let jump = store.jumpToDiffFilePath else { return }
        expandedOverrides[jump] = true
        pendingJumpTask?.cancel()
        pendingJumpTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 120_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                proxy.scrollTo("diff-file-\(jump)", anchor: .top)
            }
            store.jumpToDiffFilePath = nil
        }
    }

    private var hasConfirmedDiff: Bool {
        switch store.gitReviewScope {
        case .workingTree: return confirmedUnstagedReview != nil
        case .staged: return confirmedStagedReview != nil
        case .all: return confirmedUnstagedReview != nil && confirmedStagedReview != nil
        }
    }

    private var unverifiedDiffState: some View {
        VStack(spacing: OrbitSpacing.sm) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 24))
                .foregroundStyle(palette.warning)
                .accessibilityHidden(true)
            Text(OrbitL10n.tr("Diff could not be verified"))
                .font(OrbitTypography.body(.medium))
                .foregroundStyle(palette.fgPrimary)
            Text(diffVerificationError ?? OrbitL10n.tr("Tap Retry to refresh git status from the host."))
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgMuted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, OrbitSpacing.xl)
            Button {
                OrbitHaptics.trigger(.selection)
                Task { await refreshScopedGitReview(triggerRemote: true) }
            } label: {
                Text(OrbitL10n.tr("Retry"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.onPrimary)
                    .padding(.horizontal, OrbitSpacing.lg)
                    .frame(height: 38)
                    .background(palette.primary, in: Capsule())
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var filteredZeroState: some View {
        VStack(spacing: OrbitSpacing.sm) {
            Spacer()
            Image(systemName: "magnifyingglass")
                .font(OrbitTypography.title)
                .foregroundStyle(palette.fgMuted)
                .accessibilityHidden(true)
            Text(OrbitL10n.tr("No matching files"))
                .font(OrbitTypography.body(.medium))
                .foregroundStyle(palette.fgPrimary)
            Text(OrbitL10n.fmt("No modified files match \"%@\".", trimmedFilterQuery))
                .orbitSubheadStyle()
                .foregroundStyle(palette.fgMuted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, OrbitSpacing.xl)

            Button {
                OrbitHaptics.trigger(.selection)
                store.diffFileFilterQuery = ""
            } label: {
                Text(OrbitL10n.tr("Clear Filter"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.primary)
                    .padding(.horizontal, OrbitSpacing.md)
                    .orbitHitTarget()
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var cleanTreeZeroState: some View {
        GeometryReader { geo in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: OrbitSpacing.sm) {
                    Spacer(minLength: OrbitSpacing.xl)
                    Image(systemName: "checkmark.circle")
                        .font(OrbitTypography.title)
                        .foregroundStyle(palette.direct)
                        .accessibilityHidden(true)
                    Text(OrbitL10n.tr("Working tree clean"))
                        .font(OrbitTypography.body(.medium))
                        .foregroundStyle(palette.fgPrimary)
                    Text(cleanTreeSubtitle)
                        .orbitSubheadStyle()
                        .foregroundStyle(palette.fgMuted)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, OrbitSpacing.xl)
                    Spacer(minLength: OrbitSpacing.xl)
                }
                .frame(minWidth: geo.size.width, minHeight: geo.size.height)
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                OrbitHaptics.trigger(.selection)
                await refreshScopedGitReview(triggerRemote: true)
                await refreshScopedCollabMetadata()
            }
        }
    }

    private var cleanTreeSubtitle: String {
        let dir = OrbitFormatters.compactPath(currentTargetCwd)
        switch store.gitReviewScope {
        case .staged: return OrbitL10n.fmt("No staged changes in %@.", dir)
        case .workingTree: return OrbitL10n.fmt("No unstaged modifications in %@.", dir)
        case .all: return OrbitL10n.fmt("No pending changes in %@.", dir)
        }
    }
}
