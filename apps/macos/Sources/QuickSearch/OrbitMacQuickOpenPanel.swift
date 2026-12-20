import AppKit
import Foundation
import SwiftUI

// MARK: - Dedicated Spotlight-Style Quick Open File Panel (`⌘P`)

@MainActor
public final class OrbitMacQuickOpenPanel: NSPanel {
    private let store: OrbitMacAppStore
    private let onOpenFile: (_ path: String, _ line: Int?) -> Void
    private let onSwitchToCommandPalette: (() -> Void)?
    private var openNonce: Int = 0
    private let visualEffectView: NSVisualEffectView
    private var hostingView: NSHostingView<OrbitMacQuickOpenContentView>?
    private var isOrderingOut: Bool = false

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    public init(
        store: OrbitMacAppStore,
        onOpenFile: @escaping (_ path: String, _ line: Int?) -> Void,
        onSwitchToCommandPalette: (() -> Void)? = nil
    ) {
        self.store = store
        self.onOpenFile = onOpenFile
        self.onSwitchToCommandPalette = onSwitchToCommandPalette

        let panelRect = NSRect(x: 0, y: 0, width: 600, height: 410)
        let visualEffect = NSVisualEffectView(frame: panelRect)
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .inactive
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = 16
        visualEffect.layer?.masksToBounds = true
        self.visualEffectView = visualEffect

        super.init(
            contentRect: panelRect,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = visualEffect
    }

    public func present(in parentWindow: NSWindow?) {
        openNonce &+= 1
        visualEffectView.state = .active
        OrbitMacPaletteHelpers.requestActiveWorkspaceFiles(store: store)
        mountHostingViewIfNeeded()
        let origin = OrbitMacPaletteHelpers.anchoredOrigin(for: frame.size, in: parentWindow)
        if origin != .zero {
            setFrameOrigin(origin)
        } else {
            center()
        }
        makeKeyAndOrderFront(nil)
    }

    public func dismiss() {
        orderOut(nil)
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let chord = OrbitMacShortcutController.keyChord(from: event) {
            if chord == OrbitKeyChord(key: "W", modifiers: [.mod]) {
                dismiss()
                return true
            }
            if chord == store.shortcuts.effectiveChord(for: .quickOpenFile) {
                dismiss()
                return true
            }
            if chord == store.shortcuts.effectiveChord(for: .commandPalette),
               let onSwitchToCommandPalette {
                dismiss()
                onSwitchToCommandPalette()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    public override func orderOut(_ sender: Any?) {
        guard !isOrderingOut else { return }
        isOrderingOut = true
        defer { isOrderingOut = false }
        if firstResponder != nil {
            makeFirstResponder(nil)
        }
        visualEffectView.state = .inactive
        super.orderOut(sender)
        hostingView?.removeFromSuperview()
        hostingView = nil
    }

    public override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }

    public override func resignKey() {
        super.resignKey()
        orderOut(nil)
    }

    private func mountHostingViewIfNeeded() {
        if let existing = hostingView {
            existing.removeFromSuperview()
            hostingView = nil
        }
        let content = NSHostingView(
            rootView: OrbitMacQuickOpenContentView(
                store: store,
                openNonce: openNonce,
                onOpenFile: { [weak self] path, line in
                    self?.orderOut(nil)
                    self?.onOpenFile(path, line)
                },
                onDismiss: { [weak self] in
                    self?.orderOut(nil)
                }
            )
        )
        content.sizingOptions = []
        content.translatesAutoresizingMaskIntoConstraints = false
        visualEffectView.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: visualEffectView.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: visualEffectView.trailingAnchor),
            content.topAnchor.constraint(equalTo: visualEffectView.topAnchor),
            content.bottomAnchor.constraint(equalTo: visualEffectView.bottomAnchor),
        ])
        hostingView = content
    }
}

private struct OrbitMacQuickOpenItem: Identifiable, Equatable, Sendable {
    let id: String
    let path: String
    let basename: String
    let directoryHint: String
    let icon: String
    let gitStatus: String?
    let isRecent: Bool
    let basenameMatchIndices: [Int]?
    let pathMatchIndices: [Int]?
    let score: Int
}

private struct OrbitMacQuickOpenContentView: View {
    private static let offMainScoringFileThreshold = 2_500

    @Bindable var store: OrbitMacAppStore
    let openNonce: Int
    let onOpenFile: (_ path: String, _ line: Int?) -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @State private var recents: [String] = OrbitMacPaletteHelpers.loadQuickOpenRecents()
    @State private var items: [OrbitMacQuickOpenItem] = []
    @State private var scoringTask: Task<Void, Never>?
    @State private var scoringGeneration: UInt64 = 0

    private var resolvedPalette: OrbitPalette {
        if let prefs = store.windowPreferences {
            return prefs.resolvedPalette(for: colorScheme)
        }
        return colorScheme == .dark ? .raycastObsidian : .light
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let palette = resolvedPalette
        let parsed = OrbitMacPaletteHelpers.parseFileQueryAndLine(query)
        let workspaceFiles = OrbitMacPaletteHelpers.resolvedWorkspaceFiles(store: store)
        let selectedId = items.indices.contains(selectedIndex) ? items[selectedIndex].id : nil

        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(palette.fgMuted)

                OrbitMacPaletteSearchField(
                    text: $query,
                    placeholder: OrbitL10n.tr("Quick Open file (supports path:line)…"),
                    isDark: palette.isDark,
                    focusNonce: openNonce,
                    onMoveUp: {
                        guard !items.isEmpty else { return }
                        selectedIndex = (selectedIndex - 1 + items.count) % items.count
                    },
                    onMoveDown: {
                        guard !items.isEmpty else { return }
                        selectedIndex = (selectedIndex + 1) % items.count
                    },
                    onSubmit: {
                        if items.indices.contains(selectedIndex) {
                            openSelected(items[selectedIndex], line: parsed.line)
                        }
                    },
                    onCancel: onDismiss
                )
                .frame(height: 24)

                if let line = parsed.line {
                    Text("L\(line)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.accentSky)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.accentSky.opacity(palette.isDark ? 0.20 : 0.12), in: Capsule())
                }

                OrbitMacKbdBadge(
                    store.shortcuts.effectiveChord(for: .quickOpenFile).macDisplayString,
                    compact: true
                )
            }
            .padding(.horizontal, 16)
            .frame(height: 48)

            OrbitMacHairline()

            if items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: workspaceFiles.isEmpty ? "folder" : "doc.questionmark")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(palette.fgFaint)
                    Text(
                        workspaceFiles.isEmpty
                            ? OrbitL10n.tr("Indexing workspace files…")
                            : OrbitL10n.tr("No matching files in workspace")
                    )
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(items) { item in
                                let isSelected = item.id == selectedId
                                OrbitMacQuickOpenRowView(
                                    item: item,
                                    lineNumber: parsed.line,
                                    isSelected: isSelected,
                                    palette: palette,
                                    onSelect: { openSelected(item, line: parsed.line) }
                                )
                                .equatable()
                                .id(item.id)
                            }
                        }
                        .padding(8)
                    }
                    .onChange(of: selectedIndex) { _, nextIdx in
                        if items.indices.contains(nextIdx) {
                            proxy.scrollTo(items[nextIdx].id, anchor: .center)
                        }
                    }
                }
            }

            OrbitMacHairline()

            HStack(spacing: 8) {
                Text(OrbitPathLogic.shortPath(store.activeCwd))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgFaint)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                HStack(spacing: 10) {
                    HStack(spacing: 4) {
                        OrbitMacKbdBadge(keys: ["↑", "↓"], compact: true)
                        Text(OrbitL10n.tr("Navigate"))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgFaint)
                    }
                    HStack(spacing: 4) {
                        OrbitMacKbdBadge("↵", compact: true)
                        Text(OrbitL10n.tr("Open"))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgFaint)
                    }
                    HStack(spacing: 4) {
                        OrbitMacKbdBadge(keys: [":line"], compact: true)
                        Text(OrbitL10n.tr("Line"))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgFaint)
                    }
                }
                .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .frame(height: 34)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
        )
        .environment(\.orbitPalette, palette)
        .onAppear {
            recents = OrbitMacPaletteHelpers.loadQuickOpenRecents()
            OrbitMacPaletteHelpers.requestActiveWorkspaceFiles(store: store)
            recomputeItems(resetSelection: true)
        }
        .onDisappear {
            scoringTask?.cancel()
            scoringTask = nil
        }
        .onChange(of: openNonce) { _, _ in
            query = ""
            selectedIndex = 0
            recents = OrbitMacPaletteHelpers.loadQuickOpenRecents()
            OrbitMacPaletteHelpers.requestActiveWorkspaceFiles(store: store)
            recomputeItems(resetSelection: true)
        }
        .onChange(of: query) { _, _ in
            recomputeItems(resetSelection: true)
        }
        .onChange(of: store.workspaceFilesVersion) { _, _ in
            recomputeItems(resetSelection: false)
        }
        .onChange(of: workspaceFiles.count) { _, _ in
            recomputeItems(resetSelection: false)
        }
    }

    private func openSelected(_ item: OrbitMacQuickOpenItem, line: Int?) {
        recents = OrbitMacPaletteHelpers.recordQuickOpenRecent(path: item.path)
        onOpenFile(item.path, line)
    }

    private func applyScoredItems(
        _ nextItems: [OrbitMacQuickOpenItem],
        previousSelectedId: String?,
        resetSelection: Bool
    ) {
        items = nextItems
        if let previousSelectedId,
           let preservedIdx = nextItems.firstIndex(where: { $0.id == previousSelectedId }) {
            selectedIndex = preservedIdx
        } else if resetSelection {
            selectedIndex = 0
        } else {
            selectedIndex = nextItems.isEmpty ? 0 : min(selectedIndex, nextItems.count - 1)
        }
    }

    private nonisolated static func scoreNonEmptyQueryFiles(
        files: [String],
        query: String,
        recents: [String],
        gitStatus: [String: String],
        limit: Int = 60
    ) -> [OrbitMacQuickOpenItem]? {
        let recentSet = Set(recents)
        var out: [OrbitMacQuickOpenItem] = []
        out.reserveCapacity(min(files.count, 80))

        for (idx, path) in files.enumerated() {
            if (idx & 511) == 0, Task.isCancelled {
                return nil
            }
            let base = OrbitPathLogic.basename(path)
            let baseMatch = OrbitFuzzyMatcher.fuzzyMatch(query: query, target: base)
            let pathMatch = OrbitFuzzyMatcher.fuzzyMatch(query: query, target: path)
            guard baseMatch != nil || pathMatch != nil else { continue }

            let dir = (path as NSString).deletingLastPathComponent
            let dirHint = (dir.isEmpty || dir == ".") ? "" : dir
            let isRecent = recentSet.contains(path)
            let recencyBonus = OrbitFuzzyMatcher.paletteRecencyBonus(id: path, recents: recents)
            let status = gitStatus[path]
            let dirMatchIndices: [Int]? = {
                guard baseMatch == nil, !dirHint.isEmpty else { return nil }
                return OrbitFuzzyMatcher.fuzzyMatch(query: query, target: dirHint)?.indices
            }()
            let exactOrPrefixBoost = OrbitMacPaletteHelpers.titleExactOrPrefixBoost(
                query: query,
                title: base,
                isCommand: false
            )
            let score = max((baseMatch?.score ?? -10_000) + 45, pathMatch?.score ?? -10_000)
                + exactOrPrefixBoost
                + recencyBonus

            out.append(
                OrbitMacQuickOpenItem(
                    id: path,
                    path: path,
                    basename: base,
                    directoryHint: dirHint,
                    icon: OrbitMacPaletteHelpers.fileSymbol(for: path),
                    gitStatus: status,
                    isRecent: isRecent,
                    basenameMatchIndices: baseMatch?.indices,
                    pathMatchIndices: dirMatchIndices,
                    score: score
                )
            )
        }

        if Task.isCancelled { return nil }
        out.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.path.localizedCaseInsensitiveCompare(rhs.path) == .orderedAscending
        }
        return Array(out.prefix(limit))
    }

    private func recomputeItems(resetSelection: Bool) {
        scoringTask?.cancel()
        scoringTask = nil
        scoringGeneration &+= 1
        let generation = scoringGeneration

        let previousSelectedId: String? = (!resetSelection && items.indices.contains(selectedIndex))
            ? items[selectedIndex].id
            : nil
        let files = OrbitMacPaletteHelpers.resolvedWorkspaceFiles(store: store)
        let parsed = OrbitMacPaletteHelpers.parseFileQueryAndLine(query)
        let gitStatus = OrbitMacPaletteHelpers.gitStatusMap(from: store.activeGitReview)
        let recentsSnapshot = recents
        let recentSet = Set(recentsSnapshot)

        if parsed.query.isEmpty {
            // O(N) top-60 pick without sorting 10k+ workspace paths on `@MainActor`.
            let topPaths = OrbitMacPaletteHelpers.selectTopEmptyQueryFiles(
                files: files,
                recents: recentsSnapshot,
                gitStatus: gitStatus,
                limit: 60
            )
            let nextItems = topPaths.map { path in
                let base = OrbitPathLogic.basename(path)
                let dir = (path as NSString).deletingLastPathComponent
                let dirHint = (dir.isEmpty || dir == ".") ? "" : dir
                let isRecent = recentSet.contains(path)
                let status = gitStatus[path]
                return OrbitMacQuickOpenItem(
                    id: path,
                    path: path,
                    basename: base,
                    directoryHint: dirHint,
                    icon: OrbitMacPaletteHelpers.fileSymbol(for: path),
                    gitStatus: status,
                    isRecent: isRecent,
                    basenameMatchIndices: nil,
                    pathMatchIndices: nil,
                    score: (isRecent ? 1000 : 0) + (status != nil ? 20 : 0)
                )
            }
            applyScoredItems(nextItems, previousSelectedId: previousSelectedId, resetSelection: resetSelection)
            return
        }

        let needle = parsed.query
        if files.count <= Self.offMainScoringFileThreshold {
            let nextItems = Self.scoreNonEmptyQueryFiles(
                files: files,
                query: needle,
                recents: recentsSnapshot,
                gitStatus: gitStatus
            ) ?? []
            applyScoredItems(nextItems, previousSelectedId: previousSelectedId, resetSelection: resetSelection)
            return
        }

        // Offload >2,500-file non-empty fuzzy scoring to a cancellable worker task so typing stays 120Hz.
        scoringTask = Task { @MainActor in
            let worker = Task.detached(priority: .userInitiated) {
                Self.scoreNonEmptyQueryFiles(
                    files: files,
                    query: needle,
                    recents: recentsSnapshot,
                    gitStatus: gitStatus
                )
            }
            let scored = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, scoringGeneration == generation, let scored else { return }
            applyScoredItems(scored, previousSelectedId: previousSelectedId, resetSelection: resetSelection)
        }
    }
}

private struct OrbitMacQuickOpenRowView: View, Equatable {
    let item: OrbitMacQuickOpenItem
    let lineNumber: Int?
    let isSelected: Bool
    let palette: OrbitPalette
    let onSelect: () -> Void

    @State private var isHovered: Bool = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item == rhs.item
            && lhs.lineNumber == rhs.lineNumber
            && lhs.isSelected == rhs.isSelected
            && lhs.palette == rhs.palette
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 10) {
                Image(systemName: item.icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 1) {
                    Text(
                        OrbitMacPaletteHelpers.attributedFuzzyText(
                            item.basename,
                            indices: item.basenameMatchIndices,
                            palette: palette,
                            baseColor: palette.fgPrimary,
                            baseWeight: isSelected ? .semibold : .medium,
                            fontSize: 13
                        )
                    )
                    .lineLimit(1)

                    if !item.directoryHint.isEmpty {
                        Text(
                            OrbitMacPaletteHelpers.attributedFuzzyText(
                                item.directoryHint,
                                indices: item.pathMatchIndices,
                                palette: palette,
                                baseColor: palette.fgMuted,
                                baseWeight: .regular,
                                fontSize: 11,
                                monospaced: true
                            )
                        )
                        .lineLimit(1)
                        .truncationMode(.middle)
                    }
                }

                Spacer(minLength: 8)

                if item.isRecent {
                    Text(OrbitL10n.tr("Recent"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.fgFaint)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                }

                if let status = item.gitStatus {
                    Text(status)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(OrbitMacPaletteHelpers.gitStatusColor(status, palette: palette))
                        .frame(minWidth: 16)
                }

                if let lineNumber {
                    Text(":\(lineNumber)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.accentSky)
                }

                if isSelected {
                    OrbitMacKbdBadge("↵", compact: true)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 40)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? palette.activeRowFill : (isHovered ? palette.subtleFill : Color.clear))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isSelected ? palette.link.opacity(palette.isDark ? 0.28 : 0.22) : Color.clear,
                        lineWidth: 0.75
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
        .onHover { isHovered = $0 }
    }
}
