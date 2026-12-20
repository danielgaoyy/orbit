import AppKit
import Foundation
import SwiftUI

// MARK: - Scoped 3-Way Git Conflict Resolver Sheet (`P2-INSP-01`)

struct OrbitMacGitConflictResolverSheet: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let hostId: String
    let cwd: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var selectedPath: String?
    @State private var manualEditingBlockIndex: UInt32?
    @State private var manualBlockText: String = ""
    @State private var isMutating: Bool = false

    private var wsKey: String {
        OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: cwd)
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let conflicts = store.workbench.gitConflictsByWorkspaceKey[wsKey] ?? []
        let activeFile = conflicts.first(where: { $0.path == selectedPath }) ?? conflicts.first
        let rebase = store.workbench.gitRebaseStatusByWorkspaceKey[wsKey]

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(palette.danger)
                Text(OrbitL10n.tr("3-Way Conflict Resolver"))
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text(OrbitL10n.fmt("%d conflicted file(s)", conflicts.count))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
            }
            .padding(14)

            OrbitMacHairline()

            if conflicts.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(palette.direct)
                    Text(OrbitL10n.tr("All merge conflicts resolved!"))
                        .font(.system(size: 13, weight: .semibold))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(conflicts, id: \.path) { file in
                                let isSelected = file.path == activeFile?.path
                                Button {
                                    selectedPath = file.path
                                    manualEditingBlockIndex = nil
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(file.path)))
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgMuted)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(OrbitPathLogic.basename(file.path))
                                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                                .foregroundStyle(palette.fgPrimary)
                                                .lineLimit(1)
                                            Text(file.isBinary ? OrbitL10n.tr("Binary") : OrbitL10n.fmt("%d block(s)", file.totalBlocks))
                                                .font(.system(size: 11))
                                                .foregroundStyle(palette.fgMuted)
                                        }
                                        Spacer()
                                    }
                                    .padding(8)
                                    .background(isSelected ? palette.activeRowFill : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(8)
                    }
                    .frame(width: 210)
                    .background(palette.drawer)

                    OrbitMacHairline(axis: .vertical)

                    if let file = activeFile {
                        VStack(spacing: 0) {
                            HStack(spacing: 8) {
                                Text(file.path)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button {
                                    let prompt = OrbitGitConflictPromptLogic.formatResolveConflictsPrompt(
                                        conflicts: [file],
                                        rebaseStatus: rebase
                                    )
                                    store.sendPromptTextToComposer(prompt, autoSubmit: false)
                                    store.showToast(OrbitL10n.tr("Sent file conflict to Composer"), style: .info)
                                    dismiss()
                                } label: {
                                    Label(OrbitL10n.tr("Ask Agent"), systemImage: "sparkles")
                                }
                                .controlSize(.small)

                                Button(OrbitL10n.tr("Accept All Ours")) {
                                    resolve(file: file, blockIndex: nil, resolution: .ours)
                                }
                                .controlSize(.small)
                                .disabled(isMutating)

                                Button(OrbitL10n.tr("Accept All Theirs")) {
                                    resolve(file: file, blockIndex: nil, resolution: .theirs)
                                }
                                .controlSize(.small)
                                .disabled(isMutating)
                            }
                            .padding(10)
                            .background(palette.elevated)

                            OrbitMacHairline()

                            ScrollView {
                                VStack(alignment: .leading, spacing: 12) {
                                    if file.isBinary {
                                        Text(OrbitL10n.tr("Binary conflict — choose Accept All Ours or Accept All Theirs above."))
                                            .font(.system(size: 13))
                                            .foregroundStyle(palette.fgMuted)
                                            .padding(12)
                                    } else {
                                        ForEach(file.blocks, id: \.index) { block in
                                            conflictBlockCard(file: file, block: block, palette: palette)
                                        }
                                    }
                                }
                                .padding(12)
                            }
                            .background(palette.code)
                        }
                    }
                }
            }

            OrbitMacHairline()

            HStack(spacing: 8) {
                if !conflicts.isEmpty {
                    Button {
                        let prompt = OrbitGitConflictPromptLogic.formatResolveConflictsPrompt(
                            conflicts: conflicts,
                            rebaseStatus: rebase
                        )
                        store.sendPromptTextToComposer(prompt, autoSubmit: false)
                        store.showToast(OrbitL10n.tr("Sent conflict context to Composer"), style: .info)
                        dismiss()
                    } label: {
                        Label(OrbitL10n.tr("Ask Agent to Resolve Conflicts"), systemImage: "sparkles")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                if rebase?.inProgress == true {
                    Button(OrbitL10n.tr("Abort Rebase"), role: .destructive) {
                        Task { @MainActor in
                            await store.gitContinueOrAbortRebase(abort: true, hostId: hostId, cwd: cwd)
                            OrbitScopedGitCoordinator.refreshBothModes(store: store, hostId: hostId, cwd: cwd)
                            dismiss()
                        }
                    }
                    .controlSize(.small)

                    Button(OrbitL10n.tr("Continue Rebase")) {
                        Task { @MainActor in
                            await store.gitContinueOrAbortRebase(abort: false, hostId: hostId, cwd: cwd)
                            OrbitScopedGitCoordinator.refreshBothModes(store: store, hostId: hostId, cwd: cwd)
                            let remaining = store.workbench.gitConflictsByWorkspaceKey[wsKey] ?? []
                            if remaining.isEmpty {
                                dismiss()
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!conflicts.isEmpty || isMutating)
                }
                Spacer()
                Button(OrbitL10n.tr("Done")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(width: 840, height: 560)
        .onAppear {
            let scoped = store.workbench.gitConflictsByWorkspaceKey[wsKey] ?? []
            if selectedPath == nil {
                selectedPath = scoped.first?.path
            }
        }
    }

    @ViewBuilder
    private func conflictBlockCard(
        file: GitConflictFile,
        block: GitConflictBlock,
        palette: OrbitPalette
    ) -> some View {
        let isEditingManually = manualEditingBlockIndex == block.index

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Conflict #\(block.index + 1) · L\(block.startLine)–L\(block.endLine)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgSecondary)
                Spacer()
                Button(OrbitL10n.tr("Accept Ours")) {
                    resolve(file: file, blockIndex: block.index, resolution: .ours)
                }
                .controlSize(.mini)
                .disabled(isMutating)

                Button(OrbitL10n.tr("Accept Theirs")) {
                    resolve(file: file, blockIndex: block.index, resolution: .theirs)
                }
                .controlSize(.mini)
                .disabled(isMutating)

                Button(OrbitL10n.tr("Accept Both")) {
                    resolve(file: file, blockIndex: block.index, resolution: .both)
                }
                .controlSize(.mini)
                .disabled(isMutating)

                Button(isEditingManually ? OrbitL10n.tr("Cancel Edit") : OrbitL10n.tr("Edit Manually")) {
                    if isEditingManually {
                        manualEditingBlockIndex = nil
                    } else {
                        manualEditingBlockIndex = block.index
                        manualBlockText = block.ours + (block.theirs.isEmpty ? "" : "\n" + block.theirs)
                    }
                }
                .controlSize(.mini)
            }

            if !block.contextBefore.isEmpty {
                Text(block.contextBefore.joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgFaint)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if isEditingManually {
                VStack(alignment: .trailing, spacing: 6) {
                    TextEditor(text: $manualBlockText)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(minHeight: 110)
                        .padding(4)
                        .background(palette.drawer, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.borderStrong, lineWidth: 1)
                        )
                    Button(OrbitL10n.tr("Save Resolution")) {
                        let resolvedText = manualBlockText
                        manualEditingBlockIndex = nil
                        resolve(file: file, blockIndex: block.index, resolution: .manualContent(content: resolvedText))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isMutating)
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text("OURS (\(block.oursLabel))")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.added)
                    Text(block.ours.isEmpty ? "(empty)" : block.ours)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .textSelection(.enabled)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.added.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                if let base = block.base {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("BASE (\(block.baseLabel ?? "ancestor"))")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                        Text(base.isEmpty ? "(empty)" : base)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgSecondary)
                            .textSelection(.enabled)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("THEIRS (\(block.theirsLabel))")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                    Text(block.theirs.isEmpty ? "(empty)" : block.theirs)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .textSelection(.enabled)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.subtleFill.opacity(0.75), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            if !block.contextAfter.isEmpty {
                Text(block.contextAfter.joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgFaint)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(10)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    private func resolve(file: GitConflictFile, blockIndex: UInt32?, resolution: GitConflictResolution) {
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            _ = await store.resolveGitConflictBlock(
                path: file.path,
                blockIndex: blockIndex,
                resolution: resolution,
                autoStage: true,
                expectedSha256: file.contentSha256,
                hostId: hostId,
                cwd: cwd
            )
            _ = await OrbitScopedGitCoordinator.refreshStashesAndConflicts(store: store, hostId: hostId, cwd: cwd)
            OrbitScopedGitCoordinator.refreshBothModes(store: store, hostId: hostId, cwd: cwd)
        }
    }
}

// MARK: - Orbit Patrol Report Panel

struct OrbitMacPatrolReportPanelView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let cwd: String
    let palette: OrbitPalette
    let report: OrbitPatrolReport?
    let metadata: OrbitPatrolRunMetadata?
    let isRunning: Bool
    let onJumpToFileLine: (String, Int, Int) -> Void
    let onClose: () -> Void

    @State private var selectedSeverity: OrbitPatrolSeverity? = nil
    @State private var filterQuery: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                Text(OrbitL10n.tr("Orbit Patrol"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)

                if let report {
                    verdictBadge(OrbitPatrolReportModel.computeVerdict(report))
                }

                Spacer()

                Button {
                    Task { @MainActor in
                        _ = await store.runPrPatrolAndStoreReport(hostId: hostId, cwd: cwd)
                    }
                } label: {
                    HStack(spacing: 4) {
                        if isRunning {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 11))
                        }
                        Text(report == nil ? OrbitL10n.tr("Run") : OrbitL10n.tr("Re-run"))
                            .font(.system(size: 11, weight: .medium))
                    }
                }
                .controlSize(.small)
                .disabled(isRunning)

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
            }

            if isRunning && report == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(OrbitL10n.tr("Analyzing diff for security, correctness, and concurrency risks…"))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                }
                .padding(.vertical, 6)
            } else if let report {
                let counts = OrbitPatrolReportModel.countBySeverity(report.findings)
                let actionable = report.findings.filter { $0.severity == .p0 || $0.severity == .p1 }
                let visibleFindings = OrbitPatrolReportModel.filterFindings(
                    report.findings,
                    severities: selectedSeverity.map { [$0] },
                    query: filterQuery
                )

                HStack(spacing: 6) {
                    severityFilterPill(label: "\(OrbitL10n.tr("All")) (\(counts.total))", severity: nil)
                    severityFilterPill(label: "P0 (\(counts.p0))", severity: .p0)
                    severityFilterPill(label: "P1 (\(counts.p1))", severity: .p1)
                    severityFilterPill(label: "P2 (\(counts.p2))", severity: .p2)

                    Spacer(minLength: 4)

                    if !actionable.isEmpty {
                        Button(OrbitL10n.fmt("Fix All (%d)", actionable.count)) {
                            let prompt = OrbitPatrolReportModel.formatPatrolFixPrompt(findings: actionable, report: report)
                            store.sendPromptTextToComposer(prompt, autoSubmit: false)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }
                }

                if !report.findings.isEmpty || !filterQuery.isEmpty {
                    OrbitInspectorFilterBar(
                        placeholder: OrbitL10n.tr("Filter findings…"),
                        text: $filterQuery,
                        palette: palette
                    )
                }

                if visibleFindings.isEmpty {
                    Text(
                        report.findings.isEmpty
                            ? OrbitL10n.tr("No issues detected — changes look clean.")
                            : OrbitL10n.tr("No findings match the current filter.")
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.vertical, 4)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(visibleFindings) { finding in
                                findingCard(finding)
                            }
                        }
                    }
                    .frame(maxHeight: 210)
                }
            } else {
                Text(OrbitL10n.tr("Run Orbit Patrol to inspect your branch changes for bugs, security risks, and regressions."))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
            }
        }
        .padding(10)
        .background(palette.drawer)
    }

    @ViewBuilder
    private func verdictBadge(_ verdict: OrbitPatrolVerdict) -> some View {
        let (label, color): (String, Color) = {
            switch verdict {
            case .clean: return (OrbitL10n.tr("Clean"), palette.direct)
            case .needsReview: return (OrbitL10n.tr("Needs Review"), palette.warning)
            case .blocked: return (OrbitL10n.tr("Blocked"), palette.danger)
            }
        }()
        Text(label)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
    }

    @ViewBuilder
    private func severityFilterPill(label: String, severity: OrbitPatrolSeverity?) -> some View {
        let isSelected = selectedSeverity == severity
        Button(label) {
            selectedSeverity = severity
        }
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
        .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(isSelected ? palette.activeRowFill : palette.subtleFill.opacity(0.5), in: Capsule())
    }

    @ViewBuilder
    private func findingCard(_ finding: OrbitPatrolFinding) -> some View {
        let sevColor: Color = {
            switch finding.severity {
            case .p0: return palette.danger
            case .p1: return palette.warning
            case .p2: return palette.fgSecondary
            }
        }()

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(finding.severity.rawValue)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(sevColor)

                Button {
                    onJumpToFileLine(finding.filePath, finding.startLine, finding.endLine)
                } label: {
                    Text(OrbitPatrolReportModel.formatLocation(finding))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .underline()
                        .lineLimit(1)
                }
                .buttonStyle(.plain)

                Spacer()

                Button(OrbitL10n.tr("Fix")) {
                    let prompt = OrbitPatrolReportModel.formatPatrolFixPrompt(finding: finding)
                    store.sendPromptTextToComposer(prompt, autoSubmit: false)
                }
                .controlSize(.mini)
            }

            Text(finding.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

            if !finding.summary.isEmpty {
                Text(finding.summary)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(3)
            }
        }
        .padding(8)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}
