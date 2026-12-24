import AppKit
import Foundation
import SwiftUI

// MARK: - Worktree Handoff Modal Sheet (Bidirectional Dry-Run Preview & Execution)

public struct OrbitMacWorktreeHandoffSheet: View {
    @Bindable var store: OrbitMacAppStore
    let request: OrbitMacWorktreeHandoffRequest
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var direction: FfiWorktreeHandoffDirection
    @State private var mode: FfiWorktreeHandoffMode = .apply
    @State private var includeCommitted: Bool = false
    @State private var branchName: String = ""
    @State private var allowThreeWayConflicts: Bool = false
    @State private var preview: FfiWorktreeHandoffPreview?
    @State private var outcome: FfiWorktreeHandoffOutcome?
    @State private var isLoadingPreview: Bool = false
    @State private var isExecuting: Bool = false
    @State private var errorMessage: String?

    public init(
        store: OrbitMacAppStore,
        request: OrbitMacWorktreeHandoffRequest,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.request = request
        self.onDismiss = onDismiss
        self._direction = State(initialValue: request.direction)
    }

    private var resolvedWorkspaceId: String {
        if let explicit = request.workspaceId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return explicit
        }
        if let agent = store.fleet.hostDetailsById[request.hostId]?.agents.first(where: { $0.agentId == request.agentId }) {
            let wsId = agent.workspaceId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !wsId.isEmpty {
                return wsId
            }
        }
        if let sidebar = store.fleet.sidebar {
            func matchedWorkspaceId(in items: [FfiSidebarConversation], fallbackWorkspaceId: String? = nil) -> String? {
                guard let matched = items.first(where: {
                    $0.hostId == request.hostId && $0.agent.agentId == request.agentId
                }) else {
                    return nil
                }
                let agentWs = matched.agent.workspaceId.trimmingCharacters(in: .whitespacesAndNewlines)
                if !agentWs.isEmpty { return agentWs }
                if let fallback = fallbackWorkspaceId?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !fallback.isEmpty {
                    return fallback
                }
                return nil
            }

            if let wsId = matchedWorkspaceId(in: sidebar.needsAttention)
                ?? matchedWorkspaceId(in: sidebar.pinnedConversations) {
                return wsId
            }
            for project in sidebar.projects where project.hostId == request.hostId {
                if let wsId = matchedWorkspaceId(in: project.conversations)
                    ?? matchedWorkspaceId(in: project.unclassifiedConversations) {
                    return wsId
                }
                for ws in project.workspaces {
                    if let wsId = matchedWorkspaceId(in: ws.conversations, fallbackWorkspaceId: ws.workspaceId) {
                        return wsId
                    }
                }
            }
        }
        return ""
    }

    private var hasUntrackedConflict: Bool {
        preview?.files.contains(where: { $0.isUntracked && $0.hasConflict }) ?? false
    }

    private var canExecute: Bool {
        guard !isLoadingPreview, !isExecuting, !resolvedWorkspaceId.isEmpty, let preview else { return false }
        if preview.files.isEmpty && !(includeCommitted && preview.commitCount > 0) {
            return false
        }
        if !preview.conflicts.isEmpty {
            if hasUntrackedConflict { return false }
            return allowThreeWayConflicts
        }
        return true
    }

    private var previewReloadKey: String {
        "\(request.id)::\(direction)::\(includeCommitted)"
    }

    public var body: some View {
        let palette = OrbitMacModalFormat.resolvedPalette(store: store, colorScheme: colorScheme)

        VStack(spacing: 0) {
            OrbitMacSheetHeader(
                icon: "arrow.triangle.merge",
                title: OrbitL10n.tr("Worktree Handoff"),
                subtitle: request.title,
                isCloseDisabled: isExecuting,
                onDismiss: {
                    if !isExecuting { onDismiss() }
                }
            )

            OrbitMacHairline()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Direction & Mode controls
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(OrbitL10n.tr("Direction"))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                Picker("", selection: $direction) {
                                    Text(OrbitL10n.tr("Worktree → Local")).tag(FfiWorktreeHandoffDirection.worktreeToLocal)
                                    Text(OrbitL10n.tr("Local → Worktree")).tag(FfiWorktreeHandoffDirection.localToWorktree)
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .disabled(isExecuting)
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                Text(OrbitL10n.tr("Mode"))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                Picker("", selection: $mode) {
                                    Text(OrbitL10n.tr("Apply (Keep Source)")).tag(FfiWorktreeHandoffMode.apply)
                                    Text(OrbitL10n.tr("Move (Reset Source)")).tag(FfiWorktreeHandoffMode.move)
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .disabled(isExecuting)
                            }
                        }

                        if direction == .localToWorktree {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(OrbitL10n.tr("Target Branch (optional)"))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                TextField(OrbitL10n.tr("e.g. feat/handoff-branch"), text: $branchName)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                                    )
                                    .disabled(isExecuting)
                            }
                        }

                        if direction == .worktreeToLocal || (preview?.commitCount ?? 0) > 0 {
                            Toggle(isOn: $includeCommitted) {
                                let commitSuffix = (preview?.commitCount ?? 0) > 0
                                    ? " (\(preview?.commitCount ?? 0) \(OrbitL10n.tr("commits ahead")))"
                                    : ""
                                Text(OrbitL10n.tr("Include committed changes") + commitSuffix)
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgPrimary)
                            }
                            .toggleStyle(.checkbox)
                            .disabled(isExecuting)
                        }
                    }

                    if let errorMessage {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "xmark.octagon.fill")
                                .foregroundStyle(palette.danger)
                            Text(errorMessage)
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgPrimary)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.danger.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    if let outcome {
                        OrbitMacSurfaceCard(cornerRadius: 11, fill: palette.direct.opacity(0.10)) {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(palette.direct)
                                    Text(outcome.summary.isEmpty ? OrbitL10n.tr("Handoff completed") : outcome.summary)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(palette.fgPrimary)
                                }
                                if let backup = outcome.backupRef, !backup.isEmpty {
                                    Text(OrbitL10n.fmt("Backup ref: %@", backup))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.fgSecondary)
                                }
                                if outcome.hadConflicts && !outcome.conflictFiles.isEmpty {
                                    Text(OrbitL10n.fmt("Conflict markers written to %d file(s)", outcome.conflictFiles.count))
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(palette.warning)
                                }
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    // Live dry-run preview
                    if isLoadingPreview {
                        HStack(spacing: 8) {
                            OrbitMacActivitySpinner(.compact)
                            Text(OrbitL10n.tr("Calculating dry-run diff preview…"))
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .frame(maxWidth: .infinity, minHeight: 120)
                    } else if let preview {
                        OrbitMacSurfaceCard(cornerRadius: 11, fill: palette.recessed) {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 8) {
                                    branchChip(preview.sourceBranch ?? OrbitPathLogic.basename(preview.sourceCwd), palette: palette)
                                    Image(systemName: "arrow.right")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(palette.fgFaint)
                                    branchChip(preview.targetBranch ?? OrbitPathLogic.basename(preview.targetCwd), palette: palette)
                                    Spacer()
                                    if preview.targetDirty {
                                        Text(OrbitL10n.tr("Target dirty"))
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(palette.warning)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(palette.warning.opacity(0.16), in: Capsule())
                                    }
                                }

                                HStack(spacing: 12) {
                                    Text("\(preview.files.count) \(OrbitL10n.tr("files"))")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(palette.fgSecondary)
                                    Text("+\(preview.totalInsertions)")
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(palette.added)
                                    Text("-\(preview.totalDeletions)")
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(palette.removed)
                                    Spacer()
                                    Text(OrbitPathLogic.shortPath(preview.targetCwd))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.fgFaint)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            .padding(12)
                        }

                        if let warning = preview.warning, !warning.isEmpty {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(palette.warning)
                                Text(warning)
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgPrimary)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.warning.opacity(0.13), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }

                        if !preview.conflicts.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(palette.warning)
                                    Text(
                                        hasUntrackedConflict
                                            ? OrbitL10n.tr("Untracked file collision detected — resolve target files before handoff.")
                                            : OrbitL10n.fmt("%d file(s) would conflict with target working tree.", preview.conflicts.count)
                                    )
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                }

                                if !hasUntrackedConflict {
                                    Toggle(isOn: $allowThreeWayConflicts) {
                                        Text(OrbitL10n.tr("Apply with 3-way conflict markers"))
                                            .font(.system(size: 12))
                                            .foregroundStyle(palette.fgPrimary)
                                    }
                                    .toggleStyle(.checkbox)
                                    .disabled(isExecuting)
                                }
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.warning.opacity(0.13), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text(OrbitL10n.tr("Changed Files"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)

                            if preview.files.isEmpty {
                                Text(OrbitL10n.tr("No uncommitted file differences found."))
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgMuted)
                                    .padding(12)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            } else {
                                OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
                                    let fileRows = ForEach(Array(preview.files.enumerated()), id: \.offset) { idx, file in
                                        if idx > 0 { OrbitMacHairline() }
                                        HStack(spacing: 8) {
                                            Text(file.status.isEmpty ? "M" : file.status)
                                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                                .foregroundStyle(fileStatusColor(file, palette: palette))
                                                .frame(width: 22, alignment: .center)
                                            Text(file.path)
                                                .font(.system(size: 12, design: .monospaced))
                                                .foregroundStyle(palette.fgPrimary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Spacer(minLength: 8)
                                            if file.hasConflict {
                                                Text(OrbitL10n.tr("Conflict"))
                                                    .font(.system(size: 10, weight: .semibold))
                                                    .foregroundStyle(palette.warning)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 1)
                                                    .background(palette.warning.opacity(0.16), in: Capsule())
                                            }
                                            Text("+\(file.insertions)")
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(palette.added)
                                            Text("-\(file.deletions)")
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(palette.removed)
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 7)
                                    }

                                    // Avoid nesting `LazyVStack` directly inside the outer `ScrollView -> VStack`:
                                    // small diffs use an eager `VStack`; large diffs use a dedicated fixed-height `ScrollView`.
                                    if preview.files.count > 12 {
                                        ScrollView(.vertical) {
                                            LazyVStack(spacing: 0) {
                                                fileRows
                                            }
                                        }
                                        .frame(height: 280)
                                    } else {
                                        VStack(spacing: 0) {
                                            fileRows
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(20)
            }

            OrbitMacHairline()

            HStack {
                HStack(spacing: 5) {
                    Image(systemName: "shield.checkered")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.direct)
                    Text(OrbitL10n.tr("Automatic Git backup snapshot created before applying."))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                }
                Spacer()
                OrbitMacPillButton(title: OrbitL10n.tr("Cancel")) {
                    if !isExecuting { onDismiss() }
                }
                .disabled(isExecuting)
                .opacity(isExecuting ? 0.45 : 1.0)

                OrbitMacPillButton(
                    title: isExecuting
                        ? OrbitL10n.tr("Applying…")
                        : (mode == .apply ? OrbitL10n.tr("Apply Changes") : OrbitL10n.tr("Move Changes")),
                    systemImage: "arrow.triangle.merge",
                    isProminent: true
                ) {
                    guard canExecute else { return }
                    Task { @MainActor in await executeHandoff() }
                }
                .opacity(canExecute ? 1.0 : 0.45)
                .disabled(!canExecute)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 600, height: 560)
        .background(palette.canvas)
        .environment(\.orbitPalette, palette)
        .interactiveDismissDisabled(isExecuting)
        .orbitSheetBackdropDismissDisabled(isExecuting)
        .task(id: previewReloadKey) {
            await loadPreview()
        }
    }

    private func branchChip(_ label: String, palette: OrbitPalette) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 10))
            Text(label)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .lineLimit(1)
        }
        .foregroundStyle(palette.fgPrimary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(palette.elevated, in: Capsule())
        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
    }

    private func fileStatusColor(_ file: FfiHandoffFileChange, palette: OrbitPalette) -> Color {
        if file.hasConflict { return palette.warning }
        switch file.status.trimmingCharacters(in: .whitespaces).uppercased() {
        case "A", "??": return palette.added
        case "D": return palette.removed
        case "M", "R": return palette.warning
        default: return palette.fgMuted
        }
    }

    private func loadPreview() async {
        guard let core = store.session?.core else {
            errorMessage = OrbitL10n.tr("Orbit Core is not ready yet")
            return
        }
        let wsId = resolvedWorkspaceId
        guard !wsId.isEmpty else {
            preview = nil
            errorMessage = OrbitL10n.tr("Workspace ID unavailable for this conversation")
            return
        }
        isLoadingPreview = true
        outcome = nil
        errorMessage = nil
        allowThreeWayConflicts = false
        defer { isLoadingPreview = false }
        do {
            let fetched: FfiWorktreeHandoffPreview = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.previewWorktreeHandoff(
                    req: FfiPreviewWorktreeHandoffRequest(
                        hostId: request.hostId,
                        workspaceId: wsId,
                        sourceAgentId: request.agentId,
                        direction: direction,
                        targetWorkspaceId: nil,
                        includeCommitted: includeCommitted
                    )
                )
            }
            guard !Task.isCancelled else { return }
            preview = fetched
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            preview = nil
            errorMessage = error.localizedDescription
        }
    }

    private func executeHandoff() async {
        guard let core = store.session?.core else { return }
        let wsId = resolvedWorkspaceId
        guard !wsId.isEmpty else {
            errorMessage = OrbitL10n.tr("Workspace ID unavailable for this conversation")
            return
        }
        isExecuting = true
        errorMessage = nil
        defer { isExecuting = false }
        let trimmedBranch = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
        let handoffReq = FfiExecuteWorktreeHandoffRequest(
            hostId: request.hostId,
            workspaceId: wsId,
            sourceAgentId: request.agentId,
            direction: direction,
            mode: mode,
            targetWorkspaceId: nil,
            includeCommitted: includeCommitted,
            branch: trimmedBranch.isEmpty ? nil : trimmedBranch,
            allowThreeWayConflicts: allowThreeWayConflicts
        )
        do {
            let result: FfiWorktreeHandoffOutcome = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.executeWorktreeHandoff(req: handoffReq)
            }
            outcome = result
            await store.refreshGitReview(staged: false)
            await store.refreshAndReconcileHostDetail(hostId: request.hostId, core: core)
            await store.fleet.refreshSidebar(core: core)
            store.syncDerivedActiveState()

            let toastMsg: String = {
                if let backup = result.backupRef, !backup.isEmpty {
                    return "\(result.summary) (\(backup))"
                }
                return result.summary.isEmpty ? OrbitL10n.tr("Worktree handoff applied") : result.summary
            }()
            store.showToast(toastMsg, style: result.hadConflicts ? .warning : .success)
            if !result.hadConflicts {
                onDismiss()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
