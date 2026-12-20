import SwiftUI

struct OrbitSettingsPermissionsGuardianPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let rootEpoch: UInt64
    let focusKey: String?

    @Environment(\.orbitPalette) private var palette

    private struct Scope: Equatable {
        let hostId: String
        let rootEpoch: UInt64
        let hostEpoch: UInt64
        let projectCwd: String?
    }

    @State private var loadedHostId: String?
    @State private var selectedProjectCwd: String = ""
    @State private var guardianLoadError: String?
    @State private var loadGeneration: UInt64 = 0
    @State private var guardianSnapshot: GuardianConfigSnapshotView? = nil
    @State private var rules: [PermissionRuleRecord] = []
    @State private var loading: Bool = false
    @State private var savingGuardian: Bool = false
    @State private var saveGuardianTask: Task<Void, Never>? = nil
    @State private var deleteRuleTask: Task<Void, Never>? = nil
    @State private var errorText: String? = nil
    @State private var isAddRulePresented: Bool = false
    @State private var confirmDeleteRule: PermissionRuleRecord? = nil
    @State private var scopeNonce: UInt64 = 0

    private static let rowInsets = EdgeInsets(top: 10, leading: OrbitSpacing.lg, bottom: 10, trailing: OrbitSpacing.lg)

    private func resolveEffectiveProjectCwd(in cwds: [String]) -> String? {
        let clean = selectedProjectCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty, clean != "~", cwds.contains(clean) {
            return clean
        }
        if hostId == store.selectedHostId {
            let active = store.activeCwd.trimmingCharacters(in: .whitespacesAndNewlines)
            if !active.isEmpty, active != "~" {
                return active
            }
        }
        return cwds.first
    }

    private func currentScope(projectCwd: String?) -> Scope {
        Scope(hostId: hostId, rootEpoch: rootEpoch, hostEpoch: store.hostSelectionEpoch, projectCwd: projectCwd)
    }

    var body: some View {
        let hostCwds = orbitCollectHostProjectCwds(store: store, hostId: hostId)
        let activeProjectCwd = resolveEffectiveProjectCwd(in: hostCwds)
        let scope = currentScope(projectCwd: activeProjectCwd)

        List {
            if hostId.isEmpty {
                Section {
                    OrbitSubpageEmptyRow(
                        icon: "shield",
                        title: OrbitL10n.tr("No Host Selected"),
                        subtitle: OrbitL10n.tr("Pair or select a host to configure Guardian policy and rules.")
                    )
                    .orbitSubpageRowSurface(palette, focusKey: "permissions_guardian", activeFocusKey: focusKey, insets: Self.rowInsets)
                }
            } else {
                if let err = errorText, !err.isEmpty {
                    Section {
                        OrbitSubpageErrorRow(message: err)
                            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    }
                }

                // 1. Guardian Policy (NO duplicate Default Permission Mode — exclusively in General H-55!)
                if let error = guardianLoadError, !error.isEmpty {
                    Section {
                        OrbitSubpageErrorRow(message: error)
                            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    }
                }
                guardianSection

                // 2. Recent Guardian Audits
                if let audits = guardianSnapshot?.recentAudits, !audits.isEmpty {
                    recentAuditsSection(Array(audits.prefix(6)))
                }

                // 3. Saved Permission Rules
                permissionRulesSection(hostCwds: hostCwds, activeProjectCwd: activeProjectCwd)
            }
        }
        .orbitSubpageListStyle(palette)
        .refreshable {
            OrbitHaptics.trigger(.selection)
            await OrbitSettingsRefreshHelper.settle {
                await loadAll(projectCwd: activeProjectCwd)
            }
        }
        .navigationTitle(OrbitL10n.tr("Permissions & Guardian"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scope) {
            cancelMutationTasks()
            scopeNonce &+= 1
            savingGuardian = false
            loading = false
            if loadedHostId != hostId {
                loadedHostId = hostId
                selectedProjectCwd = activeProjectCwd ?? ""
                guardianSnapshot = (hostId == store.selectedHostId) ? store.guardianConfigSnapshot : nil
                rules = (hostId == store.selectedHostId) ? store.permissionRules : []
            }
            errorText = nil
            guardianLoadError = nil
            await loadAll(projectCwd: activeProjectCwd)
        }
        .onDisappear {
            cancelMutationTasks()
            scopeNonce &+= 1
            loadGeneration &+= 1
            savingGuardian = false
            loading = false
        }
        .sheet(isPresented: $isAddRulePresented) {
            let expectedHostId = hostId
            let expectedScopeNonce = scopeNonce
            OrbitAddPermissionRuleSheet(
                store: store,
                hostId: expectedHostId,
                initialProjectCwd: activeProjectCwd
            ) { saved in
                guard hostId == expectedHostId, scopeNonce == expectedScopeNonce else { return }
                if saved.scopeKind == .project,
                   let savedCwd = saved.projectCwd?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !savedCwd.isEmpty,
                   savedCwd != activeProjectCwd {
                    selectedProjectCwd = savedCwd
                    return
                }
                if let idx = rules.firstIndex(where: { $0.id == saved.id }) {
                    rules[idx] = saved
                } else {
                    rules.insert(saved, at: 0)
                }
                if expectedHostId == store.selectedHostId {
                    store.permissionRules = rules
                }
            }
            .environment(\.orbitPalette, palette)
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete permission rule?"),
            isPresented: Binding(
                get: { confirmDeleteRule != nil },
                set: { if !$0 { confirmDeleteRule = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let rule = confirmDeleteRule {
                Button(OrbitL10n.fmt("Delete \"%@\"", rule.pattern), role: .destructive) {
                    confirmDeleteRule = nil
                    deleteRule(ruleId: rule.id)
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) { confirmDeleteRule = nil }
        }
    }

    @MainActor
    private func cancelMutationTasks() {
        saveGuardianTask?.cancel()
        saveGuardianTask = nil
        deleteRuleTask?.cancel()
        deleteRuleTask = nil
    }

    private var guardianSection: some View {
        Section {
            if loading && guardianSnapshot == nil {
                OrbitSubpageLoadingRow()
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            } else if let cfg = guardianSnapshot?.config {
                Toggle(OrbitL10n.tr("Enable Guardian"), isOn: Binding(
                    get: { cfg.enabled },
                    set: { val in
                        var next = cfg
                        next.enabled = val
                        saveGuardian(next)
                    }
                ))
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgPrimary)
                .tint(palette.direct)
                .disabled(savingGuardian)
                .orbitSubpageRowSurface(palette, focusKey: "permissions_guardian", activeFocusKey: focusKey, insets: Self.rowInsets)

                if cfg.enabled {
                    let riskButtons = HStack(spacing: OrbitSpacing.sm) {
                        riskChip(label: OrbitL10n.tr("guardian.riskLow", defaultValue: "Low"), level: .low, current: cfg.autoApproveMaxRisk) {
                            var next = cfg
                            next.autoApproveMaxRisk = .low
                            saveGuardian(next)
                        }
                        riskChip(label: OrbitL10n.tr("guardian.riskMedium", defaultValue: "Medium"), level: .medium, current: cfg.autoApproveMaxRisk) {
                            var next = cfg
                            next.autoApproveMaxRisk = .medium
                            saveGuardian(next)
                        }
                    }

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: OrbitSpacing.sm) {
                            Text(OrbitL10n.tr("Max Auto-Approve Risk"))
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgPrimary)
                                .fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: OrbitSpacing.xs)
                            riskButtons
                        }

                        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                            Text(OrbitL10n.tr("Max Auto-Approve Risk"))
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgPrimary)
                            riskButtons
                        }
                    }
                    .orbitSubpageRowSurface(
                        palette,
                        insets: EdgeInsets(top: OrbitSpacing.xs, leading: OrbitSpacing.lg, bottom: OrbitSpacing.xs, trailing: OrbitSpacing.lg)
                    )

                    Toggle(OrbitL10n.tr("Auto-Approve Read-Only Tools"), isOn: Binding(
                        get: { cfg.allowReadOnlyTools },
                        set: { val in
                            var next = cfg
                            next.allowReadOnlyTools = val
                            saveGuardian(next)
                        }
                    ))
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .tint(palette.direct)
                    .disabled(savingGuardian)
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

                    Toggle(OrbitL10n.tr("Auto-Approve Workspace Tests"), isOn: Binding(
                        get: { cfg.allowWorkspaceTests },
                        set: { val in
                            var next = cfg
                            next.allowWorkspaceTests = val
                            saveGuardian(next)
                        }
                    ))
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .tint(palette.direct)
                    .disabled(savingGuardian)
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

                    Toggle(OrbitL10n.tr("LLM Tier-2 Classifier"), isOn: Binding(
                        get: { cfg.llmTier2Enabled },
                        set: { val in
                            var next = cfg
                            next.llmTier2Enabled = val
                            saveGuardian(next)
                        }
                    ))
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .tint(palette.direct)
                    .disabled(savingGuardian)
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            } else {
                OrbitSubpageEmptyRow(
                    icon: "shield",
                    title: OrbitL10n.tr("Guardian Unavailable"),
                    subtitle: OrbitL10n.tr("Pull down to reload Guardian policy from this host.")
                )
                .orbitSubpageRowSurface(palette, focusKey: "permissions_guardian", activeFocusKey: focusKey, insets: Self.rowInsets)
            }
        } header: {
            OrbitSubpageSectionHeader(title: OrbitL10n.tr("Guardian Policy"))
        }
    }

    private func riskChip(
        label: String,
        level: GuardianRiskLevel,
        current: GuardianRiskLevel,
        action: @escaping () -> Void
    ) -> some View {
        let selected = current == level
        return Button(action: action) {
            Text(label)
                .font(OrbitTypography.meta(selected ? .semibold : .medium))
                .foregroundStyle(selected ? palette.onPrimary : palette.fgSecondary)
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, 6)
                .frame(minHeight: 32)
                .background(selected ? palette.primary : palette.subtleFill, in: Capsule())
                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(savingGuardian)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func recentAuditsSection(_ audits: [GuardianAuditEntry]) -> some View {
        Section {
            ForEach(audits, id: \.id) { audit in
                let decision = audit.assessment.decision
                let color: Color = {
                    switch decision {
                    case .autoAllow: return palette.direct
                    case .autoDeny: return palette.danger
                    case .requireHuman: return palette.warning
                    }
                }()
                let label: String = {
                    switch decision {
                    case .autoAllow: return OrbitL10n.tr("Allow")
                    case .autoDeny: return OrbitL10n.tr("Deny")
                    case .requireHuman: return OrbitL10n.tr("Ask")
                    }
                }()
                HStack(spacing: OrbitSpacing.sm) {
                    Text(label)
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(color)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(color.opacity(0.14), in: Capsule())
                        .fixedSize()

                    VStack(alignment: .leading, spacing: 2) {
                        Text(audit.targetSummary.isEmpty ? audit.toolName : audit.targetSummary)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(audit.assessment.reason)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            }
        } header: {
            OrbitSubpageSectionHeader(title: OrbitL10n.tr("Recent Guardian Audits"))
        }
    }

    private func permissionRulesSection(hostCwds: [String], activeProjectCwd: String?) -> some View {
        Section {
            if !hostCwds.isEmpty {
                HStack(spacing: OrbitSpacing.sm) {
                    Text(OrbitL10n.tr("Project Filter"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgSecondary)
                    Spacer(minLength: OrbitSpacing.sm)
                    if hostCwds.count > 1, let selected = activeProjectCwd {
                        Picker(OrbitL10n.tr("Project Filter"), selection: Binding(
                            get: { selected },
                            set: { nextCwd in
                                OrbitHaptics.trigger(.selection)
                                selectedProjectCwd = nextCwd
                            }
                        )) {
                            ForEach(hostCwds, id: \.self) { cwd in
                                Text(orbitCompactPathLabel(cwd)).tag(cwd)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .tint(palette.primary)
                    } else if let onlyCwd = activeProjectCwd {
                        Text(orbitCompactPathLabel(onlyCwd))
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            }

            if rules.isEmpty && !loading {
                OrbitSubpageEmptyRow(
                    icon: "list.bullet.rectangle",
                    title: OrbitL10n.tr("No Permission Rules"),
                    subtitle: OrbitL10n.tr("Add allow or deny rules for shell commands, file paths, or MCP tools.")
                )
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            } else if !rules.isEmpty {
                ForEach(rules, id: \.id) { rule in
                    let isAllow = rule.decision == .allow
                    let color = isAllow ? palette.direct : palette.danger
                    let scopeLabel = rule.scopeKind == .project ? OrbitL10n.tr("Project") : OrbitL10n.tr("Host")
                    HStack(spacing: OrbitSpacing.sm) {
                        Text(isAllow ? OrbitL10n.tr("Allow") : OrbitL10n.tr("Deny"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(color)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(color.opacity(0.14), in: Capsule())
                            .fixedSize()

                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.pattern)
                                .font(OrbitTypography.code(.medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(2)
                            Text(OrbitL10n.fmt(
                                "%@ · %@ · %llu hits",
                                toolKindLabel(rule.toolKind),
                                scopeLabel,
                                rule.matchCount
                            ))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Button {
                            OrbitHaptics.trigger(.warning)
                            confirmDeleteRule = rule
                        } label: {
                            Image(systemName: "trash")
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.danger)
                                .frame(width: 32, height: 32)
                                .background(palette.subtleFill, in: Circle())
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(OrbitL10n.fmt("Delete \"%@\"", rule.pattern))
                    }
                    .orbitSubpageRowSurface(
                        palette,
                        insets: EdgeInsets(top: 8, leading: OrbitSpacing.lg, bottom: 8, trailing: OrbitSpacing.lg)
                    )
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            OrbitHaptics.trigger(.warning)
                            confirmDeleteRule = rule
                        } label: {
                            Label(OrbitL10n.tr("Delete"), systemImage: "trash")
                        }
                    }
                }
            }
        } header: {
            OrbitSubpageSectionHeader(
                title: OrbitL10n.tr("Permission Rules"),
                trailingTitle: OrbitL10n.tr("Add"),
                trailingSystemImage: "plus",
                trailingIsCapsule: true,
                trailingAccessibilityLabel: OrbitL10n.tr("Add Permission Rule"),
                trailingAction: {
                    OrbitHaptics.trigger(.selection)
                    isAddRulePresented = true
                }
            )
        }
    }

    private func toolKindLabel(_ kind: PermissionRuleToolKind) -> String {
        switch kind {
        case .shell: return OrbitL10n.tr("Shell")
        case .fileWrite: return OrbitL10n.tr("File Write")
        case .fileRead: return OrbitL10n.tr("File Read")
        case .mcpTool: return OrbitL10n.tr("MCP Tool")
        case .network: return OrbitL10n.tr("Network")
        case .any: return OrbitL10n.tr("Any")
        }
    }

    @MainActor
    private func loadAll(projectCwd: String?) async {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let capturedNonce = scopeNonce
        loadGeneration &+= 1
        let generation = loadGeneration
        loading = true
        errorText = nil
        guardianLoadError = nil
        let cleanCwd = projectCwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cwdParam: String? = (cleanCwd?.isEmpty == false && cleanCwd != "~") ? cleanCwd : nil

        let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
            let guardian = Result { try core.getGuardianConfig(hostId: hid) }
            let fetchedRules = Result { try core.listPermissionRules(hostId: hid, projectCwd: cwdParam) }
            return (guardian, fetchedRules)
        }
        guard scopeNonce == capturedNonce, loadGeneration == generation else { return }
        loading = false
        guard !Task.isCancelled else { return }
        switch outcome {
        case let .success((guardian, fetchedRules)):
            switch guardian {
            case let .success(snapshot):
                guardianSnapshot = snapshot
                if target == store.selectedHostId { store.guardianConfigSnapshot = snapshot }
            case let .failure(error):
                guardianLoadError = OrbitL10n.fmt("Could not load Guardian policy: %@", OrbitErrorFormatter.humanize(error))
            }
            switch fetchedRules {
            case let .success(confirmedRules):
                rules = confirmedRules
                if target == store.selectedHostId { store.permissionRules = confirmedRules }
            case let .failure(error):
                errorText = OrbitErrorFormatter.humanize(error)
            }
        case .stale:
            break
        case let .failure(error):
            guardianLoadError = OrbitL10n.fmt("Could not load Guardian policy: %@", error)
            errorText = error
        }
    }

    @MainActor
    private func saveGuardian(_ config: GuardianPolicyConfig) {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !savingGuardian else { return }
        let capturedNonce = scopeNonce
        savingGuardian = true
        errorText = nil
        OrbitHaptics.trigger(.selection)
        saveGuardianTask?.cancel()
        saveGuardianTask = Task { @MainActor in
            defer {
                if scopeNonce == capturedNonce {
                    savingGuardian = false
                    saveGuardianTask = nil
                }
            }
            let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
                try core.updateGuardianConfig(hostId: hid, config: config)
            }
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
            switch outcome {
            case let .success(snap):
                guardianSnapshot = snap
                if target == store.selectedHostId {
                    store.guardianConfigSnapshot = snap
                }
                OrbitHaptics.trigger(.success)
            case .stale:
                break
            case let .failure(msg):
                errorText = msg
                OrbitHaptics.trigger(.warning)
            }
        }
    }

    @MainActor
    private func deleteRule(ruleId: String) {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let capturedNonce = scopeNonce
        deleteRuleTask?.cancel()
        deleteRuleTask = Task { @MainActor in
            defer {
                if scopeNonce == capturedNonce {
                    deleteRuleTask = nil
                }
            }
            let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
                try core.deletePermissionRule(hostId: hid, ruleId: ruleId)
            }
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
            switch outcome {
            case .success:
                rules.removeAll { $0.id == ruleId }
                if target == store.selectedHostId {
                    store.permissionRules = rules
                }
                OrbitHaptics.trigger(.warning)
                store.showToast(OrbitL10n.tr("Rule removed"))
            case .stale:
                break
            case let .failure(msg):
                errorText = msg
                OrbitHaptics.trigger(.warning)
            }
        }
    }
}

private struct OrbitAddPermissionRuleSheet: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    var initialProjectCwd: String? = nil
    let onSaved: (PermissionRuleRecord) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    @State private var pattern = ""
    @State private var decision: PermissionRuleDecision = .allow
    @State private var toolKind: PermissionRuleToolKind = .shell
    @State private var scopeKind: PermissionRuleScopeKind = .host
    @State private var selectedProjectCwd = ""
    @State private var note = ""
    @State private var saving = false
    @State private var formError: String? = nil
    @State private var saveTask: Task<Void, Never>? = nil

    private static let rowInsets = EdgeInsets(top: 10, leading: OrbitSpacing.lg, bottom: 10, trailing: OrbitSpacing.lg)

    private func resolveProjectCwd(in cwds: [String]) -> String? {
        let clean = selectedProjectCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty, clean != "~", cwds.contains(clean) {
            return clean
        }
        if hostId == store.selectedHostId {
            let active = store.activeCwd.trimmingCharacters(in: .whitespacesAndNewlines)
            if !active.isEmpty, active != "~" {
                return active
            }
        }
        return cwds.first
    }

    private var patternKind: PermissionRulePatternKind {
        switch toolKind {
        case .shell: return .commandPrefix
        case .fileWrite, .fileRead: return .pathGlob
        case .mcpTool, .network, .any: return .toolName
        }
    }

    private var patternPlaceholder: String {
        switch toolKind {
        case .shell: return "cargo test"
        case .fileWrite, .fileRead: return "src/**/*.rs"
        case .mcpTool, .network, .any: return "orbit_*"
        }
    }

    var body: some View {
        let cwds = orbitCollectHostProjectCwds(store: store, hostId: hostId)
        let resolvedCwd = resolveProjectCwd(in: cwds)
        let canSubmitRule: Bool = {
            guard !saving, !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
            if scopeKind == .project {
                return resolvedCwd != nil
            }
            return true
        }()

        NavigationStack {
            List {
                if let err = formError, !err.isEmpty {
                    Section {
                        OrbitSubpageErrorRow(message: err)
                            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    }
                }

                Section {
                    HStack {
                        Text(OrbitL10n.tr("Decision"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer()
                        Picker(OrbitL10n.tr("Decision"), selection: $decision) {
                            Text(OrbitL10n.tr("Allow")).tag(PermissionRuleDecision.allow)
                            Text(OrbitL10n.tr("Deny")).tag(PermissionRuleDecision.deny)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 164)
                    }
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

                    HStack {
                        Text(OrbitL10n.tr("Tool"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer()
                        Picker(OrbitL10n.tr("Tool"), selection: $toolKind) {
                            Text(OrbitL10n.tr("Shell")).tag(PermissionRuleToolKind.shell)
                            Text(OrbitL10n.tr("File Write")).tag(PermissionRuleToolKind.fileWrite)
                            Text(OrbitL10n.tr("File Read")).tag(PermissionRuleToolKind.fileRead)
                            Text(OrbitL10n.tr("MCP Tool")).tag(PermissionRuleToolKind.mcpTool)
                            Text(OrbitL10n.tr("Network")).tag(PermissionRuleToolKind.network)
                            Text(OrbitL10n.tr("Any")).tag(PermissionRuleToolKind.any)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .tint(palette.fgPrimary)
                    }
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

                    HStack {
                        Text(OrbitL10n.tr("Scope"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer()
                        Picker(OrbitL10n.tr("Scope"), selection: $scopeKind) {
                            Text(OrbitL10n.tr("Host")).tag(PermissionRuleScopeKind.host)
                            Text(OrbitL10n.tr("Project")).tag(PermissionRuleScopeKind.project)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 164)
                    }
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

                    if scopeKind == .project {
                        if let projectCwd = resolvedCwd {
                            HStack(spacing: OrbitSpacing.sm) {
                                Text(OrbitL10n.tr("Project"))
                                    .font(OrbitTypography.subhead(.regular))
                                    .foregroundStyle(palette.fgPrimary)
                                Spacer(minLength: OrbitSpacing.sm)
                                if cwds.count > 1 {
                                    Picker(OrbitL10n.tr("Project"), selection: Binding(
                                        get: { projectCwd },
                                        set: { selectedProjectCwd = $0 }
                                    )) {
                                        ForEach(cwds, id: \.self) { cwd in
                                            Text(OrbitFormatters.shortPath(cwd)).tag(cwd)
                                        }
                                    }
                                    .labelsHidden()
                                    .pickerStyle(.menu)
                                    .tint(palette.primary)
                                } else {
                                    Text(OrbitFormatters.shortPath(projectCwd))
                                        .font(OrbitTypography.code(.regular))
                                        .foregroundStyle(palette.fgSecondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                        } else {
                            Text(OrbitL10n.tr("No project directory is available on this host. Switch scope to Host or open a workspace first."))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.warning)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                        }
                    }

                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        Text(OrbitL10n.tr("Pattern"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgSecondary)
                        TextField(patternPlaceholder, text: $pattern)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgPrimary)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .frame(minHeight: 30)
                    }
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        Text(OrbitL10n.tr("Note (Optional)"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgSecondary)
                        TextField(OrbitL10n.tr("Reason for this rule"), text: $note)
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                            .frame(minHeight: 30)
                    }
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            }
            .orbitSubpageListStyle(palette)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(OrbitL10n.tr("Add Permission Rule"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(OrbitL10n.tr("Cancel")) { dismiss() }
                        .foregroundStyle(palette.fgSecondary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Save")) { saveRule(resolvedProjectCwd: resolvedCwd) }
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.primary)
                        .disabled(!canSubmitRule)
                }
            }
            .onAppear {
                if selectedProjectCwd.isEmpty {
                    if let initial = initialProjectCwd, !initial.isEmpty, cwds.contains(initial) {
                        selectedProjectCwd = initial
                    } else if let fallback = resolvedCwd {
                        selectedProjectCwd = fallback
                    }
                }
            }
            .onDisappear {
                saveTask?.cancel()
                saveTask = nil
                saving = false
            }
        }
    }

    @MainActor
    private func saveRule(resolvedProjectCwd: String?) {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !saving else { return }
        let projectCwd: String?
        if scopeKind == .project {
            guard let resolved = resolvedProjectCwd, !resolved.isEmpty else {
                formError = OrbitL10n.tr("No project directory is available on this host. Switch scope to Host or open a workspace first.")
                OrbitHaptics.trigger(.warning)
                return
            }
            projectCwd = resolved
        } else {
            projectCwd = nil
        }
        saving = true
        formError = nil
        let cleanNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let input = UpsertPermissionRuleInput(
            id: nil,
            scopeKind: scopeKind,
            projectCwd: projectCwd,
            provider: nil,
            toolKind: toolKind,
            patternKind: patternKind,
            pattern: trimmed,
            decision: decision,
            source: .manual,
            note: cleanNote.isEmpty ? nil : cleanNote
        )
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
                try core.upsertPermissionRule(hostId: hid, rule: input)
            }
            guard !Task.isCancelled else { return }
            saving = false
            saveTask = nil
            switch outcome {
            case let .success(saved):
                OrbitHaptics.trigger(.success)
                onSaved(saved)
                store.showToast(OrbitL10n.tr("Rule saved"))
                dismiss()
            case .stale:
                formError = OrbitL10n.tr("Host unavailable before saving. Please verify and try again.")
                OrbitHaptics.trigger(.warning)
            case let .failure(msg):
                formError = msg
                OrbitHaptics.trigger(.warning)
            }
        }
    }
}
