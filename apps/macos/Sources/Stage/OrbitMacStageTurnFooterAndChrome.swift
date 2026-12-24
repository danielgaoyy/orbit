import AppKit
import Observation
import SwiftUI

// MARK: - Turn Diff Summary Presentation Logic (Pure, Unit Tested)

struct OrbitTurnDiffStatBlocks: Equatable {
    let added: Int
    let removed: Int
    let neutral: Int
}

enum OrbitTurnDiffCardLogic {
    static let collapsedPreviewCount: Int = 3

    /// Computes GitHub/Xcode-style proportional 5-block diffstat counts.
    /// Small edits (`total <= totalBlocks`) render honest exact counts; larger edits scale
    /// proportionally while guaranteeing at least 1 block for any non-zero side.
    static func diffStatBlocks(
        additions: UInt32,
        deletions: UInt32,
        totalBlocks: Int = 5
    ) -> OrbitTurnDiffStatBlocks {
        let slots = max(1, totalBlocks)
        let total = UInt64(additions) + UInt64(deletions)
        guard total > 0 else {
            return OrbitTurnDiffStatBlocks(added: 0, removed: 0, neutral: slots)
        }
        if total <= UInt64(slots) {
            let addCount = Int(additions)
            let delCount = Int(deletions)
            return OrbitTurnDiffStatBlocks(
                added: addCount,
                removed: delCount,
                neutral: max(0, slots - addCount - delCount)
            )
        }
        let rawAdd = (Double(additions) / Double(total)) * Double(slots)
        var addCount = Int(rawAdd.rounded())
        if additions > 0 { addCount = max(1, addCount) }
        if deletions > 0 { addCount = min(slots - 1, addCount) }
        let finalAdd = min(slots, max(0, addCount))
        let finalDel = deletions > 0 ? max(1, slots - finalAdd) : 0
        let clampedDel = min(slots - finalAdd, finalDel)
        let neutral = max(0, slots - finalAdd - clampedDel)
        return OrbitTurnDiffStatBlocks(added: finalAdd, removed: clampedDel, neutral: neutral)
    }

    static func splitDisplayPath(_ rawPath: String, cwd: String) -> (basename: String, parentDir: String?) {
        let rel = OrbitMacStageLogic.stripWorkspacePrefix(rawPath, cwd: cwd)
        let cleanRel = rel.isEmpty ? rawPath : rel
        let base = OrbitPathLogic.basename(cleanRel)
        let parent = (cleanRel as NSString).deletingLastPathComponent
        let cleanParent: String? = (parent.isEmpty || parent == ".") ? nil : parent
        return (base.isEmpty ? cleanRel : base, cleanParent)
    }

    /// Compact, language-neutral inline filename preview for the collapsed multi-file row:
    /// - 1 file: `nil` (single-file mode displays the filename directly as the primary row title)
    /// - 2 files: `"Foo.swift, Bar.swift"`
    /// - 3+ files: `"Foo.swift, +2"`
    static func collapsedFilesSummary(diffs: [FfiTurnFileDiffSummary], cwd: String) -> String? {
        guard diffs.count >= 2 else { return nil }
        let firstName = splitDisplayPath(diffs[0].path, cwd: cwd).basename
        if diffs.count == 2 {
            let secondName = splitDisplayPath(diffs[1].path, cwd: cwd).basename
            return "\(firstName), \(secondName)"
        }
        return "\(firstName), +\(diffs.count - 1)"
    }

    /// Resolves a strictly local filesystem path for Finder operations, returning `nil` for remote
    /// hosts or uninitialized working directories.
    static func resolveLocalFilesystemPath(
        rawPath: String,
        cwd: String,
        isLocalHost: Bool
    ) -> String? {
        guard isLocalHost else { return nil }
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("/") {
            return trimmed
        }
        let cleanCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCwd.isEmpty, cleanCwd != "~" else { return nil }
        let expandedBase = cleanCwd.hasPrefix("~")
            ? (cleanCwd as NSString).expandingTildeInPath
            : cleanCwd
        guard expandedBase.hasPrefix("/") else { return nil }
        return (expandedBase as NSString).appendingPathComponent(trimmed)
    }
}

// MARK: - Native macOS Turn Changes Strip (Single-Row Default + In-Place Disclosure, Zero Web Card Chrome)

struct OrbitMacTurnChangesBar: View, Equatable {
    static let compactRowHeight: CGFloat = 32
    static let expandedFileRowHeight: CGFloat = 27
    static let scrollableExpansionThreshold: Int = 10
    static let maxExpandedListHeight: CGFloat = 276

    let diffs: [FfiTurnFileDiffSummary]
    let cwd: String
    let router: OrbitMacStageActionRouter

    init(
        diffs: [FfiTurnFileDiffSummary],
        cwd: String,
        router: OrbitMacStageActionRouter,
        initialExpanded: Bool = false
    ) {
        self.diffs = diffs
        self.cwd = cwd
        self.router = router
        _isExpanded = State(initialValue: initialExpanded)
    }

    static func == (lhs: OrbitMacTurnChangesBar, rhs: OrbitMacTurnChangesBar) -> Bool {
        lhs.router === rhs.router
            && lhs.cwd == rhs.cwd
            && lhs.diffs == rhs.diffs
    }

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded: Bool
    @State private var isPrimaryRowHovered: Bool = false
    @State private var isReviewHovered: Bool = false

    private var isLocalHost: Bool {
        guard let store = router.store else { return false }
        let hostId = router.explicitScope?.hostId
            ?? store.activeScope?.hostId
            ?? store.fleet.selectedHostId
            ?? ""
        guard !hostId.isEmpty else { return false }
        let host = store.fleet.hostsById[hostId]
            ?? store.fleet.hosts.first(where: { $0.hostId == hostId })
        return host?.isLocal == true
    }

    private func openFileOrDiff(_ path: String) {
        if NSApp?.currentEvent?.modifierFlags.contains(.command) == true {
            router.onOpenFile(path)
        } else {
            router.onOpenDiff(path)
        }
    }

    private func copyRelativePath(_ path: String) {
        let rel = OrbitMacStageLogic.stripWorkspacePrefix(path, cwd: cwd)
        let value = rel.isEmpty ? path : rel
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        router.store?.showToast(OrbitL10n.tr("Copied relative path"), style: .info)
    }

    @ViewBuilder
    private func fileContextMenuItems(for diff: FfiTurnFileDiffSummary) -> some View {
        Button {
            router.onOpenDiff(diff.path)
        } label: {
            Label(OrbitL10n.tr("Open Diff"), systemImage: "arrow.left.arrow.right")
        }
        Button {
            router.onOpenFile(diff.path)
        } label: {
            Label(OrbitL10n.tr("Open File"), systemImage: "doc.text")
        }
        Divider()
        Button {
            copyRelativePath(diff.path)
        } label: {
            Label(OrbitL10n.tr("Copy Relative Path"), systemImage: "doc.on.doc")
        }
        if let localPath = OrbitTurnDiffCardLogic.resolveLocalFilesystemPath(
            rawPath: diff.path,
            cwd: cwd,
            isLocalHost: isLocalHost
        ) {
            Button {
                _ = OrbitExternalEditorService.revealInFinder(localPath)
            } label: {
                Label(OrbitL10n.tr("Reveal in Finder"), systemImage: "folder")
            }
        }
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        if diffs.count == 1, let single = diffs.first {
            singleFileRow(single)
        } else if !diffs.isEmpty {
            multiFileDisclosureRow
        }
    }

    private func singleFileRow(_ diff: FfiTurnFileDiffSummary) -> some View {
        let parts = OrbitTurnDiffCardLogic.splitDisplayPath(diff.path, cwd: cwd)
        let symbolName = OrbitFileTreeModel.sfSymbolName(forFilename: parts.basename)

        return Button {
            openFileOrDiff(diff.path)
        } label: {
            HStack(spacing: 7) {
                Image(systemName: symbolName)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(isPrimaryRowHovered ? palette.fgSecondary : palette.fgMuted)
                    .frame(width: 14, alignment: .center)

                Text(parts.basename)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)

                if let parentDir = parts.parentDir {
                    Text(parentDir)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                        .lineLimit(1)
                        .truncationMode(.head)
                }

                Spacer(minLength: 8)

                diffStatText(additions: diff.additions, deletions: diff.deletions)

                Rectangle()
                    .fill(palette.hairline.opacity(palette.isDark ? 0.9 : 0.85))
                    .frame(width: 0.5, height: 14)

                HStack(spacing: 3) {
                    Text(OrbitL10n.tr("overview.review", defaultValue: "Review"))
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                }
                .foregroundStyle(isPrimaryRowHovered ? palette.fgPrimary : palette.fgMuted)
                .padding(.horizontal, 8)
                .frame(height: 22)
                .fixedSize()
            }
            .padding(.leading, 10)
            .padding(.trailing, 4)
            .frame(maxWidth: .infinity, minHeight: Self.compactRowHeight, maxHeight: Self.compactRowHeight, alignment: .leading)
            .background(
                isPrimaryRowHovered
                    ? palette.subtleFill.opacity(palette.isDark ? 0.92 : 1.0)
                    : palette.subtleFill.opacity(palette.isDark ? 0.52 : 0.68),
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(
                        isPrimaryRowHovered
                            ? palette.borderDefault.opacity(palette.isDark ? 0.95 : 0.9)
                            : palette.hairline.opacity(palette.isDark ? 0.9 : 0.85),
                        lineWidth: 0.5
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .help(diff.path)
        .contextMenu {
            fileContextMenuItems(for: diff)
        }
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling { return }
            if isPrimaryRowHovered != hovering { isPrimaryRowHovered = hovering }
        }
    }

    private var multiFileDisclosureRow: some View {
        let totalAdd = diffs.reduce(UInt32(0)) { $0 + $1.additions }
        let totalDel = diffs.reduce(UInt32(0)) { $0 + $1.deletions }
        let primaryPath = diffs.first?.path ?? ""
        let headerTitle = OrbitL10n.fmt("%d files changed", diffs.count)
        let previewHint = isExpanded ? nil : OrbitTurnDiffCardLogic.collapsedFilesSummary(diffs: diffs, cwd: cwd)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Button {
                    if reduceMotion {
                        isExpanded.toggle()
                    } else {
                        withAnimation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion)) {
                            isExpanded.toggle()
                        }
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(isPrimaryRowHovered || isExpanded ? palette.fgSecondary : palette.fgMuted)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .frame(width: 12, alignment: .center)

                        Text(headerTitle)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .fixedSize()

                        if let previewHint {
                            Text(previewHint)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        Spacer(minLength: 8)

                        diffStatText(additions: totalAdd, deletions: totalDel)
                    }
                    .padding(.leading, 10)
                    .padding(.trailing, 8)
                    .frame(maxWidth: .infinity, minHeight: Self.compactRowHeight, maxHeight: Self.compactRowHeight, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling { return }
                    if isPrimaryRowHovered != hovering { isPrimaryRowHovered = hovering }
                }

                Rectangle()
                    .fill(palette.hairline.opacity(palette.isDark ? 0.9 : 0.85))
                    .frame(width: 0.5, height: 14)

                Button {
                    router.onOpenDiff(primaryPath)
                } label: {
                    HStack(spacing: 3) {
                        Text(OrbitL10n.tr("overview.review", defaultValue: "Review"))
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(isReviewHovered ? palette.fgPrimary : palette.fgMuted)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(
                        isReviewHovered ? palette.subtleFill : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .fixedSize()
                .padding(.horizontal, 4)
                .onHover { hovering in
                    if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling { return }
                    if isReviewHovered != hovering { isReviewHovered = hovering }
                }
            }
            .frame(height: Self.compactRowHeight)
            .background(
                isPrimaryRowHovered && !isExpanded
                    ? palette.subtleFill.opacity(palette.isDark ? 0.38 : 0.48)
                    : Color.clear
            )
            .contextMenu {
                Button {
                    router.onOpenDiff(primaryPath)
                } label: {
                    Label(OrbitL10n.tr("Open Diff Review"), systemImage: "arrow.left.arrow.right")
                }
            }

            if isExpanded {
                Rectangle()
                    .fill(palette.hairline.opacity(palette.isDark ? 0.8 : 0.75))
                    .frame(height: 0.5)

                if diffs.count > Self.scrollableExpansionThreshold {
                    ScrollView(.vertical) {
                        expandedFileRowsStack
                    }
                    .frame(maxHeight: Self.maxExpandedListHeight)
                } else {
                    expandedFileRowsStack
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(palette.subtleFill.opacity(palette.isDark ? 0.52 : 0.68))
        )
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    (isExpanded || isPrimaryRowHovered || isReviewHovered)
                        ? palette.borderDefault.opacity(palette.isDark ? 0.95 : 0.9)
                        : palette.hairline.opacity(palette.isDark ? 0.9 : 0.85),
                    lineWidth: 0.5
                )
        )
    }

    private var expandedFileRowsStack: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(diffs.enumerated()), id: \.offset) { _, diff in
                OrbitTurnChangesFileRow(
                    diff: diff,
                    cwd: cwd,
                    palette: palette,
                    onOpen: { openFileOrDiff(diff.path) },
                    contextMenuContent: { AnyView(fileContextMenuItems(for: diff)) }
                )
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func diffStatText(additions: UInt32, deletions: UInt32) -> some View {
        if additions > 0 || deletions > 0 {
            HStack(spacing: 4) {
                if additions > 0 {
                    Text("+\(additions)")
                        .foregroundStyle(palette.added)
                }
                if deletions > 0 {
                    Text("-\(deletions)")
                        .foregroundStyle(palette.removed)
                }
            }
            .font(.system(size: 11.5, weight: .medium, design: .monospaced).monospacedDigit())
            .fixedSize()
        }
    }
}

private struct OrbitTurnChangesFileRow: View {
    let diff: FfiTurnFileDiffSummary
    let cwd: String
    let palette: OrbitPalette
    let onOpen: () -> Void
    let contextMenuContent: () -> AnyView

    @State private var isHovered: Bool = false

    var body: some View {
        let parts = OrbitTurnDiffCardLogic.splitDisplayPath(diff.path, cwd: cwd)
        let symbolName = OrbitFileTreeModel.sfSymbolName(forFilename: parts.basename)

        Button(action: onOpen) {
            HStack(spacing: 7) {
                Image(systemName: symbolName)
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(isHovered ? palette.fgSecondary : palette.fgMuted)
                    .frame(width: 14, alignment: .center)

                Text(parts.basename)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)

                if let parentDir = parts.parentDir {
                    Text(parentDir)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                        .lineLimit(1)
                        .truncationMode(.head)
                }

                Spacer(minLength: 8)

                if diff.additions > 0 || diff.deletions > 0 {
                    HStack(spacing: 4) {
                        if diff.additions > 0 {
                            Text("+\(diff.additions)")
                                .foregroundStyle(palette.added)
                        }
                        if diff.deletions > 0 {
                            Text("-\(diff.deletions)")
                                .foregroundStyle(palette.removed)
                        }
                    }
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced).monospacedDigit())
                    .fixedSize()
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(isHovered ? palette.fgSecondary : palette.fgFaint.opacity(0.6))
            }
            .padding(.horizontal, 8)
            .frame(height: OrbitMacTurnChangesBar.expandedFileRowHeight)
            .background(
                isHovered ? palette.subtleFill.opacity(palette.isDark ? 0.9 : 1.0) : Color.clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(diff.path)
        .contextMenu {
            contextMenuContent()
        }
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling { return }
            if isHovered != hovering { isHovered = hovering }
        }
    }
}

// MARK: - Shared Stage Footer Chrome Tokens (Unified Color & Geometry for Copy · Fork · Undo · Timestamp)

enum OrbitStageFooterStyle {
    static let iconSize: CGFloat = 13
    static let iconStrokeWidth: CGFloat = 1.8
    static let buttonSize: CGFloat = 22
    static let buttonCornerRadius: CGFloat = 6

    static func restingForeground(in palette: OrbitPalette) -> Color {
        palette.fgMuted
    }

    static func hoveredActionForeground(in palette: OrbitPalette) -> Color {
        palette.fgPrimary
    }

    static func hoveredTimestampForeground(in palette: OrbitPalette) -> Color {
        palette.fgSecondary
    }
}

// MARK: - Completed Turn Footer (Copy · Fork · Relative Timestamp)

@MainActor
private final class OrbitTurnForkMenuActionProxy: NSObject {
    private let onSelect: () -> Void

    init(onSelect: @escaping () -> Void) {
        self.onSelect = onSelect
    }

    @objc func invoke(_ sender: Any?) {
        onSelect()
    }
}

@MainActor
private final class OrbitTurnFooterAnchorBox {
    weak var view: NSView?
}

private struct OrbitTurnFooterAnchorProbe: NSViewRepresentable {
    let box: OrbitTurnFooterAnchorBox

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        box.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if box.view !== nsView {
            box.view = nsView
        }
    }
}

struct OrbitMacTurnFooterView: View, Equatable {
    let footer: OrbitStageTurnFooterModel
    let isLastTurn: Bool
    @Bindable var hoverState: OrbitTurnHoverState
    let canForkWorktree: Bool
    let router: OrbitMacStageActionRouter

    static func == (lhs: OrbitMacTurnFooterView, rhs: OrbitMacTurnFooterView) -> Bool {
        lhs.router === rhs.router
            && lhs.hoverState === rhs.hoverState
            && lhs.isLastTurn == rhs.isLastTurn
            && lhs.canForkWorktree == rhs.canForkWorktree
            && lhs.footer == rhs.footer
    }

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isForkMenuOpen: Bool = false
    @State private var forkAnchorBox = OrbitTurnFooterAnchorBox()

    private var visible: Bool {
        (!footer.isAwaitingAsyncWork && isLastTurn) || hoverState.isHovered || isForkMenuOpen
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let isVisible = visible
        // Keep exact fixed height (`0pt` layout shift) while lazily mounting action buttons and
        // the AppKit `OrbitTurnFooterAnchorProbe` only when visible (last turn or hovered/open menu).
        ZStack(alignment: .leading) {
            Color.clear
                .frame(height: OrbitStageFooterStyle.buttonSize)
            if isVisible {
                HStack(spacing: 4) {
                    if let replyText = footer.replyText {
                        OrbitMacStageCopyButton(text: replyText)
                    }

                    if footer.showFork,
                       let onRequestFork = router.onRequestFork,
                       (isLastTurn || footer.forkUpToSeq != nil) {
                        let targetSeq: UInt64? = isLastTurn ? nil : footer.forkUpToSeq
                        OrbitMacGhostActionButton(
                            isActive: isForkMenuOpen,
                            activeTint: palette.fgPrimary,
                            cornerRadius: OrbitStageFooterStyle.buttonCornerRadius,
                            horizontalPadding: 0,
                            minSize: CGSize(
                                width: OrbitStageFooterStyle.buttonSize,
                                height: OrbitStageFooterStyle.buttonSize
                            )
                        ) {
                            if canForkWorktree {
                                presentForkMenu(targetSeq: targetSeq, onRequestFork: onRequestFork)
                            } else {
                                onRequestFork(targetSeq, false)
                            }
                        } label: { isHovered in
                            OrbitLucideIcon(
                                .gitBranch,
                                size: OrbitStageFooterStyle.iconSize,
                                strokeWidth: OrbitStageFooterStyle.iconStrokeWidth
                            )
                            .foregroundStyle(
                                (isHovered || isForkMenuOpen)
                                    ? OrbitStageFooterStyle.hoveredActionForeground(in: palette)
                                    : OrbitStageFooterStyle.restingForeground(in: palette)
                            )
                        }
                        .background(
                            OrbitTurnFooterAnchorProbe(box: forkAnchorBox)
                                .allowsHitTesting(false)
                        )
                        .help(OrbitL10n.tr("Fork conversation from here"))
                    }

                    if let completedAtMs = footer.completedAtMs, completedAtMs > 0 {
                        OrbitMacRelativeTimestampLabel(timestampMs: completedAtMs, isVisible: true)
                            .padding(.leading, 2)
                    }
                }
                .transition(.opacity)
            }
        }
        .frame(height: OrbitStageFooterStyle.buttonSize)
        .animation(.easeOut(duration: 0.14), value: isVisible)
    }

    private func presentForkMenu(
        targetSeq: UInt64?,
        onRequestFork: @escaping (UInt64?, Bool) -> Void
    ) {
        let menu = NSMenu(title: OrbitL10n.tr("Fork"))
        var proxies: [OrbitTurnForkMenuActionProxy] = []

        let forkHereProxy = OrbitTurnForkMenuActionProxy {
            onRequestFork(targetSeq, false)
        }
        proxies.append(forkHereProxy)
        let forkHereItem = NSMenuItem(
            title: OrbitL10n.tr("Fork here"),
            action: #selector(OrbitTurnForkMenuActionProxy.invoke(_:)),
            keyEquivalent: ""
        )
        forkHereItem.target = forkHereProxy
        if let img = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil) {
            img.isTemplate = true
            forkHereItem.image = img
        }
        menu.addItem(forkHereItem)

        let forkWorktreeProxy = OrbitTurnForkMenuActionProxy {
            onRequestFork(targetSeq, true)
        }
        proxies.append(forkWorktreeProxy)
        let forkWorktreeItem = NSMenuItem(
            title: OrbitL10n.tr("Fork in new worktree"),
            action: #selector(OrbitTurnForkMenuActionProxy.invoke(_:)),
            keyEquivalent: ""
        )
        forkWorktreeItem.target = forkWorktreeProxy
        if let img = NSImage(systemSymbolName: "point.3.connected.trianglepath.dotted", accessibilityDescription: nil) {
            img.isTemplate = true
            forkWorktreeItem.image = img
        }
        menu.addItem(forkWorktreeItem)

        isForkMenuOpen = true
        defer {
            withExtendedLifetime(proxies) {}
            isForkMenuOpen = false
        }

        if let anchorView = forkAnchorBox.view, anchorView.window != nil {
            let y: CGFloat = anchorView.isFlipped ? (anchorView.bounds.maxY + 4) : -4
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: y), in: anchorView)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }
}

struct OrbitMacRelativeTimestampLabel: View {
    let timestampMs: Int64
    var isVisible: Bool = true

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var fullTooltip: String = ""
    @State private var subscribed: Bool = false
    @State private var isHovered: Bool = false

    private static let maxLiveAgeMs: Int64 = 14 * 86_400_000

    init(timestampMs: Int64, isVisible: Bool = true) {
        self.timestampMs = timestampMs
        self.isVisible = isVisible
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let wallNow = Int64(Date().timeIntervalSince1970 * 1_000)
        let shouldTrackLiveClock = isVisible && abs(wallNow - timestampMs) < Self.maxLiveAgeMs
        // Always read `shared.nowMs` while tracking (registering @Observable dependency) while taking
        // `max(shared.nowMs, wallNow)` so the first frame after idle never flashes stale `"just now"`.
        let nowMs = shouldTrackLiveClock
            ? max(OrbitStageRelativeClock.shared.nowMs, wallNow)
            : wallNow

        Text(OrbitMacStageLogic.formatRelativeTime(timestampMs: timestampMs, nowMs: nowMs))
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(
                isHovered
                    ? OrbitStageFooterStyle.hoveredTimestampForeground(in: palette)
                    : OrbitStageFooterStyle.restingForeground(in: palette)
            )
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
            .onHover { hovering in
                if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                    return
                }
                if isHovered != hovering {
                    isHovered = hovering
                }
            }
            .help(fullTooltip)
            .onAppear {
                refreshTooltipIfVisible()
                updateSubscription(shouldSubscribe: shouldTrackLiveClock)
            }
            .onChange(of: isVisible) { _, _ in
                refreshTooltipIfVisible()
            }
            .onChange(of: shouldTrackLiveClock) { _, next in
                updateSubscription(shouldSubscribe: next)
            }
            .onChange(of: timestampMs) { _, nextTs in
                if isVisible {
                    fullTooltip = OrbitMacStageLogic.formatFullTimestamp(timestampMs: nextTs)
                } else {
                    fullTooltip = ""
                }
            }
            .onDisappear {
                updateSubscription(shouldSubscribe: false)
            }
    }

    private func refreshTooltipIfVisible() {
        guard isVisible, fullTooltip.isEmpty else { return }
        fullTooltip = OrbitMacStageLogic.formatFullTimestamp(timestampMs: timestampMs)
    }

    private func updateSubscription(shouldSubscribe: Bool) {
        guard subscribed != shouldSubscribe else { return }
        subscribed = shouldSubscribe
        if shouldSubscribe {
            OrbitStageRelativeClock.shared.retainSubscriber()
        } else {
            OrbitStageRelativeClock.shared.releaseSubscriber()
        }
    }
}

// MARK: - 10s Streaming Silence Indicator (Active Assistant Stream)

/// Reference timestamp tracker avoiding 30Hz `@State` mutations & `Task` cancel/recreate storms.
@MainActor
private final class OrbitStreamingGrowthTracker {
    var lastTextLength: Int = -1
    var lastGrowthAt: Date = Date()

    func record(length: Int) -> Bool {
        guard length != lastTextLength else { return false }
        lastTextLength = length
        lastGrowthAt = Date()
        return true
    }
}

/// Shows a calm hairline indicator when an actively streaming assistant message produces no new
/// characters for >= 10 seconds, without interrupting markdown rendering, scroll position, or
/// cancelling/spawning Tasks at 30Hz.
struct OrbitMacStreamingSilenceRow: View {
    let textLength: Int

    @Environment(\.orbitPalette) private var palette
    @State private var tracker = OrbitStreamingGrowthTracker()
    @State private var isSilent: Bool = false
    @State private var silentSinceMs: Int64 = 0

    var body: some View {
        let grew = tracker.record(length: textLength)
        let isVisible = OrbitMacAppVisibilityState.shared.isVisible

        Group {
            if isSilent && !grew {
                HStack(spacing: 6) {
                    OrbitMacActivitySpinner(.inline)
                    Text(OrbitL10n.tr("Waiting for response…"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    OrbitMacLiveElapsedLabel(startedAtMs: silentSinceMs)
                }
                .padding(.top, 2)
                .transition(.opacity)
            }
        }
        .onChange(of: textLength) { _, _ in
            if isSilent {
                isSilent = false
            }
        }
        .task(id: isVisible) {
            guard isVisible else { return }
            while !Task.isCancelled {
                let elapsed = Date().timeIntervalSince(tracker.lastGrowthAt)
                if elapsed >= 10.0 {
                    let ts = Int64(tracker.lastGrowthAt.timeIntervalSince1970 * 1_000)
                    if !isSilent || silentSinceMs != ts {
                        silentSinceMs = ts
                        isSilent = true
                    }
                    do {
                        try await Task.sleep(nanoseconds: 2_000_000_000)
                    } catch {
                        return
                    }
                } else {
                    if isSilent {
                        isSilent = false
                    }
                    let waitSec = max(1.0, 10.0 - elapsed)
                    let nanos = UInt64(waitSec * 1_000_000_000)
                    do {
                        try await Task.sleep(nanoseconds: nanos)
                    } catch {
                        return
                    }
                }
            }
        }
    }
}

// MARK: - Stage Activity Wave & Forked-From Provenance Banner

/// Quiet borderless inline status line at the bottom of the conversation stream (Tauri
/// `StageActivityWave` parity): zero box/border/chevron clutter, subtle GPU shimmer breath
/// while background work is active, non-interactive plain text while Overview is already open
/// (except blocking approvals), and one-click direct jump when Overview is hidden.
struct OrbitMacStageOverviewActivityWaveView: View {
    let model: OrbitStageOverviewActivityWave
    let isInteractive: Bool
    var tooltip: String? = nil
    let onTap: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false
    @State private var isBreathingDim: Bool = false

    private var shouldBreathe: Bool {
        model.hasRunningWork
            && !model.hasApprovalAlert
            && !reduceMotion
            && OrbitMacAppVisibilityState.shared.isVisible
    }

    var body: some View {
        Group {
            if isInteractive {
                Button(action: onTap) {
                    rowContent
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                        return
                    }
                    if isHovered != hovering {
                        isHovered = hovering
                    }
                }
                .help(tooltip ?? model.headline)
            } else {
                rowContent
                    .help(model.detail.map { "\(model.headline) · \($0)" } ?? model.headline)
            }
        }
        .padding(.horizontal, 2)
        .onAppear {
            syncBreathAnimation()
        }
        .onChange(of: shouldBreathe) { _, _ in
            syncBreathAnimation()
        }
    }

    private func syncBreathAnimation() {
        if shouldBreathe {
            withAnimation(.easeInOut(duration: 1.5).repeatForever(autoreverses: true)) {
                isBreathingDim = true
            }
        } else {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                isBreathingDim = false
            }
        }
    }

    @ViewBuilder
    private var rowContent: some View {
        let isAlert = model.hasApprovalAlert
        HStack(spacing: 6) {
            if isAlert {
                OrbitLucideIcon(.shieldAlert, size: 13)
                    .foregroundStyle(palette.warning)
            } else if model.hasRunningWork {
                OrbitMacActivitySpinner(.inline)
            } else {
                OrbitLucideIcon(.timer, size: 12.5)
                    .foregroundStyle(palette.fgMuted)
            }

            Text(model.headline)
                .font(.system(size: 13, weight: isAlert ? .medium : .regular))
                .monospacedDigit()
                .foregroundStyle(
                    isAlert
                        ? palette.warning
                        : (isInteractive && isHovered ? palette.fgPrimary : palette.fgSecondary)
                )
                .opacity(shouldBreathe && !isHovered ? (isBreathingDim ? 0.58 : 1.0) : 1.0)
                .lineLimit(1)

            if let detail = model.detail, !detail.isEmpty {
                Text("·")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgFaint)

                Text(detail)
                    .font(.system(size: 13))
                    .foregroundStyle(isInteractive && isHovered ? palette.fgSecondary : palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .frame(minHeight: 24, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct OrbitMacForkedFromBanner: View {
    let parentTitle: String
    let canJump: Bool
    let onJump: () -> Void

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: 6) {
            OrbitLucideIcon(.gitBranch, size: 12)
                .foregroundStyle(palette.fgMuted)
            if canJump {
                Button {
                    onJump()
                } label: {
                    Text(OrbitL10n.fmt("Forked from %@", parentTitle))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                }
                .buttonStyle(.link)
            } else {
                Text(OrbitL10n.fmt("Forked from %@", parentTitle))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 4)
    }
}
