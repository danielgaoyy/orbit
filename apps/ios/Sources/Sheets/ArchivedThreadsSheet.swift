import SwiftUI

/// Standalone full-screen Archived Sessions cover (launched from Sidebar filter menu or `/archive`).
struct ArchivedThreadsSheet: View {
    @ObservedObject var store: OrbitIosStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    var body: some View {
        NavigationStack {
            OrbitArchivedSessionsContent(
                store: store,
                onRestoreAndOpenComplete: { dismiss() }
            )
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                    }
                    .accessibilityLabel(OrbitL10n.tr("Close"))
                }
            }
        }
        .overlay(alignment: .top) {
            OrbitFullScreenToastOverlay(store: store)
                .environment(\.orbitPalette, palette)
        }
    }
}

/// Settings Group 2 (`Fleet & Sync`) pushed destination for Archived Sessions.
struct OrbitSettingsArchivedSessionsPage: View {
    @ObservedObject var store: OrbitIosStore
    let focusKey: String?
    let onCloseAll: () -> Void

    var body: some View {
        let _ = focusKey
        OrbitArchivedSessionsContent(
            store: store,
            onRestoreAndOpenComplete: onCloseAll
        )
    }
}

/// Shared full-screen Archived Sessions body used by both:
/// - `OrbitSettingsArchivedSessionsPage` (pushed inside Settings `NavigationStack`)
/// - `ArchivedThreadsSheet` (standalone `.fullScreenCover` from Sidebar filter menu)
///
/// Interactions (aligned with HarmonyOS & Android):
/// - Tap row body -> restore and immediately open the conversation.
/// - Tap right "Restore" capsule -> restore in-place so multiple threads can be restored cleanly.
/// - Swipe trailing -> Restore + Delete Forever (with confirmation dialog).
/// - Empty Archive / Delete N -> destructive batch delete of active filtered scope with confirmation dialog.
private struct OrbitArchivedSessionsContent: View {
    @ObservedObject var store: OrbitIosStore
    let onRestoreAndOpenComplete: () -> Void

    @Environment(\.orbitPalette) private var palette

    @State private var searchQuery = ""
    @State private var selectedHostFilter = ""
    @State private var selectedProjectFilter = ""
    @State private var confirmDeleteItem: ScopedArchivedItem? = nil
    @State private var confirmBatchTargets: [(hostId: String, agentId: String)]? = nil
    @State private var cachedSnapshot: ArchivedProjectionSnapshot = .empty

    private struct ArchivedProjectionSnapshot {
        let hostChips: [HostChipOption]
        let compactHostLabels: [String: String]
        let itemById: [String: ScopedArchivedItem]
        let projection: OrbitArchivedSessionsProjection
        let avatars: [String: OrbitSubagentAvatarAsset]
        let catalogsByHostId: [String: [FfiProviderModelCatalog]]

        static let empty = ArchivedProjectionSnapshot(
            hostChips: [],
            compactHostLabels: [:],
            itemById: [:],
            projection: OrbitArchivedSessionsLogic.project(
                items: [],
                query: "",
                hostFilterId: "",
                projectFilter: "",
                validHostIds: []
            ),
            avatars: [:],
            catalogsByHostId: [:]
        )
    }

    private struct ScopedArchivedItem: Identifiable {
        let host: FfiHostCard
        let agent: FfiAgentCard
        var id: String { "\(host.hostId)::\(agent.agentId)" }
    }

    private struct HostChipOption: Identifiable {
        let hostId: String
        let label: String
        var id: String { hostId }
    }

    private static let rowInsets = EdgeInsets(
        top: 10,
        leading: OrbitSpacing.lg,
        bottom: 10,
        trailing: OrbitSpacing.lg
    )

    private func bucketTitle(_ bucket: OrbitArchivedTimeBucket) -> String {
        switch bucket {
        case .today:
            return OrbitL10n.tr("Today")
        case .thisWeek:
            return OrbitL10n.tr("This Week")
        case .earlier:
            return OrbitL10n.tr("Earlier")
        }
    }

    private func clearAllFilters() {
        OrbitHaptics.trigger(.selection)
        searchQuery = ""
        selectedHostFilter = ""
        selectedProjectFilter = ""
    }

    private func restoreInPlace(_ item: ScopedArchivedItem) {
        OrbitHaptics.trigger(.success)
        store.unarchiveAgent(item.agent.agentId, hostId: item.host.hostId)
    }

    private func restoreAndOpen(_ item: ScopedArchivedItem) {
        OrbitHaptics.trigger(.success)
        store.unarchiveAgent(item.agent.agentId, hostId: item.host.hostId)
        onRestoreAndOpenComplete()
        store.selectAgent(hostId: item.host.hostId, agentId: item.agent.agentId)
        store.markAgentReadOnCore(hostId: item.host.hostId, agentId: item.agent.agentId)
    }

    private var sourceFingerprint: Int {
        var hasher = Hasher()
        hasher.combine(store.hosts.count)
        for host in store.hosts {
            hasher.combine(host.hostId)
            hasher.combine(host.displayName)
            hasher.combine(host.hostname)
        }
        let archived = store.allArchivedAgentsAcrossHosts
        hasher.combine(archived.count)
        for entry in archived {
            hasher.combine(entry.host.hostId)
            hasher.combine(entry.agent.agentId)
            hasher.combine(entry.agent.title)
            hasher.combine(entry.agent.archivedAtRfc3339)
            hasher.combine(entry.agent.updatedAtRfc3339)
        }
        return hasher.finalize()
    }

    private func rebuildProjectionSnapshot() {
        let hosts = store.hosts
        let hostChips: [HostChipOption] = hosts.map { host in
            HostChipOption(
                hostId: host.hostId,
                label: OrbitFormatters.compactHostLabel(for: host, in: hosts)
            )
        }
        let compactHostLabels = Dictionary(
            hostChips.map { ($0.hostId, $0.label) },
            uniquingKeysWith: { first, _ in first }
        )
        let validHostIds = Set(hosts.map(\.hostId))
        let allItems = store.allArchivedAgentsAcrossHosts.map {
            ScopedArchivedItem(host: $0.host, agent: $0.agent)
        }
        let itemById = Dictionary(
            allItems.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let inputs = allItems.map { item in
            OrbitArchivedSessionInput(
                id: item.id,
                hostId: item.host.hostId,
                hostCompactLabel: compactHostLabels[item.host.hostId] ?? item.host.displayName,
                hostDisplayName: item.host.displayName,
                hostname: item.host.hostname,
                agentId: item.agent.agentId,
                title: item.agent.title,
                cwd: item.agent.cwd,
                handle: item.agent.handle,
                model: item.agent.model,
                providerLabel: OrbitFormatters.providerLabel(item.agent.provider),
                timestampRfc3339: item.agent.archivedAtRfc3339 ?? item.agent.updatedAtRfc3339
            )
        }
        let projection = OrbitArchivedSessionsLogic.project(
            items: inputs,
            query: searchQuery,
            hostFilterId: selectedHostFilter,
            projectFilter: selectedProjectFilter,
            validHostIds: validHostIds
        )
        let avatars = projection.filteredIds.isEmpty
            ? [:]
            : OrbitSubagentAvatarRoster.assign(seeds: projection.filteredIds)
        let catalogsByHostId = Dictionary(
            hosts.map { ($0.hostId, store.detail(forHostId: $0.hostId)?.providerCatalogs ?? []) },
            uniquingKeysWith: { first, _ in first }
        )
        cachedSnapshot = ArchivedProjectionSnapshot(
            hostChips: hostChips,
            compactHostLabels: compactHostLabels,
            itemById: itemById,
            projection: projection,
            avatars: avatars,
            catalogsByHostId: catalogsByHostId
        )
    }

    var body: some View {
        let hosts = store.hosts
        let snap = cachedSnapshot
        let hostChips = snap.hostChips
        let compactHostLabels = snap.compactHostLabels
        let itemById = snap.itemById
        let projection = snap.projection
        let hasActiveFilter = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !projection.effectiveHostFilterId.isEmpty
            || !projection.effectiveProjectFilter.isEmpty
        let showHostMeta = hosts.count > 1 && projection.effectiveHostFilterId.isEmpty
        let avatars = snap.avatars
        let catalogsByHostId = snap.catalogsByHostId
        let batchIsSubset = (confirmBatchTargets?.count ?? 0) < projection.totalCount

        List {
            if (hostChips.count > 1 || projection.projectOptions.count > 1 || projection.filteredCount > 0)
                && projection.totalCount > 0 {
                Section {
                    VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                        if hostChips.count > 1 {
                            filterChipStrip(
                                allTitle: OrbitL10n.tr("All Hosts"),
                                selectedKey: projection.effectiveHostFilterId,
                                options: hostChips.map { ($0.hostId, $0.label) }
                            ) { nextHost in
                                OrbitHaptics.trigger(.selection)
                                selectedHostFilter = nextHost
                                selectedProjectFilter = ""
                            }
                        }

                        if projection.projectOptions.count > 1 {
                            filterChipStrip(
                                allTitle: OrbitL10n.tr("All Projects"),
                                selectedKey: projection.effectiveProjectFilter,
                                options: projection.projectOptions.map { ($0, $0) }
                            ) { nextProject in
                                OrbitHaptics.trigger(.selection)
                                selectedProjectFilter = nextProject
                            }
                        }

                        if projection.filteredCount > 0 {
                            summaryActionBar(
                                projection: projection,
                                itemById: itemById
                            )
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }

            if projection.sections.isEmpty {
                Section {
                    emptyStateRow(hasActiveFilter: hasActiveFilter)
                        .listRowInsets(EdgeInsets(top: OrbitSpacing.xl, leading: 0, bottom: OrbitSpacing.xl, trailing: 0))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            } else {
                ForEach(projection.sections) { section in
                    Section {
                        ForEach(section.ids, id: \.self) { rowId in
                            if let item = itemById[rowId] {
                                let hostLabel = compactHostLabels[item.host.hostId]
                                    ?? OrbitFormatters.compactHostLabel(for: item.host, in: hosts)
                                archivedRow(
                                    item: item,
                                    hostLabel: hostLabel,
                                    showHostMeta: showHostMeta,
                                    catalogs: catalogsByHostId[item.host.hostId] ?? [],
                                    avatar: avatars[item.id]
                                )
                                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        OrbitHaptics.trigger(.warning)
                                        confirmDeleteItem = item
                                    } label: {
                                        Label(OrbitL10n.tr("Delete Forever"), systemImage: "trash")
                                    }

                                    Button {
                                        restoreInPlace(item)
                                    } label: {
                                        Label(OrbitL10n.tr("Restore"), systemImage: "arrow.uturn.backward")
                                    }
                                    .tint(palette.isDark ? Color(hex: "#4A5060") : palette.primary)
                                }
                            }
                        }
                    } header: {
                        OrbitSubpageSectionHeader(
                            title: bucketTitle(section.bucket),
                            trailingBadgeText: "\(section.ids.count)",
                            trailingBadgeColor: palette.fgMuted
                        )
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(palette.groupedCanvas.ignoresSafeArea())
        .environment(\.defaultMinListRowHeight, OrbitSpacing.hitTarget)
        .orbitSoftScrollEdgeEffect()
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            await OrbitSettingsRefreshHelper.settle {
                store.refreshAllHostsForArchived()
            }
        }
        .onAppear {
            rebuildProjectionSnapshot()
            store.refreshAllHostsForArchived()
        }
        .onChange(of: sourceFingerprint) {
            rebuildProjectionSnapshot()
        }
        .onChange(of: searchQuery) {
            rebuildProjectionSnapshot()
        }
        .onChange(of: selectedHostFilter) {
            rebuildProjectionSnapshot()
        }
        .onChange(of: selectedProjectFilter) {
            rebuildProjectionSnapshot()
        }
        .navigationTitle(OrbitL10n.tr("Archived Sessions"))
        .navigationBarTitleDisplayMode(.inline)
        .searchable(
            text: $searchQuery,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: Text(OrbitL10n.tr("Search archived conversations…"))
        )
        .confirmationDialog(
            batchIsSubset
                ? OrbitL10n.fmt("Delete %d archived conversations?", confirmBatchTargets?.count ?? 0)
                : OrbitL10n.tr("Empty archive across all hosts?"),
            isPresented: Binding(
                get: { confirmBatchTargets != nil },
                set: { if !$0 { confirmBatchTargets = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let targets = confirmBatchTargets {
                Button(
                    batchIsSubset
                        ? OrbitL10n.fmt("Delete %d", targets.count)
                        : OrbitL10n.tr("Delete All Archived"),
                    role: .destructive
                ) {
                    OrbitHaptics.trigger(.warning)
                    store.deleteArchivedAgentsBatch(targets)
                    confirmBatchTargets = nil
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                confirmBatchTargets = nil
            }
        } message: {
            if let targets = confirmBatchTargets, batchIsSubset {
                Text(OrbitL10n.fmt(
                    "This permanently removes %d archived session histories and cannot be undone.",
                    targets.count
                ))
            } else {
                Text(OrbitL10n.tr("This permanently removes all archived session histories and cannot be undone."))
            }
        }
        .confirmationDialog(
            confirmDeleteItem.map {
                let label = $0.agent.title.trimmingCharacters(in: .whitespacesAndNewlines)
                return OrbitL10n.fmt(
                    "Permanently delete \"%@\"?",
                    label.isEmpty ? OrbitFormatters.providerLabel($0.agent.provider) : label
                )
            } ?? OrbitL10n.tr("Permanently delete conversation?"),
            isPresented: Binding(
                get: { confirmDeleteItem != nil },
                set: { if !$0 { confirmDeleteItem = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let item = confirmDeleteItem {
                Button(OrbitL10n.tr("Delete Forever"), role: .destructive) {
                    OrbitHaptics.trigger(.warning)
                    store.deleteAgentPermanently(item.agent.agentId, hostId: item.host.hostId)
                    confirmDeleteItem = nil
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                confirmDeleteItem = nil
            }
        } message: {
            Text(OrbitL10n.tr("This permanently removes the session history from the host daemon and cannot be undone."))
        }
    }

    private func filterChipStrip(
        allTitle: String,
        selectedKey: String,
        options: [(key: String, label: String)],
        onSelect: @escaping (String) -> Void
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: OrbitSpacing.xs) {
                filterChipButton(
                    label: allTitle,
                    isSelected: selectedKey.isEmpty,
                    action: { onSelect("") }
                )
                ForEach(options, id: \.key) { option in
                    filterChipButton(
                        label: option.label,
                        isSelected: selectedKey == option.key,
                        action: { onSelect(option.key) }
                    )
                }
            }
            .padding(.horizontal, 2)
            .padding(.vertical, 2)
        }
    }

    private func filterChipButton(
        label: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(label)
                .font(OrbitTypography.meta(isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? palette.onPrimary : palette.fgSecondary)
                .lineLimit(1)
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, 6)
                .frame(minHeight: 32)
                .background(isSelected ? palette.primary : palette.elevated, in: Capsule())
                .overlay(
                    Capsule()
                        .stroke(isSelected ? Color.clear : palette.hairline, lineWidth: 0.75)
                )
                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func summaryActionBar(
        projection: OrbitArchivedSessionsProjection,
        itemById: [String: ScopedArchivedItem]
    ) -> some View {
        let isSubset = projection.filteredCount < projection.totalCount
        let countText = isSubset
            ? OrbitL10n.fmt("%d of %d archived", projection.filteredCount, projection.totalCount)
            : OrbitL10n.fmt("%d archived", projection.filteredCount)
        let actionLabel = isSubset
            ? OrbitL10n.fmt("Delete %d", projection.filteredCount)
            : OrbitL10n.tr("Empty Archive")

        return HStack(spacing: OrbitSpacing.sm) {
            Text(countText)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgMuted)
                .monospacedDigit()
                .lineLimit(1)

            Spacer(minLength: OrbitSpacing.xs)

            Button(role: .destructive) {
                OrbitHaptics.trigger(.warning)
                let targets: [(hostId: String, agentId: String)] = projection.filteredIds.compactMap { rowId in
                    guard let item = itemById[rowId] else { return nil }
                    return (item.host.hostId, item.agent.agentId)
                }
                if !targets.isEmpty {
                    confirmBatchTargets = targets
                }
            } label: {
                Label(actionLabel, systemImage: "trash")
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.danger)
                    .padding(.horizontal, OrbitSpacing.md)
                    .padding(.vertical, 6)
                    .frame(minHeight: 32)
                    .background(palette.danger.opacity(0.10), in: Capsule())
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(actionLabel)
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }

    private func archivedRow(
        item: ScopedArchivedItem,
        hostLabel: String,
        showHostMeta: Bool,
        catalogs: [FfiProviderModelCatalog],
        avatar: OrbitSubagentAvatarAsset?
    ) -> some View {
        let agent = item.agent
        let modelLabel = OrbitFormatters.compactAgentModelLabel(agent: agent, catalogs: catalogs)
        let effortLabel = agent.effort.map(OrbitFormatters.compactEffortLabel)
        let repo = OrbitFormatters.shortPath(agent.cwd)
        let relativeTime = OrbitFormatters.relativeUpdatedTime(
            rfc3339: agent.archivedAtRfc3339 ?? agent.updatedAtRfc3339
        )
        let displayTitle = agent.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? OrbitL10n.tr("Untitled Session")
            : agent.title

        return HStack(alignment: .center, spacing: OrbitSpacing.sm) {
            Button {
                restoreAndOpen(item)
            } label: {
                HStack(alignment: .center, spacing: OrbitSpacing.sm + 2) {
                    CachedSubagentAvatarView(
                        seed: agent.agentId,
                        size: 28,
                        assetOverride: avatar
                    )

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(displayTitle)
                                .font(OrbitTypography.rowTitle(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)

                            Spacer(minLength: 4)

                            if !relativeTime.isEmpty {
                                Text(relativeTime)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgFaint)
                                    .monospacedDigit()
                                    .fixedSize()
                            }
                        }

                        HStack(spacing: 4) {
                            OrbitAgentMetaLineView(
                                provider: agent.provider,
                                modelLabel: modelLabel,
                                effortLabel: effortLabel,
                                fallbackLabel: OrbitFormatters.agentFallbackProviderLabel(for: agent),
                                secondaryMeta: showHostMeta ? nil : repo
                            )

                            if showHostMeta {
                                Text("·")
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgFaint)
                                    .accessibilityHidden(true)

                                Text(hostLabel)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                if !repo.isEmpty {
                                    Text("·")
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgFaint)
                                        .accessibilityHidden(true)

                                    Text(repo)
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(displayTitle)
            .accessibilityHint(OrbitL10n.tr("Restore & Open"))

            Button {
                restoreInPlace(item)
            } label: {
                Text(OrbitL10n.tr("Restore"))
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.primary)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 30)
                    .background(palette.subtleFill, in: Capsule())
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .fixedSize()
            .accessibilityLabel(OrbitL10n.fmt("Restore %@", displayTitle))
        }
        .frame(minHeight: OrbitSpacing.hitTarget)
    }

    @ViewBuilder
    private func emptyStateRow(hasActiveFilter: Bool) -> some View {
        if #available(iOS 17.0, *) {
            if hasActiveFilter {
                ContentUnavailableView {
                    Label(
                        OrbitL10n.tr("No Matching Archived Conversations"),
                        systemImage: "archivebox"
                    )
                    .foregroundStyle(palette.fgPrimary)
                } actions: {
                    Button {
                        clearAllFilters()
                    } label: {
                        Text(OrbitL10n.tr("Clear filters"))
                            .font(OrbitTypography.subhead(.semibold))
                            .foregroundStyle(palette.primary)
                            .padding(.horizontal, OrbitSpacing.md)
                            .orbitHitTarget()
                    }
                    .buttonStyle(.borderless)
                }
                .frame(maxWidth: .infinity)
            } else {
                ContentUnavailableView(
                    OrbitL10n.tr("No Archived Conversations"),
                    systemImage: "archivebox",
                    description: Text(OrbitL10n.tr("Archived sessions can be restored here or deleted permanently."))
                )
                .frame(maxWidth: .infinity)
            }
        } else {
            VStack(spacing: OrbitSpacing.sm) {
                Image(systemName: "archivebox")
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)

                Text(
                    hasActiveFilter
                        ? OrbitL10n.tr("No Matching Archived Conversations")
                        : OrbitL10n.tr("No Archived Conversations")
                )
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgPrimary)
                .multilineTextAlignment(.center)

                if !hasActiveFilter {
                    Text(OrbitL10n.tr("Archived sessions can be restored here or deleted permanently."))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .multilineTextAlignment(.center)
                } else {
                    Button {
                        clearAllFilters()
                    } label: {
                        Text(OrbitL10n.tr("Clear filters"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.primary)
                            .padding(.horizontal, OrbitSpacing.md)
                            .orbitHitTarget()
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(OrbitSpacing.xl)
            .frame(maxWidth: .infinity)
            .orbitGroupedInsetCard()
        }
    }
}
