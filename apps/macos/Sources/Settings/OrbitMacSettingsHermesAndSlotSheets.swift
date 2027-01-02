import Foundation
import SwiftUI

struct OrbitKeyedProviderQuota: Identifiable {
    let id: String
    let quota: FfiProviderQuota
    let showSlotBadge: Bool
    let slotBadgeText: String?

    init(
        id: String,
        quota: FfiProviderQuota,
        showSlotBadge: Bool = false,
        slotBadgeText: String? = nil
    ) {
        self.id = id
        self.quota = quota
        self.showSlotBadge = showSlotBadge
        self.slotBadgeText = slotBadgeText
    }

    static func build(from quotas: [FfiProviderQuota]) -> [OrbitKeyedProviderQuota] {
        var seenCounts: [String: Int] = [:]
        return quotas.map { quota in
            let baseKey = "\(quota.provider)::\(quota.accountSlotId ?? "")"
            let count = (seenCounts[baseKey] ?? 0) + 1
            seenCounts[baseKey] = count
            let key = count == 1 ? baseKey : "\(baseKey)#\(count)"
            return OrbitKeyedProviderQuota(id: key, quota: quota)
        }
    }

    private static func mapProbeStatus(_ status: FfiQuotaProbeStatus) -> OrbitQuotaProbeStatusKind {
        switch status {
        case .ready: return .ready
        case .unauthenticated: return .unauthenticated
        case .unsupportedAuth: return .unsupportedAuth
        case .error: return .error
        }
    }

    private static func slotSortTuple(_ normalizedSlotId: String) -> (Int, UInt64, String) {
        if normalizedSlotId.isEmpty {
            return (0, 0, "")
        }
        if normalizedSlotId.hasPrefix("slot_"),
           let num = UInt64(normalizedSlotId.dropFirst(5)) {
            return (1, num, normalizedSlotId)
        }
        return (2, 0, normalizedSlotId)
    }

    private static func compareCanonical(_ lhs: FfiProviderQuota, _ rhs: FfiProviderQuota) -> Bool {
        let lSlug = OrbitSettingsProviderCatalog.providerSlug(lhs.provider)
        let rSlug = OrbitSettingsProviderCatalog.providerSlug(rhs.provider)
        let lr = OrbitUsageQuotasLogic.providerRank(lSlug)
        let rr = OrbitUsageQuotasLogic.providerRank(rSlug)
        if lr != rr { return lr < rr }
        if lSlug != rSlug { return lSlug < rSlug }
        let ls = slotSortTuple(OrbitUsageQuotasLogic.normalizeSlotId(lhs.accountSlotId))
        let rs = slotSortTuple(OrbitUsageQuotasLogic.normalizeSlotId(rhs.accountSlotId))
        if ls.0 != rs.0 { return ls.0 < rs.0 }
        if ls.1 != rs.1 { return ls.1 < rs.1 }
        if ls.2 != rs.2 { return ls.2 < rs.2 }
        let ll = (lhs.accountLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rl = (rhs.accountLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ll < rl
    }

    /// Partitions and orders host quota snapshots for Settings -> Live Provider Quotas,
    /// matching Desktop (`partitionAndSortQuotas`) and iOS (`OrbitUsageQuotasLogic.projectQuotas`):
    /// - Deduplicates by `(provider, normalizedSlotId)`
    /// - Keeps `.ready` snapshots with live windows/credits first, followed by genuine `.error` snapshots
    /// - Omits `.unauthenticated` and `.unsupportedAuth` siblings (e.g., unsigned-out default profiles
    ///   alongside signed-in `slot_1` accounts) and returns their count in `inactiveCount`.
    static func buildVisibleLiveQuotas(
        from quotas: [FfiProviderQuota]
    ) -> (items: [OrbitKeyedProviderQuota], inactiveCount: Int) {
        var deduped: [FfiProviderQuota] = []
        var indexByKey: [String: Int] = [:]
        for quota in quotas {
            let slug = OrbitSettingsProviderCatalog.providerSlug(quota.provider)
            let normSlot = OrbitUsageQuotasLogic.normalizeSlotId(quota.accountSlotId)
            let key = "\(slug)::\(normSlot)"
            if let existingIdx = indexByKey[key] {
                deduped[existingIdx] = quota
            } else {
                indexByKey[key] = deduped.count
                deduped.append(quota)
            }
        }

        var activeRaw: [FfiProviderQuota] = []
        var errorRaw: [FfiProviderQuota] = []
        var inactiveCount = 0

        for quota in deduped {
            let slug = OrbitSettingsProviderCatalog.providerSlug(quota.provider)
            let input = OrbitQuotaSnapshotInput(
                providerSlug: slug,
                providerLabel: quota.providerLabel,
                status: mapProbeStatus(quota.status),
                accountSlotId: quota.accountSlotId,
                accountLabel: quota.accountLabel,
                windows: quota.windows.map { w in
                    OrbitQuotaWindowInput(
                        label: w.label,
                        usedPercent: Double(w.usedPercent),
                        resetsAtRfc3339: w.resetsAtRfc3339,
                        unknown: w.unknown
                    )
                },
                creditsRemaining: quota.creditsRemaining,
                error: quota.error
            )
            switch OrbitUsageQuotasLogic.resolveStatus(input) {
            case .ready:
                if !quota.windows.isEmpty || quota.creditsRemaining != nil {
                    activeRaw.append(quota)
                } else {
                    inactiveCount += 1
                }
            case .error:
                // Also hide legacy/misclassified unauthenticated errors if an older daemon sent `.error`.
                let inferred = OrbitUsageQuotasLogic.resolveStatus(
                    OrbitQuotaSnapshotInput(
                        providerSlug: slug,
                        providerLabel: quota.providerLabel,
                        status: nil,
                        accountSlotId: quota.accountSlotId,
                        accountLabel: quota.accountLabel,
                        windows: input.windows,
                        creditsRemaining: quota.creditsRemaining,
                        error: quota.error
                    )
                )
                if inferred == .unauthenticated || inferred == .unsupportedAuth {
                    inactiveCount += 1
                } else {
                    errorRaw.append(quota)
                }
            case .unauthenticated, .unsupportedAuth:
                inactiveCount += 1
            }
        }

        activeRaw.sort(by: compareCanonical)
        errorRaw.sort(by: compareCanonical)

        let combined = activeRaw + errorRaw
        var visibleCountByProvider: [String: Int] = [:]
        for quota in combined {
            let slug = OrbitSettingsProviderCatalog.providerSlug(quota.provider)
            visibleCountByProvider[slug, default: 0] += 1
        }

        let items: [OrbitKeyedProviderQuota] = combined.map { quota in
            let slug = OrbitSettingsProviderCatalog.providerSlug(quota.provider)
            let normSlot = OrbitUsageQuotasLogic.normalizeSlotId(quota.accountSlotId)
            let slotKey = normSlot.isEmpty ? "default" : normSlot
            let showSlot = (visibleCountByProvider[slug] ?? 0) >= 2
            let badgeText = normSlot.isEmpty ? OrbitL10n.tr("Default") : normSlot
            return OrbitKeyedProviderQuota(
                id: "\(slug)::\(slotKey)",
                quota: quota,
                showSlotBadge: showSlot,
                slotBadgeText: showSlot ? badgeText : nil
            )
        }
        return (items: items, inactiveCount: inactiveCount)
    }

    static func buildDomainQuotas(from quotas: [FfiProviderQuota]) -> [OrbitQuotaSnapshotRecord] {
        quotas.map { q in
            OrbitQuotaSnapshotRecord(
                provider: OrbitSettingsProviderCatalog.providerSlug(q.provider),
                accountSlotId: q.accountSlotId,
                accountLabel: q.accountLabel,
                windows: q.windows.map { w in
                    let resetMs = OrbitSettingsFormatters.parseIso8601Date(w.resetsAtRfc3339).map {
                        Int64($0.timeIntervalSince1970 * 1000.0)
                    }
                    return OrbitQuotaWindowRecord(
                        label: w.label,
                        usedPercent: Double(w.usedPercent),
                        unknown: w.unknown,
                        resetsAtMs: resetMs
                    )
                },
                creditsRemaining: q.creditsRemaining,
                error: q.error
            )
        }
    }

    static func resolveHermesLoginMethods(from snapshot: OrbitWireAccountSlotsSnapshotView?) -> [OrbitHermesLoginMethod] {
        let cap = snapshot?.capabilities.first(where: { $0.provider == "acp" })
        let inputs: [OrbitHermesLoginMethodInput]? = cap?.login_methods?.map { opt in
            OrbitHermesLoginMethodInput(
                id: opt.id,
                label: opt.label,
                isolationKind: opt.isolation_kind,
                acceptsCodeInput: opt.accepts_code_input ?? false,
                requiresPlugin: opt.requires_plugin,
                isCustom: opt.is_custom ?? opt.id.hasPrefix("custom:")
            )
        }
        return OrbitHermesAccountModels.resolveLoginMethods(dynamicOptions: inputs)
    }

    static func buildHermesGroups(
        from snapshot: OrbitWireAccountSlotsSnapshotView?,
        dynamicMethods: [OrbitHermesLoginMethod]
    ) -> [OrbitHermesCredentialGroup] {
        let hermesSlots = (snapshot?.slots ?? [])
            .filter { OrbitHermesAccountModels.isHermesAccountSlot(provider: $0.provider, slotId: $0.slot_id) }
            .map(\.toHermesSlotRecord)
        return OrbitHermesAccountModels.groupCredentialsByPool(
            hermesSlots,
            dynamicMethods: dynamicMethods
        )
    }
}

enum OrbitAccountSlotAuthFormatting {
    static func label(_ state: OrbitAccountSlotAuthState, exhausted: Bool) -> String {
        if exhausted { return OrbitL10n.tr("Exhausted") }
        switch state {
        case .ready: return OrbitL10n.tr("Ready")
        case .exhausted: return OrbitL10n.tr("Exhausted")
        case .authRequired: return OrbitL10n.tr("Re-auth Required")
        case .unauthenticated: return OrbitL10n.tr("Signed Out")
        case .cooldown: return OrbitL10n.tr("Cooldown")
        case .unknown: return OrbitL10n.tr("Unknown")
        }
    }

    static func tone(_ state: OrbitAccountSlotAuthState, exhausted: Bool) -> OrbitSettingsBadgeTone {
        if exhausted { return .danger }
        switch state {
        case .ready: return .success
        case .exhausted: return .danger
        case .authRequired, .cooldown: return .warning
        case .unauthenticated, .unknown: return .neutral
        }
    }
}

// MARK: - Tab 1: Quotas & Spend Section Content

struct OrbitQuotasAndSpendSectionContent: View {
    let items: [OrbitKeyedProviderQuota]
    var inactiveCount: Int = 0
    let usageInsights: FfiUsageInsightsSnapshot?
    @Binding var selectedDays: Int
    @Binding var breakdownDimension: OrbitSettingsUsageBreakdownDimension.Kind
    @Binding var showAllBreakdownRows: Bool
    let highlightedSettingId: String?
    let onRefreshQuotas: () -> Void
    var onOpenAccountsTab: (() -> Void)? = nil

    private let l10n = OrbitLocalizationState.shared

    var body: some View {
        let _ = l10n.revision

        Section {
            if items.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: OrbitMacSettingsSection.quotas.systemImage)
                        .symbolRenderingMode(.monochrome)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("No live subscription quotas detected"))
                            .font(.system(size: 13, weight: .medium))
                        Text(OrbitL10n.tr("Sign in to Claude Code, Codex, or Antigravity to track remaining quota windows and burn-rate depletion forecasts."))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let onOpenAccountsTab {
                        Button(OrbitL10n.tr("Provider Accounts"), action: onOpenAccountsTab)
                            .controlSize(.small)
                    }
                    Button(OrbitL10n.tr("Probe Now"), action: onRefreshQuotas)
                        .controlSize(.small)
                }
                .padding(.vertical, 4)
            } else {
                OrbitMacAdaptiveGridLayout(
                    minItemWidth: 220,
                    maxColumns: 2,
                    horizontalSpacing: 12,
                    verticalSpacing: 12
                ) {
                    ForEach(items) { item in
                        OrbitSettingsQuotaProviderCard(
                            quota: item.quota,
                            forecasts: usageInsights?.forecasts ?? [],
                            showSlotBadge: item.showSlotBadge,
                            slotBadgeText: item.slotBadgeText,
                            onRetry: onRefreshQuotas
                        )
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text(OrbitL10n.tr("Live Provider Quotas"))
        }
        .orbitSettingsScrollAnchor("usage.quotas", highlightedId: highlightedSettingId)

        Section {
            OrbitSettingsSpendAnalyticsSectionContent(
                insights: usageInsights,
                selectedDays: $selectedDays,
                breakdownDimension: $breakdownDimension,
                showAllBreakdownRows: $showAllBreakdownRows
            )
        } header: {
            Text(OrbitL10n.tr("Usage & Spend Analytics"))
        }
        .orbitSettingsScrollAnchor("usage.dailyUsage", highlightedId: highlightedSettingId)
    }
}

// MARK: - Tab 3: Hermes Credentials & Bridge Export Section Content

struct OrbitHermesCredentialsSectionContent: View {
    let groups: [OrbitHermesCredentialGroup]
    let accountsSnapshot: OrbitWireAccountSlotsSnapshotView?
    @Binding var hermesPoolFilter: String
    let isMutatingSlots: Bool
    let isExportingBridge: Bool
    let highlightedSettingId: String?
    let onOpenAddHermes: () -> Void
    let onLaunchHermesLogin: (OrbitHermesLoginMethod) -> Void
    let onSetActiveSlot: (String) -> Void
    let onDeleteSlot: (OrbitWireProviderAccountSlot) -> Void
    let onExportBridge: () -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    var body: some View {
        let _ = l10n.revision
        let filteredGroups: [OrbitHermesCredentialGroup] = {
            if hermesPoolFilter == "all" { return groups }
            return groups.filter { $0.pool == hermesPoolFilter }
        }()

        Section {
            HStack(spacing: 10) {
                if !groups.isEmpty {
                    Picker(OrbitL10n.tr("Source Pool"), selection: $hermesPoolFilter) {
                        Text(OrbitL10n.tr("All Pools")).tag("all")
                        ForEach(groups) { group in
                            Text("\(group.label) (\(group.credentials.count))").tag(group.pool)
                        }
                    }
                    .frame(maxWidth: 260)
                }
                Spacer()
                Button(action: onOpenAddHermes) {
                    Label(OrbitL10n.tr("Add Hermes Credential…"), systemImage: "plus")
                }
                .controlSize(.small)
                .disabled(isMutatingSlots)
            }

            if filteredGroups.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(OrbitL10n.tr("No Hermes provider credentials configured yet."))
                        .font(.system(size: 13, weight: .medium))
                    Text(OrbitL10n.tr("Connect OpenAI Codex, Anthropic, OpenRouter, Nous, Google Gemini, or custom endpoints for Hermes sessions."))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } else {
                ForEach(filteredGroups) { group in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(group.label)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(palette.fgSecondary)
                            OrbitSettingsStatusBadge(text: group.pool)
                            Spacer()
                            if let method = group.loginMethod {
                                Button(OrbitL10n.tr("Sign In Another…")) {
                                    onLaunchHermesLogin(method)
                                }
                                .controlSize(.small)
                            }
                        }
                        ForEach(group.credentials) { cred in
                            let wireSlot = accountsSnapshot?.slots.first(where: { $0.provider == "acp" && $0.slot_id == cred.slotId })
                            let authState = OrbitAccountSlotAuthState(rawValue: wireSlot?.auth_state ?? "ready") ?? .ready
                            HStack(spacing: 10) {
                                Image(systemName: cred.isolationKind == "api_key" ? "key.fill" : "person.badge.key.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgMuted)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(cred.label)
                                            .font(.system(size: 13, weight: .medium))
                                        OrbitSettingsStatusBadge(
                                            text: cred.isolationKind == "api_key" ? "API Key" : "OAuth",
                                            tone: .neutral
                                        )
                                        if cred.isDefault {
                                            OrbitSettingsStatusBadge(text: OrbitL10n.tr("Active"), tone: .info)
                                        }
                                        OrbitSettingsStatusBadge(
                                            text: OrbitAccountSlotAuthFormatting.label(authState, exhausted: authState == .exhausted),
                                            tone: OrbitAccountSlotAuthFormatting.tone(authState, exhausted: authState == .exhausted)
                                        )
                                    }
                                    Text(cred.slotId)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if !cred.isDefault {
                                    Button(OrbitL10n.tr("Set Active")) {
                                        onSetActiveSlot(cred.slotId)
                                    }
                                    .controlSize(.small)
                                    .disabled(isMutatingSlots)
                                }
                                if let wireSlot {
                                    Button(role: .destructive) {
                                        onDeleteSlot(wireSlot)
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .controlSize(.small)
                                    .disabled(isMutatingSlots)
                                }
                            }
                            .padding(.vertical, 3)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        } header: {
            Text(OrbitL10n.tr("Hermes Source Pools & Credentials"))
        }
        .orbitSettingsScrollAnchor("usage.hermesAccounts", highlightedId: highlightedSettingId)

        Section {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("External Hermes Gateway Bridge"))
                        .font(.system(size: 13, weight: .medium))
                    Text(OrbitL10n.tr("Export MCP HTTP YAML, bridge toolset config, SOUL.md, and SKILL.md snippets for connecting an external Hermes Gateway."))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: onExportBridge) {
                    if isExportingBridge {
                        OrbitMacActivitySpinner(.compact)
                    } else {
                        Label(OrbitL10n.tr("Export Bridge Config…"), systemImage: "doc.text")
                    }
                }
                .disabled(isExportingBridge)
            }
        } header: {
            Text(OrbitL10n.tr("Hermes Bridge Configuration"))
        }
    }
}

// MARK: - Hermes Provider Picker & Zero-Data-Loss Account Slot Editor Sheets

struct OrbitAddHermesLoginSheet: View {
    let methods: [OrbitHermesLoginMethod]
    @Binding var searchQuery: String
    @Binding var customSlugDraft: String
    let onSelectMethod: (OrbitHermesLoginMethod) -> Void
    let onClose: () -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    var body: some View {
        let _ = l10n.revision
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = q.isEmpty ? methods : methods.filter {
            $0.name.lowercased().contains(q) || $0.id.lowercased().contains(q) || $0.shortName.lowercased().contains(q)
        }
        let oauthMethods = filtered.filter { !$0.isApiKey }
        let apiKeyMethods = filtered.filter { $0.isApiKey }

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(OrbitL10n.tr("Connect Hermes Provider"))
                    .font(.headline)
                Spacer()
                Button(OrbitL10n.tr("Close"), action: onClose)
            }
            TextField(OrbitL10n.tr("Filter providers (Codex, Anthropic, OpenRouter, Gemini…)"), text: $searchQuery)
                .textFieldStyle(.roundedBorder)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !oauthMethods.isEmpty {
                        Text("OAuth")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        ForEach(oauthMethods) { method in
                            methodPickerRow(method: method)
                        }
                    }
                    if !apiKeyMethods.isEmpty {
                        Text("API Key")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        ForEach(apiKeyMethods) { method in
                            methodPickerRow(method: method)
                        }
                    }
                }
            }
            .frame(height: 240)

            OrbitMacHairline()

            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("Custom endpoint slug (e.g. my-proxy)"), text: $customSlugDraft)
                    .textFieldStyle(.roundedBorder)
                Button(OrbitL10n.tr("Add Custom")) {
                    let slug = customSlugDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !slug.isEmpty else { return }
                    let fullId = slug.hasPrefix("custom:") ? slug : "custom:\(slug)"
                    let customMethod = OrbitHermesLoginMethod(
                        id: fullId,
                        name: slug,
                        shortName: slug,
                        isApiKey: true,
                        acceptsCodeInput: true,
                        requiresPlugin: nil,
                        isCustom: true
                    )
                    customSlugDraft = ""
                    onSelectMethod(customMethod)
                }
                .disabled(customSlugDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func methodPickerRow(method: OrbitHermesLoginMethod) -> some View {
        Button {
            onSelectMethod(method)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(method.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                    Text(method.id)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let plugin = method.requiresPlugin, !plugin.isEmpty {
                    OrbitSettingsStatusBadge(text: "Plugin: \(plugin)", tone: .warning)
                }
                OrbitSettingsStatusBadge(text: method.isApiKey ? "API Key" : "OAuth", tone: method.isApiKey ? .neutral : .info)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

struct RenameAccountSlotSheet: View {
    let slot: OrbitWireProviderAccountSlot
    let onSave: @MainActor (String) async throws -> Void
    let onCancel: () -> Void

    private let l10n = OrbitLocalizationState.shared
    @State private var labelDraft: String
    @State private var isSaving: Bool = false
    @State private var sheetError: String? = nil

    init(
        slot: OrbitWireProviderAccountSlot,
        onSave: @escaping @MainActor (String) async throws -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.slot = slot
        self.onSave = onSave
        self.onCancel = onCancel
        _labelDraft = State(initialValue: slot.label)
    }

    var body: some View {
        let _ = l10n.revision
        let trimmed = labelDraft.trimmingCharacters(in: .whitespacesAndNewlines)

        VStack(alignment: .leading, spacing: 14) {
            Text(OrbitL10n.tr("Rename Account Slot"))
                .font(.headline)

            if let sheetError {
                OrbitSettingsFeedbackBanner(message: sheetError, tone: .danger) {
                    self.sheetError = nil
                }
            }

            TextField(OrbitL10n.tr("Display label"), text: $labelDraft)
                .textFieldStyle(.roundedBorder)
                .disabled(isSaving)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                    .disabled(isSaving)
                Button {
                    Task { @MainActor in
                        isSaving = true
                        sheetError = nil
                        defer { isSaving = false }
                        do {
                            try await onSave(trimmed)
                        } catch {
                            sheetError = error.localizedDescription
                        }
                    }
                } label: {
                    if isSaving {
                        OrbitMacActivitySpinner(.compact)
                    } else {
                        Text(OrbitL10n.tr("Save"))
                    }
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .disabled(trimmed.isEmpty || isSaving)
            }
        }
        .padding(20)
        .frame(width: 380)
        .orbitSheetBackdropDismissDisabled(isSaving)
    }
}

struct ManualAccountSlotCreationSheet: View {
    let provider: String
    let onSave: @MainActor (String, String) async throws -> Void
    let onCancel: () -> Void

    private let l10n = OrbitLocalizationState.shared
    @State private var labelDraft: String = ""
    @State private var isolationKind: String = "api_key"
    @State private var isSaving: Bool = false
    @State private var sheetError: String? = nil

    var body: some View {
        let _ = l10n.revision
        let trimmed = labelDraft.trimmingCharacters(in: .whitespacesAndNewlines)

        VStack(alignment: .leading, spacing: 14) {
            Text(OrbitL10n.fmt("Create Manual %@ Slot", OrbitSettingsProviderCatalog.providerLabel(provider)))
                .font(.headline)

            if let sheetError {
                OrbitSettingsFeedbackBanner(message: sheetError, tone: .danger) {
                    self.sheetError = nil
                }
            }

            TextField(OrbitL10n.tr("Account label (e.g. Work API)"), text: $labelDraft)
                .textFieldStyle(.roundedBorder)
                .disabled(isSaving)

            Picker(OrbitL10n.tr("Isolation Kind"), selection: $isolationKind) {
                Text(OrbitL10n.tr("API Key")).tag("api_key")
                Text(OrbitL10n.tr("GCP Application Default Credentials")).tag("gcp_adc")
                Text(OrbitL10n.tr("Isolated Env Dir")).tag("env_dir")
            }
            .disabled(isSaving)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                    .disabled(isSaving)
                Button {
                    let chosenIsolation = isolationKind
                    Task { @MainActor in
                        isSaving = true
                        sheetError = nil
                        defer { isSaving = false }
                        do {
                            try await onSave(trimmed, chosenIsolation)
                        } catch {
                            sheetError = error.localizedDescription
                        }
                    }
                } label: {
                    if isSaving {
                        OrbitMacActivitySpinner(.compact)
                    } else {
                        Text(OrbitL10n.tr("Create Slot"))
                    }
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .disabled(trimmed.isEmpty || isSaving)
            }
        }
        .padding(20)
        .frame(width: 410)
        .orbitSheetBackdropDismissDisabled(isSaving)
    }
}
