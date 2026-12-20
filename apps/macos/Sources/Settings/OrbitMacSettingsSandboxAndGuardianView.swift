import AppKit
import Foundation
import SwiftUI

// MARK: - 5. OrbitMacSettingsSandboxAndGuardianView (Sandbox, Guardian Classifier & Permission Rules)

public struct OrbitMacSettingsSandboxAndGuardianView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    var highlightedSettingId: String? = nil
    var jumpNonce: UInt64 = 0
    var requestedSubTab: OrbitSettingsSubTabTarget? = nil

    private enum SubTab: String, CaseIterable, Identifiable {
        case sandbox
        case guardian
        case permissionRules

        var id: String { rawValue }
        var title: String {
            switch self {
            case .sandbox: return OrbitL10n.tr("Sandbox")
            case .guardian: return OrbitL10n.tr("Guardian")
            case .permissionRules: return OrbitL10n.tr("Permission Rules")
            }
        }
    }

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitSettingsIsVisible) private var isSettingsVisible
    private let l10n = OrbitLocalizationState.shared

    @State private var activeTab: SubTab = .sandbox
    @State private var isLoading: Bool = false
    @State private var isSaving: Bool = false
    @State private var errorMessage: String?

    // Sandbox State
    @State private var sandboxMode: FfiSandboxMode = .workspaceWrite
    @State private var sandboxAllowNetwork: Bool = false
    @State private var sandboxWritableRoots: [String] = []
    @State private var sandboxDeniedReadPaths: [String] = []
    @State private var sandboxAllowedDomains: [String] = []
    @State private var sandboxDeniedDomains: [String] = []
    @State private var newWritablePathDraft: String = ""
    @State private var newDeniedPathDraft: String = ""
    @State private var newAllowedDomainDraft: String = ""
    @State private var newDeniedDomainDraft: String = ""

    // Guardian State
    @State private var guardianConfig = GuardianPolicyConfig(
        enabled: true,
        autoApproveMaxRisk: .low,
        useAiClassifierForMedium: true,
        classifierTimeoutMs: 5000,
        allowReadOnlyTools: true,
        allowWorkspaceTests: true,
        blockedCommandPatterns: [],
        trustedCommandPrefixes: [],
        llmTier2Enabled: false,
        llmProvider: nil,
        llmModel: nil,
        llmTimeoutMs: 8000
    )
    @State private var guardianAudits: [GuardianAuditEntry] = []
    @State private var newTrustedPrefixDraft: String = ""
    @State private var newBlockedPatternDraft: String = ""

    // Permission Rules State
    @State private var rawPermissionRules: [PermissionRuleRecord] = []
    @State private var ruleSearchQuery: String = ""
    @State private var ruleFilterTab: OrbitPermissionRuleFilterTab = .all
    @State private var isAddRuleSheetPresented: Bool = false
    @State private var isRevokeAllAlwaysAllowConfirmOpen: Bool = false
    @State private var isResetSandboxConfirmOpen: Bool = false

    public init(
        store: OrbitMacAppStore,
        hostId: String?,
        highlightedSettingId: String? = nil,
        jumpNonce: UInt64 = 0,
        requestedSubTab: OrbitSettingsSubTabTarget? = nil
    ) {
        self.store = store
        self.hostId = hostId
        self.highlightedSettingId = highlightedSettingId
        self.jumpNonce = jumpNonce
        self.requestedSubTab = requestedSubTab
    }

    private var resolvedHostId: String? {
        OrbitSettingsHostScope.resolveHostId(explicit: hostId, store: store)
    }

    private func isCurrentHost(_ capturedHostId: String?) -> Bool {
        OrbitSettingsHostScope.isActiveHost(capturedHostId, resolvedHostId: resolvedHostId, store: store)
    }

    private var cachedSandboxPolicy: FfiSandboxPolicy? {
        store.sandboxPolicy(forHostId: resolvedHostId)
    }

    private var availableWorkspacePaths: [String] {
        OrbitSettingsHostScope.workspaceOptions(for: resolvedHostId, store: store)
    }

    public var body: some View {
        let _ = l10n.revision

        Group {
            if let hid = resolvedHostId {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Picker("", selection: $activeTab) {
                            ForEach(SubTab.allCases) { tab in
                                Text(tab.title).tag(tab)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 400)
                        Spacer()
                        if isLoading || isSaving {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(.bar)

                    OrbitMacHairline()

                    if let errorMessage {
                        OrbitSettingsFeedbackBanner(
                            message: errorMessage,
                            tone: .danger,
                            onRetry: { Task { @MainActor in await reloadAllFromHost(hostId: hid) } },
                            onDismiss: { self.errorMessage = nil }
                        )
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                    }

                    OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
                        Form {
                            switch activeTab {
                            case .sandbox:
                                sandboxSections(hostId: hid)
                            case .guardian:
                                guardianSections(hostId: hid)
                            case .permissionRules:
                                OrbitPermissionRulesSections(
                                    rawPermissionRules: rawPermissionRules,
                                    ruleSearchQuery: $ruleSearchQuery,
                                    ruleFilterTab: $ruleFilterTab,
                                    highlightedSettingId: highlightedSettingId,
                                    onAddRule: { isAddRuleSheetPresented = true },
                                    onRevokeAllAlwaysAllow: { isRevokeAllAlwaysAllowConfirmOpen = true },
                                    onDeleteRule: { ruleId in
                                        Task { @MainActor in await deletePermissionRule(hostId: hid, ruleId: ruleId) }
                                    }
                                )
                            }
                        }
                        .formStyle(.grouped)
                    }
                }
                .onAppear {
                    applyRequestedSubTabIfNeeded()
                    applySandboxPolicy(cachedSandboxPolicy)
                }
                .onChange(of: requestedSubTab) { _, _ in
                    applyRequestedSubTabIfNeeded()
                }
                .onChange(of: jumpNonce) { _, _ in
                    applyRequestedSubTabIfNeeded()
                }
                .onChange(of: cachedSandboxPolicy) { _, nextPolicy in
                    if !isSaving {
                        applySandboxPolicy(nextPolicy)
                    }
                }
                .task(id: "\(isSettingsVisible)::\(hid)") {
                    guard isSettingsVisible else { return }
                    await loadGuardianAndPermissionRules(hostId: hid)
                }
            } else {
                OrbitSettingsEmptyHostPlaceholder(
                    title: OrbitL10n.tr("No Host Selected"),
                    subtitle: OrbitL10n.tr("Connect a host to configure filesystem sandbox, Guardian classifier, and permission rules.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $isAddRuleSheetPresented) {
            if let hid = resolvedHostId {
                AddPermissionRuleSheet(workspaceOptions: availableWorkspacePaths) { input in
                    try await upsertPermissionRule(hostId: hid, input: input)
                    isAddRuleSheetPresented = false
                } onCancel: {
                    isAddRuleSheetPresented = false
                }
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Revoke All Always-Allow Rules?"),
            isPresented: $isRevokeAllAlwaysAllowConfirmOpen,
            titleVisibility: .visible
        ) {
            if let hid = resolvedHostId {
                Button(OrbitL10n.tr("Revoke All"), role: .destructive) {
                    Task { @MainActor in await revokeAllAlwaysAllowRules(hostId: hid) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        } message: {
            Text(OrbitL10n.tr("All session-granted Always-Allow rules on this host will be removed. Manual Allow/Deny rules remain untouched."))
        }
        .confirmationDialog(
            OrbitL10n.tr("Reset Sandbox Policy to Host Default?"),
            isPresented: $isResetSandboxConfirmOpen,
            titleVisibility: .visible
        ) {
            if let hid = resolvedHostId {
                Button(OrbitL10n.tr("Reset to Default"), role: .destructive) {
                    Task { @MainActor in await saveSandboxPolicy(hostId: hid, resetToDefault: true) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        } message: {
            Text(OrbitL10n.tr("Custom writable roots, denied read paths, and network domain allow/deny lists for this host will be cleared and restored to host defaults."))
        }
    }

    private func applyRequestedSubTabIfNeeded() {
        guard let requestedSubTab else { return }
        switch requestedSubTab {
        case .sandbox: activeTab = .sandbox
        case .guardian: activeTab = .guardian
        case .permissionRules: activeTab = .permissionRules
        default: break
        }
    }

    private func applySandboxPolicy(_ policy: FfiSandboxPolicy?) {
        guard let policy else {
            sandboxMode = .workspaceWrite
            sandboxAllowNetwork = false
            sandboxWritableRoots = []
            sandboxDeniedReadPaths = []
            sandboxAllowedDomains = []
            sandboxDeniedDomains = []
            return
        }
        sandboxMode = policy.mode
        sandboxAllowNetwork = policy.allowNetwork
        sandboxWritableRoots = policy.writableRoots
        sandboxDeniedReadPaths = policy.deniedReadPaths
        sandboxAllowedDomains = policy.allowedDomains
        sandboxDeniedDomains = policy.deniedDomains
    }

    // MARK: Tab 1 — Filesystem Sandbox (Strictly Guards Local Finder Browse)

    @ViewBuilder
    private func sandboxSections(hostId: String) -> some View {
        let isLocalHost = store.isHostLocal(hostId)

        Section {
            Picker(OrbitL10n.tr("Sandbox Isolation Mode"), selection: $sandboxMode) {
                Text(OrbitL10n.tr("Off")).tag(FfiSandboxMode.off)
                Text(OrbitL10n.tr("Workspace Write")).tag(FfiSandboxMode.workspaceWrite)
                Text(OrbitL10n.tr("Strict Read-Only")).tag(FfiSandboxMode.strictReadOnly)
            }
            .pickerStyle(.segmented)

            Toggle(OrbitL10n.tr("Allow Outbound Network Access"), isOn: $sandboxAllowNetwork)

            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(palette.direct)
                    .padding(.top, 1)
                Text(OrbitL10n.tr("Host credential directories (~/.ssh, ~/.aws, ~/.gnupg, ~/.kube, ~/.orbit/pairing-secret) are always protected when sandboxing is active."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text(OrbitL10n.tr("OS Sandbox Policy"))
        }
        .orbitSettingsScrollAnchor("securityOps.sandboxModeTitle", highlightedId: highlightedSettingId)

        Section {
            ForEach(sandboxWritableRoots, id: \.self) { path in
                HStack {
                    Text(path)
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button(role: .destructive) {
                        sandboxWritableRoots.removeAll { $0 == path }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.danger)
                }
            }
            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("/path/to/writable/directory"), text: $newWritablePathDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        appendUniqueEntry(&sandboxWritableRoots, draft: &newWritablePathDraft)
                    }
                Button(OrbitL10n.tr("Add")) {
                    appendUniqueEntry(&sandboxWritableRoots, draft: &newWritablePathDraft)
                }
                .controlSize(.small)
                .disabled(newWritablePathDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if isLocalHost {
                    Button(OrbitL10n.tr("Browse…")) {
                        let capturedHostId = hostId
                        Task { @MainActor in
                            if let chosen = await OrbitSettingsFilePanel.chooseOpenPath(
                                canChooseDirectories: true,
                                canChooseFiles: false
                            ), isCurrentHost(capturedHostId), !sandboxWritableRoots.contains(chosen) {
                                sandboxWritableRoots.append(chosen)
                            }
                        }
                    }
                    .controlSize(.small)
                }
            }
        } header: {
            Text(OrbitL10n.tr("Additional Writable Paths"))
        }

        Section {
            ForEach(sandboxDeniedReadPaths, id: \.self) { path in
                HStack {
                    Text(path)
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button(role: .destructive) {
                        sandboxDeniedReadPaths.removeAll { $0 == path }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.danger)
                }
            }
            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("~/.secrets or /path/to/deny"), text: $newDeniedPathDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        appendUniqueEntry(&sandboxDeniedReadPaths, draft: &newDeniedPathDraft)
                    }
                Button(OrbitL10n.tr("Add")) {
                    appendUniqueEntry(&sandboxDeniedReadPaths, draft: &newDeniedPathDraft)
                }
                .controlSize(.small)
                .disabled(newDeniedPathDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if isLocalHost {
                    Button(OrbitL10n.tr("Browse…")) {
                        let capturedHostId = hostId
                        Task { @MainActor in
                            if let chosen = await OrbitSettingsFilePanel.chooseOpenPath(
                                canChooseDirectories: true,
                                canChooseFiles: true
                            ), isCurrentHost(capturedHostId), !sandboxDeniedReadPaths.contains(chosen) {
                                sandboxDeniedReadPaths.append(chosen)
                            }
                        }
                    }
                    .controlSize(.small)
                }
            }
        } header: {
            Text(OrbitL10n.tr("Denied Read Paths"))
        }

        Section {
            Text(OrbitL10n.tr("Allowed Domains"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.fgSecondary)
            ForEach(sandboxAllowedDomains, id: \.self) { domain in
                HStack {
                    Text(domain).font(.system(size: 12, design: .monospaced))
                    Spacer()
                    Button(role: .destructive) {
                        sandboxAllowedDomains.removeAll { $0 == domain }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.danger)
                }
            }
            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("Allowlisted domain (e.g. api.github.com)"), text: $newAllowedDomainDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        appendUniqueEntry(&sandboxAllowedDomains, draft: &newAllowedDomainDraft)
                    }
                Button(OrbitL10n.tr("Add")) {
                    appendUniqueEntry(&sandboxAllowedDomains, draft: &newAllowedDomainDraft)
                }
                .controlSize(.small)
                .disabled(newAllowedDomainDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            OrbitMacHairline()

            Text(OrbitL10n.tr("Denied Domains"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.fgSecondary)
            ForEach(sandboxDeniedDomains, id: \.self) { domain in
                HStack {
                    Text(domain).font(.system(size: 12, design: .monospaced))
                    Spacer()
                    Button(role: .destructive) {
                        sandboxDeniedDomains.removeAll { $0 == domain }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.danger)
                }
            }
            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("Blocked domain (e.g. pastebin.com)"), text: $newDeniedDomainDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        appendUniqueEntry(&sandboxDeniedDomains, draft: &newDeniedDomainDraft)
                    }
                Button(OrbitL10n.tr("Add")) {
                    appendUniqueEntry(&sandboxDeniedDomains, draft: &newDeniedDomainDraft)
                }
                .controlSize(.small)
                .disabled(newDeniedDomainDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            HStack {
                Button(OrbitL10n.tr("Reset to Host Default"), role: .destructive) {
                    isResetSandboxConfirmOpen = true
                }
                .disabled(isSaving)
                Spacer()
                Button(OrbitL10n.tr("Save Sandbox Policy")) {
                    Task { @MainActor in await saveSandboxPolicy(hostId: hostId, resetToDefault: false) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSaving)
            }
        } header: {
            Text(OrbitL10n.tr("Network Allowlist, Denylist & Persistence"))
        }
    }

    // MARK: Tab 2 — Guardian Safety Classifier & Live Decisions

    @ViewBuilder
    private func guardianSections(hostId: String) -> some View {
        Section {
            Toggle(OrbitL10n.tr("Enable Guardian Auto-Approval Classifier"), isOn: $guardianConfig.enabled)
                .orbitSettingsScrollAnchor("guardian.enableTitle", highlightedId: highlightedSettingId)

            Picker(OrbitL10n.tr("Auto-Approve Up To Risk Level"), selection: $guardianConfig.autoApproveMaxRisk) {
                Text(OrbitL10n.tr("Low Risk Only")).tag(GuardianRiskLevel.low)
                Text(OrbitL10n.tr("Medium Risk (with Tier-2)")).tag(GuardianRiskLevel.medium)
            }
            .orbitSettingsScrollAnchor("guardian.thresholdTitle", highlightedId: highlightedSettingId)

            Toggle(OrbitL10n.tr("Auto-Approve Read-Only Tools"), isOn: $guardianConfig.allowReadOnlyTools)
                .orbitSettingsScrollAnchor("guardian.readOnlyTitle", highlightedId: highlightedSettingId)
            Toggle(OrbitL10n.tr("Auto-Approve Workspace Tests"), isOn: $guardianConfig.allowWorkspaceTests)
                .orbitSettingsScrollAnchor("guardian.workspaceTestsTitle", highlightedId: highlightedSettingId)
        } header: {
            Text(OrbitL10n.tr("Guardian Safety Policy"))
        }
        .orbitSettingsScrollAnchor("guardian.groupPolicy", highlightedId: highlightedSettingId)

        Section {
            Toggle(OrbitL10n.tr("Enable Tier-2 AI Risk Classifier for Medium Risk"), isOn: $guardianConfig.useAiClassifierForMedium)
                .orbitSettingsScrollAnchor("guardian.tier2Title", highlightedId: highlightedSettingId)
            Toggle(OrbitL10n.tr("Use LLM Second-Opinion Classifier"), isOn: $guardianConfig.llmTier2Enabled)
            if guardianConfig.llmTier2Enabled {
                Picker(OrbitL10n.tr("Classifier Provider"), selection: $guardianConfig.llmProvider) {
                    Text(OrbitL10n.tr("Auto")).tag(ProviderKind?.none)
                    ForEach(OrbitSettingsProviderCatalog.allSelectableProviders) { opt in
                        Text(opt.label).tag(Optional(opt.protocolKind))
                    }
                }
                TextField(
                    OrbitL10n.tr("Classifier Model (optional)"),
                    text: Binding(
                        get: { guardianConfig.llmModel ?? "" },
                        set: { guardianConfig.llmModel = $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
                    )
                )
                Picker(OrbitL10n.tr("LLM Timeout"), selection: $guardianConfig.llmTimeoutMs) {
                    Text("4s").tag(UInt64(4_000))
                    Text("8s").tag(UInt64(8_000))
                    Text("12s").tag(UInt64(12_000))
                    Text("20s").tag(UInt64(20_000))
                }
            }
        } header: {
            Text(OrbitL10n.tr("Tier-2 Classifier Settings"))
        }

        Section {
            ForEach(guardianConfig.trustedCommandPrefixes, id: \.self) { prefix in
                HStack {
                    Text(prefix).font(.system(size: 12, design: .monospaced))
                    Spacer()
                    Button(role: .destructive) {
                        guardianConfig.trustedCommandPrefixes.removeAll { $0 == prefix }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.danger)
                }
            }
            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("Trusted command prefix (e.g. cargo test)"), text: $newTrustedPrefixDraft)
                    .textFieldStyle(.roundedBorder)
                Button(OrbitL10n.tr("Add")) {
                    appendUniqueEntry(&guardianConfig.trustedCommandPrefixes, draft: &newTrustedPrefixDraft)
                }
                .controlSize(.small)
                .disabled(newTrustedPrefixDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            OrbitMacHairline()

            ForEach(guardianConfig.blockedCommandPatterns, id: \.self) { pattern in
                HStack {
                    Text(pattern).font(.system(size: 12, design: .monospaced))
                    Spacer()
                    Button(role: .destructive) {
                        guardianConfig.blockedCommandPatterns.removeAll { $0 == pattern }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.danger)
                }
            }
            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("Blocked command pattern (e.g. rm -rf /)"), text: $newBlockedPatternDraft)
                    .textFieldStyle(.roundedBorder)
                Button(OrbitL10n.tr("Add")) {
                    appendUniqueEntry(&guardianConfig.blockedCommandPatterns, draft: &newBlockedPatternDraft)
                }
                .controlSize(.small)
                .disabled(newBlockedPatternDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Save Guardian Config")) {
                    Task { @MainActor in await saveGuardianConfig(hostId: hostId) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSaving)
            }
        } header: {
            Text(OrbitL10n.tr("Trusted Prefixes & Blocked Patterns"))
        }
        .orbitSettingsScrollAnchor("guardian.groupCustomRules", highlightedId: highlightedSettingId)

        Section {
            if guardianAudits.isEmpty {
                Text(OrbitL10n.tr("No recent Guardian safety decisions recorded on this host."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(guardianAudits, id: \.id) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            OrbitSettingsStatusBadge(
                                text: OrbitGuardianFormatting.decisionLabel(entry.assessment.decision),
                                tone: OrbitGuardianFormatting.decisionTone(entry.assessment.decision)
                            )
                            OrbitSettingsStatusBadge(
                                text: OrbitGuardianFormatting.riskLabel(entry.assessment.riskLevel),
                                tone: OrbitGuardianFormatting.riskTone(entry.assessment.riskLevel)
                            )
                            OrbitSettingsStatusBadge(text: entry.assessment.classifierTier)
                            Text(entry.toolName)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            Spacer()
                            Text("\(entry.assessment.latencyMs)ms · \(OrbitSettingsFormatters.formatRelativeMs(entry.decidedAtMs))")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        if !entry.targetSummary.isEmpty {
                            Text(entry.targetSummary)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(2)
                        }
                        if !entry.assessment.reason.isEmpty {
                            Text(entry.assessment.reason)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
        } header: {
            Text(OrbitL10n.fmt("Recent Guardian Decisions (%d)", guardianAudits.count))
        }
        .orbitSettingsScrollAnchor("guardian.groupRecentDecisions", highlightedId: highlightedSettingId)
    }

    // MARK: Helpers & RPCs

    private func appendUniqueEntry(_ array: inout [String], draft: inout String) {
        let trimmedCheck = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCheck.isEmpty else { return }
        let cleaned = draft.trimmingCharacters(in: .newlines)
        if !array.contains(cleaned) {
            array.append(cleaned)
        }
        draft = ""
    }

    private func reloadAllFromHost(hostId: String) async {
        let capturedHostId = hostId
        await store.refreshSettingsAndAutomations(for: .sandbox, hostId: capturedHostId)
        guard isCurrentHost(capturedHostId) else { return }
        applySandboxPolicy(store.sandboxPolicy(forHostId: capturedHostId))
        await loadGuardianAndPermissionRules(hostId: capturedHostId)
    }

    private func loadGuardianAndPermissionRules(hostId: String) async {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        isLoading = true
        errorMessage = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isLoading = false
            }
        }

        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                do {
                    let snap = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try core.getGuardianConfig(hostId: capturedHostId)
                    }
                    guard self.isCurrentHost(capturedHostId) else { return }
                    self.guardianConfig = snap.config
                    self.guardianAudits = snap.recentAudits
                } catch {
                    guard self.isCurrentHost(capturedHostId) else { return }
                    self.errorMessage = error.localizedDescription
                }
            }
            group.addTask { @MainActor in
                do {
                    let rules = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try core.listPermissionRules(hostId: capturedHostId, projectCwd: nil)
                    }
                    guard self.isCurrentHost(capturedHostId) else { return }
                    self.rawPermissionRules = rules
                } catch {
                    guard self.isCurrentHost(capturedHostId) else { return }
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func saveSandboxPolicy(hostId: String, resetToDefault: Bool) async {
        let capturedHostId = hostId
        guard let core = store.session?.core, let desktop = store.session?.desktop else { return }
        isSaving = true
        errorMessage = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isSaving = false
            }
        }
        do {
            let payloadJson: String?
            if resetToDefault {
                payloadJson = nil
            } else {
                let modeSlug: String = {
                    switch sandboxMode {
                    case .off: return "off"
                    case .workspaceWrite: return "workspace_write"
                    case .strictReadOnly: return "strict_read_only"
                    }
                }()
                let wire = WireSandboxPolicy(
                    mode: modeSlug,
                    writable_roots: sandboxWritableRoots,
                    denied_read_paths: sandboxDeniedReadPaths,
                    allow_network: sandboxAllowNetwork,
                    allowed_domains: sandboxAllowedDomains,
                    denied_domains: sandboxDeniedDomains
                )
                let encoded = try JSONEncoder().encode(wire)
                payloadJson = String(data: encoded, encoding: .utf8)
            }
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.updateSandboxConfigJson(hostId: capturedHostId, sandboxPolicyJson: payloadJson)
            }
            let refreshed = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.getSandboxConfig(hostId: capturedHostId)
            }
            store.sandboxPolicyByHost[capturedHostId] = refreshed
            guard isCurrentHost(capturedHostId) else { return }
            applySandboxPolicy(refreshed)
            store.showToast(OrbitL10n.tr("Updated Sandbox policy"), style: .success)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func saveGuardianConfig(hostId: String) async {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        isSaving = true
        errorMessage = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isSaving = false
            }
        }
        let config = guardianConfig
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateGuardianConfig(hostId: capturedHostId, config: config)
            }
            guard isCurrentHost(capturedHostId) else { return }
            guardianConfig = updated.config
            guardianAudits = updated.recentAudits
            store.showToast(OrbitL10n.tr("Updated Guardian policy"), style: .success)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func upsertPermissionRule(hostId: String, input: UpsertPermissionRuleInput) async throws {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        isSaving = true
        defer {
            if isCurrentHost(capturedHostId) {
                isSaving = false
            }
        }
        _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
            try core.upsertPermissionRule(hostId: capturedHostId, rule: input)
        }
        let refreshed = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
            try core.listPermissionRules(hostId: capturedHostId, projectCwd: nil)
        }
        guard isCurrentHost(capturedHostId) else { return }
        rawPermissionRules = refreshed
        store.showToast(OrbitL10n.tr("Saved permission rule"), style: .success)
    }

    private func deletePermissionRule(hostId: String, ruleId: String) async {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        isSaving = true
        errorMessage = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isSaving = false
            }
        }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.deletePermissionRule(hostId: capturedHostId, ruleId: ruleId)
            }
            guard isCurrentHost(capturedHostId) else { return }
            rawPermissionRules.removeAll { $0.id == ruleId }
            store.showToast(OrbitL10n.tr("Deleted permission rule"), style: .info)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func revokeAllAlwaysAllowRules(hostId: String) async {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        let idsToDelete = rawPermissionRules
            .filter { $0.source == .alwaysAllowGrant }
            .map(\.id)
        guard !idsToDelete.isEmpty else { return }
        isSaving = true
        errorMessage = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isSaving = false
            }
        }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                for id in idsToDelete {
                    _ = try core.deletePermissionRule(hostId: capturedHostId, ruleId: id)
                }
            }
            guard isCurrentHost(capturedHostId) else { return }
            rawPermissionRules.removeAll { idsToDelete.contains($0.id) }
            store.showToast(OrbitL10n.fmt("Revoked %d Always-Allow rule(s)", idsToDelete.count), style: .info)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}
