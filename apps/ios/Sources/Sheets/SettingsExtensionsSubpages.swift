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

// MARK: - Shared Native Inset-Grouped Subpage Primitives

struct OrbitSubpageIndexedItem<Value>: Identifiable {
    let id: String
    let value: Value
}

func orbitStableItems<Value>(
    _ items: [Value],
    key: (Value) -> String
) -> [OrbitSubpageIndexedItem<Value>] {
    var counts: [String: Int] = [:]
    counts.reserveCapacity(items.count)
    return items.map { item in
        let base = key(item)
        let next = (counts[base] ?? 0) + 1
        counts[base] = next
        let uniqueId = next == 1 ? base : "\(base)#\(next)"
        return OrbitSubpageIndexedItem(id: uniqueId, value: item)
    }
}

struct OrbitSubpageSectionHeader: View {
    let title: String
    var trailingTitle: String? = nil
    var trailingSystemImage: String? = nil
    var trailingIsCapsule: Bool = false
    var trailingBadgeText: String? = nil
    var trailingBadgeColor: Color? = nil
    var trailingAccessibilityLabel: String? = nil
    var trailingAction: (() -> Void)? = nil

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: OrbitSpacing.sm) {
            Text(title)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgMuted)
                .textCase(.uppercase)
                .monospacedDigit()
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: OrbitSpacing.xs)

            if let trailingBadgeText, !trailingBadgeText.isEmpty {
                Text(trailingBadgeText)
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(trailingBadgeColor ?? palette.fgSecondary)
                    .textCase(nil)
            } else if let trailingTitle, let trailingAction {
                Button(action: trailingAction) {
                    Group {
                        if trailingIsCapsule {
                            HStack(spacing: OrbitSpacing.xs) {
                                if let trailingSystemImage {
                                    Image(systemName: trailingSystemImage)
                                        .font(OrbitTypography.iconMicro)
                                        .accessibilityHidden(true)
                                }
                                Text(trailingTitle)
                                    .font(OrbitTypography.meta(.semibold))
                            }
                            .foregroundStyle(palette.fgPrimary)
                            .padding(.horizontal, OrbitSpacing.md)
                            .padding(.vertical, 5)
                            .frame(minHeight: 28)
                            .background(palette.elevated, in: Capsule())
                            .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                        } else {
                            HStack(spacing: OrbitSpacing.xs) {
                                if let trailingSystemImage {
                                    Image(systemName: trailingSystemImage)
                                        .font(OrbitTypography.iconMicro)
                                        .accessibilityHidden(true)
                                }
                                Text(trailingTitle)
                                    .font(OrbitTypography.meta(.semibold))
                            }
                            .foregroundStyle(palette.accentSky)
                            .monospacedDigit()
                        }
                    }
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .textCase(nil)
                .accessibilityLabel(trailingAccessibilityLabel ?? trailingTitle)
            }
        }
    }
}

struct OrbitSubpageEmptyRow: View {
    let icon: String
    let title: String
    var subtitle: String? = nil

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        VStack {
            if #available(iOS 17.0, *) {
                ContentUnavailableView {
                    Label {
                        Text(title)
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                    } icon: {
                        Image(systemName: icon)
                            .font(OrbitTypography.icon)
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                    }
                } description: {
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                .padding(.vertical, OrbitSpacing.xs)
            } else {
                VStack(spacing: OrbitSpacing.sm) {
                    Image(systemName: icon)
                        .font(OrbitTypography.icon)
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 40, height: 40)
                        .background(palette.subtleFill, in: Circle())
                        .accessibilityHidden(true)

                    Text(title)
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .multilineTextAlignment(.center)

                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, OrbitSpacing.lg)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

struct OrbitSubpageLoadingRow: View {
    var message: String = OrbitL10n.tr("Loading…")

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: OrbitSpacing.sm) {
            OrbitSpinnerRingView(color: palette.fgSecondary, size: 14)
                .accessibilityHidden(true)
            Text(message)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgMuted)
            Spacer(minLength: 0)
        }
        .padding(.vertical, OrbitSpacing.xs)
        .frame(minHeight: OrbitSpacing.hitTarget - 16)
        .accessibilityElement(children: .combine)
    }
}

struct OrbitSubpageErrorRow: View {
    let message: String

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(alignment: .top, spacing: OrbitSpacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(OrbitTypography.iconSmall)
                .foregroundStyle(palette.danger)
                .padding(.top, 1)
                .accessibilityHidden(true)
            Text(message)
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.danger)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

extension View {
    func orbitSubpageRowSurface(
        _ palette: OrbitPalette,
        focusKey: String? = nil,
        activeFocusKey: String? = nil,
        insets: EdgeInsets? = nil
    ) -> some View {
        self
            .listRowInsets(insets)
            .listRowSeparatorTint(palette.hairline)
            .listRowBackground(
                Group {
                    if let focusKey {
                        palette.elevated
                            .orbitSettingsFocusHighlight(focusKey, activeFocusKey: activeFocusKey)
                    } else {
                        palette.elevated
                    }
                }
            )
    }

    func orbitSubpageClearRow(
        insets: EdgeInsets = EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
    ) -> some View {
        self
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(insets)
    }

    func orbitSubpageListStyle(_ palette: OrbitPalette) -> some View {
        self
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(palette.groupedCanvas.ignoresSafeArea())
            .orbitSoftScrollEdgeEffect()
    }
}

// MARK: - Shared Extension Scope & Read-Only Controls

private struct OrbitExtensionRequestScope: Equatable {
    let hostId: String
    let rootEpoch: UInt64
    let hostEpoch: UInt64
    let cwd: String?

    func hasSameHostContext(as other: OrbitExtensionRequestScope?) -> Bool {
        guard let other else { return false }
        return hostId == other.hostId && rootEpoch == other.rootEpoch && hostEpoch == other.hostEpoch
    }
}

private struct OrbitExtensionScopeControls: View {
    let title: String
    let cwds: [String]
    let effectiveCwd: String?
    var includeProjectScope: Binding<Bool>? = nil
    var showSingleCwd: Bool = false
    let onSelectCwd: (String) -> Void

    @Environment(\.orbitPalette) private var palette

    private var shouldShowCwdStrip: Bool {
        guard includeProjectScope?.wrappedValue ?? true else { return false }
        return showSingleCwd ? !cwds.isEmpty : cwds.count > 1
    }

    var body: some View {
        Section {
            if let includeBinding = includeProjectScope {
                Picker(title, selection: includeBinding) {
                    Text(OrbitL10n.tr("Project + Host")).tag(true)
                    Text(OrbitL10n.tr("Host Only")).tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(minHeight: OrbitSpacing.hitTarget)
                .onChange(of: includeBinding.wrappedValue) { _ in
                    OrbitHaptics.trigger(.selection)
                }
                .orbitSubpageClearRow()
            }

            if shouldShowCwdStrip {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: OrbitSpacing.sm) {
                        ForEach(cwds, id: \.self) { cwd in
                            let selected = (effectiveCwd == cwd)
                            Button {
                                OrbitHaptics.trigger(.selection)
                                onSelectCwd(cwd)
                            } label: {
                                Text(orbitCompactPathLabel(cwd))
                                    .font(OrbitTypography.meta(selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? palette.onPrimary : palette.fgSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .padding(.horizontal, OrbitSpacing.md)
                                    .padding(.vertical, 6)
                                    .frame(minHeight: 32)
                                    .background(selected ? palette.primary : palette.elevated, in: Capsule())
                                    .overlay(
                                        Capsule().strokeBorder(
                                            selected ? Color.clear : palette.hairline,
                                            lineWidth: 0.5
                                        )
                                    )
                                    .frame(minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(cwd)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                    .padding(.horizontal, 1)
                }
                .orbitSubpageClearRow()
            }
        } header: {
            OrbitSubpageSectionHeader(title: title)
        }
    }
}

private struct OrbitReadOnlyBannerRow: View {
    let message: String

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: OrbitSpacing.sm) {
            Text(OrbitL10n.tr("Read-Only"))
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.fgSecondary)
                .padding(.horizontal, OrbitSpacing.sm)
                .padding(.vertical, OrbitSpacing.xs)
                .background(palette.elevated, in: Capsule())
                .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                .fixedSize()
            Text(message)
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgMuted)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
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
            store.showToast(msg)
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
    @State private var mutationTasks: [String: Task<Void, Never>] = [:]
    @State private var isLoading = false
    @State private var errorMessage: String? = nil
    @State private var loadNonce: UInt64 = 0
    @State private var requestGeneration: UInt64 = 0
    @State private var loadedScope: OrbitExtensionRequestScope?

    private static let rowInsets = EdgeInsets(top: 12, leading: OrbitSpacing.lg, bottom: 12, trailing: OrbitSpacing.lg)

    private var currentScope: OrbitExtensionRequestScope {
        OrbitExtensionRequestScope(
            hostId: hostId,
            rootEpoch: rootEpoch,
            hostEpoch: store.hostSelectionEpoch,
            cwd: nil
        )
    }

    var body: some View {
        let scope = currentScope

        List {
            if let errorMessage, !errorMessage.isEmpty {
                Section {
                    OrbitSubpageErrorRow(message: errorMessage)
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            }

            if isLoading && plugins.isEmpty {
                Section {
                    OrbitSubpageLoadingRow(message: OrbitL10n.tr("Loading plugins…"))
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            } else if plugins.isEmpty && (errorMessage == nil || errorMessage?.isEmpty == true) {
                Section {
                    OrbitSubpageEmptyRow(
                        icon: "puzzlepiece.extension",
                        title: OrbitL10n.tr("No plugins installed"),
                        subtitle: OrbitL10n.tr("WASM plugins installed under $ORBIT_HOME/plugins on this host appear here.")
                    )
                    .orbitSubpageRowSurface(palette, focusKey: "plugins", activeFocusKey: focusKey, insets: Self.rowInsets)
                }
            } else if !plugins.isEmpty {
                Section {
                    ForEach(Array(plugins.enumerated()), id: \.element.manifest.id) { idx, plugin in
                        pluginRow(plugin)
                            .orbitSubpageRowSurface(
                                palette,
                                focusKey: idx == 0 ? "plugins" : nil,
                                activeFocusKey: focusKey,
                                insets: Self.rowInsets
                            )
                    }
                } header: {
                    OrbitSubpageSectionHeader(
                        title: OrbitL10n.fmt("%d Installed", plugins.count)
                    )
                }
            }
        }
        .orbitSubpageListStyle(palette)
        .navigationTitle(OrbitL10n.tr("Plugins"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await OrbitSettingsRefreshHelper.settle {
                await reloadPlugins(showSpinnerIfEmpty: false, expectedScope: currentScope)
            }
        }
        .task(id: scope) {
            if loadedScope != scope {
                cancelAllMutationTasks()
                requestGeneration &+= 1
                loadedScope = scope
                plugins = []
                togglingIds = []
                errorMessage = nil
            }
            await reloadPlugins(showSpinnerIfEmpty: plugins.isEmpty, expectedScope: scope)
        }
        .onDisappear {
            cancelAllMutationTasks()
            requestGeneration &+= 1
            loadNonce &+= 1
            togglingIds = []
            isLoading = false
        }
    }

    private func pluginRow(_ plugin: FfiInstalledPlugin) -> some View {
        let pluginId = plugin.manifest.id
        let isBusy = togglingIds.contains(pluginId)
        let toolCount = plugin.manifest.mcpOps.count
        let hookCount = plugin.manifest.capabilities.hookEvents.count

        return HStack(alignment: .center, spacing: OrbitSpacing.md) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                HStack(spacing: 6) {
                    Text(plugin.manifest.name)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    Text("v\(plugin.manifest.version)")
                        .font(OrbitTypography.code())
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()
                        .fixedSize()
                }

                if !plugin.manifest.description.isEmpty {
                    Text(plugin.manifest.description)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(2)
                }

                HStack(spacing: OrbitSpacing.sm) {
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
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .accessibilityLabel(OrbitL10n.tr("Loading…"))
            } else {
                Toggle(OrbitL10n.fmt("Enable %@", plugin.manifest.name), isOn: Binding(
                    get: { plugin.enabled },
                    set: { next in
                        startTogglePlugin(plugin, enabled: next)
                    }
                ))
                .labelsHidden()
                .fixedSize()
                .tint(palette.direct)
                .frame(minHeight: OrbitSpacing.hitTarget)
            }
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
    private func reloadPlugins(showSpinnerIfEmpty: Bool, expectedScope: OrbitExtensionRequestScope) async {
        loadNonce &+= 1
        let nonce = loadNonce
        let generation = requestGeneration
        if showSpinnerIfEmpty && plugins.isEmpty {
            isLoading = true
        }
        defer {
            if loadNonce == nonce, requestGeneration == generation {
                isLoading = false
            }
        }
        errorMessage = nil
        let outcome = await store.fetchPlugins(hostId: expectedScope.hostId)
        guard !Task.isCancelled,
              loadNonce == nonce,
              requestGeneration == generation,
              loadedScope == expectedScope,
              currentScope == expectedScope else { return }
        switch outcome {
        case .success(let items):
            plugins = items
        case .stale:
            break
        case .failure(let msg):
            errorMessage = msg
        }
    }

    @MainActor
    private func startTogglePlugin(_ plugin: FfiInstalledPlugin, enabled: Bool) {
        let scope = currentScope
        let pluginId = plugin.manifest.id
        guard loadedScope == scope, !togglingIds.contains(pluginId) else { return }
        mutationTasks[pluginId] = Task { @MainActor in
            await togglePlugin(plugin, enabled: enabled, scope: scope)
        }
    }

    @MainActor
    private func togglePlugin(
        _ plugin: FfiInstalledPlugin,
        enabled: Bool,
        scope: OrbitExtensionRequestScope
    ) async {
        let pluginId = plugin.manifest.id
        let generation = requestGeneration
        guard loadedScope == scope, !togglingIds.contains(pluginId) else { return }
        togglingIds.insert(pluginId)
        defer {
            if requestGeneration == generation {
                togglingIds.remove(pluginId)
                mutationTasks.removeValue(forKey: pluginId)
            }
        }
        OrbitHaptics.trigger(.selection)
        let outcome = await store.setPluginEnabled(hostId: scope.hostId, pluginId: pluginId, enabled: enabled)
        guard !Task.isCancelled,
              requestGeneration == generation,
              loadedScope == scope,
              currentScope == scope else { return }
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
    @State private var requestGeneration: UInt64 = 0
    @State private var loadedScope: OrbitExtensionRequestScope?

    private static let rowInsets = EdgeInsets(top: 12, leading: OrbitSpacing.lg, bottom: 12, trailing: OrbitSpacing.lg)
    private static let pathRowInsets = EdgeInsets(top: 10, leading: OrbitSpacing.lg, bottom: 10, trailing: OrbitSpacing.lg)

    private var currentScope: OrbitExtensionRequestScope {
        OrbitExtensionRequestScope(
            hostId: hostId,
            rootEpoch: rootEpoch,
            hostEpoch: store.hostSelectionEpoch,
            cwd: nil
        )
    }

    var body: some View {
        let scope = currentScope

        List {
            Section {
                OrbitReadOnlyBannerRow(
                    message: OrbitL10n.tr("Configured on the host daemon to enforce filesystem & network boundaries.")
                )
                .orbitSubpageClearRow(insets: EdgeInsets(top: OrbitSpacing.xs, leading: 2, bottom: OrbitSpacing.xs, trailing: 2))
            }

            if let errorMessage, !errorMessage.isEmpty {
                Section {
                    OrbitSubpageErrorRow(message: errorMessage)
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            }

            if isLoading && !hasLoaded {
                Section {
                    OrbitSubpageLoadingRow(message: OrbitL10n.tr("Loading OS sandbox policy…"))
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            } else if let policy {
                Section {
                    summaryRow(
                        label: OrbitL10n.tr("Sandbox Mode"),
                        value: sandboxModeLabel(policy.mode),
                        tone: sandboxModeTone(policy.mode)
                    )
                    .orbitSubpageRowSurface(palette, focusKey: "sandbox", activeFocusKey: focusKey, insets: Self.rowInsets)

                    summaryRow(
                        label: OrbitL10n.tr("Network Access"),
                        value: policy.allowNetwork ? OrbitL10n.tr("Allowed") : OrbitL10n.tr("Blocked"),
                        tone: policy.allowNetwork ? palette.warning : palette.direct
                    )
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                } header: {
                    OrbitSubpageSectionHeader(title: OrbitL10n.tr("Policy Overview"))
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
                Section {
                    OrbitSubpageEmptyRow(
                        icon: "lock.shield",
                        title: OrbitL10n.tr("OS Sandbox Disabled"),
                        subtitle: OrbitL10n.tr("No explicit OS-level sandbox policy is active on this host.")
                    )
                    .orbitSubpageRowSurface(palette, focusKey: "sandbox", activeFocusKey: focusKey, insets: Self.rowInsets)
                }
            }
        }
        .orbitSubpageListStyle(palette)
        .navigationTitle(OrbitL10n.tr("OS Sandbox"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await OrbitSettingsRefreshHelper.settle {
                await reloadSandbox(showSpinnerIfEmpty: false, expectedScope: currentScope)
            }
        }
        .task(id: scope) {
            if loadedScope != scope {
                requestGeneration &+= 1
                loadedScope = scope
                policy = nil
                hasLoaded = false
                errorMessage = nil
            }
            await reloadSandbox(showSpinnerIfEmpty: !hasLoaded, expectedScope: scope)
        }
        .onDisappear {
            requestGeneration &+= 1
            loadNonce &+= 1
            isLoading = false
        }
    }

    private func summaryRow(label: String, value: String, tone: Color) -> some View {
        HStack(spacing: OrbitSpacing.md) {
            Text(label)
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgPrimary)
            Spacer(minLength: OrbitSpacing.sm)
            Text(value)
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(tone)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(tone.opacity(0.14), in: Capsule())
                .fixedSize()
        }
        .accessibilityElement(children: .combine)
    }

    private func pathListSection(title: String, items: [String], emptyText: String) -> some View {
        let stableEntries = orbitStableItems(items) { $0 }
        return Section {
            if stableEntries.isEmpty {
                Text(emptyText)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            } else {
                ForEach(stableEntries) { entry in
                    Text(entry.value)
                        .font(OrbitTypography.code())
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .orbitSubpageRowSurface(palette, insets: Self.pathRowInsets)
                }
            }
        } header: {
            OrbitSubpageSectionHeader(title: title)
        }
    }

    @MainActor
    private func reloadSandbox(showSpinnerIfEmpty: Bool, expectedScope: OrbitExtensionRequestScope) async {
        loadNonce &+= 1
        let nonce = loadNonce
        let generation = requestGeneration
        if showSpinnerIfEmpty && !hasLoaded {
            isLoading = true
        }
        defer {
            if loadNonce == nonce, requestGeneration == generation {
                isLoading = false
            }
        }
        errorMessage = nil
        let outcome = await store.fetchSandboxConfig(hostId: expectedScope.hostId)
        guard !Task.isCancelled,
              loadNonce == nonce,
              requestGeneration == generation,
              loadedScope == expectedScope,
              currentScope == expectedScope else { return }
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
