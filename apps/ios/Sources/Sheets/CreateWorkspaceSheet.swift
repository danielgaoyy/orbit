import SwiftUI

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
                                .onChange(of: isolation) {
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
                                    .onChange(of: worktreeMode) {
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
