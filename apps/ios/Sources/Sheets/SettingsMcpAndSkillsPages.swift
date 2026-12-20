import SwiftUI

// MARK: - Group 4 · 1. MCP Servers

struct OrbitSettingsMcpPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let rootEpoch: UInt64
    let focusKey: String?

    @Environment(\.orbitPalette) private var palette
    @State private var servers: [FfiExternalMcpServerRecord] = []
    @State private var isLoading = false
    @State private var errorMessage: String? = nil
    @State private var includeProjectScope = true
    @State private var selectedProjectCwd: String = ""
    @State private var togglingIds: Set<String> = []
    @State private var toggleTask: Task<Void, Never>? = nil
    @State private var loadNonce: UInt64 = 0
    @State private var requestGeneration: UInt64 = 0
    @State private var loadedScope: OrbitExtensionRequestScope?

    private static let rowInsets = EdgeInsets(top: 12, leading: OrbitSpacing.lg, bottom: 12, trailing: OrbitSpacing.lg)

    private func resolveEffectiveCwd(in cwds: [String]) -> String? {
        guard includeProjectScope else { return nil }
        let clean = selectedProjectCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty, cwds.contains(clean) { return clean }
        return cwds.first
    }

    private func currentRequestScope() -> OrbitExtensionRequestScope {
        let cwds = orbitCollectHostProjectCwds(store: store, hostId: hostId)
        return OrbitExtensionRequestScope(
            hostId: hostId,
            rootEpoch: rootEpoch,
            hostEpoch: store.hostSelectionEpoch,
            cwd: resolveEffectiveCwd(in: cwds)
        )
    }

    var body: some View {
        let cwds = orbitCollectHostProjectCwds(store: store, hostId: hostId)
        let currentCwd = resolveEffectiveCwd(in: cwds)
        let scope = OrbitExtensionRequestScope(
            hostId: hostId,
            rootEpoch: rootEpoch,
            hostEpoch: store.hostSelectionEpoch,
            cwd: currentCwd
        )

        List {
            if !cwds.isEmpty {
                OrbitExtensionScopeControls(
                    title: OrbitL10n.tr("Discovery Scope"),
                    cwds: cwds,
                    effectiveCwd: currentCwd,
                    includeProjectScope: $includeProjectScope,
                    onSelectCwd: { selectedProjectCwd = $0 }
                )
            }

            if let errorMessage, !errorMessage.isEmpty {
                Section {
                    OrbitSubpageErrorRow(message: errorMessage)
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            }

            if isLoading && servers.isEmpty {
                Section {
                    OrbitSubpageLoadingRow(message: OrbitL10n.tr("Loading MCP servers…"))
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            } else if servers.isEmpty && (errorMessage == nil || errorMessage?.isEmpty == true) {
                Section {
                    OrbitSubpageEmptyRow(
                        icon: "powerplug",
                        title: OrbitL10n.tr("No MCP servers found"),
                        subtitle: OrbitL10n.tr("Configure external Model Context Protocol servers on this host or workspace, then pull down to refresh.")
                    )
                    .orbitSubpageRowSurface(palette, focusKey: "mcp", activeFocusKey: focusKey, insets: Self.rowInsets)
                }
            } else if !servers.isEmpty {
                Section {
                    ForEach(Array(servers.enumerated()), id: \.element.id) { idx, server in
                        mcpServerRow(server)
                            .orbitSubpageRowSurface(
                                palette,
                                focusKey: idx == 0 ? "mcp" : nil,
                                activeFocusKey: focusKey,
                                insets: Self.rowInsets
                            )
                    }
                } header: {
                    OrbitSubpageSectionHeader(
                        title: OrbitL10n.fmt("%d Servers", servers.count)
                    )
                }
            }
        }
        .orbitSubpageListStyle(palette)
        .navigationTitle(OrbitL10n.tr("MCP Servers"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await OrbitSettingsRefreshHelper.settle {
                await reloadServers(showSpinnerIfEmpty: false, expectedScope: currentRequestScope())
            }
        }
        .task(id: scope) {
            if loadedScope != scope {
                let switchedHost = !scope.hasSameHostContext(as: loadedScope)
                toggleTask?.cancel()
                toggleTask = nil
                requestGeneration &+= 1
                loadedScope = scope
                servers = []
                togglingIds = []
                errorMessage = nil
                if switchedHost {
                    selectedProjectCwd = scope.cwd ?? ""
                }
            }
            await reloadServers(showSpinnerIfEmpty: servers.isEmpty, expectedScope: scope)
        }
        .onDisappear {
            toggleTask?.cancel()
            toggleTask = nil
            requestGeneration &+= 1
            loadNonce &+= 1
            togglingIds = []
            isLoading = false
        }
    }

    private func mcpServerRow(_ server: FfiExternalMcpServerRecord) -> some View {
        let isBusy = togglingIds.contains(server.id)
        return HStack(alignment: .center, spacing: OrbitSpacing.md) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                HStack(spacing: 6) {
                    Text(server.name)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    Text(scopeBadgeTitle(server.scope))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                        .fixedSize()
                }

                Text(transportSummary(server.transport))
                    .font(OrbitTypography.code())
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let probe = server.lastProbe {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(probe.ok ? palette.direct : palette.danger)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        if probe.ok {
                            Text(OrbitL10n.fmt("%d tools · %dms", probe.tools.count, Int(clamping: probe.latencyMs)))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.direct)
                                .monospacedDigit()
                        } else {
                            Text(probe.error ?? OrbitL10n.tr("Probe failed"))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.danger)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isBusy {
                OrbitSpinnerRingView(color: palette.fgSecondary, size: 16)
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .accessibilityLabel(OrbitL10n.tr("Loading…"))
            } else {
                Toggle(OrbitL10n.fmt("Enable %@", server.name), isOn: Binding(
                    get: { server.enabled },
                    set: { next in
                        startToggleServer(server, enabled: next)
                    }
                ))
                .labelsHidden()
                .fixedSize()
                .tint(palette.direct)
                .disabled(!togglingIds.isEmpty)
                .frame(minHeight: OrbitSpacing.hitTarget)
            }
        }
    }

    @MainActor
    private func reloadServers(showSpinnerIfEmpty: Bool, expectedScope: OrbitExtensionRequestScope) async {
        loadNonce &+= 1
        let nonce = loadNonce
        let generation = requestGeneration
        if showSpinnerIfEmpty && servers.isEmpty {
            isLoading = true
        }
        defer {
            if loadNonce == nonce, requestGeneration == generation {
                isLoading = false
            }
        }
        errorMessage = nil
        let outcome = await store.fetchExternalMcpServers(hostId: expectedScope.hostId, cwd: expectedScope.cwd)
        guard !Task.isCancelled,
              loadNonce == nonce,
              requestGeneration == generation,
              loadedScope == expectedScope,
              currentRequestScope() == expectedScope else { return }
        switch outcome {
        case .success(let items):
            servers = items
        case .stale:
            break
        case .failure(let msg):
            errorMessage = msg
        }
    }

    @MainActor
    private func startToggleServer(_ server: FfiExternalMcpServerRecord, enabled: Bool) {
        let scope = currentRequestScope()
        guard loadedScope == scope, togglingIds.isEmpty else { return }
        toggleTask?.cancel()
        toggleTask = Task { @MainActor in
            await toggleServer(server, enabled: enabled, scope: scope)
        }
    }

    @MainActor
    private func toggleServer(
        _ server: FfiExternalMcpServerRecord,
        enabled: Bool,
        scope: OrbitExtensionRequestScope
    ) async {
        let generation = requestGeneration
        guard loadedScope == scope, togglingIds.isEmpty else { return }
        togglingIds.insert(server.id)
        defer {
            if requestGeneration == generation {
                togglingIds.remove(server.id)
                toggleTask = nil
            }
        }
        OrbitHaptics.trigger(.selection)
        let outcome = await store.toggleExternalMcpServer(
            hostId: scope.hostId,
            serverId: server.id,
            enabled: enabled,
            cwd: scope.cwd
        )
        guard !Task.isCancelled,
              requestGeneration == generation,
              loadedScope == scope,
              currentRequestScope() == scope else { return }
        switch outcome {
        case .success(let updated):
            loadNonce &+= 1
            isLoading = false
            servers = updated
            store.showToast(
                enabled
                    ? OrbitL10n.fmt("Enabled %@", server.name)
                    : OrbitL10n.fmt("Disabled %@", server.name)
            )
        case .stale:
            break
        case .failure(let msg):
            OrbitHaptics.trigger(.warning)
            store.showToast(msg, isWarning: true)
        }
    }

    private func scopeBadgeTitle(_ scope: FfiMcpServerScope) -> String {
        switch scope {
        case .orbitUser: return "Orbit"
        case .projectDotMcp: return ".mcp.json"
        case .claudeUser: return "Claude"
        case .codexUser: return "Codex"
        case .antigravityUser: return "Antigravity"
        }
    }

    private func transportSummary(_ transport: FfiMcpTransportKind) -> String {
        switch transport {
        case .stdio(let command, let args):
            let joined = ([command] + args).joined(separator: " ")
            return "stdio · \(joined)"
        case .streamableHttp(let url, _):
            return "http · \(url)"
        }
    }
}

// MARK: - Group 4 · 2. Skills (Read-Only)

struct OrbitSettingsSkillsPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let rootEpoch: UInt64
    let focusKey: String?

    @Environment(\.orbitPalette) private var palette
    @State private var skills: [FfiManagedSkillRecord] = []
    @State private var isLoading = false
    @State private var errorMessage: String? = nil
    @State private var includeProjectScope = true
    @State private var selectedProjectCwd: String = ""
    @State private var loadNonce: UInt64 = 0
    @State private var requestGeneration: UInt64 = 0
    @State private var loadedScope: OrbitExtensionRequestScope?

    private static let rowInsets = EdgeInsets(top: 12, leading: OrbitSpacing.lg, bottom: 12, trailing: OrbitSpacing.lg)

    private func resolveEffectiveCwd(in cwds: [String]) -> String? {
        guard includeProjectScope else { return nil }
        let clean = selectedProjectCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty, cwds.contains(clean) { return clean }
        return cwds.first
    }

    private func currentRequestScope() -> OrbitExtensionRequestScope {
        let cwds = orbitCollectHostProjectCwds(store: store, hostId: hostId)
        return OrbitExtensionRequestScope(
            hostId: hostId,
            rootEpoch: rootEpoch,
            hostEpoch: store.hostSelectionEpoch,
            cwd: resolveEffectiveCwd(in: cwds)
        )
    }

    var body: some View {
        let cwds = orbitCollectHostProjectCwds(store: store, hostId: hostId)
        let currentCwd = resolveEffectiveCwd(in: cwds)
        let scope = OrbitExtensionRequestScope(
            hostId: hostId,
            rootEpoch: rootEpoch,
            hostEpoch: store.hostSelectionEpoch,
            cwd: currentCwd
        )

        List {
            Section {
                OrbitReadOnlyBannerRow(
                    message: OrbitL10n.tr("Skills are discovered from host & project SKILL.md files.")
                )
                .orbitSubpageClearRow(insets: EdgeInsets(top: OrbitSpacing.xs, leading: 2, bottom: OrbitSpacing.xs, trailing: 2))
            }

            if !cwds.isEmpty {
                OrbitExtensionScopeControls(
                    title: OrbitL10n.tr("Discovery Scope"),
                    cwds: cwds,
                    effectiveCwd: currentCwd,
                    includeProjectScope: $includeProjectScope,
                    onSelectCwd: { selectedProjectCwd = $0 }
                )
            }

            if let errorMessage, !errorMessage.isEmpty {
                Section {
                    OrbitSubpageErrorRow(message: errorMessage)
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            }

            if isLoading && skills.isEmpty {
                Section {
                    OrbitSubpageLoadingRow(message: OrbitL10n.tr("Loading skills…"))
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            } else if skills.isEmpty && (errorMessage == nil || errorMessage?.isEmpty == true) {
                Section {
                    OrbitSubpageEmptyRow(
                        icon: "book.closed",
                        title: OrbitL10n.tr("No skills discovered"),
                        subtitle: OrbitL10n.tr("Add SKILL.md packages to your host or workspace directories and pull down to refresh.")
                    )
                    .orbitSubpageRowSurface(palette, focusKey: "skills", activeFocusKey: focusKey, insets: Self.rowInsets)
                }
            } else if !skills.isEmpty {
                Section {
                    ForEach(Array(skills.enumerated()), id: \.element.id) { idx, skill in
                        skillRow(skill)
                            .orbitSubpageRowSurface(
                                palette,
                                focusKey: idx == 0 ? "skills" : nil,
                                activeFocusKey: focusKey,
                                insets: Self.rowInsets
                            )
                    }
                } header: {
                    OrbitSubpageSectionHeader(
                        title: OrbitL10n.fmt("%d Skills", skills.count)
                    )
                }
            }
        }
        .orbitSubpageListStyle(palette)
        .navigationTitle(OrbitL10n.tr("Skills"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await OrbitSettingsRefreshHelper.settle {
                await reloadSkills(showSpinnerIfEmpty: false, expectedScope: currentRequestScope())
            }
        }
        .task(id: scope) {
            let switchedScope = loadedScope != scope
            if switchedScope {
                let switchedHost = !scope.hasSameHostContext(as: loadedScope)
                requestGeneration &+= 1
                loadedScope = scope
                skills = []
                errorMessage = nil
                if switchedHost {
                    selectedProjectCwd = scope.cwd ?? ""
                }
            }
            await reloadSkills(showSpinnerIfEmpty: switchedScope || skills.isEmpty, expectedScope: scope)
        }
        .onDisappear {
            requestGeneration &+= 1
            loadNonce &+= 1
            isLoading = false
        }
    }

    private func skillRow(_ skill: FfiManagedSkillRecord) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle()
                    .fill(skill.enabled ? palette.direct : palette.fgFaint)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)

                Text(skill.name)
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(skill.enabled ? palette.fgPrimary : palette.fgSecondary)
                    .lineLimit(1)

                if !skill.enabled {
                    Text(OrbitL10n.tr("Disabled"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                        .fixedSize()
                }

                Spacer(minLength: OrbitSpacing.xs)

                Text(sourceLabel(skill.source))
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.fgSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(palette.subtleFill, in: Capsule())
                    .fixedSize()
            }

            if !skill.description.isEmpty {
                Text(skill.description)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(2)
            }

            HStack(spacing: OrbitSpacing.sm) {
                Text("/\(skill.slug)")
                    .font(OrbitTypography.code())
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if skill.approxTokens > 0 {
                    Text(OrbitL10n.fmt("~%d tok", Int(skill.approxTokens)))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()
                        .fixedSize()
                }
                if skill.isCommand {
                    Text(OrbitL10n.tr("Command"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.accentSky)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.accentSky.opacity(0.12), in: Capsule())
                        .fixedSize()
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(skill.enabled ? OrbitL10n.tr("Enabled") : OrbitL10n.tr("Disabled"))
    }

    @MainActor
    private func reloadSkills(showSpinnerIfEmpty: Bool, expectedScope: OrbitExtensionRequestScope) async {
        loadNonce &+= 1
        let nonce = loadNonce
        let generation = requestGeneration
        if showSpinnerIfEmpty && skills.isEmpty {
            isLoading = true
        }
        defer {
            if loadNonce == nonce, requestGeneration == generation {
                isLoading = false
            }
        }
        errorMessage = nil
        let outcome = await store.fetchManagedSkills(hostId: expectedScope.hostId, cwd: expectedScope.cwd)
        guard !Task.isCancelled,
              loadNonce == nonce,
              requestGeneration == generation,
              loadedScope == expectedScope,
              currentRequestScope() == expectedScope else { return }
        switch outcome {
        case .success(let items):
            skills = items
        case .stale:
            break
        case .failure(let msg):
            errorMessage = msg
        }
    }

    private func sourceLabel(_ source: FfiSkillSource) -> String {
        switch source {
        case .orbitUser: return OrbitL10n.tr("Orbit User")
        case .orbitProject: return OrbitL10n.tr("Orbit Project")
        case .claudeUser: return OrbitL10n.tr("Claude User")
        case .claudeProject: return OrbitL10n.tr("Claude Project")
        case .codexUser: return "Codex"
        case .antigravityUser: return "Antigravity"
        case .builtin: return OrbitL10n.tr("Built-in")
        }
    }
}
