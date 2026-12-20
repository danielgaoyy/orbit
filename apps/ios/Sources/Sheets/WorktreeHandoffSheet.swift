import SwiftUI

// MARK: - Worktree Handoff Preview & Execute Sheet (H-44, H-47, H-59)

private struct WorktreeHandoffGuardState: Equatable {
    let hasConflicts: Bool
    let hasHardBlocker: Bool
    let hasUntrackedConflict: Bool
    let canOfferThreeWay: Bool
    let hasTransferableWork: Bool
    let canExecute: Bool
}

/// Exact parity with HarmonyOS `evaluateWorktreeHandoffGuards` & Android `WorktreeHandoffSheet.kt`:
/// - Hard blocker (`!canApplyCleanly && conflicts.isEmpty`) always blocks execution.
/// - Untracked file conflicts cannot be resolved by `--3way`.
/// - Tracked conflicts with no hard blocker require explicit user opt-in to `--3way`.
private func evaluateWorktreeHandoffGuards(
    preview: FfiWorktreeHandoffPreview?,
    direction: FfiWorktreeHandoffDirection,
    includeCommitted: Bool,
    allowThreeWayConflicts: Bool,
    isLoading: Bool,
    isExecuting: Bool
) -> WorktreeHandoffGuardState {
    guard let preview else {
        return WorktreeHandoffGuardState(
            hasConflicts: false,
            hasHardBlocker: false,
            hasUntrackedConflict: false,
            canOfferThreeWay: false,
            hasTransferableWork: false,
            canExecute: false
        )
    }
    let hasConflicts = !preview.conflicts.isEmpty
    let hasHardBlocker = !preview.canApplyCleanly && preview.conflicts.isEmpty
    let hasUntrackedConflict = preview.files.contains { $0.isUntracked && $0.hasConflict }
    let canOfferThreeWay = hasConflicts && !hasUntrackedConflict && !hasHardBlocker
    let creatingNewWorktree = direction == .localToWorktree
    let hasTransferableWork = !preview.files.isEmpty
        || (includeCommitted && preview.commitCount > 0)
        || creatingNewWorktree
    let canExecute = !isLoading
        && !isExecuting
        && !hasHardBlocker
        && !hasUntrackedConflict
        && hasTransferableWork
        && (!hasConflicts || (canOfferThreeWay && allowThreeWayConflicts))
    return WorktreeHandoffGuardState(
        hasConflicts: hasConflicts,
        hasHardBlocker: hasHardBlocker,
        hasUntrackedConflict: hasUntrackedConflict,
        canOfferThreeWay: canOfferThreeWay,
        hasTransferableWork: hasTransferableWork,
        canExecute: canExecute
    )
}

struct WorktreeHandoffSheet: View {
    @ObservedObject var store: OrbitIosStore
    let workspaceId: String
    private let explicitHostId: String?
    @State private var targetHostId: String?

    init(store: OrbitIosStore, workspaceId: String, hostId: String? = nil) {
        self.store = store
        self.workspaceId = workspaceId
        let trimmed = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedExplicit = (trimmed?.isEmpty == false) ? trimmed : nil
        self.explicitHostId = normalizedExplicit
        self._targetHostId = State(initialValue: normalizedExplicit ?? store.selectedHostId)
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    @State private var direction: FfiWorktreeHandoffDirection = .worktreeToLocal
    @State private var mode: FfiWorktreeHandoffMode = .apply
    @State private var includeCommitted: Bool = true
    @State private var allowThreeWayConflicts: Bool = false
    @State private var branchInput: String = ""
    @State private var selectedSourceAgentId: String? = nil
    @State private var preview: FfiWorktreeHandoffPreview? = nil
    @State private var isLoading: Bool = false
    @State private var isExecuting: Bool = false
    @State private var errorMessage: String? = nil
    @State private var previewGeneration: UInt64 = 0
    @State private var hasInitializedDefaults: Bool = false
    @State private var executeTask: Task<Void, Never>? = nil

    private var effectiveHostId: String? {
        explicitHostId ?? targetHostId ?? store.selectedHostId
    }

    private var hostDetail: FfiHostDetail? {
        guard let hid = effectiveHostId else { return nil }
        return store.detail(forHostId: hid)
    }

    private var workspace: FfiWorkspaceSummary? {
        hostDetail?.workspaces.first(where: { $0.workspaceId == workspaceId })
    }

    private var worktreePeers: [FfiAgentCard] {
        (hostDetail?.agents ?? []).filter {
            $0.workspaceId == workspaceId
                && !($0.worktreeBranch?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
    }

    private var effectiveSourceAgentId: String? {
        guard direction == .worktreeToLocal else { return nil }
        if let selected = selectedSourceAgentId,
           worktreePeers.contains(where: { $0.agentId == selected }) {
            return selected
        }
        if workspace?.isWorktree != true {
            return worktreePeers.first?.agentId
        }
        return nil
    }

    private var guards: WorktreeHandoffGuardState {
        evaluateWorktreeHandoffGuards(
            preview: preview,
            direction: direction,
            includeCommitted: includeCommitted,
            allowThreeWayConflicts: allowThreeWayConflicts,
            isLoading: isLoading,
            isExecuting: isExecuting
        )
    }

    private struct PreviewRequestKey: Equatable {
        let initialized: Bool
        let hostId: String
        let hostEpoch: UInt64
        let workspaceId: String
        let sourceAgentId: String
        let direction: FfiWorktreeHandoffDirection
        let includeCommitted: Bool
    }

    private var previewRequestKey: PreviewRequestKey {
        PreviewRequestKey(
            initialized: hasInitializedDefaults,
            hostId: effectiveHostId ?? "",
            hostEpoch: explicitHostId == nil ? store.hostSelectionEpoch : 0,
            workspaceId: workspaceId,
            sourceAgentId: effectiveSourceAgentId ?? "",
            direction: direction,
            includeCommitted: includeCommitted
        )
    }

    var body: some View {
        let activeWorkspace = workspace
        let peers = worktreePeers
        let activeGuards = guards

        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
                    VStack(spacing: 0) {
                        Picker(OrbitL10n.tr("Direction"), selection: $direction) {
                            Text(OrbitL10n.tr("Worktree → Local")).tag(FfiWorktreeHandoffDirection.worktreeToLocal)
                            Text(OrbitL10n.tr("Local → Worktree")).tag(FfiWorktreeHandoffDirection.localToWorktree)
                        }
                        .pickerStyle(.segmented)
                        .disabled(isExecuting)
                        .onChange(of: direction) {
                            OrbitHaptics.trigger(.selection)
                        }
                        .padding(OrbitSpacing.md)

                        if direction == .worktreeToLocal,
                           !peers.isEmpty,
                           (activeWorkspace?.isWorktree != true || peers.count > 1) {
                            sourceWorktreePickerRow(peers: peers)
                        }

                        OrbitHairline().padding(.leading, OrbitSpacing.md)

                        Picker(OrbitL10n.tr("Mode"), selection: $mode) {
                            Text(OrbitL10n.tr("Apply Copy")).tag(FfiWorktreeHandoffMode.apply)
                            Text(OrbitL10n.tr("Move & Clean")).tag(FfiWorktreeHandoffMode.move)
                        }
                        .pickerStyle(.segmented)
                        .disabled(isExecuting)
                        .onChange(of: mode) {
                            OrbitHaptics.trigger(.selection)
                        }
                        .padding(OrbitSpacing.md)

                        OrbitHairline().padding(.leading, OrbitSpacing.md)

                        Toggle(OrbitL10n.tr("Include Committed Branch Changes"), isOn: $includeCommitted)
                            .font(OrbitTypography.subhead(.regular))
                            .tint(palette.direct)
                            .disabled(isExecuting)
                            .padding(.horizontal, OrbitSpacing.md)
                            .padding(.vertical, 10)
                            .frame(minHeight: OrbitSpacing.hitTarget)

                        if direction == .localToWorktree {
                            OrbitHairline().padding(.leading, OrbitSpacing.md)

                            VStack(alignment: .leading, spacing: 6) {
                                Text(OrbitL10n.tr("Target Branch (optional)"))
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.fgSecondary)
                                TextField(OrbitL10n.tr("e.g. feat/handoff-branch"), text: $branchInput)
                                    .font(OrbitTypography.code(.regular))
                                    .foregroundStyle(palette.fgPrimary)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .disabled(isExecuting)
                                    .padding(.horizontal, 10)
                                    .frame(minHeight: OrbitSpacing.hitTarget)
                                    .background(palette.code, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                                    )
                            }
                            .padding(OrbitSpacing.md)
                        }
                    }
                    .orbitGroupedInsetCard(cornerRadius: 14)

                    if let err = errorMessage {
                        HStack(alignment: .top, spacing: OrbitSpacing.xs) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.danger)
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                            Text(err)
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.danger)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(OrbitSpacing.md)
                        .background(palette.danger.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    if isLoading {
                        HStack(spacing: OrbitSpacing.sm) {
                            OrbitSpinnerRingView(color: palette.primary, size: 15)
                            Text(OrbitL10n.tr("Analyzing git worktree changes…"))
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, OrbitSpacing.lg)
                    } else if let preview {
                        previewCard(preview, guards: activeGuards)
                    }

                    Button {
                        runExecute()
                    } label: {
                        HStack(spacing: OrbitSpacing.xs) {
                            if isExecuting {
                                OrbitSpinnerRingView(
                                    color: activeGuards.canExecute ? palette.onPrimary : palette.fgSecondary,
                                    size: 14
                                )
                            }
                            Text(mode == .move ? OrbitL10n.tr("Move Changes & Handoff") : OrbitL10n.tr("Apply Changes"))
                                .font(OrbitTypography.subhead(.semibold))
                        }
                        .foregroundStyle(activeGuards.canExecute ? palette.onPrimary : palette.fgSecondary)
                        .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                        .background(
                            activeGuards.canExecute ? palette.primary : palette.elevated,
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(activeGuards.canExecute ? Color.clear : palette.hairline, lineWidth: 0.6)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!activeGuards.canExecute)
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, OrbitSpacing.md)
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                OrbitHaptics.trigger(.selection)
                await OrbitSettingsRefreshHelper.settle {
                    await loadPreviewAsync()
                }
            }
            .background(palette.groupedCanvas.ignoresSafeArea())
            .navigationTitle(OrbitL10n.tr("Worktree Handoff"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(OrbitL10n.tr("Cancel")) {
                        OrbitHaptics.trigger(.selection)
                        dismiss()
                    }
                    .foregroundStyle(palette.fgSecondary)
                    .disabled(isExecuting)
                }
            }
            .onAppear {
                if !hasInitializedDefaults {
                    if effectiveHostId == store.selectedHostId, let active = store.activeAgent,
                       active.workspaceId == workspaceId,
                       peers.contains(where: { $0.agentId == active.agentId }) {
                        selectedSourceAgentId = active.agentId
                    } else if activeWorkspace?.isWorktree != true {
                        if let firstPeer = peers.first {
                            selectedSourceAgentId = firstPeer.agentId
                        } else {
                            direction = .localToWorktree
                        }
                    }
                    hasInitializedDefaults = true
                }
            }
            .onDisappear {
                executeTask?.cancel()
                executeTask = nil
            }
            .onChange(of: store.hostSelectionEpoch) {
                guard explicitHostId == nil else { return }
                targetHostId = store.selectedHostId
                previewGeneration &+= 1
                preview = nil
                errorMessage = nil
                allowThreeWayConflicts = false
            }
            .task(id: previewRequestKey) {
                guard hasInitializedDefaults else { return }
                await loadPreviewAsync()
            }
        }
        .interactiveDismissDisabled(isExecuting)
    }

    @ViewBuilder
    private func previewCard(_ preview: FfiWorktreeHandoffPreview, guards: WorktreeHandoffGuardState) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.xs) {
                let count = preview.files.count
                let commitPart = preview.commitCount > 0 ? "\(preview.commitCount) \(preview.commitCount == 1 ? OrbitL10n.tr("commit") : OrbitL10n.tr("commits")) · " : ""
                Text("\(commitPart)\(count) \(count == 1 ? OrbitL10n.tr("file") : OrbitL10n.tr("files")) · +\(preview.totalInsertions) -\(preview.totalDeletions)")
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .monospacedDigit()
                Spacer(minLength: 4)
                if let srcBr = preview.sourceBranch, let dstBr = preview.targetBranch {
                    Text("\(srcBr) → \(dstBr)")
                        .font(OrbitTypography.code(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            if guards.hasHardBlocker {
                handoffStatusBanner(
                    icon: "xmark.octagon.fill",
                    text: OrbitL10n.tr("Cannot apply cleanly to target workspace. Resolve target blocker before handoff."),
                    tint: palette.danger
                )
            } else if guards.hasUntrackedConflict {
                handoffStatusBanner(
                    icon: "exclamationmark.triangle.fill",
                    text: "\(OrbitL10n.tr("Untracked file conflicts cannot be merged with --3way")): \(preview.conflicts.joined(separator: ", "))",
                    tint: palette.danger
                )
            } else if guards.hasConflicts {
                VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                    Text("\(OrbitL10n.tr("Potential conflicts")) (\(preview.conflicts.count)): \(preview.conflicts.joined(separator: ", "))")
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.danger)
                        .monospacedDigit()

                    if guards.canOfferThreeWay {
                        Toggle(isOn: $allowThreeWayConflicts) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(OrbitL10n.tr("Allow 3-way conflict markers (--3way)"))
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                Text(OrbitL10n.tr("Write git conflict markers into conflicting tracked files instead of aborting."))
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                            }
                        }
                        .tint(palette.danger)
                        .disabled(isExecuting)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                    }
                }
                .padding(OrbitSpacing.sm)
                .background(palette.danger.opacity(palette.isDark ? 0.16 : 0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if preview.canApplyCleanly && guards.hasTransferableWork {
                handoffStatusBanner(
                    icon: "checkmark.circle.fill",
                    text: OrbitL10n.tr("Ready to apply cleanly with automatic backup ref."),
                    tint: palette.direct
                )
            } else {
                Text(OrbitL10n.tr("No transferable changes found for the selected options."))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
            }

            if preview.targetDirty {
                Text(OrbitL10n.tr("Target workspace has uncommitted changes; a safety backup ref will be recorded before applying."))
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.warning)
            }

            if let warn = preview.warning, !warn.isEmpty {
                Text(warn)
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.warning)
            }

            if !preview.files.isEmpty {
                OrbitHairline()
                LazyVStack(spacing: 0) {
                    ForEach(preview.files.prefix(30), id: \.path) { file in
                        HStack(spacing: 6) {
                            Text(file.status)
                                .font(OrbitTypography.code(.semibold))
                                .foregroundStyle(file.hasConflict ? palette.danger : palette.primary)
                                .frame(width: 20, alignment: .leading)
                            Text(file.path)
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(file.hasConflict ? palette.danger : palette.fgPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            if file.insertions > 0 {
                                Text("+\(file.insertions)")
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.added)
                                    .monospacedDigit()
                            }
                            if file.deletions > 0 {
                                Text("-\(file.deletions)")
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.removed)
                                    .monospacedDigit()
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 14)
    }

    private func handoffStatusBanner(icon: String, text: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .padding(.top, 1)
                .accessibilityHidden(true)
            Text(text)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(tint)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(OrbitSpacing.sm)
        .background(tint.opacity(palette.isDark ? 0.16 : 0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private func sourceWorktreePickerRow(peers: [FfiAgentCard]) -> some View {
        let activePeer = peers.first(where: { $0.agentId == effectiveSourceAgentId }) ?? peers.first
        OrbitHairline().padding(.leading, OrbitSpacing.md)

        HStack(spacing: OrbitSpacing.md) {
            Text(OrbitL10n.tr("Source Worktree"))
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: OrbitSpacing.sm)
            Menu {
                Picker(OrbitL10n.tr("Source Worktree"), selection: sourceAgentBinding) {
                    ForEach(peers, id: \.agentId) { peer in
                        Text(peerSourceLabel(peer)).tag(peer.agentId)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(activePeer.map(peerSourceLabel) ?? OrbitL10n.tr("Select worktree"))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.primary)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                .contentShape(Rectangle())
            }
            .disabled(isExecuting)
        }
        .padding(.horizontal, OrbitSpacing.md)
        .frame(minHeight: OrbitSpacing.hitTarget)
    }

    private var sourceAgentBinding: Binding<String> {
        Binding<String>(
            get: { effectiveSourceAgentId ?? "" },
            set: { selectedSourceAgentId = $0.isEmpty ? nil : $0 }
        )
    }

    private func peerSourceLabel(_ peer: FfiAgentCard) -> String {
        let handle = peer.handle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanHandle = handle.trimmingCharacters(in: CharacterSet(charactersIn: "@"))
        let titleFallback = peer.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = cleanHandle.isEmpty
            ? (titleFallback.isEmpty ? OrbitL10n.tr("Peer") : titleFallback)
            : "@\(cleanHandle)"
        let branch = peer.worktreeBranch ?? OrbitL10n.tr("Git Worktree")
        return "\(prefix) · \(branch)"
    }

    @MainActor
    private func loadPreviewAsync() async {
        guard let hid = effectiveHostId, let scope = store.captureHostScope(hostId: hid), !isExecuting else { return }
        previewGeneration &+= 1
        let expectedGen = previewGeneration
        isLoading = true
        errorMessage = nil
        allowThreeWayConflicts = false
        let agentId = effectiveSourceAgentId
        let currentDirection = direction
        let currentIncludeCommitted = includeCommitted

        defer {
            if expectedGen == previewGeneration {
                isLoading = false
            }
        }

        let outcome = await store.previewWorktreeHandoffScoped(
            hostId: scope.hostId,
            workspaceId: workspaceId,
            sourceAgentId: agentId,
            direction: currentDirection,
            includeCommitted: currentIncludeCommitted
        )
        guard expectedGen == previewGeneration, !Task.isCancelled, store.isScopeCurrent(scope) else { return }
        switch outcome {
        case let .success(res):
            preview = res
        case let .failure(msg):
            preview = nil
            errorMessage = msg
        case .stale:
            break
        }
    }

    private func runExecute() {
        guard let hid = effectiveHostId, let scope = store.captureHostScope(hostId: hid), guards.canExecute else { return }
        // Invalidate any in-flight preview and freeze execution parameters
        previewGeneration &+= 1
        isLoading = false
        isExecuting = true
        errorMessage = nil
        let agentId = effectiveSourceAgentId
        let currentDirection = direction
        let currentMode = mode
        let currentIncludeCommitted = includeCommitted
        let cleanBranch = branchInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let frozenBranch = (currentDirection == .localToWorktree && !cleanBranch.isEmpty) ? cleanBranch : nil
        let frozenAllowThreeWay = guards.canOfferThreeWay && allowThreeWayConflicts

        executeTask?.cancel()
        executeTask = Task { @MainActor in
            defer { isExecuting = false }
            let outcome = await store.executeWorktreeHandoffScoped(
                hostId: scope.hostId,
                workspaceId: workspaceId,
                sourceAgentId: agentId,
                direction: currentDirection,
                mode: currentMode,
                includeCommitted: currentIncludeCommitted,
                branch: frozenBranch,
                allowThreeWayConflicts: frozenAllowThreeWay
            )
            guard !Task.isCancelled, store.isScopeCurrent(scope) else { return }
            switch outcome {
            case .success:
                dismiss()
            case let .failure(msg):
                errorMessage = msg
                OrbitHaptics.trigger(.warning)
            case .stale:
                break
            }
        }
    }
}
