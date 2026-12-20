import SwiftUI

// MARK: - ACP Registry Section & Custom ACP Editor Sheet

extension OrbitSettingsAgentsModelsPage {
    var acpRegistrySection: some View {
        Section {
            if hostId.isEmpty {
                OrbitSubpageEmptyRow(
                    icon: "cpu",
                    title: OrbitL10n.tr("No Host Selected"),
                    subtitle: OrbitL10n.tr("Pair or select a host to manage ACP agents.")
                )
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            } else if loadingRegistry && acpAgents.isEmpty {
                OrbitSubpageLoadingRow()
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            } else if acpAgents.isEmpty {
                OrbitSubpageEmptyRow(
                    icon: "terminal",
                    title: OrbitL10n.tr("No ACP Agents"),
                    subtitle: OrbitL10n.tr("Pull down to refresh the registry or add a custom ACP agent.")
                )
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            } else {
                ForEach(acpAgents, id: \.spec.id) { item in
                    acpAgentRow(item)
                        .orbitSubpageRowSurface(
                            palette,
                            insets: EdgeInsets(top: 8, leading: OrbitSpacing.lg, bottom: 8, trailing: OrbitSpacing.lg)
                        )
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if item.spec.source == .custom {
                                Button(role: .destructive) {
                                    OrbitHaptics.trigger(.warning)
                                    confirmDeleteAcp = item
                                } label: {
                                    Label(OrbitL10n.tr("Delete"), systemImage: "trash")
                                }
                            }
                        }
                }
            }
        } header: {
            OrbitSubpageSectionHeader(
                title: OrbitL10n.tr("ACP Registry"),
                trailingTitle: hostId.isEmpty ? nil : OrbitL10n.tr("Add"),
                trailingSystemImage: hostId.isEmpty ? nil : "plus",
                trailingIsCapsule: true,
                trailingAccessibilityLabel: hostId.isEmpty ? nil : OrbitL10n.tr("Add Custom ACP Agent"),
                trailingAction: hostId.isEmpty ? nil : {
                    OrbitHaptics.trigger(.selection)
                    isAddCustomAcpPresented = true
                }
            )
        }
    }

    private func acpAgentRow(_ item: FfiAcpAgentAvailability) -> some View {
        let cmdLine = ([item.spec.command] + item.spec.args).joined(separator: " ")
        let acpHarnessId = "acp:\(item.spec.id)"
        let acpHarness = cliHarnesses.first(where: { $0.harnessId == acpHarnessId })
        let rowUpdating = updatingAllClis || updatingHarnessId == acpHarnessId
        return HStack(spacing: OrbitSpacing.sm) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.spec.name)
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    Text(item.installed ? OrbitL10n.tr("Installed") : OrbitL10n.tr("Not Installed"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(item.installed ? palette.direct : palette.fgMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            (item.installed ? palette.direct : palette.fgMuted).opacity(0.12),
                            in: Capsule()
                        )
                        .fixedSize()
                }
                Text(cmdLine)
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: OrbitSpacing.sm) {
                if let h = acpHarness, h.installed, h.canUpdate {
                    Button {
                        runUpdateHarnesses(harnessIds: [h.harnessId], includeAcp: true)
                    } label: {
                        Group {
                            if rowUpdating {
                                OrbitSpinnerRingView(color: palette.primary, size: 12)
                                    .frame(minWidth: 48, minHeight: 32)
                            } else {
                                Text(OrbitL10n.tr("Update"))
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(palette.primary)
                                    .padding(.horizontal, OrbitSpacing.sm)
                                    .padding(.vertical, 6)
                                    .frame(minHeight: 32)
                                    .background(palette.subtleFill, in: Capsule())
                            }
                        }
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(updatingAllClis || updatingHarnessId != nil)
                    .accessibilityLabel(OrbitL10n.fmt("Update %@", item.spec.name))
                }

                Button {
                    testAcpAgent(agentId: item.spec.id)
                } label: {
                    Group {
                        if testingAgentId == item.spec.id {
                            OrbitSpinnerRingView(color: palette.primary, size: 12)
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: 32)
                        } else {
                            Text(OrbitL10n.tr("Test"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.primary)
                                .padding(.horizontal, OrbitSpacing.md)
                                .padding(.vertical, 6)
                                .frame(minHeight: 32)
                                .background(palette.subtleFill, in: Capsule())
                        }
                    }
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(testingAgentId != nil)
                .accessibilityLabel(OrbitL10n.fmt("Test %@", item.spec.name))

                if item.spec.source == .custom {
                    Button {
                        OrbitHaptics.trigger(.warning)
                        confirmDeleteAcp = item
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
                    .accessibilityLabel(OrbitL10n.fmt("Delete %@", item.spec.name))
                }
            }
        }
    }

    @MainActor
    func testAcpAgent(agentId: String) {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, testingAgentId == nil else { return }
        let capturedNonce = scopeNonce
        testingAgentId = agentId
        OrbitHaptics.trigger(.action)
        testAcpTask?.cancel()
        testAcpTask = Task { @MainActor in
            defer {
                if scopeNonce == capturedNonce {
                    testingAgentId = nil
                    testAcpTask = nil
                }
            }
            let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
                try core.testAcpAgent(hostId: hid, agentId: agentId, cwd: nil)
            }
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
            switch outcome {
            case let .success(probe):
                if probe.ok {
                    OrbitHaptics.trigger(.success)
                    store.showToast(OrbitL10n.fmt("%@ ready · %dms", probe.agentId, Int(clamping: probe.latencyMs)))
                } else {
                    OrbitHaptics.trigger(.warning)
                    let detail = probe.error?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let msg = detail.isEmpty
                        ? OrbitL10n.fmt("%@ test failed", probe.agentId)
                        : OrbitL10n.fmt("%@ failed: %@", probe.agentId, detail)
                    store.showToast(msg, isWarning: true)
                }
            case .stale:
                break
            case let .failure(msg):
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
            }
        }
    }

    @MainActor
    func deleteCustomAcp(agentId: String) {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let capturedNonce = scopeNonce
        deleteAcpTask?.cancel()
        deleteAcpTask = Task { @MainActor in
            defer {
                if scopeNonce == capturedNonce {
                    deleteAcpTask = nil
                }
            }
            let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
                try core.deleteCustomAcpAgent(hostId: hid, agentId: agentId)
            }
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
            switch outcome {
            case let .success(updated):
                acpAgents = updated
                OrbitHaptics.trigger(.warning)
                store.showToast(OrbitL10n.tr("ACP agent removed"))
            case .stale:
                break
            case let .failure(msg):
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
            }
        }
    }
}

struct OrbitAddCustomAcpSheet: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let onSaved: ([FfiAcpAgentAvailability]) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    @State private var agentId = ""
    @State private var name = ""
    @State private var command = ""
    @State private var argsText = ""
    @State private var saving = false
    @State private var formError: String? = nil
    @State private var saveTask: Task<Void, Never>? = nil

    private static let rowInsets = EdgeInsets(top: 10, leading: OrbitSpacing.lg, bottom: 10, trailing: OrbitSpacing.lg)

    private var canSave: Bool {
        !saving
            && !agentId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            List {
                if let err = formError, !err.isEmpty {
                    Section {
                        OrbitSubpageErrorRow(message: err)
                            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    }
                }

                Section {
                    fieldRow(label: OrbitL10n.tr("Agent ID"), placeholder: "my-acp-agent", text: $agentId, isMono: true)
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    fieldRow(label: OrbitL10n.tr("Display Name"), placeholder: OrbitL10n.tr("My ACP Agent"), text: $name, isMono: false)
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    fieldRow(label: OrbitL10n.tr("Command"), placeholder: "npx", text: $command, isMono: true)
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    fieldRow(label: OrbitL10n.tr("Arguments"), placeholder: "-y @example/acp-agent", text: $argsText, isMono: true)
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            }
            .orbitSubpageListStyle(palette)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(OrbitL10n.tr("Add Custom ACP Agent"))
            .navigationBarTitleDisplayMode(.inline)
            .onDisappear {
                saveTask?.cancel()
                saveTask = nil
                saving = false
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(OrbitL10n.tr("Cancel")) { dismiss() }
                        .foregroundStyle(palette.fgSecondary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Save")) { saveAgent() }
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.primary)
                        .disabled(!canSave)
                }
            }
        }
    }

    private func fieldRow(label: String, placeholder: String, text: Binding<String>, isMono: Bool) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            Text(label)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgSecondary)
            TextField(placeholder, text: text)
                .font(isMono ? OrbitTypography.code(.regular) : OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .frame(minHeight: 30)
        }
    }

    @MainActor
    private func saveAgent() {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, canSave else { return }
        saving = true
        formError = nil
        let args = argsText.split(whereSeparator: \.isWhitespace).map(String.init)
        let spec = FfiAcpAgentSpec(
            id: agentId.trimmingCharacters(in: .whitespacesAndNewlines),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            description: "",
            command: command.trimmingCharacters(in: .whitespacesAndNewlines),
            args: args,
            env: [:],
            installHint: nil,
            homepage: nil,
            version: nil,
            source: .custom,
            enabled: true
        )
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
                try core.upsertCustomAcpAgent(hostId: hid, spec: spec)
            }
            guard !Task.isCancelled else { return }
            saving = false
            saveTask = nil
            switch outcome {
            case let .success(updated):
                OrbitHaptics.trigger(.success)
                onSaved(updated)
                store.showToast(OrbitL10n.tr("Custom ACP agent saved"))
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
