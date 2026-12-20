import AppKit
import Observation
import SwiftUI

// MARK: - 1-Click Personal Agent Setup Card (`OrbitPersonalAgentSetupCard`)

public struct OrbitPersonalAgentSetupCard: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let onOpenSettings: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var discoveredHosts: [RouterHostCapabilities] = []
    @State private var selectedHostId: String = ""
    @State private var selectedProviderSlug: String = "acp"
    @State private var isDiscovering: Bool = true
    @State private var isActivating: Bool = false
    @State private var errorMessage: String? = nil

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        onOpenSettings: @escaping () -> Void = {}
    ) {
        self.store = store
        self.preferences = preferences
        self.onOpenSettings = onOpenSettings
    }

    private var domainCapabilities: [OrbitRouterHostCapability] {
        discoveredHosts.map(OrbitBriefingBridgeHelpers.toDomainCapability)
    }

    private var recommendedCapability: OrbitRouterHostCapability? {
        OrbitPersonalAgentBriefingModel.selectRecommendedRouterHost(domainCapabilities)
    }

    private var activeTarget: RouterHostCapabilities? {
        if !selectedHostId.isEmpty,
           let matched = discoveredHosts.first(where: { $0.hostId == selectedHostId })
        {
            return matched
        }
        if let rec = recommendedCapability,
           let matched = discoveredHosts.first(where: { $0.hostId == rec.hostId })
        {
            return matched
        }
        return discoveredHosts.first
    }

    private var selectableProvidersForTarget: [(slug: String, label: String, isHermes: Bool)] {
        guard let target = activeTarget else {
            return [("claude_code", "Claude Code", false)]
        }
        var items: [(slug: String, label: String, isHermes: Bool)] = []
        if target.hermesInstalled {
            items.append(("acp", OrbitL10n.tr("Hermes (Recommended)"), true))
        }
        for provider in target.availableProviders {
            let slug = OrbitBriefingBridgeHelpers.providerSlug(provider)
            if slug == "acp" && target.hermesInstalled { continue }
            if !items.contains(where: { $0.slug == slug }) {
                items.append((slug, OrbitBriefingBridgeHelpers.providerLabel(for: slug), false))
            }
        }
        if items.isEmpty {
            items.append(("claude_code", "Claude Code", false))
        }
        return items
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let target = activeTarget
        let isRecommendedSelected = target?.hostId == recommendedCapability?.hostId

        VStack(alignment: .leading, spacing: 18) {
            // Hero Header
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(palette.subtleFill)
                        .frame(width: 40, height: 40)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                    Image(systemName: OrbitMacSidebarNavIcon.personalAgent)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(OrbitL10n.tr("briefing.setupTitle", defaultValue: "Set up Personal Agent"))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                    Text(
                        OrbitL10n.tr(
                            "briefing.setupDescription",
                            defaultValue: "Run one persistent coordinator across your hosts to dispatch workers, pre-review medium-risk approvals, and surface only the decisions that need you."
                        )
                    )
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Host Discovery / Selection Box
            if isDiscovering {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(OrbitL10n.tr("briefing.setupDiscovering", defaultValue: "Checking connected hosts…"))
                        .font(.system(size: 13))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
            } else if let target {
                VStack(alignment: .leading, spacing: 12) {
                    // Host Picker Row
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(OrbitL10n.tr("Router Host").uppercased())
                                .font(.system(size: 11, weight: .semibold))
                                .tracking(0.5)
                                .foregroundStyle(palette.fgMuted)
                            Spacer()
                            if isRecommendedSelected {
                                Text(OrbitL10n.tr("Recommended"))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.direct)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(palette.direct.opacity(0.12), in: Capsule())
                            }
                        }

                        if discoveredHosts.count > 1 {
                            Picker(OrbitL10n.tr("Router Host"), selection: $selectedHostId) {
                                ForEach(discoveredHosts, id: \.hostId) { host in
                                    HStack(spacing: 6) {
                                        Text(host.hostName)
                                        if !host.online {
                                            Text("(\(OrbitL10n.tr("Offline")))")
                                        }
                                    }
                                    .tag(host.hostId)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .onChange(of: selectedHostId) { _, _ in
                                syncDefaultProviderForSelectedHost()
                            }
                        } else {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(target.online ? palette.direct : palette.fgMuted)
                                    .frame(width: 7, height: 7)
                                Text(target.hostName)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                Spacer()
                                Text(target.online ? OrbitL10n.tr("Online") : OrbitL10n.tr("Offline"))
                                    .font(.system(size: 12))
                                    .foregroundStyle(target.online ? palette.direct : palette.fgMuted)
                            }
                        }

                        // Capability chips
                        HStack(spacing: 6) {
                            capabilityChip(
                                target.isLocal
                                    ? OrbitL10n.tr("briefing.setupTagLocal", defaultValue: "This machine")
                                    : OrbitL10n.tr("briefing.setupTagAlwaysOn", defaultValue: "Always-on"),
                                icon: target.isLocal ? "laptopcomputer" : "server.rack",
                                palette: palette
                            )
                            if target.hermesInstalled {
                                let versionSuffix = target.hermesVersion.map { " \($0)" } ?? ""
                                capabilityChip(
                                    "Hermes\(versionSuffix)",
                                    icon: "sparkles",
                                    accent: palette.direct,
                                    palette: palette
                                )
                            }
                            if target.hermesHasExistingMemory {
                                capabilityChip(
                                    OrbitL10n.tr("Memory Ready"),
                                    lucide: .brain,
                                    palette: palette
                                )
                            }
                        }

                        if let reason = target.recommendationReason?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !reason.isEmpty
                        {
                            Text(reason)
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgMuted)
                        }
                    }

                    OrbitMacHairline()

                    // Provider Picker Row
                    HStack(spacing: 10) {
                        Text(OrbitL10n.tr("Engine"))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                        Spacer()
                        Picker(OrbitL10n.tr("Engine"), selection: $selectedProviderSlug) {
                            ForEach(selectableProvidersForTarget, id: \.slug) { item in
                                Text(item.label).tag(item.slug)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(maxWidth: 220)
                    }
                }
                .padding(14)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "externaldrive.badge.xmark")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.fgMuted)
                    Text(OrbitL10n.tr("No online hosts available. Connect or pair a host in Settings first."))
                        .font(.system(size: 13))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if let errorMessage, !errorMessage.isEmpty {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.danger)
                        .padding(.top, 1)
                    Text(errorMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.danger.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.danger.opacity(0.28), lineWidth: 0.5)
                )
            }

            // Primary 1-Click Activate + Secondary Settings
            VStack(spacing: 8) {
                Button {
                    Task { @MainActor in
                        await activatePersonalAgent()
                    }
                } label: {
                    HStack(spacing: 8) {
                        if isActivating {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        Text(
                            isActivating
                                ? OrbitL10n.tr("briefing.setupEnabling", defaultValue: "Enabling…")
                                : (target.map { OrbitL10n.fmtKey("briefing.setupEnableOnHost", defaultValue: "Enable on %@", $0.hostName) }
                                    ?? OrbitL10n.tr("briefing.setupEnableDefault", defaultValue: "Enable Personal Agent"))
                        )
                        .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(palette.onPrimary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(
                        palette.primary.opacity((isDiscovering || isActivating || target?.online != true) ? 0.45 : 1.0),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(isDiscovering || isActivating || target?.online != true)

                Button(action: onOpenSettings) {
                    HStack(spacing: 6) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 12, weight: .medium))
                        Text(OrbitL10n.tr("briefing.setupCustomSettings", defaultValue: "Custom settings"))
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(palette.fgSecondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(22)
        .frame(maxWidth: 460)
        .modifier(OrbitOverviewSurfaceModifier(isDocked: true, cornerRadius: 16, palette: palette))
        .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: isDiscovering)
        .task(id: store.fleet.hosts.count) {
            await discoverHosts()
        }
    }

    @ViewBuilder
    private func capabilityChip(
        _ label: String,
        icon: String? = nil,
        lucide: OrbitLucideGlyph? = nil,
        accent: Color? = nil,
        palette: OrbitPalette
    ) -> some View {
        HStack(spacing: 4) {
            if let lucide {
                OrbitLucideIcon(lucide, size: 11)
            } else if let icon {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .medium))
            }
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(accent ?? palette.fgSecondary)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background((accent ?? palette.fgMuted).opacity(0.11), in: Capsule())
    }

    private func discoverHosts() async {
        guard let core = store.session?.core else {
            isDiscovering = false
            return
        }
        isDiscovering = true
        errorMessage = nil
        do {
            let hosts = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.discoverFleetRouterHosts()
            }
            guard !Task.isCancelled else { return }
            discoveredHosts = hosts
            if let rec = OrbitPersonalAgentBriefingModel.selectRecommendedRouterHost(
                hosts.map(OrbitBriefingBridgeHelpers.toDomainCapability)
            ) {
                if selectedHostId.isEmpty || !hosts.contains(where: { $0.hostId == selectedHostId }) {
                    selectedHostId = rec.hostId
                }
            } else if let first = hosts.first, selectedHostId.isEmpty {
                selectedHostId = first.hostId
            }
            syncDefaultProviderForSelectedHost()
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
        isDiscovering = false
    }

    private func syncDefaultProviderForSelectedHost() {
        guard let target = activeTarget else { return }
        if target.hermesInstalled {
            selectedProviderSlug = "acp"
        } else if let first = target.availableProviders.first {
            selectedProviderSlug = OrbitBriefingBridgeHelpers.providerSlug(first)
        } else {
            selectedProviderSlug = "claude_code"
        }
    }

    private func activatePersonalAgent() async {
        guard let target = activeTarget,
              target.online,
              !isActivating,
              let core = store.session?.core,
              let desktop = store.session?.desktop
        else {
            return
        }

        isActivating = true
        errorMessage = nil
        defer { isActivating = false }

        let targetHostId = target.hostId
        let chosenProvider = selectedProviderSlug
        let chosenAcpAgentId: String? = (chosenProvider == "acp") ? "hermes" : nil
        let hasExistingRouter = target.activeRouterAgentId != nil

        do {
            let existingConfig: OrbitPersonalRouterConfigPayload? = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                do {
                    let raw = try desktop.getPersonalRouterStatusJson(hostId: targetHostId)
                    guard let data = raw.data(using: .utf8) else {
                        if hasExistingRouter {
                            throw NSError(
                                domain: "OrbitPersonalAgent",
                                code: 1,
                                userInfo: [
                                    NSLocalizedDescriptionKey: "Failed to decode existing Personal Router status response."
                                ]
                            )
                        }
                        return nil
                    }
                    let decoded = try JSONDecoder().decode(OrbitPersonalRouterStatusResponse.self, from: data)
                    if hasExistingRouter && decoded.config == nil {
                        throw NSError(
                            domain: "OrbitPersonalAgent",
                            code: 2,
                            userInfo: [
                                NSLocalizedDescriptionKey: "Existing Personal Router configuration was missing from host status response."
                            ]
                        )
                    }
                    return decoded.config
                } catch {
                    if hasExistingRouter {
                        throw error
                    }
                    return nil
                }
            }

            let configPayload = OrbitPersonalRouterConfigPayload(
                enabled: true,
                routerAgentId: existingConfig?.routerAgentId ?? target.activeRouterAgentId,
                provider: chosenProvider,
                acpAgentId: chosenAcpAgentId,
                model: (existingConfig?.provider == chosenProvider) ? existingConfig?.model : nil,
                effort: (existingConfig?.provider == chosenProvider) ? existingConfig?.effort : nil,
                cwd: existingConfig?.cwd,
                scope: existingConfig?.scope ?? "global_fleet",
                preReviewMode: existingConfig?.preReviewMode ?? "medium_risk_only",
                shareHostHermesMemory: existingConfig?.shareHostHermesMemory ?? true,
                soulPromptOverride: existingConfig?.soulPromptOverride,
                externalWebhookUrl: existingConfig?.externalWebhookUrl,
                hasExternalWebhookSecret: existingConfig?.hasExternalWebhookSecret ?? false
            )

            let encodedData = try JSONEncoder().encode(configPayload)
            guard let configJson = String(data: encodedData, encoding: .utf8) else {
                errorMessage = OrbitL10n.tr("Failed to encode Personal Router configuration")
                return
            }

            let responseJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.configurePersonalRouterJson(
                    hostId: targetHostId,
                    configJson: configJson,
                    externalWebhookSecret: nil,
                    activate: true
                )
            }

            var resolvedAgentId = target.activeRouterAgentId
            if let data = responseJson.data(using: .utf8) {
                do {
                    let decoded = try JSONDecoder().decode(OrbitPersonalRouterStatusResponse.self, from: data)
                    if let createdId = decoded.routerAgent?.agentId, !createdId.isEmpty {
                        resolvedAgentId = createdId
                    }
                } catch {
                    // Preserve fallback to `target.activeRouterAgentId` when older daemon response omits `router_agent`.
                }
            }

            let nowMs = UInt64(max(0, Int64(Date().timeIntervalSince1970 * 1_000)))
            let selection = FfiPrimaryRouterSelection(
                hostId: targetHostId,
                agentId: resolvedAgentId,
                updatedAtMs: nowMs
            )
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.setPrimaryRouterSelection(selection: selection)
            }

            store.sidebarPrefs.primaryRouterHostId = targetHostId
            await store.fleet.refreshHostDetail(hostId: targetHostId, core: core)
            await store.fleet.refreshSidebar(core: core)
            await store.refreshPersonalAgentBriefing(openIfDiscovered: true)
            store.showToast(
                OrbitL10n.fmt("Personal Agent active on %@", target.hostName),
                style: .success
            )

            if let agentId = resolvedAgentId, !agentId.isEmpty {
                store.selectSession(hostId: targetHostId, agentId: agentId)
            } else if let ref = store.resolvedPersonalAgentRef {
                store.selectSession(hostId: ref.hostId, agentId: ref.agentId)
            }
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}

// MARK: - Dismissible "While you were away" Banner (`OrbitPersonalAgentAwayBanner`)

public struct OrbitPersonalAgentAwayBanner: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let activityEntries: [FfiPersonalAgentActivityEntry]
    public let onDismiss: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dismissedForVisitMs: UInt64? = nil

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        activityEntries: [FfiPersonalAgentActivityEntry] = [],
        onDismiss: (() -> Void)? = nil
    ) {
        self.store = store
        self.preferences = preferences
        self.activityEntries = activityEntries
        self.onDismiss = onDismiss
    }

    private var resolvedTargetHostId: String {
        store.resolvedPersonalAgentRef?.hostId
            ?? store.sidebarPrefs.primaryRouterHostId
            ?? store.fleet.selectedHostId
            ?? store.fleet.hosts.first?.hostId
            ?? "fleet"
    }

    private var effectiveLastVisitMs: UInt64 {
        let targetHost = resolvedTargetHostId
        if let perHost = store.sidebarPrefs.paLastVisitMsByHost[targetHost], perHost > 0 {
            return perHost
        }
        return store.sidebarPrefs.paLastVisitMs
    }

    private var summaryMetrics: (completed: Int, needsYou: Int, autoHandled: Int, shouldShow: Bool) {
        let briefing = store.personalAgentBriefing
        let lastVisitU64 = effectiveLastVisitMs
        let lastVisitMs = Int64(lastVisitU64)
        let sinceSummary = OrbitPersonalAgentBriefingModel.computeSinceLastVisitSummary(
            coreCompleted: Int(briefing?.sinceLastVisit.completed ?? 0),
            coreAutoHandled: Int(briefing?.sinceLastVisit.autoHandled ?? 0),
            filteredActivityTimestampsMs: activityEntries.map(\.timestampMs),
            previousVisitMs: lastVisitMs > 0 ? lastVisitMs : nil
        )
        let needsYou = Int(briefing?.counts.needsYou ?? 0)

        var recentCompletedFromLive = 0
        if lastVisitMs > 0, let briefing {
            for mission in briefing.missions {
                if mission.updatedAtMs > lastVisitMs && mission.state == .done {
                    recentCompletedFromLive += 1
                }
            }
        }
        let completed = max(sinceSummary.completed, recentCompletedFromLive)
        let hasRecentActivity = completed > 0 || sinceSummary.autoHandled > 0 || needsYou > 0
        let isDismissed = dismissedForVisitMs == lastVisitU64
        return (completed, needsYou, sinceSummary.autoHandled, hasRecentActivity && !isDismissed)
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let metrics = summaryMetrics

        if metrics.shouldShow {
            let targetHostId = resolvedTargetHostId

            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "clock.badge.checkmark")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(metrics.needsYou > 0 ? palette.warning : palette.direct)

                VStack(alignment: .leading, spacing: 2) {
                    Text(bannerSummaryLine(completed: metrics.completed, needsYou: metrics.needsYou, autoHandled: metrics.autoHandled))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(2)
                }

                Spacer(minLength: 6)

                OrbitMacPillButton(
                    title: OrbitL10n.tr("Mark Caught Up"),
                    systemImage: "checkmark"
                ) {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                        store.recordPersonalAgentVisit(hostId: targetHostId)
                        dismissedForVisitMs = effectiveLastVisitMs
                        onDismiss?()
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        (metrics.needsYou > 0 ? palette.warning : palette.borderDefault).opacity(0.45),
                        lineWidth: 0.5
                    )
            )
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    private func bannerSummaryLine(completed: Int, needsYou: Int, autoHandled: Int) -> String {
        var parts: [String] = []
        parts.append("\(completed) \(OrbitL10n.tr("completed"))")
        parts.append("\(needsYou) \(OrbitL10n.tr("need you"))")
        if autoHandled > 0 {
            parts.append("\(autoHandled) \(OrbitL10n.tr("auto-handled"))")
        }
        return "\(OrbitL10n.tr("While you were away")): \(parts.joined(separator: " · "))"
    }
}
