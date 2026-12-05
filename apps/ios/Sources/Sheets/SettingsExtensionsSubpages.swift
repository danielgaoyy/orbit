import SwiftUI

// MARK: - Host-Scoped Project Directory Collector (Strict Host Isolation)

/// Collects project/workspace CWDs strictly scoped to `hostId`.
/// Never falls back to another host's `store.activeCwd` so switching hosts cannot leak paths.
@MainActor
func orbitCollectHostProjectCwds(store: OrbitIosStore, hostId: String) -> [String] {
    var seen = Set<String>()
    var out: [String] = []

    func appendClean(_ raw: String?) {
        guard let raw else { return }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "~" else { return }
        if seen.insert(trimmed).inserted {
            out.append(trimmed)
        }
    }

    if hostId == store.selectedHostId {
        appendClean(store.activeCwd)
    }
    if let detail = store.hostDetailsByHostId[hostId] {
        for ws in detail.workspaces where ws.archivedAtRfc3339 == nil {
            appendClean(ws.cwd)
        }
        for project in detail.discoveredProjects {
            appendClean(project.path)
        }
        for agent in detail.agents where agent.archivedAtRfc3339 == nil {
            appendClean(agent.cwd)
        }
    }
    for project in store.projects where project.hostId == hostId {
        for dir in project.directories {
            appendClean(dir)
        }
    }
    return out
}

private func orbitCompactPathLabel(_ path: String) -> String {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return path }
    let normalized = trimmed.hasSuffix("/") && trimmed.count > 1 ? String(trimmed.dropLast()) : trimmed
    let parts = normalized.split(separator: "/").map(String.init)
    if parts.count >= 2 {
        return "\(parts[parts.count - 2])/\(parts[parts.count - 1])"
    }
    return parts.last ?? normalized
}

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
    @State private var loadNonce: UInt64 = 0
    @State private var requestGeneration: UInt64 = 0
    @State private var loadedScope: ServerScope?

    private struct ServerScope: Equatable {
        let hostId: String
        let rootEpoch: UInt64
        let hostEpoch: UInt64
        let cwd: String?
    }

    private var serverScope: ServerScope {
        ServerScope(hostId: hostId, rootEpoch: rootEpoch, hostEpoch: store.hostSelectionEpoch, cwd: effectiveCwd)
    }

    private var projectCwds: [String] {
        orbitCollectHostProjectCwds(store: store, hostId: hostId)
    }

    private var effectiveCwd: String? {
        guard includeProjectScope else { return nil }
        let cwds = projectCwds
        let clean = selectedProjectCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty, cwds.contains(clean) { return clean }
        return cwds.first
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                if !projectCwds.isEmpty {
                    scopeControlsSection
                }

                if let errorMessage, !errorMessage.isEmpty {
                    OrbitSettingsErrorCard(message: errorMessage)
                }

                if isLoading && servers.isEmpty {
                    OrbitSettingsLoadingCard(message: OrbitL10n.tr("Loading MCP servers…"))
                } else if servers.isEmpty && (errorMessage == nil || errorMessage?.isEmpty == true) {
                    OrbitSettingsEmptyCard(
                        icon: "powerplug",
                        title: OrbitL10n.tr("No MCP servers found"),
                        subtitle: OrbitL10n.tr("Configure external Model Context Protocol servers on this host or workspace, then pull down to refresh.")
                    )
                } else if !servers.isEmpty {
                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        OrbitSettingsSectionHeader(
                            title: OrbitL10n.fmt("%d Servers", servers.count)
                        )
                        VStack(spacing: 0) {
                            ForEach(Array(servers.enumerated()), id: \.element.id) { idx, server in
                                if idx > 0 { OrbitHairline().padding(.leading, OrbitSpacing.lg) }
                                mcpServerRow(server)
                            }
                        }
                        .orbitGroupedInsetCard()
                        .orbitSettingsFocusHighlight("mcp", activeFocusKey: focusKey)
                    }
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, OrbitSpacing.md)
            .padding(.bottom, OrbitSpacing.xxl)
        }
        .background(palette.groupedCanvas.ignoresSafeArea())
        .navigationTitle(OrbitL10n.tr("MCP Servers"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await OrbitSettingsRefreshHelper.settle {
                await reloadServers(showSpinnerIfEmpty: false)
            }
        }
        .task(id: serverScope) {
            let scope = serverScope
            if loadedScope != scope {
                requestGeneration &+= 1
                loadedScope = scope
                servers = []
                togglingIds = []
                errorMessage = nil
            }
            await reloadServers(showSpinnerIfEmpty: servers.isEmpty)
        }
        .onDisappear {
            requestGeneration &+= 1
            loadNonce &+= 1
            togglingIds = []
            isLoading = false
        }
    }

    private var scopeControlsSection: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            OrbitSettingsSectionHeader(title: OrbitL10n.tr("Discovery Scope"))

            HStack(spacing: OrbitSpacing.xs) {
                scopePill(title: OrbitL10n.tr("Project + Host"), selected: includeProjectScope) {
                    OrbitHaptics.trigger(.selection)
                    includeProjectScope = true
                }
                scopePill(title: OrbitL10n.tr("Host Only"), selected: !includeProjectScope) {
                    OrbitHaptics.trigger(.selection)
                    includeProjectScope = false
                }
            }

            if includeProjectScope && projectCwds.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: OrbitSpacing.xs + 2) {
                        ForEach(projectCwds, id: \.self) { cwd in
                            let selected = (effectiveCwd == cwd)
                            Button {
                                OrbitHaptics.trigger(.selection)
                                selectedProjectCwd = cwd
                            } label: {
                                Text(orbitCompactPathLabel(cwd))
                                    .font(OrbitTypography.meta(selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? palette.onPrimary : palette.fgSecondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(selected ? palette.primary : palette.elevated, in: Capsule())
                                    .overlay(
                                        Capsule().strokeBorder(
                                            selected ? Color.clear : palette.hairline,
                                            lineWidth: 0.5
                                        )
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func scopePill(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(OrbitTypography.meta(selected ? .semibold : .medium))
                .foregroundStyle(selected ? palette.onPrimary : palette.fgSecondary)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .background(selected ? palette.primary : palette.elevated, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(selected ? Color.clear : palette.hairline, lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
    }

    private func mcpServerRow(_ server: FfiExternalMcpServerRecord) -> some View {
        let isBusy = togglingIds.contains(server.id)
        return HStack(alignment: .top, spacing: OrbitSpacing.md) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(server.name)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    Text(scopeBadgeTitle(server.scope))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                }

                Text(transportSummary(server.transport))
                    .font(OrbitTypography.code())
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(2)

                if let probe = server.lastProbe {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(probe.ok ? palette.direct : palette.danger)
                            .frame(width: 6, height: 6)
                        if probe.ok {
                            Text(OrbitL10n.fmt("%d tools · %dms", probe.tools.count, Int(probe.latencyMs)))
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
                    .padding(.top, 6)
            } else {
                Toggle("", isOn: Binding(
                    get: { server.enabled },
                    set: { next in
                        Task { await toggleServer(server, enabled: next) }
                    }
                ))
                .labelsHidden()
                .tint(palette.direct)
                .disabled(!togglingIds.isEmpty)
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 12)
    }

    private func reloadServers(showSpinnerIfEmpty: Bool) async {
        loadNonce &+= 1
        let nonce = loadNonce
        let scope = serverScope
        if showSpinnerIfEmpty && servers.isEmpty {
            isLoading = true
        }
        errorMessage = nil
        let outcome = await store.fetchExternalMcpServers(hostId: scope.hostId, cwd: scope.cwd)
        guard !Task.isCancelled, loadNonce == nonce, loadedScope == scope, serverScope == scope else { return }
        isLoading = false
        switch outcome {
        case .success(let items):
            servers = items
        case .stale:
            break
        case .failure(let msg):
            errorMessage = msg
        }
    }

    private func toggleServer(_ server: FfiExternalMcpServerRecord, enabled: Bool) async {
        let scope = serverScope
        let generation = requestGeneration
        guard loadedScope == scope, togglingIds.isEmpty else { return }
        togglingIds.insert(server.id)
        OrbitHaptics.trigger(.selection)
        let outcome = await store.toggleExternalMcpServer(
            hostId: scope.hostId,
            serverId: server.id,
            enabled: enabled,
            cwd: scope.cwd
        )
        guard requestGeneration == generation, loadedScope == scope, serverScope == scope else { return }
        togglingIds.remove(server.id)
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
            store.showToast(msg)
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
    @State private var loadedHostScopeKey: String = ""

    private var projectCwds: [String] {
        orbitCollectHostProjectCwds(store: store, hostId: hostId)
    }

    private var effectiveCwd: String? {
        guard includeProjectScope else { return nil }
        let cwds = projectCwds
        let clean = selectedProjectCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty, cwds.contains(clean) { return clean }
        return cwds.first
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                HStack(spacing: OrbitSpacing.sm) {
                    Text(OrbitL10n.tr("Read-Only"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(palette.elevated, in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                    Text(OrbitL10n.tr("Skills are discovered from host & project SKILL.md files."))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(2)
                }

                if !projectCwds.isEmpty {
                    HStack(spacing: OrbitSpacing.xs) {
                        scopeButton(title: OrbitL10n.tr("Project + Host"), selected: includeProjectScope) {
                            OrbitHaptics.trigger(.selection)
                            includeProjectScope = true
                        }
                        scopeButton(title: OrbitL10n.tr("Host Only"), selected: !includeProjectScope) {
                            OrbitHaptics.trigger(.selection)
                            includeProjectScope = false
                        }
                    }

                    if includeProjectScope && projectCwds.count > 1 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: OrbitSpacing.xs + 2) {
                                ForEach(projectCwds, id: \.self) { cwd in
                                    let selected = (effectiveCwd == cwd)
                                    Button {
                                        OrbitHaptics.trigger(.selection)
                                        selectedProjectCwd = cwd
                                    } label: {
                                        Text(orbitCompactPathLabel(cwd))
                                            .font(OrbitTypography.meta(selected ? .semibold : .medium))
                                            .foregroundStyle(selected ? palette.onPrimary : palette.fgSecondary)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(selected ? palette.primary : palette.elevated, in: Capsule())
                                            .overlay(
                                                Capsule().strokeBorder(
                                                    selected ? Color.clear : palette.hairline,
                                                    lineWidth: 0.5
                                                )
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }

                if let errorMessage, !errorMessage.isEmpty {
                    OrbitSettingsErrorCard(message: errorMessage)
                }

                if isLoading && skills.isEmpty {
                    OrbitSettingsLoadingCard(message: OrbitL10n.tr("Loading skills…"))
                } else if skills.isEmpty && (errorMessage == nil || errorMessage?.isEmpty == true) {
                    OrbitSettingsEmptyCard(
                        icon: "book.closed",
                        title: OrbitL10n.tr("No skills discovered"),
                        subtitle: OrbitL10n.tr("Add SKILL.md packages to your host or workspace directories and pull down to refresh.")
                    )
                } else if !skills.isEmpty {
                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        OrbitSettingsSectionHeader(
                            title: OrbitL10n.fmt("%d Skills", skills.count)
                        )
                        VStack(spacing: 0) {
                            ForEach(Array(skills.enumerated()), id: \.element.id) { idx, skill in
                                if idx > 0 { OrbitHairline().padding(.leading, OrbitSpacing.lg) }
                                skillRow(skill)
                            }
                        }
                        .orbitGroupedInsetCard()
                        .orbitSettingsFocusHighlight("skills", activeFocusKey: focusKey)
                    }
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, OrbitSpacing.md)
            .padding(.bottom, OrbitSpacing.xxl)
        }
        .background(palette.groupedCanvas.ignoresSafeArea())
        .navigationTitle(OrbitL10n.tr("Skills"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await OrbitSettingsRefreshHelper.settle {
                await reloadSkills(showSpinnerIfEmpty: false)
            }
        }
        .task(id: "\(hostId)::\(rootEpoch)::\(includeProjectScope)::\(effectiveCwd ?? "")") {
            let hostKey = "\(hostId)::\(rootEpoch)"
            let switchedHost = loadedHostScopeKey != hostKey
            if switchedHost {
                loadedHostScopeKey = hostKey
                skills = []
                errorMessage = nil
                let cwds = projectCwds
                if !cwds.contains(selectedProjectCwd) {
                    selectedProjectCwd = cwds.first ?? ""
                }
            }
            await reloadSkills(showSpinnerIfEmpty: switchedHost || skills.isEmpty)
        }
    }

    private func scopeButton(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(OrbitTypography.meta(selected ? .semibold : .medium))
                .foregroundStyle(selected ? palette.onPrimary : palette.fgSecondary)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .background(selected ? palette.primary : palette.elevated, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(selected ? Color.clear : palette.hairline, lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
    }

    private func skillRow(_ skill: FfiManagedSkillRecord) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle()
                    .fill(skill.enabled ? palette.direct : palette.fgFaint)
                    .frame(width: 6, height: 6)
                Text(skill.name)
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(sourceLabel(skill.source))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(palette.subtleFill, in: Capsule())
            }

            if !skill.description.isEmpty {
                Text(skill.description)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(2)
            }

            HStack(spacing: 8) {
                Text("/\(skill.slug)")
                    .font(OrbitTypography.code())
                    .foregroundStyle(palette.fgMuted)
                if skill.approxTokens > 0 {
                    Text("~\(skill.approxTokens) tok")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()
                }
                if skill.isCommand {
                    Text(OrbitL10n.tr("Command"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.accentSky)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(palette.accentSky.opacity(0.12), in: Capsule())
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 12)
    }

    private func reloadSkills(showSpinnerIfEmpty: Bool) async {
        loadNonce &+= 1
        let nonce = loadNonce
        if showSpinnerIfEmpty && skills.isEmpty {
            isLoading = true
        }
        errorMessage = nil
        let outcome = await store.fetchManagedSkills(hostId: hostId, cwd: effectiveCwd)
        guard loadNonce == nonce else { return }
        isLoading = false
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
        case .orbitUser: return "Orbit User"
        case .orbitProject: return "Orbit Project"
        case .claudeUser: return "Claude User"
        case .claudeProject: return "Claude Project"
        case .codexUser: return "Codex"
        case .antigravityUser: return "Antigravity"
        case .builtin: return "Built-in"
        }
    }
}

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
    @State private var confirmDeleteItem: FfiProjectMemoryItem? = nil
    @State private var isLoading = false
    @State private var errorMessage: String? = nil
    @State private var loadNonce: UInt64 = 0
    @State private var loadedHostScopeKey: String = ""

    private var projectCwds: [String] {
        orbitCollectHostProjectCwds(store: store, hostId: hostId)
    }

    private var effectiveCwd: String {
        let cwds = projectCwds
        let clean = selectedCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty, cwds.contains(clean) {
            return clean
        }
        return cwds.first ?? ""
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                if !projectCwds.isEmpty {
                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        OrbitSettingsSectionHeader(title: OrbitL10n.tr("Project Workspace"))
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: OrbitSpacing.xs + 2) {
                                ForEach(projectCwds, id: \.self) { cwd in
                                    let selected = effectiveCwd == cwd
                                    Button {
                                        OrbitHaptics.trigger(.selection)
                                        selectedCwd = cwd
                                    } label: {
                                        Text(orbitCompactPathLabel(cwd))
                                            .font(OrbitTypography.meta(selected ? .semibold : .medium))
                                            .foregroundStyle(selected ? palette.onPrimary : palette.fgSecondary)
                                            .padding(.horizontal, 11)
                                            .padding(.vertical, 6)
                                            .background(selected ? palette.primary : palette.elevated, in: Capsule())
                                            .overlay(
                                                Capsule().strokeBorder(
                                                    selected ? Color.clear : palette.hairline,
                                                    lineWidth: 0.5
                                                )
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }

                if let errorMessage, !errorMessage.isEmpty {
                    OrbitSettingsErrorCard(message: errorMessage)
                }

                if effectiveCwd.isEmpty {
                    OrbitSettingsEmptyCard(
                        icon: "brain",
                        title: OrbitL10n.tr("No workspace directory selected"),
                        subtitle: OrbitL10n.tr("Open a project workspace on this host to view and confirm its cross-provider memories.")
                    )
                } else if isLoading && memories.isEmpty {
                    OrbitSettingsLoadingCard(message: OrbitL10n.tr("Loading project memory…"))
                } else if memories.isEmpty && (errorMessage == nil || errorMessage?.isEmpty == true) {
                    OrbitSettingsEmptyCard(
                        icon: "brain",
                        title: OrbitL10n.tr("No project memories yet"),
                        subtitle: OrbitL10n.tr("Durable conventions, architecture notes, and workflow decisions recorded by agents appear here.")
                    )
                } else if !memories.isEmpty {
                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        OrbitSettingsSectionHeader(
                            title: OrbitL10n.fmt("%d Memories", memories.count)
                        )
                        VStack(spacing: 0) {
                            ForEach(Array(memories.enumerated()), id: \.element.id) { idx, item in
                                if idx > 0 { OrbitHairline().padding(.leading, OrbitSpacing.lg) }
                                memoryRow(item)
                            }
                        }
                        .orbitGroupedInsetCard()
                        .orbitSettingsFocusHighlight("memory", activeFocusKey: focusKey)
                    }
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, OrbitSpacing.md)
            .padding(.bottom, OrbitSpacing.xxl)
        }
        .background(palette.groupedCanvas.ignoresSafeArea())
        .navigationTitle(OrbitL10n.tr("Project Memory"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await OrbitSettingsRefreshHelper.settle {
                await reloadMemories(showSpinnerIfEmpty: false)
            }
        }
        .task(id: "\(hostId)::\(rootEpoch)::\(effectiveCwd)") {
            let hostKey = "\(hostId)::\(rootEpoch)"
            if loadedHostScopeKey != hostKey {
                loadedHostScopeKey = hostKey
                memories = []
                expandedIds = []
                busyIds = []
                confirmDeleteItem = nil
                errorMessage = nil
                selectedCwd = effectiveCwd
            } else {
                memories = []
                expandedIds = []
                errorMessage = nil
            }
            await reloadMemories(showSpinnerIfEmpty: true)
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
                    Task { await deleteMemory(target) }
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
        return VStack(alignment: .leading, spacing: 8) {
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
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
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
            .buttonStyle(.plain)

            HStack(spacing: OrbitSpacing.sm) {
                if item.status != .confirmed {
                    Button {
                        Task { await confirmMemory(item) }
                    } label: {
                        HStack(spacing: 4) {
                            if isBusy {
                                OrbitSpinnerRingView(color: palette.direct, size: 11)
                            } else {
                                Image(systemName: "checkmark.circle")
                                    .font(.system(size: 11.5, weight: .semibold))
                            }
                            Text(OrbitL10n.tr("Confirm"))
                                .font(OrbitTypography.meta(.semibold))
                        }
                        .foregroundStyle(palette.direct)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(palette.direct.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                }

                Spacer(minLength: 0)

                Button {
                    OrbitHaptics.trigger(.warning)
                    confirmDeleteItem = item
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "trash")
                            .font(.system(size: 11, weight: .medium))
                        Text(OrbitL10n.tr("Delete"))
                            .font(OrbitTypography.meta(.medium))
                    }
                    .foregroundStyle(palette.danger)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(palette.danger.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 12)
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
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(tone)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tone.opacity(0.14), in: Capsule())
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

    private func reloadMemories(showSpinnerIfEmpty: Bool) async {
        let cwd = effectiveCwd
        guard !cwd.isEmpty else {
            memories = []
            isLoading = false
            return
        }
        loadNonce &+= 1
        let nonce = loadNonce
        if showSpinnerIfEmpty && memories.isEmpty {
            isLoading = true
        }
        errorMessage = nil
        let outcome = await store.fetchProjectMemories(
            hostId: hostId,
            cwd: cwd,
            limit: 100
        )
        guard loadNonce == nonce else { return }
        isLoading = false
        switch outcome {
        case .success(let items):
            memories = items
        case .stale:
            break
        case .failure(let msg):
            errorMessage = msg
        }
    }

    private func confirmMemory(_ item: FfiProjectMemoryItem) async {
        let cwd = effectiveCwd
        guard !cwd.isEmpty, !busyIds.contains(item.id) else { return }
        busyIds.insert(item.id)
        let outcome = await store.confirmProjectMemory(
            hostId: hostId,
            cwd: cwd,
            memoryId: item.id
        )
        busyIds.remove(item.id)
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
            store.showToast(msg)
        }
    }

    private func deleteMemory(_ item: FfiProjectMemoryItem) async {
        let cwd = effectiveCwd
        guard !cwd.isEmpty, !busyIds.contains(item.id) else { return }
        busyIds.insert(item.id)
        let outcome = await store.deleteProjectMemory(
            hostId: hostId,
            cwd: cwd,
            memoryId: item.id
        )
        busyIds.remove(item.id)
        switch outcome {
        case .success:
            memories.removeAll(where: { $0.id == item.id })
            OrbitHaptics.trigger(.action)
            store.showToast(OrbitL10n.tr("Memory deleted"))
        case .stale:
            break
        case .failure(let msg):
            store.showToast(msg)
        }
    }
}

// MARK: - Group 4 · 4. Plugins

struct OrbitSettingsPluginsPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let rootEpoch: UInt64
    let focusKey: String?

    @Environment(\.orbitPalette) private var palette
    @State private var plugins: [FfiInstalledPlugin] = []
    @State private var togglingIds: Set<String> = []
    @State private var isLoading = false
    @State private var errorMessage: String? = nil
    @State private var loadNonce: UInt64 = 0

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                if let errorMessage, !errorMessage.isEmpty {
                    OrbitSettingsErrorCard(message: errorMessage)
                }

                if isLoading && plugins.isEmpty {
                    OrbitSettingsLoadingCard(message: OrbitL10n.tr("Loading plugins…"))
                } else if plugins.isEmpty && (errorMessage == nil || errorMessage?.isEmpty == true) {
                    OrbitSettingsEmptyCard(
                        icon: "puzzlepiece.extension",
                        title: OrbitL10n.tr("No plugins installed"),
                        subtitle: OrbitL10n.tr("WASM plugins installed under $ORBIT_HOME/plugins on this host appear here.")
                    )
                } else if !plugins.isEmpty {
                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        OrbitSettingsSectionHeader(
                            title: OrbitL10n.fmt("%d Installed", plugins.count)
                        )
                        VStack(spacing: 0) {
                            ForEach(Array(plugins.enumerated()), id: \.element.manifest.id) { idx, plugin in
                                if idx > 0 { OrbitHairline().padding(.leading, OrbitSpacing.lg) }
                                pluginRow(plugin)
                            }
                        }
                        .orbitGroupedInsetCard()
                        .orbitSettingsFocusHighlight("plugins", activeFocusKey: focusKey)
                    }
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, OrbitSpacing.md)
            .padding(.bottom, OrbitSpacing.xxl)
        }
        .background(palette.groupedCanvas.ignoresSafeArea())
        .navigationTitle(OrbitL10n.tr("Plugins"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await OrbitSettingsRefreshHelper.settle {
                await reloadPlugins(showSpinnerIfEmpty: false)
            }
        }
        .task(id: "\(hostId)-\(rootEpoch)") {
            plugins = []
            togglingIds = []
            errorMessage = nil
            await reloadPlugins(showSpinnerIfEmpty: true)
        }
    }

    private func pluginRow(_ plugin: FfiInstalledPlugin) -> some View {
        let pluginId = plugin.manifest.id
        let isBusy = togglingIds.contains(pluginId)
        let toolCount = plugin.manifest.mcpOps.count
        let hookCount = plugin.manifest.capabilities.hookEvents.count

        return HStack(alignment: .top, spacing: OrbitSpacing.md) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(plugin.manifest.name)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    Text("v\(plugin.manifest.version)")
                        .font(OrbitTypography.code())
                        .foregroundStyle(palette.fgMuted)
                }

                if !plugin.manifest.description.isEmpty {
                    Text(plugin.manifest.description)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(2)
                }

                HStack(spacing: 8) {
                    Text(OrbitL10n.fmt("%d tools · %d hooks", toolCount, hookCount))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()

                    if !plugin.manifest.capabilities.httpDomains.isEmpty {
                        Text(OrbitL10n.fmt("%d domains", plugin.manifest.capabilities.httpDomains.count))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .monospacedDigit()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isBusy {
                OrbitSpinnerRingView(color: palette.fgSecondary, size: 16)
                    .padding(.top, 6)
            } else {
                Toggle("", isOn: Binding(
                    get: { plugin.enabled },
                    set: { next in
                        Task { await togglePlugin(plugin, enabled: next) }
                    }
                ))
                .labelsHidden()
                .tint(palette.direct)
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 12)
    }

    private func reloadPlugins(showSpinnerIfEmpty: Bool) async {
        loadNonce &+= 1
        let nonce = loadNonce
        if showSpinnerIfEmpty && plugins.isEmpty {
            isLoading = true
        }
        errorMessage = nil
        let outcome = await store.fetchPlugins(hostId: hostId)
        guard loadNonce == nonce else { return }
        isLoading = false
        switch outcome {
        case .success(let items):
            plugins = items
        case .stale:
            break
        case .failure(let msg):
            errorMessage = msg
        }
    }

    private func togglePlugin(_ plugin: FfiInstalledPlugin, enabled: Bool) async {
        let pluginId = plugin.manifest.id
        guard !togglingIds.contains(pluginId) else { return }
        togglingIds.insert(pluginId)
        OrbitHaptics.trigger(.selection)
        let outcome = await store.setPluginEnabled(hostId: hostId, pluginId: pluginId, enabled: enabled)
        togglingIds.remove(pluginId)
        switch outcome {
        case .success:
            if let idx = plugins.firstIndex(where: { $0.manifest.id == pluginId }) {
                plugins[idx].enabled = enabled
            }
            store.showToast(
                enabled
                    ? OrbitL10n.fmt("Enabled %@", plugin.manifest.name)
                    : OrbitL10n.fmt("Disabled %@", plugin.manifest.name)
            )
        case .stale:
            break
        case .failure(let msg):
            store.showToast(msg)
        }
    }
}

// MARK: - Group 4 · 5. OS Sandbox (Read-Only)

struct OrbitSettingsSandboxPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let rootEpoch: UInt64
    let focusKey: String?

    @Environment(\.orbitPalette) private var palette
    @State private var policy: FfiSandboxPolicy? = nil
    @State private var hasLoaded = false
    @State private var isLoading = false
    @State private var errorMessage: String? = nil
    @State private var loadNonce: UInt64 = 0

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                HStack(spacing: OrbitSpacing.sm) {
                    Text(OrbitL10n.tr("Read-Only"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(palette.elevated, in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                    Text(OrbitL10n.tr("Configured on the host daemon to enforce filesystem & network boundaries."))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(2)
                }

                if let errorMessage, !errorMessage.isEmpty {
                    OrbitSettingsErrorCard(message: errorMessage)
                }

                if isLoading && !hasLoaded {
                    OrbitSettingsLoadingCard(message: OrbitL10n.tr("Loading OS sandbox policy…"))
                } else if let policy {
                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        OrbitSettingsSectionHeader(title: OrbitL10n.tr("Policy Overview"))
                        VStack(spacing: 0) {
                            summaryRow(
                                label: OrbitL10n.tr("Sandbox Mode"),
                                value: sandboxModeLabel(policy.mode),
                                tone: sandboxModeTone(policy.mode)
                            )
                            OrbitHairline().padding(.leading, OrbitSpacing.lg)
                            summaryRow(
                                label: OrbitL10n.tr("Network Access"),
                                value: policy.allowNetwork ? OrbitL10n.tr("Allowed") : OrbitL10n.tr("Blocked"),
                                tone: policy.allowNetwork ? palette.warning : palette.direct
                            )
                        }
                        .orbitGroupedInsetCard()
                        .orbitSettingsFocusHighlight("sandbox", activeFocusKey: focusKey)
                    }

                    pathListSection(
                        title: OrbitL10n.tr("Writable Roots"),
                        items: policy.writableRoots,
                        emptyText: OrbitL10n.tr("No extra writable roots configured.")
                    )

                    pathListSection(
                        title: OrbitL10n.tr("Denied Read Paths"),
                        items: policy.deniedReadPaths,
                        emptyText: OrbitL10n.tr("Default credential paths protected by host policy.")
                    )

                    if !policy.allowedDomains.isEmpty {
                        pathListSection(
                            title: OrbitL10n.tr("Allowed Domains"),
                            items: policy.allowedDomains,
                            emptyText: ""
                        )
                    }

                    if !policy.deniedDomains.isEmpty {
                        pathListSection(
                            title: OrbitL10n.tr("Denied Domains"),
                            items: policy.deniedDomains,
                            emptyText: ""
                        )
                    }
                } else if errorMessage == nil || errorMessage?.isEmpty == true {
                    OrbitSettingsEmptyCard(
                        icon: "lock.shield",
                        title: OrbitL10n.tr("OS Sandbox Disabled"),
                        subtitle: OrbitL10n.tr("No explicit OS-level sandbox policy is active on this host.")
                    )
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, OrbitSpacing.md)
            .padding(.bottom, OrbitSpacing.xxl)
        }
        .background(palette.groupedCanvas.ignoresSafeArea())
        .navigationTitle(OrbitL10n.tr("OS Sandbox"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await OrbitSettingsRefreshHelper.settle {
                await reloadSandbox(showSpinnerIfEmpty: false)
            }
        }
        .task(id: "\(hostId)-\(rootEpoch)") {
            policy = nil
            hasLoaded = false
            errorMessage = nil
            await reloadSandbox(showSpinnerIfEmpty: true)
        }
    }

    private func summaryRow(label: String, value: String, tone: Color) -> some View {
        HStack(spacing: OrbitSpacing.md) {
            Text(label)
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgPrimary)
            Spacer(minLength: OrbitSpacing.sm)
            Text(value)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tone)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(tone.opacity(0.14), in: Capsule())
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 12)
    }

    private func pathListSection(title: String, items: [String], emptyText: String) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            OrbitSettingsSectionHeader(title: title)
            VStack(spacing: 0) {
                if items.isEmpty {
                    Text(emptyText)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, 12)
                } else {
                    ForEach(Array(items.enumerated()), id: \.offset) { idx, entry in
                        if idx > 0 { OrbitHairline().padding(.leading, OrbitSpacing.lg) }
                        Text(entry)
                            .font(OrbitTypography.code())
                            .foregroundStyle(palette.fgPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, OrbitSpacing.lg)
                            .padding(.vertical, 10)
                    }
                }
            }
            .orbitGroupedInsetCard()
        }
    }

    private func reloadSandbox(showSpinnerIfEmpty: Bool) async {
        loadNonce &+= 1
        let nonce = loadNonce
        if showSpinnerIfEmpty && !hasLoaded {
            isLoading = true
        }
        errorMessage = nil
        let outcome = await store.fetchSandboxConfig(hostId: hostId)
        guard loadNonce == nonce else { return }
        isLoading = false
        hasLoaded = true
        switch outcome {
        case .success(let cfg):
            policy = cfg
        case .stale:
            break
        case .failure(let msg):
            errorMessage = msg
        }
    }

    private func sandboxModeLabel(_ mode: FfiSandboxMode) -> String {
        switch mode {
        case .off: return OrbitL10n.tr("Off")
        case .workspaceWrite: return OrbitL10n.tr("Workspace Write")
        case .strictReadOnly: return OrbitL10n.tr("Strict Read-Only")
        }
    }

    private func sandboxModeTone(_ mode: FfiSandboxMode) -> Color {
        switch mode {
        case .off: return palette.fgMuted
        case .workspaceWrite: return palette.accentSky
        case .strictReadOnly: return palette.direct
        }
    }
}
