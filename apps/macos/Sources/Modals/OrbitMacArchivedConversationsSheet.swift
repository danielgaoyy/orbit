import AppKit
import Foundation
import SwiftUI

// MARK: - Archived Conversations Modal Sheet

private struct OrbitMacArchivedRowItem: Identifiable, Equatable {
    let id: String
    let hostId: String
    let hostName: String
    let agent: FfiAgentCard
}

public struct OrbitMacArchivedConversationsSheet: View {
    @Bindable var store: OrbitMacAppStore
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var searchQuery: String = ""
    @State private var pendingDeleteTarget: OrbitMacArchivedRowItem?
    @State private var cachedSnapshotToken: OrbitFleetSnapshotToken?
    @State private var cachedArchivedItems: [OrbitMacArchivedRowItem] = []

    public init(store: OrbitMacAppStore, onDismiss: @escaping () -> Void) {
        self.store = store
        self.onDismiss = onDismiss
    }

    private func computeAllArchivedItems() -> [OrbitMacArchivedRowItem] {
        let hostsById = store.fleet.hostsById
        var rows: [OrbitMacArchivedRowItem] = []
        for (hostId, detail) in store.fleet.hostDetailsById {
            let hostName = hostsById[hostId]?.displayName ?? detail.host.displayName
            for agent in detail.archivedAgents {
                guard OrbitMacSidebarPresentation.isVisibleArchivedCard(agent) else { continue }
                rows.append(
                    OrbitMacArchivedRowItem(
                        id: "\(hostId)::\(agent.agentId)",
                        hostId: hostId,
                        hostName: hostName,
                        agent: agent
                    )
                )
            }
        }
        rows.sort { lhs, rhs in
            (lhs.agent.archivedAtRfc3339 ?? lhs.agent.updatedAtRfc3339)
                > (rhs.agent.archivedAtRfc3339 ?? rhs.agent.updatedAtRfc3339)
        }
        return rows
    }

    private func filteredItems(from source: [OrbitMacArchivedRowItem]) -> [OrbitMacArchivedRowItem] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return source }
        return source.compactMap { item -> (OrbitMacArchivedRowItem, Int)? in
            let title = OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(
                title: item.agent.title,
                handle: item.agent.handle,
                fallback: item.agent.agentId
            )
            let haystack = "\(title) \(item.hostName) \(item.agent.cwd) \(item.agent.providerLabel)"
            guard let res = OrbitFuzzyMatcher.fuzzyMatch(query: trimmed, target: haystack) else { return nil }
            return (item, res.score)
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }

    public var body: some View {
        let palette = OrbitMacModalFormat.resolvedPalette(store: store, colorScheme: colorScheme)
        let snapshotToken = store.fleet.snapshotToken
        let archived = (cachedSnapshotToken == snapshotToken) ? cachedArchivedItems : computeAllArchivedItems()
        let rows = filteredItems(from: archived)

        VStack(spacing: 0) {
            OrbitMacSheetHeader(
                icon: "archivebox",
                title: OrbitL10n.tr("Archived Conversations"),
                subtitle: OrbitL10n.fmt("%d archived across fleet", archived.count),
                onDismiss: onDismiss
            )

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                TextField(OrbitL10n.tr("Filter archived conversations…"), text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgFaint)
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
            .padding(.horizontal, 20)
            .padding(.bottom, 12)

            OrbitMacHairline()

            if rows.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "archivebox")
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(palette.fgFaint)
                    Text(
                        searchQuery.isEmpty
                            ? OrbitL10n.tr("No archived conversations")
                            : OrbitL10n.tr("No archived conversations match your search")
                    )
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(rows) { item in
                            archivedRow(item, palette: palette)
                        }
                    }
                    .padding(16)
                }
            }

            OrbitMacHairline()

            HStack {
                Spacer()
                OrbitMacPillButton(title: OrbitL10n.tr("Done"), isProminent: true, action: onDismiss)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 580, height: 500)
        .background(palette.canvas)
        .environment(\.orbitPalette, palette)
        .onAppear {
            let token = store.fleet.snapshotToken
            cachedSnapshotToken = token
            cachedArchivedItems = computeAllArchivedItems()
        }
        .onChange(of: store.fleet.snapshotToken) { _, nextToken in
            cachedSnapshotToken = nextToken
            cachedArchivedItems = computeAllArchivedItems()
        }
        .task {
            if let core = store.session?.core {
                await store.fleet.refreshAllOnlineHostDetails(core: core)
            }
        }
        .alert(
            OrbitL10n.tr("Delete Conversation Permanently?"),
            isPresented: Binding(
                get: { pendingDeleteTarget != nil },
                set: { if !$0 { pendingDeleteTarget = nil } }
            ),
            presenting: pendingDeleteTarget
        ) { target in
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                pendingDeleteTarget = nil
            }
            Button(OrbitL10n.tr("Delete Permanently"), role: .destructive) {
                store.deleteConversationPermanently(hostId: target.hostId, agentId: target.agent.agentId)
                pendingDeleteTarget = nil
            }
        } message: { target in
            Text(
                OrbitL10n.fmt(
                    "\"%@\" and its local transcript history will be permanently removed. This cannot be undone.",
                    target.agent.title.isEmpty ? target.agent.agentId : target.agent.title
                )
            )
        }
    }

    private func archivedRow(_ item: OrbitMacArchivedRowItem, palette: OrbitPalette) -> some View {
        let title = OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(
            title: item.agent.title,
            handle: item.agent.handle,
            fallback: item.agent.agentId
        )
        return OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
            HStack(spacing: 10) {
                OrbitProviderIcon(provider: item.agent.provider, size: 16)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    Text("\(item.hostName) · \(OrbitPathLogic.shortPath(item.agent.cwd))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                OrbitMacPillButton(
                    title: OrbitL10n.tr("Restore"),
                    systemImage: "arrow.uturn.backward"
                ) {
                    store.unarchiveConversation(hostId: item.hostId, agentId: item.agent.agentId)
                    onDismiss()
                }

                Button {
                    pendingDeleteTarget = item
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.danger)
                        .frame(width: 26, height: 26)
                        .background(palette.danger.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .help(OrbitL10n.tr("Delete Permanently"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
    }
}
