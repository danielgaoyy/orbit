import SwiftUI

/// Modal sheet for spawning a Mission Workspace Peer (`+ Peer`).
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

    private static func normalizedPeerMode(_ raw: FfiSessionMode) -> FfiSessionMode {
        let normalized = OrbitFormatters.normalizePermissionMode(raw)
        switch normalized {
        case .default, .acceptEdits, .fullAccess:
            return normalized
        case .auto:
            return .acceptEdits
        default:
            return .acceptEdits
        }
    }

    private var inheritedPeerMode: FfiSessionMode {
        let base = OrbitFormatters.normalizePermissionMode(store.activeAgent?.mode ?? store.selectedMode)
        if base != .plan {
            return Self.normalizedPeerMode(base)
        }
        return Self.normalizedPeerMode(store.defaultPermissionMode)
    }

    private var permissionModeBinding: Binding<FfiSessionMode> {
        Binding(
            get: { Self.normalizedPeerMode(mode) },
            set: { next in
                OrbitHaptics.trigger(.selection)
                mode = Self.normalizedPeerMode(next)
            }
        )
    }

    var body: some View {
        let isGitRepo = isWorkspaceGitRepo
        let providers = availableProviders
        let clampedProvider = providers.contains(provider) ? provider : (providers.first ?? .claudeCode)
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
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(providers, id: \.self) { prov in
                                        let selected = clampedProvider == prov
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
                                                    .fixedSize(horizontal: true, vertical: false)
                                            }
                                            .foregroundStyle(selected ? palette.fgPrimary : palette.fgSecondary)
                                            .padding(.horizontal, OrbitSpacing.md)
                                            .frame(minHeight: 34)
                                            .background(
                                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                    .fill(selected ? palette.activeRowFill : palette.subtleFill.opacity(0.6))
                                            )
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                    .strokeBorder(selected ? palette.primary.opacity(0.35) : Color.clear, lineWidth: 0.75)
                                            )
                                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityAddTraits(selected ? .isSelected : [])
                                    }
                                }
                                .padding(.vertical, 1)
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
                            provider: clampedProvider,
                            model: nil,
                            effort: nil,
                            mode: Self.normalizedPeerMode(mode),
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
                let providers = availableProviders
                provider = providers.contains(store.selectedProvider)
                    ? store.selectedProvider
                    : (providers.first ?? .claudeCode)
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
