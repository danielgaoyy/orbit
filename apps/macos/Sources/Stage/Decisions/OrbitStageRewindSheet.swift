import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Interactive Selective Rewind Sheet (Per-File Restore Paths, Conflicts & Inline Reverse Diff)

public struct OrbitMacStageRewindSheet: View {
    @Bindable var store: OrbitMacAppStore
    public let hostId: String
    public let agentId: String
    public let toBeforeSeq: UInt64
    public let promptText: String
    public let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.orbitPalette) private var envPalette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var preview: FfiRewindPreview?
    @State private var isLoadingPreview: Bool = true
    @State private var previewError: String?
    @State private var restoreFiles: Bool = true
    @State private var selectedPaths: Set<String> = []
    @State private var inspectedFilePath: String?
    @State private var isSubmitting: Bool = false
    @State private var reloadNonce: UInt64 = 0

    public init(
        store: OrbitMacAppStore,
        hostId: String,
        agentId: String,
        toBeforeSeq: UInt64,
        promptText: String,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.hostId = hostId
        self.agentId = agentId
        self.toBeforeSeq = toBeforeSeq
        self.promptText = promptText
        self.onDismiss = onDismiss
    }

    private var resolvedPalette: OrbitPalette {
        if envPalette.isDark == (colorScheme == .dark) {
            return envPalette
        }
        return colorScheme == .dark ? .graphiteDark : .light
    }

    private var scope: OrbitSessionScopeKey {
        OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
    }

    private var cwd: String {
        if let agentCwd = store.stagePool.existingStore(for: scope)?.agentCard?.cwd, !agentCwd.isEmpty {
            return agentCwd
        }
        return store.activeCwd
    }

    private var isAgentRunning: Bool {
        if let stageCard = store.stagePool.existingStore(for: scope)?.agentCard {
            return stageCard.isForegroundRunning
        }
        return store.fleet.hostDetailsById[hostId]?.agents
            .first(where: { $0.agentId == agentId })?.isForegroundRunning ?? false
    }

    private var affectedTurnsCount: Int {
        guard let turns = store.stagePool.existingStore(for: scope)?.turns else { return 1 }
        let count = turns.filter { $0.anchorSeq >= toBeforeSeq }.count
        return max(1, count)
    }

    private var files: [FfiRewindPreviewFile] {
        preview?.files ?? []
    }

    private var externalConflictCount: Int {
        let topLevel = preview?.externalConflicts.count ?? 0
        let perFile = files.filter(\.hasExternalConflict).count
        return max(topLevel, perFile)
    }

    private var selectedOrderedPaths: [String] {
        files.map(\.path).filter { selectedPaths.contains($0) }
    }

    private var inspectedFile: FfiRewindPreviewFile? {
        guard let path = inspectedFilePath else { return nil }
        return files.first(where: { $0.path == path })
    }

    public var body: some View {
        let palette = resolvedPalette
        let sheetWidth: CGFloat = inspectedFile != nil ? 720 : 500
        let selectedCount = selectedOrderedPaths.count
        let canRestoreFiles = !files.isEmpty && restoreFiles && selectedCount > 0

        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "arrow.uturn.backward.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(palette.accentSky)
                VStack(alignment: .leading, spacing: 3) {
                    Text(OrbitL10n.tr("Rewind to this turn?"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                    Text(
                        affectedTurnsCount > 1
                            ? OrbitL10n.fmt("Removes %d turn(s) from conversation history and returns the prompt to the composer.", affectedTurnsCount)
                            : OrbitL10n.tr("Removes this turn from conversation history and returns the prompt to the composer.")
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Prompt being rewound
            let trimmedPrompt = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedPrompt.isEmpty {
                Text(trimmedPrompt)
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(3)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        palette.recessed,
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                    )
            }

            // Active turn warning
            if isAgentRunning {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.warning)
                        .padding(.top, 1)
                    Text(OrbitL10n.tr("This agent is currently running. Rewinding will stop the active turn first."))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.warning.opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.warning.opacity(0.28), lineWidth: 0.5)
                )
            }

            // Preview loading / error / selective file list
            if isLoadingPreview {
                HStack(spacing: 8) {
                    OrbitMacActivitySpinner(.compact)
                    Text(OrbitL10n.tr("Checking checkpoint and modified files…"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgSecondary)
                }
                .padding(.vertical, 4)
            } else if let previewError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(palette.warning)
                    Text(previewError)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(2)
                    Spacer()
                    Button(OrbitL10n.tr("Retry")) {
                        reloadNonce &+= 1
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(10)
                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else if !files.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    if externalConflictCount > 0 && restoreFiles {
                        HStack(alignment: .top, spacing: 7) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.warning)
                                .padding(.top, 1)
                            Text(
                                OrbitL10n.fmt(
                                    "%d file(s) were modified externally since this checkpoint. Uncheck any file you want to keep as-is.",
                                    externalConflictCount
                                )
                            )
                            .font(.system(size: 12))
                            .foregroundStyle(palette.warning)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.warning.opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(palette.warning.opacity(0.28), lineWidth: 0.5)
                        )
                    }

                    // Master checkbox + count
                    HStack {
                        Toggle(
                            OrbitL10n.tr("Restore modified files"),
                            isOn: Binding(
                                get: { restoreFiles && selectedCount > 0 },
                                set: { next in
                                    restoreFiles = next
                                    if next && selectedPaths.isEmpty {
                                        selectedPaths = Set(files.map(\.path))
                                    }
                                }
                            )
                        )
                        .toggleStyle(.checkbox)
                        .font(.system(size: 13, weight: .medium))
                        .disabled(isSubmitting)

                        Spacer()

                        Text(OrbitL10n.fmt("%d / %d selected", restoreFiles ? selectedCount : 0, files.count))
                            .font(.system(size: 11, design: .monospaced).monospacedDigit())
                            .foregroundStyle(palette.fgMuted)
                    }

                    // Per-file checkbox rows with conflict badges + inline reverse diff disclosure
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(files, id: \.path) { file in
                                rewindFileRow(file, palette: palette)
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: 190)
                    .opacity(restoreFiles ? 1.0 : 0.5)
                    .background(palette.elevated, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                    )

                    // Inline reverse diff preview for the inspected file
                    if let inspected = inspectedFile {
                        let reverseLines = Self.resolveReverseDiffLines(for: inspected)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.left.arrow.right.square")
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgSecondary)
                                Text(OrbitMacStageLogic.stripWorkspacePrefix(inspected.path, cwd: cwd))
                                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(OrbitL10n.tr("(reverse diff preview)"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                                Spacer()
                                Button {
                                    OrbitMotion.withResolvedAnimation(OrbitMotion.panel, reduceMotion: reduceMotion) {
                                        inspectedFilePath = nil
                                    }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(palette.fgSecondary)
                            }

                            if reverseLines.isEmpty {
                                Text(OrbitL10n.tr("No inline diff lines available for this file."))
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgMuted)
                                    .padding(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(palette.code, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            } else {
                                OrbitDecisionInlineDiffView(
                                    lines: reverseLines,
                                    codeFontSize: 12,
                                    maxHeight: 220,
                                    maxLines: 200
                                )
                            }
                        }
                    }
                }
            } else {
                Text(OrbitL10n.tr("No workspace file changes recorded after this turn."))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
            }

            OrbitMacHairline()

            // Footer: Cancel + "Restore conversation only" vs "Restore conversation & selected files"
            HStack(spacing: 8) {
                Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                    onDismiss()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(isSubmitting)

                Spacer()

                if canRestoreFiles {
                    Button {
                        performRewind(shouldRestoreFiles: false)
                    } label: {
                        Text(OrbitL10n.tr("Restore conversation only"))
                    }
                    .buttonStyle(.bordered)
                    .disabled(isSubmitting)
                }

                Button {
                    performRewind(shouldRestoreFiles: canRestoreFiles)
                } label: {
                    HStack(spacing: 6) {
                        if isSubmitting {
                            OrbitMacActivitySpinner(.compact)
                        }
                        Text(
                            canRestoreFiles
                                ? OrbitL10n.fmt("Restore conversation & %d file(s)", selectedCount)
                                : OrbitL10n.tr("Restore conversation only")
                        )
                    }
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .orbitPointingHandCursor(!isSubmitting && !isLoadingPreview)
                .keyboardShortcut(.defaultAction)
                .disabled(isSubmitting || isLoadingPreview)
            }
        }
        .padding(20)
        .frame(width: sheetWidth)
        .background(palette.canvas)
        .environment(\.orbitPalette, palette)
        .orbitSheetBackdropDismissDisabled(isSubmitting)
        .animation(OrbitMotion.resolve(OrbitMotion.panel, reduceMotion: reduceMotion), value: inspectedFilePath)
        .task(id: "\(hostId)::\(agentId)::\(toBeforeSeq)::\(reloadNonce)") {
            isLoadingPreview = true
            previewError = nil
            do {
                let loaded = try await store.previewRewindSession(
                    hostId: hostId,
                    agentId: agentId,
                    toSeq: toBeforeSeq
                )
                guard !Task.isCancelled else { return }
                preview = loaded
                selectedPaths = Set(loaded.files.map(\.path))
                restoreFiles = !loaded.files.isEmpty
                isLoadingPreview = false
            } catch {
                guard !Task.isCancelled else { return }
                preview = nil
                previewError = error.localizedDescription
                restoreFiles = false
                isLoadingPreview = false
            }
        }
    }

    @ViewBuilder
    private func rewindFileRow(_ file: FfiRewindPreviewFile, palette: OrbitPalette) -> some View {
        let isChecked = restoreFiles && selectedPaths.contains(file.path)
        let isInspected = inspectedFilePath == file.path
        let hasDiff = (file.diffFile?.lines.isEmpty == false)
            || !file.reverseUnifiedDiff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let relPath = OrbitMacStageLogic.stripWorkspacePrefix(file.path, cwd: cwd)

        HStack(spacing: 7) {
            Toggle(
                "",
                isOn: Binding(
                    get: { isChecked },
                    set: { checked in
                        if checked {
                            selectedPaths.insert(file.path)
                            restoreFiles = true
                        } else {
                            selectedPaths.remove(file.path)
                            if selectedPaths.isEmpty {
                                restoreFiles = false
                            }
                        }
                    }
                )
            )
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(isSubmitting)

            Button {
                guard hasDiff else { return }
                OrbitMotion.withResolvedAnimation(OrbitMotion.panel, reduceMotion: reduceMotion) {
                    inspectedFilePath = isInspected ? nil : file.path
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: file.action.lowercased() == "delete" ? "doc.badge.minus" : "doc.text")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgSecondary)

                    Text(relPath.isEmpty ? file.path : relPath)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(isChecked ? palette.fgPrimary : palette.fgMuted)
                        .strikethrough(!isChecked)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 4)

                    if file.hasExternalConflict {
                        HStack(spacing: 3) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 9))
                            Text(OrbitL10n.tr("Conflict"))
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(palette.warning.opacity(0.14), in: Capsule())
                        .help(OrbitL10n.tr("Modified externally since this checkpoint"))
                    }

                    if file.additions > 0 || file.deletions > 0 {
                        HStack(spacing: 3) {
                            if file.additions > 0 {
                                Text("+\(file.additions)")
                                    .foregroundStyle(palette.added)
                            }
                            if file.deletions > 0 {
                                Text("-\(file.deletions)")
                                    .foregroundStyle(palette.removed)
                            }
                        }
                        .font(.system(size: 11, design: .monospaced).monospacedDigit())
                    }

                    if hasDiff {
                        Image(systemName: isInspected ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(isInspected ? palette.accentSky : palette.fgMuted)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!hasDiff)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(
            isInspected ? palette.accentSky.opacity(0.12) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
    }

    private func performRewind(shouldRestoreFiles: Bool) {
        guard !isSubmitting else { return }
        isSubmitting = true
        let orderedSelected = selectedOrderedPaths
        let pathsToRestore: [String]? = {
            guard shouldRestoreFiles, !orderedSelected.isEmpty else { return nil }
            return orderedSelected.count < files.count ? orderedSelected : nil
        }()

        Task { @MainActor in
            let ok = await store.rewindSessionWithPaths(
                hostId: hostId,
                agentId: agentId,
                toBeforeSeq: toBeforeSeq,
                restoreFiles: shouldRestoreFiles,
                restorePaths: pathsToRestore
            )
            isSubmitting = false
            if ok {
                onDismiss()
            }
        }
    }

    private static func resolveReverseDiffLines(for file: FfiRewindPreviewFile) -> [FfiDiffLine] {
        if let diffFile = file.diffFile, !diffFile.lines.isEmpty {
            return diffFile.lines
        }
        let raw = file.reverseUnifiedDiff.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return [] }
        return OrbitMacStageLogic.parseUnifiedDiffFallback(raw)
    }
}
