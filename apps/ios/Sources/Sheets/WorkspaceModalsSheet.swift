import SwiftUI

/// Modal sheets for spawning a Mission Workspace Peer (`+ Peer`), creating a Workspace v2
/// (local or git worktree: branchOff / checkoutBranch / checkoutPr), and Worktree Handoff.
struct SpawnPeerSheet: View {
    @ObservedObject var store: OrbitIosStore
    let workspaceId: String
    var hostId: String? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    @State private var handle: String = ""
    @State private var provider: FfiProviderKind = .claudeCode
    @State private var mode: FfiSessionMode = .acceptEdits
    @State private var useWorktree: Bool = false
    @State private var prompt: String = ""

    private var effectiveHostId: String? {
        let trimmed = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : store.selectedHostId
    }

    private var targetHostDetail: FfiHostDetail? {
        guard let hid = effectiveHostId else { return nil }
        return store.detail(forHostId: hid)
    }

    private var availableProviders: [FfiProviderKind] {
        let live = store.hosts.first(where: { $0.hostId == effectiveHostId })?.availableProviders ?? []
        return live.isEmpty ? [.claudeCode, .codex, .antigravity] : live
    }

    private var workspaceTitle: String {
        targetHostDetail?.workspaces.first(where: { $0.workspaceId == workspaceId })?.title
            ?? OrbitL10n.tr("Mission Workspace")
    }

    private var workspaceCwd: String? {
        targetHostDetail?.workspaces.first(where: { $0.workspaceId == workspaceId })?.cwd
    }

    private var isWorkspaceGitRepo: Bool {
        let fallbackCwd = effectiveHostId == store.selectedHostId ? store.activeCwd : nil
        guard let targetCwd = workspaceCwd ?? fallbackCwd, !targetCwd.isEmpty else {
            return false
        }
        return store.isActiveFolderGitRepo(hostId: effectiveHostId, cwd: targetCwd)
    }

    private var inheritedPeerMode: FfiSessionMode {
        let base = OrbitFormatters.normalizePermissionMode(store.activeAgent?.mode ?? store.selectedMode)
        if base != .plan {
            return base
        }
        return store.defaultPermissionMode
    }

    private var permissionModeBinding: Binding<FfiSessionMode> {
        Binding(
            get: {
                let normalized = OrbitFormatters.normalizePermissionMode(mode)
                switch normalized {
                case .default, .acceptEdits, .fullAccess:
                    return normalized
                default:
                    return .acceptEdits
                }
            },
            set: { next in
                OrbitHaptics.trigger(.selection)
                mode = next
            }
        )
    }

    var body: some View {
        let isGitRepo = isWorkspaceGitRepo
        let providers = availableProviders
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let canSubmit = !trimmedPrompt.isEmpty

        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
                    // Quick 1-Tap Presets
                    VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                        Text(OrbitL10n.tr("Quick Presets"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.horizontal, 4)
                            .accessibilityAddTraits(.isHeader)

                        HStack(spacing: OrbitSpacing.sm) {
                            presetCard(
                                title: OrbitL10n.tr("Code Reviewer"),
                                subtitle: OrbitL10n.tr("Read-only second opinion"),
                                icon: "doc.text.magnifyingglass",
                                tint: palette.accentViolet
                            ) {
                                handle = "reviewer"
                                mode = .default
                                useWorktree = false
                                prompt = "Review the recent changes and shared blackboard decisions in this workspace. Identify bugs, regressions, edge cases, and architectural mismatches without editing files."
                            }

                            presetCard(
                                title: OrbitL10n.tr("Worktree Worker"),
                                subtitle: OrbitL10n.tr("Parallel isolated branch"),
                                icon: "arrow.triangle.branch",
                                tint: palette.accentSky
                            ) {
                                handle = "worker"
                                mode = inheritedPeerMode
                                useWorktree = isGitRepo
                                prompt = "Read BOARD.md and pick up the next independent task on an isolated git worktree."
                            }
                        }
                    }

                    // Configuration Form
                    VStack(spacing: 0) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(OrbitL10n.tr("Peer Handle (optional)"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)
                            TextField(OrbitL10n.tr("e.g. reviewer, backend, tester"), text: $handle)
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgPrimary)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .frame(minHeight: 28)
                        }
                        .padding(OrbitSpacing.md)

                        OrbitHairline().padding(.leading, OrbitSpacing.md)

                        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                            Text(OrbitL10n.tr("Provider"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)
                            HStack(spacing: 6) {
                                ForEach(providers, id: \.self) { prov in
                                    let selected = provider == prov
                                    Button {
                                        OrbitHaptics.trigger(.selection)
                                        provider = prov
                                    } label: {
                                        HStack(spacing: 5) {
                                            OrbitProviderIcon(provider: prov, size: 13)
                                                .accessibilityHidden(true)
                                            Text(OrbitFormatters.providerShortLabel(prov))
                                                .font(OrbitTypography.meta(selected ? .semibold : .medium))
                                                .lineLimit(1)
                                        }
                                        .foregroundStyle(selected ? palette.fgPrimary : palette.fgSecondary)
                                        .frame(maxWidth: .infinity, minHeight: 34)
                                        .background(
                                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                .fill(selected ? palette.activeRowFill : palette.subtleFill.opacity(0.6))
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                .strokeBorder(selected ? palette.primary.opacity(0.35) : Color.clear, lineWidth: 0.75)
                                        )
                                        .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityAddTraits(selected ? .isSelected : [])
                                }
                            }
                        }
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, OrbitSpacing.sm)

                        OrbitHairline().padding(.leading, OrbitSpacing.md)

                        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                            Text(OrbitL10n.tr("Access Permissions"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)
                            Picker(OrbitL10n.tr("Access Permissions"), selection: permissionModeBinding) {
                                Text(OrbitL10n.tr("Always Ask")).tag(FfiSessionMode.default)
                                Text(OrbitL10n.tr("Accept Edits")).tag(FfiSessionMode.acceptEdits)
                                Text(OrbitL10n.tr("Full Access")).tag(FfiSessionMode.fullAccess)
                            }
                            .pickerStyle(.segmented)
                        }
                        .padding(OrbitSpacing.md)

                        OrbitHairline().padding(.leading, OrbitSpacing.md)

                        Toggle(isOn: $useWorktree) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(OrbitL10n.tr("Isolated Git Worktree"))
                                    .font(OrbitTypography.subhead(.medium))
                                    .foregroundStyle(isGitRepo ? palette.fgPrimary : palette.fgMuted)
                                Text(
                                    isGitRepo
                                        ? OrbitL10n.tr("Run peer on its own branch to avoid file conflicts")
                                        : OrbitL10n.tr("Git repository required for isolated worktrees")
                                )
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                            }
                        }
                        .tint(palette.direct)
                        .disabled(!isGitRepo)
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 10)
                        .frame(minHeight: OrbitSpacing.hitTarget)

                        OrbitHairline().padding(.leading, OrbitSpacing.md)

                        VStack(alignment: .leading, spacing: 6) {
                            Text(OrbitL10n.tr("Initial Task Prompt"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)
                            TextEditor(text: $prompt)
                                .font(OrbitTypography.body(.regular))
                                .foregroundStyle(palette.fgPrimary)
                                .scrollContentBackground(.hidden)
                                .frame(minHeight: 96)
                                .padding(8)
                                .background(palette.subtleFill)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .padding(OrbitSpacing.md)
                    }
                    .orbitGroupedInsetCard(cornerRadius: 14)

                    Button {
                        guard !trimmedPrompt.isEmpty, let targetHostId = effectiveHostId else { return }
                        OrbitHaptics.trigger(.action)
                        let allowWorktree = OrbitComposerLogic.canCreateWorktreeSession(
                            isWorktreeMode: useWorktree,
                            isGitRepo: isGitRepo
                        ) ? useWorktree : false
                        store.spawnWorkspacePeer(
                            workspaceId: workspaceId,
                            provider: provider,
                            model: nil,
                            effort: nil,
                            mode: mode,
                            handle: handle,
                            initialPrompt: trimmedPrompt,
                            useWorktree: allowWorktree,
                            hostId: targetHostId
                        )
                        dismiss()
                    } label: {
                        Text(OrbitL10n.fmt("Spawn Peer in %@", workspaceTitle))
                            .font(OrbitTypography.subhead(.semibold))
                            .foregroundStyle(canSubmit ? palette.onPrimary : palette.fgSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.horizontal, OrbitSpacing.md)
                            .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                            .background(
                                canSubmit ? palette.primary : palette.elevated,
                                in: Capsule()
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(canSubmit ? Color.clear : palette.hairline, lineWidth: 0.6)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSubmit)
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, OrbitSpacing.md)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(palette.groupedCanvas.ignoresSafeArea())
            .navigationTitle(OrbitL10n.tr("Add Workspace Peer"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(OrbitL10n.tr("Cancel")) {
                        OrbitHaptics.trigger(.selection)
                        dismiss()
                    }
                    .foregroundStyle(palette.fgSecondary)
                }
            }
            .onAppear {
                provider = store.selectedProvider
                mode = inheritedPeerMode
                if !isWorkspaceGitRepo {
                    useWorktree = false
                }
            }
        }
    }

    private func presetCard(
        title: String,
        subtitle: String,
        icon: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            OrbitHaptics.trigger(.selection)
            action()
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                Text(title)
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget, alignment: .leading)
            .padding(OrbitSpacing.md)
            .orbitGroupedInsetCard(cornerRadius: 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Workspace v2 Creation Sheet (Local & Worktree: branchOff / checkoutBranch / checkoutPr, H-46)

struct CreateWorkspaceSheet: View {
    @ObservedObject var store: OrbitIosStore
    var hostId: String? = nil
    let projectRoot: String
    let projectName: String
    let isGitRepo: Bool
    let moveAgentId: String?

    private var effectiveHostId: String? {
        let trimmed = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : store.selectedHostId
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    @State private var title: String = ""
    @State private var missionGoal: String = ""
    @State private var isolation: FfiWorkspaceIsolation = .local
    @State private var worktreeMode: FfiWorktreeCreateMode = .branchOff
    @State private var branchInput: String = ""
    @State private var baseRefInput: String = ""
    @State private var prNumberInput: String = ""
    @State private var isCreating: Bool = false
    @State private var errorMessage: String? = nil
    @State private var createTask: Task<Void, Never>? = nil

    private var parsedPrNumber: UInt32? {
        let clean = prNumberInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let num = UInt32(clean), num > 0 else { return nil }
        return num
    }

    private var canSubmit: Bool {
        guard !isCreating else { return false }
        if moveAgentId != nil {
            return !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if isolation == .worktree {
            switch worktreeMode {
            case .branchOff:
                return true
            case .checkoutBranch:
                return !branchInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .checkoutPr:
                return parsedPrNumber != nil
            }
        }
        return !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let hosts = store.hosts
        let submitEnabled = canSubmit
        let targetHostLabel: String? = {
            guard hosts.count > 1,
                  let hid = effectiveHostId,
                  let matched = hosts.first(where: { $0.hostId == hid }) else {
                return nil
            }
            return OrbitFormatters.compactHostLabel(for: matched, in: hosts)
        }()

        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
                    if let err = errorMessage, !err.isEmpty {
                        HStack(spacing: OrbitSpacing.sm) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(palette.danger)
                                .accessibilityHidden(true)
                            Text(err)
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.danger)
                            Spacer()
                        }
                        .padding(OrbitSpacing.md)
                        .background(palette.danger.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    VStack(spacing: 0) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(moveAgentId != nil ? OrbitL10n.tr("Workspace Title") : OrbitL10n.tr("Workspace Title (optional for worktrees)"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)
                            TextField(OrbitL10n.tr("e.g. iOS UI Parity & Release"), text: $title)
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgPrimary)
                                .frame(minHeight: 28)
                        }
                        .padding(OrbitSpacing.md)

                        if moveAgentId != nil {
                            OrbitHairline().padding(.leading, OrbitSpacing.md)

                            VStack(alignment: .leading, spacing: 6) {
                                Text(OrbitL10n.tr("Mission Goal (optional)"))
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.fgSecondary)
                                TextField(OrbitL10n.tr("Shared objective visible on BOARD.md"), text: $missionGoal, axis: .vertical)
                                    .lineLimit(2...4)
                                    .font(OrbitTypography.subhead(.regular))
                                    .foregroundStyle(palette.fgPrimary)
                            }
                            .padding(OrbitSpacing.md)
                        } else {
                            OrbitHairline().padding(.leading, OrbitSpacing.md)

                            VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                                Text(OrbitL10n.tr("Workspace Mode"))
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.fgSecondary)

                                Picker(OrbitL10n.tr("Isolation"), selection: $isolation) {
                                    Text(OrbitL10n.tr("Local")).tag(FfiWorkspaceIsolation.local)
                                    Text(OrbitL10n.tr("Git Worktree")).tag(FfiWorkspaceIsolation.worktree)
                                }
                                .pickerStyle(.segmented)
                                .disabled(!isGitRepo)
                                .onChange(of: isolation) { _ in
                                    OrbitHaptics.trigger(.selection)
                                }

                                if !isGitRepo {
                                    Text(OrbitL10n.tr("Git repository required to create an isolated worktree."))
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                }
                            }
                            .padding(OrbitSpacing.md)

                            if isolation == .worktree && isGitRepo {
                                OrbitHairline().padding(.leading, OrbitSpacing.md)

                                VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                                    Text(OrbitL10n.tr("Worktree Source"))
                                        .font(OrbitTypography.meta(.medium))
                                        .foregroundStyle(palette.fgSecondary)

                                    Picker(OrbitL10n.tr("Worktree Mode"), selection: $worktreeMode) {
                                        Text(OrbitL10n.tr("New Branch")).tag(FfiWorktreeCreateMode.branchOff)
                                        Text(OrbitL10n.tr("Branch")).tag(FfiWorktreeCreateMode.checkoutBranch)
                                        Text(OrbitL10n.tr("PR")).tag(FfiWorktreeCreateMode.checkoutPr)
                                    }
                                    .pickerStyle(.segmented)
                                    .onChange(of: worktreeMode) { _ in
                                        OrbitHaptics.trigger(.selection)
                                    }

                                    if worktreeMode == .checkoutPr {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(OrbitL10n.tr("Pull Request Number"))
                                                .font(OrbitTypography.meta(.medium))
                                                .foregroundStyle(palette.fgSecondary)
                                            TextField(OrbitL10n.tr("e.g. 142"), text: $prNumberInput)
                                                .font(OrbitTypography.code(.regular))
                                                .foregroundStyle(palette.fgPrimary)
                                                .keyboardType(.numberPad)
                                                .padding(.horizontal, 10)
                                                .frame(minHeight: OrbitSpacing.hitTarget)
                                                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        }
                                    } else {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(
                                                worktreeMode == .checkoutBranch
                                                    ? OrbitL10n.tr("Existing Branch Name")
                                                    : OrbitL10n.tr("Branch Name (optional)")
                                            )
                                            .font(OrbitTypography.meta(.medium))
                                            .foregroundStyle(palette.fgSecondary)
                                            TextField(OrbitL10n.tr("feat/my-branch"), text: $branchInput)
                                                .font(OrbitTypography.code(.regular))
                                                .foregroundStyle(palette.fgPrimary)
                                                .textInputAutocapitalization(.never)
                                                .autocorrectionDisabled()
                                                .padding(.horizontal, 10)
                                                .frame(minHeight: OrbitSpacing.hitTarget)
                                                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        }

                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(OrbitL10n.tr("Base Ref (optional)"))
                                                .font(OrbitTypography.meta(.medium))
                                                .foregroundStyle(palette.fgSecondary)
                                            TextField("main", text: $baseRefInput)
                                                .font(OrbitTypography.code(.regular))
                                                .foregroundStyle(palette.fgPrimary)
                                                .textInputAutocapitalization(.never)
                                                .autocorrectionDisabled()
                                                .padding(.horizontal, 10)
                                                .frame(minHeight: OrbitSpacing.hitTarget)
                                                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        }
                                    }
                                }
                                .padding(OrbitSpacing.md)
                            }
                        }
                    }
                    .orbitGroupedInsetCard(cornerRadius: 14)

                    HStack(spacing: 4) {
                        if let hostLabel = targetHostLabel {
                            Text(hostLabel)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("·")
                                .foregroundStyle(palette.fgFaint)
                                .accessibilityHidden(true)
                        }
                        Text("\(OrbitL10n.tr("Project")): \(projectName) (\(OrbitFormatters.compactPath(projectRoot)))")
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 4)

                    Button {
                        submitCreate()
                    } label: {
                        HStack(spacing: OrbitSpacing.xs) {
                            if isCreating {
                                OrbitSpinnerRingView(
                                    color: submitEnabled ? palette.onPrimary : palette.fgSecondary,
                                    size: 14
                                )
                            }
                            Text(
                                moveAgentId != nil
                                    ? OrbitL10n.tr("Create & Move Session")
                                    : OrbitL10n.tr("Create Workspace")
                            )
                            .font(OrbitTypography.subhead(.semibold))
                        }
                        .foregroundStyle(submitEnabled ? palette.onPrimary : palette.fgSecondary)
                        .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                        .background(
                            submitEnabled ? palette.primary : palette.elevated,
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(submitEnabled ? Color.clear : palette.hairline, lineWidth: 0.6)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!submitEnabled)
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, OrbitSpacing.md)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(palette.groupedCanvas.ignoresSafeArea())
            .navigationTitle(OrbitL10n.tr("New Workspace"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(OrbitL10n.tr("Cancel")) {
                        OrbitHaptics.trigger(.selection)
                        dismiss()
                    }
                    .foregroundStyle(palette.fgSecondary)
                    .disabled(isCreating)
                }
            }
            .onAppear {
                if !isGitRepo {
                    isolation = .local
                }
            }
            .onDisappear {
                createTask?.cancel()
                createTask = nil
            }
        }
        .interactiveDismissDisabled(isCreating)
    }

    private func submitCreate() {
        guard let targetHostId = effectiveHostId else {
            errorMessage = OrbitL10n.tr("No host connected")
            return
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)

        // Preserve existing create-and-move session flow when `moveAgentId != nil`
        if let moveId = moveAgentId {
            guard !cleanTitle.isEmpty else { return }
            store.createMissionWorkspace(
                sourceCwd: projectRoot,
                title: cleanTitle,
                missionGoal: missionGoal,
                useWorktree: false,
                moveAgentId: moveId,
                hostId: targetHostId
            )
            dismiss()
            return
        }

        guard let scope = store.captureHostScope(hostId: targetHostId) else {
            errorMessage = OrbitL10n.tr("No host connected")
            return
        }

        let effectiveIsolation: FfiWorkspaceIsolation = isGitRepo ? isolation : .local
        let effectiveMode: FfiWorktreeCreateMode = (effectiveIsolation == .worktree) ? worktreeMode : .branchOff
        let cleanBranch = branchInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBaseRef = baseRefInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let prNum = (effectiveIsolation == .worktree && effectiveMode == .checkoutPr) ? parsedPrNumber : nil

        isCreating = true
        errorMessage = nil

        createTask?.cancel()
        createTask = Task { @MainActor in
            defer { isCreating = false }
            let outcome = await store.createWorkspaceV2(
                hostId: scope.hostId,
                sourceCwd: projectRoot,
                title: cleanTitle.isEmpty ? nil : cleanTitle,
                isolation: effectiveIsolation,
                worktreeMode: effectiveMode,
                worktreeBranch: (effectiveIsolation == .worktree && !cleanBranch.isEmpty) ? cleanBranch : nil,
                baseRef: (effectiveIsolation == .worktree && !cleanBaseRef.isEmpty) ? cleanBaseRef : nil,
                prNumber: prNum
            )
            guard !Task.isCancelled, store.isScopeCurrent(scope) else { return }

            switch outcome {
            case .stale:
                return
            case let .failure(err):
                errorMessage = err
                OrbitHaptics.trigger(.warning)
            case .success:
                OrbitHaptics.trigger(.success)
                store.reloadHostDetail(scope.hostId)
                let label = cleanTitle.isEmpty ? projectName : cleanTitle
                store.showToast(OrbitL10n.fmt("Created workspace \"%@\"", label))
                dismiss()
            }
        }
    }
}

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
    @State private var targetHostId: String?

    init(store: OrbitIosStore, workspaceId: String, hostId: String? = nil) {
        self.store = store
        self.workspaceId = workspaceId
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self._targetHostId = State(initialValue: (explicit?.isEmpty == false) ? explicit : store.selectedHostId)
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

    private var hostDetail: FfiHostDetail? {
        guard let targetHostId else { return nil }
        return store.detail(forHostId: targetHostId)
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
            hostId: targetHostId ?? "",
            hostEpoch: store.hostSelectionEpoch,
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
                        .onChange(of: direction) { _ in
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
                        .onChange(of: mode) { _ in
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
                    if targetHostId == store.selectedHostId, let active = store.activeAgent,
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
            .onChange(of: store.hostSelectionEpoch) { _ in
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
        guard let targetHostId, let scope = store.captureHostScope(hostId: targetHostId), !isExecuting else { return }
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
        guard let targetHostId, let scope = store.captureHostScope(hostId: targetHostId), guards.canExecute else { return }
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
