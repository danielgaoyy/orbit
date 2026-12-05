import SwiftUI

/// Desktop Archived Conversations Recovery sheet — Restore or permanently delete archived threads (H-04, H-59).
struct ArchivedThreadsSheet: View {
    @ObservedObject var store: OrbitIosStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    @State private var searchQuery = ""
    @State private var confirmDeleteItem: (host: FfiHostCard, agent: FfiAgentCard)? = nil
    @State private var confirmEmptyArchive = false

    private struct ScopedArchivedItem: Identifiable {
        let host: FfiHostCard
        let agent: FfiAgentCard
        var id: String { "\(host.hostId)::\(agent.agentId)" }
    }

    private func filterArchived(
        _ allItems: [ScopedArchivedItem],
        query: String,
        hostLabels: [String: String]
    ) -> [ScopedArchivedItem] {
        let q = query.lowercased()
        guard !q.isEmpty else { return allItems }
        return allItems.filter { item in
            let compactHost = hostLabels[item.host.hostId] ?? item.host.displayName
            return item.agent.title.lowercased().contains(q)
                || item.agent.cwd.lowercased().contains(q)
                || (item.agent.handle?.lowercased().contains(q) ?? false)
                || (item.agent.model?.lowercased().contains(q) ?? false)
                || OrbitFormatters.providerLabel(item.agent.provider).lowercased().contains(q)
                || compactHost.lowercased().contains(q)
                || item.host.displayName.lowercased().contains(q)
                || item.host.hostname.lowercased().contains(q)
        }
    }

    var body: some View {
        let hosts = store.hosts
        let showHostMeta = hosts.count > 1
        let compactHostLabels = Dictionary(
            hosts.map { ($0.hostId, OrbitFormatters.compactHostLabel(for: $0, in: hosts)) },
            uniquingKeysWith: { first, _ in first }
        )
        let allItems = store.allArchivedAgentsAcrossHosts.map {
            ScopedArchivedItem(host: $0.host, agent: $0.agent)
        }
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let items = filterArchived(allItems, query: trimmedQuery, hostLabels: compactHostLabels)
        let avatars = items.isEmpty ? [:] : OrbitSubagentAvatarRoster.assign(seeds: items.map(\.id))
        let catalogsByHostId = Dictionary(
            hosts.map { ($0.hostId, store.detail(forHostId: $0.hostId)?.providerCatalogs ?? []) },
            uniquingKeysWith: { first, _ in first }
        )

        NavigationStack {
            Group {
                if items.isEmpty {
                    emptyStateView(hasQuery: !trimmedQuery.isEmpty)
                } else {
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: OrbitSpacing.sm) {
                            HStack {
                                Text(OrbitL10n.fmt("%d archived", items.count))
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.fgMuted)
                                    .monospacedDigit()
                                Spacer()
                            }
                            .padding(.horizontal, 4)

                            ForEach(items) { item in
                                let hostLabel = compactHostLabels[item.host.hostId]
                                    ?? OrbitFormatters.compactHostLabel(for: item.host, in: hosts)
                                archivedCard(
                                    host: item.host,
                                    hostLabel: hostLabel,
                                    showHostMeta: showHostMeta,
                                    catalogs: catalogsByHostId[item.host.hostId] ?? [],
                                    agent: item.agent,
                                    avatar: avatars[item.id]
                                )
                            }
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, OrbitSpacing.md)
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            }
            .background(palette.groupedCanvas.ignoresSafeArea())
            .navigationTitle(OrbitL10n.tr("Archived Conversations"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(
                text: $searchQuery,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: Text(OrbitL10n.tr("Search archived conversations…"))
            )
            .toolbar {
                if !allItems.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(role: .destructive) {
                            OrbitHaptics.trigger(.warning)
                            confirmEmptyArchive = true
                        } label: {
                            Image(systemName: "trash")
                        }
                        .accessibilityLabel(OrbitL10n.tr("Empty Archive"))
                        .foregroundStyle(palette.danger)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Done")) {
                        OrbitHaptics.trigger(.selection)
                        dismiss()
                    }
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.primary)
                }
            }
            .confirmationDialog(
                OrbitL10n.tr("Empty archive across all hosts?"),
                isPresented: $confirmEmptyArchive,
                titleVisibility: .visible
            ) {
                Button(OrbitL10n.tr("Delete All Archived"), role: .destructive) {
                    OrbitHaptics.trigger(.warning)
                    store.emptyArchive()
                }
                Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
            } message: {
                Text(OrbitL10n.tr("This permanently removes all archived session histories and cannot be undone."))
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
    }

    private func emptyStateView(hasQuery: Bool) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            Group {
                if #available(iOS 17.0, *) {
                    if hasQuery {
                        ContentUnavailableView {
                            Label(
                                OrbitL10n.tr("No Matching Archived Conversations"),
                                systemImage: "archivebox"
                            )
                        } actions: {
                            Button {
                                OrbitHaptics.trigger(.selection)
                                searchQuery = ""
                            } label: {
                                Text(OrbitL10n.tr("Clear search"))
                                    .font(OrbitTypography.subhead(.semibold))
                                    .foregroundStyle(palette.primary)
                                    .padding(.horizontal, OrbitSpacing.md)
                                    .orbitHitTarget()
                            }
                            .buttonStyle(.plain)
                        }
                    } else {
                        ContentUnavailableView(
                            OrbitL10n.tr("No Archived Conversations"),
                            systemImage: "archivebox",
                            description: Text(OrbitL10n.tr("Archived sessions can be restored here or deleted permanently."))
                        )
                    }
                } else {
                    VStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "archivebox")
                            .font(.system(size: 26, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)

                        Text(
                            hasQuery
                                ? OrbitL10n.tr("No Matching Archived Conversations")
                                : OrbitL10n.tr("No Archived Conversations")
                        )
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .multilineTextAlignment(.center)

                        if !hasQuery {
                            Text(OrbitL10n.tr("Archived sessions can be restored here or deleted permanently."))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .multilineTextAlignment(.center)
                        } else {
                            Button {
                                OrbitHaptics.trigger(.selection)
                                searchQuery = ""
                            } label: {
                                Text(OrbitL10n.tr("Clear search"))
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(palette.primary)
                                    .padding(.horizontal, OrbitSpacing.md)
                                    .orbitHitTarget()
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(OrbitSpacing.xl)
                    .frame(maxWidth: .infinity)
                    .orbitGroupedInsetCard()
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, 56)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func archivedCard(
        host: FfiHostCard,
        hostLabel: String,
        showHostMeta: Bool,
        catalogs: [FfiProviderModelCatalog],
        agent: FfiAgentCard,
        avatar: OrbitSubagentAvatarAsset?
    ) -> some View {
        let modelLabel = OrbitFormatters.compactAgentModelLabel(agent: agent, catalogs: catalogs)
        let effortLabel = agent.effort.map(OrbitFormatters.compactEffortLabel)
        let repo = OrbitFormatters.shortPath(agent.cwd)
        let relativeTime = OrbitFormatters.relativeUpdatedTime(
            rfc3339: agent.archivedAtRfc3339 ?? agent.updatedAtRfc3339
        )

        let restore = Button {
            OrbitHaptics.trigger(.success)
            store.unarchiveAgent(agent.agentId, hostId: host.hostId)
        } label: {
            Label(OrbitL10n.tr("Restore"), systemImage: "arrow.uturn.backward")
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.onPrimary)
                .padding(.horizontal, 12)
                .frame(height: 34)
                .background(palette.primary, in: Capsule())
                .orbitHitTarget()
        }
        .buttonStyle(.plain)

        let restoreAndOpen = Button {
            OrbitHaptics.trigger(.success)
            store.unarchiveAgent(agent.agentId, hostId: host.hostId)
            dismiss()
            store.selectAgent(hostId: host.hostId, agentId: agent.agentId)
            store.markAgentReadOnCore(hostId: host.hostId, agentId: agent.agentId)
        } label: {
            Text(OrbitL10n.tr("Restore & Open"))
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.primary)
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(palette.subtleFill, in: Capsule())
                .orbitHitTarget()
        }
        .buttonStyle(.plain)

        let delete = Button(role: .destructive) {
            OrbitHaptics.trigger(.warning)
            confirmDeleteItem = (host: host, agent: agent)
        } label: {
            Label(OrbitL10n.tr("Delete Permanently"), systemImage: "trash")
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.danger)
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(palette.danger.opacity(0.10), in: Capsule())
                .orbitHitTarget()
        }
        .buttonStyle(.plain)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: OrbitSpacing.sm + 2) {
                CachedSubagentAvatarView(
                    seed: agent.agentId,
                    size: 28,
                    assetOverride: avatar
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(agent.title.isEmpty ? OrbitL10n.tr("Untitled Session") : agent.title)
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
            }
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, OrbitSpacing.md)

            OrbitHairline()

            ViewThatFits(in: .horizontal) {
                HStack(spacing: OrbitSpacing.sm) {
                    restore
                    restoreAndOpen
                    delete
                }
                .fixedSize(horizontal: true, vertical: false)

                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    restore
                    restoreAndOpen
                    delete
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, OrbitSpacing.xs)
        }
        .orbitGroupedInsetCard()
    }
}
