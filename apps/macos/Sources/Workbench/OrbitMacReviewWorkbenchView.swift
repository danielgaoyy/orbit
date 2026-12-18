import Foundation
import SwiftUI

// MARK: - Side-by-Side Diff Pairing Engine (Pure Logic, Unit Tested)

public struct OrbitSideBySideDiffRow: Identifiable, Equatable, Sendable {
    public let id: Int
    public let isHunkHeader: Bool
    public let headerText: String?
    public let leftLine: FfiDiffLine?
    public let rightLine: FfiDiffLine?

    public init(
        id: Int,
        isHunkHeader: Bool = false,
        headerText: String? = nil,
        leftLine: FfiDiffLine? = nil,
        rightLine: FfiDiffLine? = nil
    ) {
        self.id = id
        self.isHunkHeader = isHunkHeader
        self.headerText = headerText
        self.leftLine = leftLine
        self.rightLine = rightLine
    }
}

public enum OrbitSideBySideDiffBuilder {
    /// Pairs consecutive `.removed` and `.added` lines into aligned left/right columns while
    /// preserving `.hunkHeader`, `.meta`, and `.context` lines deterministically.
    public static func buildRows(from lines: [FfiDiffLine]) -> [OrbitSideBySideDiffRow] {
        var rows: [OrbitSideBySideDiffRow] = []
        rows.reserveCapacity(lines.count)
        var i = 0
        var rowId = 0

        while i < lines.count {
            let line = lines[i]
            switch line.kind {
            case .meta, .hunkHeader:
                rows.append(OrbitSideBySideDiffRow(id: rowId, isHunkHeader: true, headerText: line.content))
                rowId += 1
                i += 1

            case .context:
                rows.append(OrbitSideBySideDiffRow(id: rowId, leftLine: line, rightLine: line))
                rowId += 1
                i += 1

            case .removed, .added:
                var removedBlock: [FfiDiffLine] = []
                var addedBlock: [FfiDiffLine] = []
                while i < lines.count && lines[i].kind == .removed {
                    removedBlock.append(lines[i])
                    i += 1
                }
                while i < lines.count && lines[i].kind == .added {
                    addedBlock.append(lines[i])
                    i += 1
                }
                let pairCount = max(removedBlock.count, addedBlock.count)
                for p in 0..<pairCount {
                    rows.append(
                        OrbitSideBySideDiffRow(
                            id: rowId,
                            leftLine: p < removedBlock.count ? removedBlock[p] : nil,
                            rightLine: p < addedBlock.count ? addedBlock[p] : nil
                        )
                    )
                    rowId += 1
                }
            }
        }
        return rows
    }
}

// MARK: - Full Native Git Review Workbench (Unified / Split / Stage / Discard / Commit / Stash / Conflicts / PR Patrol)

struct OrbitMacReviewWorkbenchView: View {
    enum DiffLayoutMode: String, CaseIterable {
        case unified
        case sideBySide
    }

    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let initialSelectedPath: String?

    @Environment(\.colorScheme) private var colorScheme
    @State private var layoutMode: DiffLayoutMode = .unified
    @State private var showStaged: Bool = false
    @State private var selectedFilePath: String?
    @State private var commitMessage: String = ""
    @State private var showStashDrawer: Bool = false
    @State private var isMutating: Bool = false
    @State private var pendingDiscardPath: String?

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let review = store.activeGitReview
        let diffFiles = review?.diffFiles ?? []
        let activePath = selectedFilePath ?? initialSelectedPath ?? diffFiles.first?.path
        let activeDiffFile = diffFiles.first(where: { $0.path == activePath }) ?? diffFiles.first

        VStack(spacing: 0) {
            // Top Controls Bar
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.accentSky)
                    Text(review?.branch ?? OrbitL10n.tr("Git Review"))
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Picker("", selection: $showStaged) {
                    Text(OrbitL10n.tr("Unstaged")).tag(false)
                    Text(OrbitL10n.tr("Staged")).tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 132)
                .onChange(of: showStaged) { _, staged in
                    Task { @MainActor in
                        await store.refreshGitReview(staged: staged)
                    }
                }

                Picker("", selection: $layoutMode) {
                    Image(systemName: "rectangle.grid.1x2").tag(DiffLayoutMode.unified)
                    Image(systemName: "rectangle.split.2x1").tag(DiffLayoutMode.sideBySide)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 64)

                OrbitMacPillButton(title: OrbitL10n.tr("Stash"), systemImage: "tray.full") {
                    showStashDrawer.toggle()
                    if showStashDrawer {
                        Task { @MainActor in await store.refreshGitStashesAndConflicts() }
                    }
                }

                OrbitMacPillButton(title: OrbitL10n.tr("Patrol"), systemImage: "shield.lefthalf.filled") {
                    Task { @MainActor in await store.runPrPatrolOnActiveRepo() }
                }

                Button {
                    Task { @MainActor in
                        await store.refreshGitReview(staged: showStaged)
                        await store.refreshGitStashesAndConflicts()
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.drawer)

            OrbitMacHairline()

            if !store.activeGitConflicts.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(palette.danger)
                    Text("\(store.activeGitConflicts.count) \(OrbitL10n.tr("merge conflict file(s) detected"))")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(palette.danger.opacity(0.14))
                OrbitMacHairline()
            }

            if showStashDrawer {
                stashDrawerView(palette: palette)
                OrbitMacHairline()
            }

            // Changed File Strip + Diff Body
            if let review, review.isGitRepo {
                if diffFiles.isEmpty && review.changedFiles.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "checkmark.circle")
                            .font(.system(size: 22))
                            .foregroundStyle(palette.direct)
                        Text(showStaged ? OrbitL10n.tr("No staged changes") : OrbitL10n.tr("Working tree clean"))
                            .font(.system(size: 12.5))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(diffFiles, id: \.path) { file in
                                let isSelected = file.path == activeDiffFile?.path
                                Button {
                                    selectedFilePath = file.path
                                } label: {
                                    HStack(spacing: 5) {
                                        Text(OrbitPathLogic.basename(file.path))
                                            .font(.system(size: 11, weight: isSelected ? .semibold : .regular, design: .monospaced))
                                            .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgSecondary)
                                        Text("+\(file.additions)")
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(palette.added)
                                        Text("-\(file.deletions)")
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(palette.removed)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(
                                        isSelected ? palette.activeRowFill : palette.elevated,
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                    }
                    .background(palette.drawer)

                    OrbitMacHairline()

                    if let file = activeDiffFile {
                        HStack(spacing: 8) {
                            Text(OrbitPathLogic.shortPath(file.path))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                            Spacer()
                            OrbitMacPillButton(title: OrbitL10n.tr("Edit"), systemImage: "pencil") {
                                store.openInspectorTab(.fileViewer, title: OrbitPathLogic.basename(file.path), targetId: file.path)
                            }
                            if !showStaged {
                                OrbitMacPillButton(title: OrbitL10n.tr("Stage"), systemImage: "plus.circle") {
                                    stagePaths([file.path])
                                }
                                .disabled(isMutating)
                                OrbitMacPillButton(title: OrbitL10n.tr("Discard"), systemImage: "arrow.uturn.backward") {
                                    pendingDiscardPath = file.path
                                }
                                .disabled(isMutating)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(palette.elevated.opacity(0.6))

                        OrbitMacHairline()

                        ScrollView([.vertical, .horizontal]) {
                            if layoutMode == .unified {
                                unifiedDiffBody(file: file, palette: palette)
                            } else {
                                sideBySideDiffBody(file: file, palette: palette)
                            }
                        }
                        .background(palette.code)
                    }

                    OrbitMacHairline()
                    commitFooter(palette: palette)
                }
            } else {
                Text(OrbitL10n.tr("Not a Git repository"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.fgMuted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: "\(store.fleet.selectedHostId ?? "")::\(store.activeCwd)::\(showStaged)") {
            if let initialSelectedPath {
                selectedFilePath = initialSelectedPath
            }
            await store.refreshGitReview(staged: showStaged)
            await store.refreshGitStashesAndConflicts()
        }
        .confirmationDialog(
            OrbitL10n.tr("Discard local changes?"),
            isPresented: Binding(
                get: { pendingDiscardPath != nil },
                set: { if !$0 { pendingDiscardPath = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Discard Changes"), role: .destructive) {
                if let path = pendingDiscardPath {
                    pendingDiscardPath = nil
                    discardPaths([path])
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                pendingDiscardPath = nil
            }
        } message: {
            Text(pendingDiscardPath.map { OrbitPathLogic.shortPath($0) } ?? "")
        }
    }

    @ViewBuilder
    private func unifiedDiffBody(file: FfiDiffFile, palette: OrbitPalette) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(file.lines.enumerated()), id: \.offset) { _, line in
                HStack(spacing: 8) {
                    Text(line.oldLine.map(String.init) ?? "")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                        .frame(width: 34, alignment: .trailing)
                    Text(line.newLine.map(String.init) ?? "")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                        .frame(width: 34, alignment: .trailing)
                    Text(prefixChar(for: line.kind) + line.content)
                        .font(.system(size: preferences.density.codeFontSize - 1, design: .monospaced))
                        .foregroundStyle(lineForeground(for: line.kind, palette: palette))
                        .textSelection(.enabled)
                    Spacer(minLength: 8)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 1.5)
                .background(lineBackground(for: line.kind, palette: palette))
            }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func sideBySideDiffBody(file: FfiDiffFile, palette: OrbitPalette) -> some View {
        let rows = OrbitSideBySideDiffBuilder.buildRows(from: file.lines)
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                if row.isHunkHeader {
                    Text(row.headerText ?? "")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.accentSky)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.accentSky.opacity(0.08))
                } else {
                    HStack(spacing: 0) {
                        sideCell(line: row.leftLine, isRight: false, palette: palette)
                        Rectangle()
                            .fill(palette.hairline)
                            .frame(width: 0.5)
                        sideCell(line: row.rightLine, isRight: true, palette: palette)
                    }
                }
            }
        }
        .padding(.vertical, 6)
    }

    private func sideCell(line: FfiDiffLine?, isRight: Bool, palette: OrbitPalette) -> some View {
        HStack(spacing: 6) {
            let lineNum = isRight ? line?.newLine : line?.oldLine
            Text(lineNum.map(String.init) ?? "")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(palette.fgFaint)
                .frame(width: 32, alignment: .trailing)
            Text(line?.content ?? "")
                .font(.system(size: preferences.density.codeFontSize - 1, design: .monospaced))
                .foregroundStyle(line.map { lineForeground(for: $0.kind, palette: palette) } ?? palette.fgFaint)
                .lineLimit(1)
                .textSelection(.enabled)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 1.5)
        .frame(minWidth: 220, maxWidth: .infinity, alignment: .leading)
        .background(line.map { lineBackground(for: $0.kind, palette: palette) } ?? Color.clear)
    }

    private func stashDrawerView(palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(OrbitL10n.tr("Git Stashes"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.fgMuted)
            if store.activeGitStashes.isEmpty {
                Text(OrbitL10n.tr("No stashes saved"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgFaint)
            } else {
                ForEach(store.activeGitStashes, id: \.stashRef) { entry in
                    HStack(spacing: 6) {
                        Text(entry.stashRef)
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.accentSky)
                        Text(entry.message)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(1)
                        Spacer()
                        Button(OrbitL10n.tr("Pop")) {
                            Task { @MainActor in await store.popGitStash(entry) }
                        }
                        .controlSize(.mini)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.elevated)
    }

    private func commitFooter(palette: OrbitPalette) -> some View {
        HStack(spacing: 8) {
            TextField(OrbitL10n.tr("Commit message…"), text: $commitMessage)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5))
            Button {
                Task { @MainActor in
                    if let generated = await store.generateGitCommitMessage() {
                        commitMessage = generated
                    }
                }
            } label: {
                Image(systemName: "sparkles")
            }
            .buttonStyle(.borderless)
            .help(OrbitL10n.tr("Generate Commit Message"))

            Button(OrbitL10n.tr("Stage All")) {
                stageAll()
            }
            .controlSize(.small)
            .disabled(isMutating)

            Button(OrbitL10n.tr("Commit")) {
                commitNow()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isMutating || commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.drawer)
    }

    private func stagePaths(_ paths: [String]) {
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            await store.stageGitPaths(paths, all: false)
            await store.refreshGitReview(staged: showStaged)
        }
    }

    private func stageAll() {
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            await store.stageGitPaths([], all: true)
            await store.refreshGitReview(staged: showStaged)
        }
    }

    private func discardPaths(_ paths: [String]) {
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            await store.discardGitPaths(paths)
            await store.refreshGitReview(staged: showStaged)
        }
    }

    private func commitNow() {
        let msg = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !msg.isEmpty else { return }
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            if await store.commitStagedChanges(message: msg) {
                commitMessage = ""
                await store.refreshGitReview(staged: showStaged)
            }
        }
    }

    private func prefixChar(for kind: FfiDiffLineKind) -> String {
        switch kind {
        case .added: return "+"
        case .removed: return "-"
        case .context: return " "
        case .hunkHeader, .meta: return ""
        }
    }

    private func lineForeground(for kind: FfiDiffLineKind, palette: OrbitPalette) -> Color {
        switch kind {
        case .added: return palette.added
        case .removed: return palette.removed
        case .hunkHeader: return palette.accentSky
        case .meta: return palette.fgMuted
        case .context: return palette.fgPrimary
        }
    }

    private func lineBackground(for kind: FfiDiffLineKind, palette: OrbitPalette) -> Color {
        switch kind {
        case .added: return palette.added.opacity(0.10)
        case .removed: return palette.removed.opacity(0.10)
        case .hunkHeader: return palette.accentSky.opacity(0.08)
        case .meta, .context: return Color.clear
        }
    }
}
