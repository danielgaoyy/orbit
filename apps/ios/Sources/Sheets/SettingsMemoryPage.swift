import SwiftUI

// MARK: - Group 4 · 3. Project Memory

struct OrbitSettingsMemoryPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let rootEpoch: UInt64
    let focusKey: String?

    @Environment(\.orbitPalette) private var palette
    @State private var memories: [FfiProjectMemoryItem] = []
    @State private var selectedCwd: String = ""
    @State private var expandedIds: Set<String> = []
    @State private var busyIds: Set<String> = []
    @State private var mutationTasks: [String: Task<Void, Never>] = [:]
    @State private var confirmDeleteItem: FfiProjectMemoryItem? = nil
    @State private var isLoading = false
    @State private var errorMessage: String? = nil
    @State private var loadNonce: UInt64 = 0
    @State private var requestGeneration: UInt64 = 0
    @State private var loadedScope: OrbitExtensionRequestScope?

    private static let rowInsets = EdgeInsets(top: 12, leading: OrbitSpacing.lg, bottom: 12, trailing: OrbitSpacing.lg)

    private func resolveEffectiveCwd(in cwds: [String]) -> String {
        let clean = selectedCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty, cwds.contains(clean) {
            return clean
        }
        return cwds.first ?? ""
    }

    private func currentRequestScope() -> OrbitExtensionRequestScope {
        let cwds = orbitCollectHostProjectCwds(store: store, hostId: hostId)
        let cwd = resolveEffectiveCwd(in: cwds)
        return OrbitExtensionRequestScope(
            hostId: hostId,
            rootEpoch: rootEpoch,
            hostEpoch: store.hostSelectionEpoch,
            cwd: cwd.isEmpty ? nil : cwd
        )
    }

    var body: some View {
        let cwds = orbitCollectHostProjectCwds(store: store, hostId: hostId)
        let currentCwd = resolveEffectiveCwd(in: cwds)
        let scope = OrbitExtensionRequestScope(
            hostId: hostId,
            rootEpoch: rootEpoch,
            hostEpoch: store.hostSelectionEpoch,
            cwd: currentCwd.isEmpty ? nil : currentCwd
        )

        List {
            if !cwds.isEmpty {
                OrbitExtensionScopeControls(
                    title: OrbitL10n.tr("Project Workspace"),
                    cwds: cwds,
                    effectiveCwd: currentCwd,
                    includeProjectScope: nil,
                    showSingleCwd: true,
                    onSelectCwd: { selectedCwd = $0 }
                )
            }

            if let errorMessage, !errorMessage.isEmpty {
                Section {
                    OrbitSubpageErrorRow(message: errorMessage)
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            }

            if currentCwd.isEmpty {
                Section {
                    OrbitSubpageEmptyRow(
                        icon: "brain",
                        title: OrbitL10n.tr("No workspace directory selected"),
                        subtitle: OrbitL10n.tr("Open a project workspace on this host to view and confirm its cross-provider memories.")
                    )
                    .orbitSubpageRowSurface(palette, focusKey: "memory", activeFocusKey: focusKey, insets: Self.rowInsets)
                }
            } else if isLoading && memories.isEmpty {
                Section {
                    OrbitSubpageLoadingRow(message: OrbitL10n.tr("Loading project memory…"))
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            } else if memories.isEmpty && (errorMessage == nil || errorMessage?.isEmpty == true) {
                Section {
                    OrbitSubpageEmptyRow(
                        icon: "brain",
                        title: OrbitL10n.tr("No project memories yet"),
                        subtitle: OrbitL10n.tr("Durable conventions, architecture notes, and workflow decisions recorded by agents appear here.")
                    )
                    .orbitSubpageRowSurface(palette, focusKey: "memory", activeFocusKey: focusKey, insets: Self.rowInsets)
                }
            } else if !memories.isEmpty {
                Section {
                    ForEach(Array(memories.enumerated()), id: \.element.id) { idx, item in
                        memoryRow(item)
                            .orbitSubpageRowSurface(
                                palette,
                                focusKey: idx == 0 ? "memory" : nil,
                                activeFocusKey: focusKey,
                                insets: Self.rowInsets
                            )
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    OrbitHaptics.trigger(.warning)
                                    confirmDeleteItem = item
                                } label: {
                                    Label(OrbitL10n.tr("Delete"), systemImage: "trash")
                                }
                                .disabled(busyIds.contains(item.id))
                            }
                    }
                } header: {
                    OrbitSubpageSectionHeader(
                        title: OrbitL10n.fmt("%d Memories", memories.count)
                    )
                }
            }
        }
        .orbitSubpageListStyle(palette)
        .navigationTitle(OrbitL10n.tr("Project Memory"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await OrbitSettingsRefreshHelper.settle {
                await reloadMemories(showSpinnerIfEmpty: false, expectedScope: currentRequestScope())
            }
        }
        .task(id: scope) {
            if loadedScope != scope {
                let switchedHost = !scope.hasSameHostContext(as: loadedScope)
                cancelAllMutationTasks()
                requestGeneration &+= 1
                loadedScope = scope
                memories = []
                expandedIds = []
                busyIds = []
                confirmDeleteItem = nil
                errorMessage = nil
                if switchedHost {
                    selectedCwd = scope.cwd ?? ""
                }
            }
            await reloadMemories(showSpinnerIfEmpty: true, expectedScope: scope)
        }
        .onDisappear {
            cancelAllMutationTasks()
            requestGeneration &+= 1
            loadNonce &+= 1
            busyIds = []
            confirmDeleteItem = nil
            isLoading = false
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete memory?"),
            isPresented: Binding(
                get: { confirmDeleteItem != nil },
                set: { if !$0 { confirmDeleteItem = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let item = confirmDeleteItem {
                Button(OrbitL10n.fmt("Delete \"%@\"", item.title), role: .destructive) {
                    let target = item
                    confirmDeleteItem = nil
                    startDeleteMemory(target)
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                confirmDeleteItem = nil
            }
        }
    }

    private func memoryRow(_ item: FfiProjectMemoryItem) -> some View {
        let isExpanded = expandedIds.contains(item.id)
        let isBusy = busyIds.contains(item.id)
        return VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            Button {
                OrbitHaptics.trigger(.selection)
                if isExpanded {
                    expandedIds.remove(item.id)
                } else {
                    expandedIds.insert(item.id)
                }
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .top, spacing: 6) {
                        Text(item.title)
                            .font(OrbitTypography.subhead(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .multilineTextAlignment(.leading)

                        statusBadge(item.status)
                    }

                    HStack(spacing: 6) {
                        Text(categoryLabel(item.category))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.subtleFill, in: Capsule())

                        if let provider = item.sourceProvider, !provider.isEmpty {
                            Text(provider)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                        }
                    }

                    Text(item.content)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(isExpanded ? nil : 3)
                        .multilineTextAlignment(.leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityElement(children: .combine)
            .accessibilityValue(isExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))
            .accessibilityHint(isExpanded ? OrbitL10n.tr("Double tap to collapse") : OrbitL10n.tr("Double tap to expand"))

            HStack(spacing: OrbitSpacing.md) {
                if item.status != .confirmed {
                    Button {
                        startConfirmMemory(item)
                    } label: {
                        HStack(spacing: OrbitSpacing.xs) {
                            if isBusy {
                                OrbitSpinnerRingView(color: palette.direct, size: 12)
                                    .accessibilityHidden(true)
                            } else {
                                Image(systemName: "checkmark.circle")
                                    .font(OrbitTypography.iconMicro)
                                    .accessibilityHidden(true)
                            }
                            Text(OrbitL10n.tr("Confirm"))
                                .font(OrbitTypography.meta(.semibold))
                        }
                        .foregroundStyle(palette.direct)
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 6)
                        .frame(minHeight: 32)
                        .background(palette.direct.opacity(0.12), in: Capsule())
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(isBusy)
                    .accessibilityLabel(OrbitL10n.fmt("Confirm \"%@\"", item.title))
                }

                Spacer(minLength: 0)

                Button {
                    OrbitHaptics.trigger(.warning)
                    confirmDeleteItem = item
                } label: {
                    HStack(spacing: OrbitSpacing.xs) {
                        Image(systemName: "trash")
                            .font(OrbitTypography.iconMicro)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Delete"))
                            .font(OrbitTypography.meta(.semibold))
                    }
                    .foregroundStyle(palette.danger)
                    .padding(.horizontal, OrbitSpacing.md)
                    .padding(.vertical, 6)
                    .frame(minHeight: 32)
                    .background(palette.danger.opacity(0.10), in: Capsule())
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(isBusy)
                .accessibilityLabel(OrbitL10n.fmt("Delete \"%@\"", item.title))
            }
        }
    }

    private func statusBadge(_ status: FfiMemoryStatus) -> some View {
        let (label, tone): (String, Color) = {
            switch status {
            case .confirmed:
                return (OrbitL10n.tr("Confirmed"), palette.direct)
            case .hypothesis:
                return (OrbitL10n.tr("Hypothesis"), palette.warning)
            case .needsRevalidation:
                return (OrbitL10n.tr("Needs Review"), palette.danger)
            }
        }()
        return Text(label)
            .font(OrbitTypography.meta(.semibold))
            .foregroundStyle(tone)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tone.opacity(0.14), in: Capsule())
            .fixedSize()
    }

    private func categoryLabel(_ category: FfiMemoryCategory) -> String {
        switch category {
        case .architecture: return OrbitL10n.tr("Architecture")
        case .convention: return OrbitL10n.tr("Convention")
        case .debugging: return OrbitL10n.tr("Debugging")
        case .workflow: return OrbitL10n.tr("Workflow")
        case .decision: return OrbitL10n.tr("Decision")
        case .preference: return OrbitL10n.tr("Preference")
        }
    }

    @MainActor
    private func cancelAllMutationTasks() {
        for task in mutationTasks.values {
            task.cancel()
        }
        mutationTasks.removeAll()
    }

    @MainActor
    private func reloadMemories(showSpinnerIfEmpty: Bool, expectedScope: OrbitExtensionRequestScope) async {
        guard let cwd = expectedScope.cwd, !cwd.isEmpty else {
            memories = []
            isLoading = false
            return
        }
        loadNonce &+= 1
        let nonce = loadNonce
        let generation = requestGeneration
        if showSpinnerIfEmpty && memories.isEmpty {
            isLoading = true
        }
        defer {
            if loadNonce == nonce, requestGeneration == generation {
                isLoading = false
            }
        }
        errorMessage = nil
        let outcome = await store.fetchProjectMemories(
            hostId: expectedScope.hostId,
            cwd: cwd,
            limit: 100
        )
        guard !Task.isCancelled,
              loadNonce == nonce,
              requestGeneration == generation,
              loadedScope == expectedScope,
              currentRequestScope() == expectedScope else { return }
        switch outcome {
        case .success(let items):
            memories = items
        case .stale:
            break
        case .failure(let msg):
            errorMessage = msg
        }
    }

    @MainActor
    private func startConfirmMemory(_ item: FfiProjectMemoryItem) {
        let scope = currentRequestScope()
        guard loadedScope == scope, scope.cwd != nil, !busyIds.contains(item.id) else { return }
        mutationTasks[item.id] = Task { @MainActor in
            await confirmMemory(item, scope: scope)
        }
    }

    @MainActor
    private func confirmMemory(_ item: FfiProjectMemoryItem, scope: OrbitExtensionRequestScope) async {
        guard let cwd = scope.cwd, !cwd.isEmpty, !busyIds.contains(item.id) else { return }
        let generation = requestGeneration
        busyIds.insert(item.id)
        defer {
            if requestGeneration == generation {
                busyIds.remove(item.id)
                mutationTasks.removeValue(forKey: item.id)
            }
        }
        let outcome = await store.confirmProjectMemory(
            hostId: scope.hostId,
            cwd: cwd,
            memoryId: item.id
        )
        guard !Task.isCancelled,
              requestGeneration == generation,
              loadedScope == scope,
              currentRequestScope() == scope else { return }
        switch outcome {
        case .success(let updated):
            if let idx = memories.firstIndex(where: { $0.id == updated.id }) {
                memories[idx] = updated
            }
            OrbitHaptics.trigger(.success)
            store.showToast(OrbitL10n.tr("Memory confirmed"))
        case .stale:
            break
        case .failure(let msg):
            OrbitHaptics.trigger(.warning)
            store.showToast(msg, isWarning: true)
        }
    }

    @MainActor
    private func startDeleteMemory(_ item: FfiProjectMemoryItem) {
        let scope = currentRequestScope()
        guard loadedScope == scope, scope.cwd != nil, !busyIds.contains(item.id) else { return }
        mutationTasks[item.id] = Task { @MainActor in
            await deleteMemory(item, scope: scope)
        }
    }

    @MainActor
    private func deleteMemory(_ item: FfiProjectMemoryItem, scope: OrbitExtensionRequestScope) async {
        guard let cwd = scope.cwd, !cwd.isEmpty, !busyIds.contains(item.id) else { return }
        let generation = requestGeneration
        busyIds.insert(item.id)
        defer {
            if requestGeneration == generation {
                busyIds.remove(item.id)
                mutationTasks.removeValue(forKey: item.id)
            }
        }
        let outcome = await store.deleteProjectMemory(
            hostId: scope.hostId,
            cwd: cwd,
            memoryId: item.id
        )
        guard !Task.isCancelled,
              requestGeneration == generation,
              loadedScope == scope,
              currentRequestScope() == scope else { return }
        switch outcome {
        case .success:
            memories.removeAll(where: { $0.id == item.id })
            expandedIds.remove(item.id)
            OrbitHaptics.trigger(.action)
            store.showToast(OrbitL10n.tr("Memory deleted"))
        case .stale:
            break
        case .failure(let msg):
            OrbitHaptics.trigger(.warning)
            store.showToast(msg, isWarning: true)
        }
    }
}
