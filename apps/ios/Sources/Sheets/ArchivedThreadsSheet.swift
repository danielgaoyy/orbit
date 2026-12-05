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

    private var allArchived: [ScopedArchivedItem] {
        store.allArchivedAgentsAcrossHosts.map { ScopedArchivedItem(host: $0.host, agent: $0.agent) }
    }

    private var archivedItems: [ScopedArchivedItem] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return allArchived }
        return allArchived.filter { item in
            item.agent.title.lowercased().contains(q)
                || item.agent.cwd.lowercased().contains(q)
                || (item.agent.handle?.lowercased().contains(q) ?? false)
                || (item.agent.model?.lowercased().contains(q) ?? false)
                || OrbitFormatters.providerLabel(item.agent.provider).lowercased().contains(q)
                || item.host.displayName.lowercased().contains(q)
        }
    }

    private var avatarAssignments: [String: OrbitSubagentAvatarAsset] {
        OrbitSubagentAvatarRoster.assign(seeds: archivedItems.map(\.id))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !allArchived.isEmpty {
                    HStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.fgMuted)

                        TextField(
                            "",
                            text: $searchQuery,
                            prompt: Text(OrbitL10n.tr("Search archived conversations…"))
                                .foregroundColor(palette.fgMuted.opacity(0.70))
                        )
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgPrimary)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)

                        if !searchQuery.isEmpty {
                            Button {
                                OrbitHaptics.trigger(.selection)
                                searchQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(palette.fgMuted)
                                    .frame(width: 28, height: 28)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(OrbitL10n.tr("Clear Search"))
                        }
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, searchQuery.isEmpty ? 12 : 4)
                    .frame(height: 38)
                    .background(palette.elevated, in: Capsule())
                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.top, OrbitSpacing.sm)
                    .padding(.bottom, OrbitSpacing.sm)
                }

                if archivedItems.isEmpty {
                    VStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "archivebox")
                            .font(.system(size: 26, weight: .medium))
                            .foregroundStyle(palette.fgMuted)

                        Text(
                            searchQuery.isEmpty
                                ? OrbitL10n.tr("No Archived Conversations")
                                : OrbitL10n.tr("No Matching Archived Conversations")
                        )
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)

                        if searchQuery.isEmpty {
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
                                    .padding(.top, 2)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(OrbitSpacing.xl)
                    .frame(maxWidth: .infinity)
                    .orbitGroupedInsetCard()
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.top, OrbitSpacing.lg)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                } else {
                    let avatars = avatarAssignments
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: OrbitSpacing.sm) {
                            HStack {
                                Text(OrbitL10n.fmt("%d archived", archivedItems.count))
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.fgMuted)
                                Spacer()
                            }
                            .padding(.horizontal, 4)

                            ForEach(archivedItems) { item in
                                archivedCard(
                                    host: item.host,
                                    agent: item.agent,
                                    avatar: avatars[item.id]
                                )
                            }
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.top, OrbitSpacing.xs)
                        .padding(.bottom, OrbitSpacing.lg)
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            }
            .background(palette.groupedCanvas.ignoresSafeArea())
            .navigationTitle(OrbitL10n.tr("Archived Conversations"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !allArchived.isEmpty {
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

    private func archivedCard(
        host: FfiHostCard,
        agent: FfiAgentCard,
        avatar: OrbitSubagentAvatarAsset?
    ) -> some View {
        let catalogs = store.detail(forHostId: host.hostId)?.providerCatalogs ?? []
        let modelLabel = OrbitFormatters.compactAgentModelLabel(agent: agent, catalogs: catalogs)
        let effortLabel = agent.effort.map(OrbitFormatters.compactEffortLabel)
        let repo = OrbitFormatters.shortPath(agent.cwd)
        let locationMeta = store.hosts.count > 1 ? "\(host.displayName) · \(repo)" : repo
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
                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
                .background(palette.primary, in: Capsule())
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
                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
                .background(palette.subtleFill, in: Capsule())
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
                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
                .background(palette.danger.opacity(0.10), in: Capsule())
        }
        .buttonStyle(.plain)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: OrbitSpacing.sm + 2) {
                OrbitSubagentAvatarView(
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
                                .fixedSize()
                        }
                    }

                    OrbitAgentMetaLineView(
                        provider: agent.provider,
                        modelLabel: modelLabel,
                        effortLabel: effortLabel,
                        fallbackLabel: OrbitFormatters.agentFallbackProviderLabel(for: agent),
                        secondaryMeta: locationMeta
                    )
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

                VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                    restore
                    restoreAndOpen
                    delete
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, OrbitSpacing.sm)
        }
        .orbitGroupedInsetCard()
    }
}
