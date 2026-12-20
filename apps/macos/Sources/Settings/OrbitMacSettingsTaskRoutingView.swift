import Foundation
import SwiftUI

// MARK: - 4. OrbitMacSettingsTaskRoutingView (Structured 10-Role Policy Editor)

public struct OrbitMacSettingsTaskRoutingView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    var highlightedSettingId: String? = nil
    var jumpNonce: UInt64 = 0

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    @State private var snapshot: WireTaskRoutingSnapshot?
    @State private var domainPolicy = OrbitTaskRoutingPolicy()
    @State private var policyVersion: UInt32 = 2
    @State private var projectPins: [WireProjectRoutePin] = []
    @State private var roleModeBySlug: [String: String] = [:]

    @State private var customSourceUrl: String = ""
    @State private var rawJsonDraft: String = ""
    @State private var isAdvancedJsonExpanded: Bool = false
    @State private var isLoading: Bool = false
    @State private var isSaving: Bool = false
    @State private var isPullingRecommended: Bool = false
    @State private var errorMessage: String?

    public init(
        store: OrbitMacAppStore,
        hostId: String?,
        highlightedSettingId: String? = nil,
        jumpNonce: UInt64 = 0
    ) {
        self.store = store
        self.hostId = hostId
        self.highlightedSettingId = highlightedSettingId
        self.jumpNonce = jumpNonce
    }

    private var resolvedHostId: String? {
        OrbitSettingsHostScope.resolveHostId(explicit: hostId, store: store)
    }

    private func isCurrentHost(_ capturedHostId: String?) -> Bool {
        OrbitSettingsHostScope.isActiveHost(capturedHostId, resolvedHostId: resolvedHostId, store: store)
    }

    private var hostDetail: FfiHostDetail? {
        guard let hid = resolvedHostId else { return nil }
        return store.fleet.detail(forHostId: hid)
    }

    private var cachedPolicyJson: String {
        store.taskRoutingPolicyJson(forHostId: resolvedHostId)
    }

    private var availableProviderSlugs: [String] {
        var slugs: [String] = []
        for catalog in (hostDetail?.providerCatalogs ?? []) {
            let s = OrbitSettingsProviderCatalog.providerSlug(catalog.provider)
            if !slugs.contains(s) { slugs.append(s) }
        }
        for opt in OrbitSettingsProviderCatalog.allSelectableProviders where !slugs.contains(opt.slug) {
            slugs.append(opt.slug)
        }
        return slugs
    }

    private var hasAnyCustomOverrides: Bool {
        OrbitTaskRoutingModel.hasCustomRoutingOverrides(domainPolicy)
            || domainPolicy.roleRules.contains(where: { $0.effort != nil })
    }

    public var body: some View {
        let _ = l10n.revision

        Group {
            if let hid = resolvedHostId {
                VStack(spacing: 0) {
                    headerToolbar(hostId: hid)
                    OrbitMacHairline()
                    if let errorMessage {
                        OrbitSettingsFeedbackBanner(
                            message: errorMessage,
                            tone: .danger,
                            onRetry: { Task { @MainActor in await reloadPolicyFromHost(hostId: hid) } },
                            onDismiss: { self.errorMessage = nil }
                        )
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                    }
                    OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
                        Form {
                            overviewAndPresetSection
                            tierOverridesSection
                            canonicalRolesSection
                            recommendedSourceSection(hostId: hid)
                            advancedJsonSection(hostId: hid)
                        }
                        .formStyle(.grouped)
                    }
                }
                .onAppear {
                    if !cachedPolicyJson.isEmpty {
                        decodeSnapshotJson(cachedPolicyJson)
                    }
                }
                .onChange(of: cachedPolicyJson) { _, nextJson in
                    if !nextJson.isEmpty && !isSaving && !isPullingRecommended {
                        decodeSnapshotJson(nextJson)
                    }
                }
            } else {
                OrbitSettingsEmptyHostPlaceholder(
                    title: OrbitL10n.tr("No Host Selected"),
                    subtitle: OrbitL10n.tr("Connect a host to configure 10-role subagent task routing.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func headerToolbar(hostId: String) -> some View {
        HStack(spacing: 10) {
            if let snap = snapshot {
                OrbitSettingsStatusBadge(
                    text: OrbitL10n.fmt("%d ready providers", snap.ready_provider_count),
                    tone: snap.ready_provider_count > 0 ? .success : .warning
                )
                OrbitSettingsStatusBadge(
                    text: OrbitL10n.fmt("%d families", snap.distinct_family_count),
                    tone: .info
                )
            }
            let overrideCount = countCustomOverridesIncludingEffort()
            if overrideCount > 0 {
                OrbitSettingsStatusBadge(
                    text: OrbitL10n.fmt("%d custom overrides", overrideCount),
                    tone: .warning
                )
            }
            Spacer()
            if isLoading || isSaving || isPullingRecommended {
                ProgressView().controlSize(.small)
            }
            if hasAnyCustomOverrides {
                Button(OrbitL10n.tr("Reset Overrides")) {
                    domainPolicy = OrbitTaskRoutingModel.buildResetPolicy(domainPolicy)
                    syncRawJsonDraft()
                }
                .controlSize(.small)
            }
            Button(OrbitL10n.tr("Save Policy")) {
                Task { @MainActor in await saveCurrentPolicy(hostId: hostId) }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isSaving)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func countCustomOverridesIncludingEffort() -> Int {
        guard domainPolicy.preset == .custom else { return 0 }
        return domainPolicy.roleRules.filter { rule in
            OrbitTaskRoutingModel.canonicalRoleSlugs.contains(rule.role)
                && (rule.preferredProviders.count == 1 || !rule.preferredModels.isEmpty || rule.effort != nil)
        }.count
    }

    @ViewBuilder
    private var overviewAndPresetSection: some View {
        Section {
            Toggle(OrbitL10n.tr("Enable 10-Role Subagent Auto-Routing"), isOn: $domainPolicy.enabled)
                .onChange(of: domainPolicy.enabled) { _, _ in syncRawJsonDraft() }

            Picker(
                OrbitL10n.tr("Routing Preset"),
                selection: Binding(
                    get: { domainPolicy.preset },
                    set: { nextPreset in
                        domainPolicy = OrbitTaskRoutingModel.buildPresetPolicy(domainPolicy, preset: nextPreset)
                        syncRawJsonDraft()
                    }
                )
            ) {
                Text(OrbitL10n.tr("Auto Zero-Config")).tag(OrbitTaskRoutingPreset.autoZeroConfig)
                Text(OrbitL10n.tr("Quality First")).tag(OrbitTaskRoutingPreset.qualityFirst)
                Text(OrbitL10n.tr("Cost Saver")).tag(OrbitTaskRoutingPreset.costSaver)
                Text(OrbitL10n.tr("Custom")).tag(OrbitTaskRoutingPreset.custom)
            }
            .pickerStyle(.segmented)
        } header: {
            Text(OrbitL10n.tr("Routing Posture"))
        }
    }

    @ViewBuilder
    private var tierOverridesSection: some View {
        Section {
            tierOverrideRow(
                title: OrbitL10n.tr("Orchestrator Tier"),
                subtitle: OrbitL10n.tr("Architecture, Research & QA Verification"),
                tier: .orchestrator,
                current: domainPolicy.orchestratorModel
            )
            .orbitSettingsScrollAnchor("settings.orchestratorModel", highlightedId: highlightedSettingId)

            tierOverrideRow(
                title: OrbitL10n.tr("Executor Tier"),
                subtitle: OrbitL10n.tr("Coding, Debugging, UI Design & Quick Tasks"),
                tier: .executor,
                current: domainPolicy.executorModel
            )
            .orbitSettingsScrollAnchor("settings.executorModel", highlightedId: highlightedSettingId)
        } header: {
            Text(OrbitL10n.tr("Tier Default Overrides"))
        }
    }

    private func tierOverrideRow(
        title: String,
        subtitle: String,
        tier: OrbitTaskRoutingTier,
        current: OrbitModelRouteOverride?
    ) -> some View {
        let selectedProvider = current?.provider ?? "__auto__"
        let selectedModel = current?.model ?? ""
        let selectedEffort = current?.effort
        let catalogModels = modelsForProviderSlug(selectedProvider)

        return VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Picker("", selection: Binding(
                    get: { selectedProvider },
                    set: { prov in
                        let next: OrbitModelRouteOverride? = (prov == "__auto__")
                            ? nil
                            : OrbitModelRouteOverride(provider: prov, model: nil, effort: selectedEffort)
                        domainPolicy = OrbitTaskRoutingModel.buildTierOverridePolicy(domainPolicy, tier: tier, selection: next)
                        syncRawJsonDraft()
                    }
                )) {
                    Text(OrbitL10n.tr("Auto")).tag("__auto__")
                    if !selectedProvider.isEmpty
                        && selectedProvider != "__auto__"
                        && !availableProviderSlugs.contains(selectedProvider) {
                        Text(OrbitSettingsProviderCatalog.providerLabel(selectedProvider)).tag(selectedProvider)
                    }
                    ForEach(availableProviderSlugs, id: \.self) { slug in
                        Text(OrbitSettingsProviderCatalog.providerLabel(slug)).tag(slug)
                    }
                }
                .labelsHidden()
                .frame(width: 150)

                if selectedProvider != "__auto__" {
                    Picker("", selection: Binding(
                        get: { selectedModel },
                        set: { model in
                            let next = OrbitModelRouteOverride(
                                provider: selectedProvider,
                                model: model.isEmpty ? nil : model,
                                effort: selectedEffort
                            )
                            domainPolicy = OrbitTaskRoutingModel.buildTierOverridePolicy(domainPolicy, tier: tier, selection: next)
                            syncRawJsonDraft()
                        }
                    )) {
                        Text(OrbitL10n.tr("Provider Default")).tag("")
                        if !selectedModel.isEmpty && !catalogModels.contains(where: { $0.id == selectedModel }) {
                            Text(selectedModel).tag(selectedModel)
                        }
                        ForEach(catalogModels, id: \.id) { spec in
                            Text(spec.label.isEmpty ? spec.id : spec.label).tag(spec.id)
                        }
                    }
                    .labelsHidden()
                    .frame(minWidth: 160)

                    Picker("", selection: Binding(
                        get: { selectedEffort },
                        set: { eff in
                            let next = OrbitModelRouteOverride(
                                provider: selectedProvider,
                                model: selectedModel.isEmpty ? nil : selectedModel,
                                effort: eff
                            )
                            domainPolicy = OrbitTaskRoutingModel.buildTierOverridePolicy(domainPolicy, tier: tier, selection: next)
                            syncRawJsonDraft()
                        }
                    )) {
                        Text(OrbitL10n.tr("Auto Effort")).tag(OrbitReasoningEffort?.none)
                        ForEach(OrbitReasoningEffort.allCases, id: \.self) { eff in
                            Text(eff.defaultLabel).tag(Optional(eff))
                        }
                    }
                    .labelsHidden()
                    .frame(width: 120)
                }
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private var canonicalRolesSection: some View {
        Section {
            ForEach(OrbitCanonicalTaskRole.allCases, id: \.self) { role in
                canonicalRoleRow(role: role)
            }
        } header: {
            Text(OrbitL10n.tr("10 Canonical Subagent Roles"))
        }
    }

    private func canonicalRoleRow(role: OrbitCanonicalTaskRole) -> some View {
        let slug = role.rawValue
        let effective = snapshot?.effective_routes.first(where: { $0.role == slug })
        let explicit = OrbitTaskRoutingModel.resolveRoleExplicitOverride(domainPolicy, role: slug)
        let rule = domainPolicy.roleRules.first(where: { $0.role == slug })
        let selectedProvider = explicit?.provider ?? "__auto__"
        let selectedModel = explicit?.model ?? ""
        let selectedEffort = explicit?.effort ?? rule?.effort
        let catalogModels = modelsForProviderSlug(selectedProvider)
        let effectiveRouteBridge = OrbitEffectiveTaskRoute(
            role: slug,
            mode: effective?.mode ?? roleModeBySlug[slug] ?? "accept_edits",
            effort: effective?.effort.flatMap(OrbitReasoningEffort.init(rawValue:)),
            preferDistinctFamily: effective?.prefer_distinct_family ?? (rule?.preferDistinctFamily ?? false),
            fanOutCount: effective?.fan_out_count ?? (rule?.fanOut ?? 1)
        )

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(roleDisplayName(role))
                    .font(.system(size: 13, weight: .semibold))
                Text(slug)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                if let fanOut = effective?.fan_out_count, fanOut > 1 {
                    OrbitSettingsStatusBadge(text: "×\(fanOut) fan-out", tone: .info)
                }
                if effective?.prefer_distinct_family == true || rule?.preferDistinctFamily == true {
                    OrbitSettingsStatusBadge(text: OrbitL10n.tr("Distinct Family"), tone: .neutral)
                }
                Spacer()
                if let resolvedProv = effective?.resolved_provider {
                    let resolvedText = [
                        OrbitSettingsProviderCatalog.providerLabel(resolvedProv),
                        effective?.resolved_model,
                        effective?.effort,
                    ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                    Text(resolvedText)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 8) {
                Picker("", selection: Binding(
                    get: { selectedProvider },
                    set: { choice in
                        if choice == "__auto__" {
                            if let idx = domainPolicy.roleRules.firstIndex(where: { $0.role == slug }) {
                                domainPolicy.roleRules[idx].preferredProviders = []
                                domainPolicy.roleRules[idx].preferredModels = []
                                domainPolicy.roleRules[idx].effort = selectedEffort
                            } else if let selectedEffort {
                                domainPolicy.roleRules.append(
                                    OrbitTaskRoleRule(
                                        role: slug,
                                        enabled: true,
                                        preferredProviders: [],
                                        preferredModels: [],
                                        effort: selectedEffort,
                                        mode: effectiveRouteBridge.mode,
                                        preferDistinctFamily: effectiveRouteBridge.preferDistinctFamily,
                                        fanOut: effectiveRouteBridge.fanOutCount,
                                        fallbackToParent: true
                                    )
                                )
                            }
                        } else {
                            domainPolicy = OrbitTaskRoutingModel.buildRoleModelOverridePolicy(
                                domainPolicy,
                                route: effectiveRouteBridge,
                                selection: OrbitModelRouteOverride(
                                    provider: choice,
                                    model: nil,
                                    effort: selectedEffort
                                )
                            )
                        }
                        syncRawJsonDraft()
                    }
                )) {
                    Text(OrbitL10n.tr("Auto")).tag("__auto__")
                    if !selectedProvider.isEmpty
                        && selectedProvider != "__auto__"
                        && !availableProviderSlugs.contains(selectedProvider) {
                        Text(OrbitSettingsProviderCatalog.providerLabel(selectedProvider)).tag(selectedProvider)
                    }
                    ForEach(availableProviderSlugs, id: \.self) { provSlug in
                        Text(OrbitSettingsProviderCatalog.providerLabel(provSlug)).tag(provSlug)
                    }
                }
                .labelsHidden()
                .frame(width: 145)

                if selectedProvider != "__auto__" {
                    Picker("", selection: Binding(
                        get: { selectedModel },
                        set: { model in
                            domainPolicy = OrbitTaskRoutingModel.buildRoleModelOverridePolicy(
                                domainPolicy,
                                route: effectiveRouteBridge,
                                selection: OrbitModelRouteOverride(
                                    provider: selectedProvider,
                                    model: model.isEmpty ? nil : model,
                                    effort: selectedEffort
                                )
                            )
                            syncRawJsonDraft()
                        }
                    )) {
                        Text(OrbitL10n.tr("Auto Model")).tag("")
                        if !selectedModel.isEmpty && !catalogModels.contains(where: { $0.id == selectedModel }) {
                            Text(selectedModel).tag(selectedModel)
                        }
                        ForEach(catalogModels, id: \.id) { spec in
                            Text(spec.label.isEmpty ? spec.id : spec.label).tag(spec.id)
                        }
                    }
                    .labelsHidden()
                    .frame(minWidth: 160)
                }

                Picker("", selection: Binding(
                    get: { selectedEffort },
                    set: { eff in
                        if selectedProvider != "__auto__" {
                            domainPolicy = OrbitTaskRoutingModel.buildRoleModelOverridePolicy(
                                domainPolicy,
                                route: effectiveRouteBridge,
                                selection: OrbitModelRouteOverride(
                                    provider: selectedProvider,
                                    model: selectedModel.isEmpty ? nil : selectedModel,
                                    effort: eff
                                )
                            )
                        } else if let idx = domainPolicy.roleRules.firstIndex(where: { $0.role == slug }) {
                            domainPolicy.roleRules[idx].effort = eff
                            domainPolicy.preset = .custom
                        } else if let eff {
                            // Insert a new RoleRouteRule entry when Provider is Auto and none exists yet!
                            domainPolicy.roleRules.append(
                                OrbitTaskRoleRule(
                                    role: slug,
                                    enabled: true,
                                    preferredProviders: [],
                                    preferredModels: [],
                                    effort: eff,
                                    mode: effectiveRouteBridge.mode,
                                    preferDistinctFamily: effectiveRouteBridge.preferDistinctFamily,
                                    fanOut: effectiveRouteBridge.fanOutCount,
                                    fallbackToParent: true
                                )
                            )
                            domainPolicy.preset = .custom
                        }
                        syncRawJsonDraft()
                    }
                )) {
                    Text(OrbitL10n.tr("Auto Effort")).tag(OrbitReasoningEffort?.none)
                    ForEach(OrbitReasoningEffort.allCases, id: \.self) { eff in
                        Text(eff.defaultLabel).tag(Optional(eff))
                    }
                }
                .labelsHidden()
                .frame(width: 118)
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func recommendedSourceSection(hostId: String) -> some View {
        Section {
            if let source = snapshot?.recommended_source {
                HStack(spacing: 8) {
                    OrbitSettingsStatusBadge(text: source.source.uppercased(), tone: .info)
                    Text("Rev \(source.revision)")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                    if let updated = source.manifest_updated_at ?? source.fetched_at {
                        Text("· \(updated)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
            TextField(OrbitL10n.tr("Custom Recommended Manifest URL (optional)"), text: $customSourceUrl)
            HStack(spacing: 10) {
                Button {
                    Task { @MainActor in await pullRecommended(hostId: hostId, resetCustom: false) }
                } label: {
                    Label(OrbitL10n.tr("Apply Recommended"), systemImage: "icloud.and.arrow.down")
                }
                .disabled(isPullingRecommended)

                Button(OrbitL10n.tr("Pull & Reset Custom Overrides")) {
                    Task { @MainActor in await pullRecommended(hostId: hostId, resetCustom: true) }
                }
                .disabled(isPullingRecommended)
            }
        } header: {
            Text(OrbitL10n.tr("Recommended Routing Baseline"))
        }
    }

    @ViewBuilder
    private func advancedJsonSection(hostId: String) -> some View {
        Section {
            DisclosureGroup(OrbitL10n.tr("Advanced Raw Policy JSON"), isExpanded: $isAdvancedJsonExpanded) {
                VStack(alignment: .leading, spacing: 8) {
                    TextEditor(text: $rawJsonDraft)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(minHeight: 160)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                        )
                    HStack {
                        Spacer()
                        Button(OrbitL10n.tr("Apply Raw JSON")) {
                            Task { @MainActor in await saveRawJson(hostId: hostId, json: rawJsonDraft) }
                        }
                        .controlSize(.small)
                        .disabled(isSaving || rawJsonDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(.top, 6)
            }
        }
    }

    // MARK: Serialization & Actions

    private func roleDisplayName(_ role: OrbitCanonicalTaskRole) -> String {
        switch role {
        case .architecture: return OrbitL10n.tr("Architect")
        case .coding: return OrbitL10n.tr("Implementer / Coding")
        case .debug: return OrbitL10n.tr("Debugger")
        case .qaVerify: return OrbitL10n.tr("Reviewer & QA Tester")
        case .uiDesign: return OrbitL10n.tr("UI & Aesthetics")
        case .research: return OrbitL10n.tr("Researcher")
        case .writing: return OrbitL10n.tr("Technical Writer")
        case .proofread: return OrbitL10n.tr("Proofread & Polish")
        case .frontier: return OrbitL10n.tr("Frontier / Planner")
        case .quick: return OrbitL10n.tr("Quick / DevOps")
        }
    }

    private func modelsForProviderSlug(_ slug: String) -> [FfiProviderModelSpec] {
        guard let kind = OrbitMacAppStore.parseProviderKind(slug) else { return [] }
        return hostDetail?.providerCatalogs.first(where: { $0.provider == kind })?.models ?? []
    }

    private func decodeSnapshotJson(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(WireTaskRoutingSnapshot.self, from: data) else {
            return
        }
        applySnapshot(decoded)
    }

    private func applySnapshot(_ snap: WireTaskRoutingSnapshot) {
        snapshot = snap
        policyVersion = snap.policy.version
        projectPins = snap.policy.project_pins
        var modes: [String: String] = [:]
        for r in snap.policy.role_rules {
            if let m = r.mode { modes[r.role] = m }
        }
        roleModeBySlug = modes

        domainPolicy = OrbitTaskRoutingPolicy(
            enabled: snap.policy.enabled,
            preset: OrbitTaskRoutingPreset(rawValue: snap.policy.preset) ?? .autoZeroConfig,
            orchestratorModel: snap.policy.orchestrator_model.map {
                OrbitModelRouteOverride(
                    provider: $0.provider,
                    model: $0.model,
                    effort: $0.effort.flatMap(OrbitReasoningEffort.init(rawValue:))
                )
            },
            executorModel: snap.policy.executor_model.map {
                OrbitModelRouteOverride(
                    provider: $0.provider,
                    model: $0.model,
                    effort: $0.effort.flatMap(OrbitReasoningEffort.init(rawValue:))
                )
            },
            roleRules: snap.policy.role_rules.map { r in
                OrbitTaskRoleRule(
                    role: r.role,
                    enabled: r.enabled,
                    preferredProviders: r.preferred_providers,
                    preferredModels: r.preferred_models,
                    effort: r.effort.flatMap(OrbitReasoningEffort.init(rawValue:)),
                    mode: r.mode ?? "accept_edits",
                    preferDistinctFamily: r.prefer_distinct_family,
                    fanOut: r.fan_out,
                    fallbackToParent: r.fallback_to_parent
                )
            }
        )
        syncRawJsonDraft()
    }

    private func buildWirePolicy() -> WireTaskRoutingPolicy {
        let validSessionModes: Set<String> = ["default", "auto", "plan", "accept_edits", "full_access"]
        return WireTaskRoutingPolicy(
            version: policyVersion,
            enabled: domainPolicy.enabled,
            preset: domainPolicy.preset.rawValue,
            orchestrator_model: domainPolicy.orchestratorModel.map {
                WireTaskRouteOverride(provider: $0.provider, model: $0.model, effort: $0.effort?.rawValue)
            },
            executor_model: domainPolicy.executorModel.map {
                WireTaskRouteOverride(provider: $0.provider, model: $0.model, effort: $0.effort?.rawValue)
            },
            role_rules: domainPolicy.roleRules.map { r in
                let candidateMode = validSessionModes.contains(r.mode) ? r.mode : roleModeBySlug[r.role]
                return WireTaskRoleRule(
                    role: r.role,
                    enabled: r.enabled,
                    preferred_providers: r.preferredProviders,
                    preferred_models: r.preferredModels,
                    effort: r.effort?.rawValue,
                    mode: candidateMode.flatMap { validSessionModes.contains($0) ? $0 : nil },
                    prefer_distinct_family: r.preferDistinctFamily,
                    fan_out: max(1, min(3, r.fanOut)),
                    fallback_to_parent: r.fallbackToParent
                )
            },
            project_pins: projectPins
        )
    }

    private func syncRawJsonDraft() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(buildWirePolicy()),
           let text = String(data: data, encoding: .utf8) {
            rawJsonDraft = text
        }
    }

    private func reloadPolicyFromHost(hostId: String) async {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        isLoading = true
        errorMessage = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isLoading = false
            }
        }
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.getTaskRoutingPolicyJson(hostId: capturedHostId)
            }
            store.taskRoutingPolicyJsonByHost[capturedHostId] = raw
            guard isCurrentHost(capturedHostId) else { return }
            decodeSnapshotJson(raw)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func saveCurrentPolicy(hostId: String) async {
        let capturedHostId = hostId
        do {
            let encoded = try JSONEncoder().encode(buildWirePolicy())
            guard let json = String(data: encoded, encoding: .utf8) else { return }
            await saveRawJson(hostId: capturedHostId, json: json)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func saveRawJson(hostId: String, json: String) async {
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
            let updatedRaw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateTaskRoutingPolicyJson(hostId: capturedHostId, policyJson: json)
            }
            store.taskRoutingPolicyJsonByHost[capturedHostId] = updatedRaw
            guard isCurrentHost(capturedHostId) else { return }
            decodeSnapshotJson(updatedRaw)
            store.showToast(OrbitL10n.tr("Saved Task Routing policy"), style: .success)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func pullRecommended(hostId: String, resetCustom: Bool) async {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        isPullingRecommended = true
        errorMessage = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isPullingRecommended = false
            }
        }
        let urlArg = customSourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let updatedRaw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.refreshRecommendedTaskRoutingJson(
                    hostId: capturedHostId,
                    sourceUrl: urlArg.isEmpty ? nil : urlArg,
                    resetCustomOverrides: resetCustom
                )
            }
            store.taskRoutingPolicyJsonByHost[capturedHostId] = updatedRaw
            guard isCurrentHost(capturedHostId) else { return }
            decodeSnapshotJson(updatedRaw)
            store.showToast(OrbitL10n.tr("Applied recommended 10-role routing"), style: .success)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}
