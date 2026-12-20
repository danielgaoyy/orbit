import SwiftUI

/// Global cross-host transcript search sheet (`searchMessagesRemote` + local fallback).
struct GlobalSearchSheet: View {
    @ObservedObject var store: OrbitIosStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette
    @State private var queryText: String = ""
    @State private var selectedHostFilter: String? = nil
    @State private var debounceTask: Task<Void, Never>? = nil
    @State private var focusTask: Task<Void, Never>? = nil
    @State private var localSearchToken: UInt64 = 0
    @State private var isDebouncing = false
    @State private var isSearchPresented = false
    @State private var hasHydratedOnAppear = false
    @State private var isHydratingInitialQuery = false
    @State private var retainedHits: [ConversationSearchHit] = []

    private var isSearching: Bool {
        isDebouncing || store.isSearchingGlobal
    }

    private func resolvedHits(for trimmedQuery: String) -> [ConversationSearchHit] {
        guard !trimmedQuery.isEmpty else { return [] }
        if !isSearching,
           store.searchHostId == selectedHostFilter,
           store.globalSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedQuery {
            return store.globalSearchHits
        }
        return isSearching ? retainedHits : []
    }

    private func syncRetainedHits() {
        let trimmed = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            retainedHits = []
            return
        }
        if !isSearching,
           store.searchHostId == selectedHostFilter,
           store.globalSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed {
            retainedHits = store.globalSearchHits
        }
    }

    var body: some View {
        let hosts = store.hosts
        let compactHostLabels = Dictionary(
            hosts.map { ($0.hostId, OrbitFormatters.compactHostLabel(for: $0, in: hosts)) },
            uniquingKeysWith: { first, _ in first }
        )
        let trimmedQuery = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        let hits = resolvedHits(for: trimmedQuery)
        let showFilterChips = hosts.count > 1
        let showStats = !trimmedQuery.isEmpty && (
            (isSearching && !hits.isEmpty)
                || (!isSearching
                    && store.searchHostId == selectedHostFilter
                    && store.globalSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedQuery)
        )

        NavigationStack {
            VStack(spacing: 0) {
                if showFilterChips || showStats {
                    searchMetaBar(
                        hosts: hosts,
                        compactHostLabels: compactHostLabels,
                        hitCount: hits.count,
                        showFilterChips: showFilterChips,
                        showStats: showStats
                    )
                    OrbitHairline()
                }
                resultsContent(
                    trimmedQuery: trimmedQuery,
                    hits: hits,
                    hosts: hosts,
                    compactHostLabels: compactHostLabels
                )
            }
            .background(palette.groupedCanvas.ignoresSafeArea())
            .navigationTitle(OrbitL10n.tr("Global Search"))
            .navigationBarTitleDisplayMode(.inline)
            .modifier(
                GlobalSearchableModifier(
                    text: $queryText,
                    isPresented: $isSearchPresented,
                    prompt: OrbitL10n.tr("Search all transcripts…")
                )
            )
            .onSubmit(of: .search) {
                triggerSearch(queryText, immediate: true)
            }
            .onChange(of: queryText) { _, next in
                if isHydratingInitialQuery {
                    isHydratingInitialQuery = false
                    return
                }
                triggerSearch(next, immediate: false)
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Done")) {
                        OrbitHaptics.trigger(.selection)
                        dismiss()
                    }
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.primary)
                }
            }
            .onAppear {
                hydrateOnAppearIfNeeded()
                syncRetainedHits()
            }
            .onChange(of: store.isSearchingGlobal) {
                syncRetainedHits()
            }
            .onChange(of: store.globalSearchHits.count) {
                syncRetainedHits()
            }
            .onDisappear {
                debounceTask?.cancel()
                debounceTask = nil
                focusTask?.cancel()
                focusTask = nil
                isDebouncing = false
            }
        }
    }

    private func hydrateOnAppearIfNeeded() {
        guard !hasHydratedOnAppear else { return }
        hasHydratedOnAppear = true

        let storedQuery = store.globalSearchQuery
        if !storedQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let validStoredHost: String?
            if let hid = store.searchHostId, store.hosts.contains(where: { $0.hostId == hid }) {
                validStoredHost = hid
            } else {
                validStoredHost = nil
            }
            selectedHostFilter = validStoredHost

            if queryText != storedQuery {
                isHydratingInitialQuery = true
                queryText = storedQuery
            }

            let matchesActiveSearch = store.searchHostId == validStoredHost
            let hasLoadedSnapshot = !store.globalSearchHits.isEmpty
                || store.globalSearchRemoteQueried > 0
                || store.globalSearchRemoteFailed > 0
            if !store.isSearchingGlobal && !(matchesActiveSearch && hasLoadedSnapshot) {
                triggerSearch(storedQuery, immediate: true)
            }
            return
        }

        let drawerQuery = store.drawerSearchQuery
        if !drawerQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if queryText != drawerQuery {
                isHydratingInitialQuery = true
                queryText = drawerQuery
            }
            triggerSearch(drawerQuery, immediate: true)
            return
        }

        focusTask?.cancel()
        focusTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            isSearchPresented = true
        }
    }

    private func searchMetaBar(
        hosts: [FfiHostCard],
        compactHostLabels: [String: String],
        hitCount: Int,
        showFilterChips: Bool,
        showStats: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            if showFilterChips {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        hostFilterChip(title: OrbitL10n.tr("Global Fleet"), hostId: nil)
                        ForEach(hosts, id: \.hostId) { host in
                            let label = compactHostLabels[host.hostId]
                                ?? OrbitFormatters.compactHostLabel(for: host, in: hosts)
                            hostFilterChip(title: label, hostId: host.hostId)
                        }
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                }
            }

            if showStats {
                HStack(spacing: 6) {
                    if isSearching {
                        OrbitSpinnerRingView(color: palette.fgMuted, size: 11)
                            .accessibilityHidden(true)
                    }
                    let hitText = hitCount == 1
                        ? OrbitL10n.fmt("%d hit", hitCount)
                        : OrbitL10n.fmt("%d hits", hitCount)
                    Text(hitText)
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .monospacedDigit()
                    if store.globalSearchRemoteQueried > 0 {
                        Text("·")
                            .foregroundStyle(palette.fgFaint)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.fmt("%u remote queried", store.globalSearchRemoteQueried))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .monospacedDigit()
                    }
                    if store.globalSearchRemoteFailed > 0 {
                        Text("·")
                            .foregroundStyle(palette.fgFaint)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.fmt("%u unreachable", store.globalSearchRemoteFailed))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.warning)
                            .monospacedDigit()
                    }
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.bottom, OrbitSpacing.xs)
            }
        }
        .padding(.vertical, OrbitSpacing.xs)
        .background(palette.groupedCanvas)
    }

    private func hostFilterChip(title: String, hostId: String?) -> some View {
        let selected = selectedHostFilter == hostId
        return Button {
            OrbitHaptics.trigger(.selection)
            guard selectedHostFilter != hostId else { return }
            selectedHostFilter = hostId
            retainedHits = []
            if !queryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                triggerSearch(queryText, immediate: true)
            }
        } label: {
            Text(title)
                .font(OrbitTypography.meta(selected ? .semibold : .medium))
                .foregroundStyle(selected ? palette.onPrimary : palette.fgSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(selected ? palette.primary : palette.subtleFill, in: Capsule())
                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private func resultsContent(
        trimmedQuery: String,
        hits: [ConversationSearchHit],
        hosts: [FfiHostCard],
        compactHostLabels: [String: String]
    ) -> some View {
        if trimmedQuery.isEmpty {
            ScrollView(.vertical, showsIndicators: false) {
                Group {
                    if #available(iOS 17.0, *) {
                        ContentUnavailableView(
                            OrbitL10n.tr("Search across all hosts"),
                            systemImage: "text.magnifyingglass",
                            description: Text(OrbitL10n.tr("Search full conversation history across local cache and online hosts."))
                        )
                    } else {
                        VStack(spacing: OrbitSpacing.sm) {
                            Image(systemName: "text.magnifyingglass")
                                .font(.system(size: 26, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.tr("Search across all hosts"))
                                .font(OrbitTypography.subhead(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                            Text(OrbitL10n.tr("Search full conversation history across local cache and online hosts."))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, OrbitSpacing.xl)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 64)
                .padding(.horizontal, OrbitSpacing.lg)
            }
            .scrollDismissesKeyboard(.interactively)
        } else if isSearching && hits.isEmpty {
            ScrollView(.vertical, showsIndicators: false) {
                ProgressView(OrbitL10n.tr("Searching…"))
                    .frame(maxWidth: .infinity)
                    .padding(.top, 88)
            }
            .scrollDismissesKeyboard(.interactively)
        } else if hits.isEmpty {
            ScrollView(.vertical, showsIndicators: false) {
                Group {
                    if #available(iOS 17.0, *) {
                        ContentUnavailableView(
                            OrbitL10n.tr("No matching results"),
                            systemImage: "magnifyingglass"
                        )
                    } else {
                        VStack(spacing: OrbitSpacing.sm) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 24, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.tr("No matching results"))
                                .font(OrbitTypography.subhead(.medium))
                                .foregroundStyle(palette.fgSecondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 72)
                .padding(.horizontal, OrbitSpacing.lg)
            }
            .scrollDismissesKeyboard(.interactively)
        } else {
            let stableHits = orbitStableItems(hits) { hit in
                "\(hit.hostId)::\(hit.agentId)::\(hit.role)::\(hit.updatedAtRfc3339)::\(hit.snippet.prefix(32))"
            }
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(spacing: OrbitSpacing.sm) {
                    ForEach(stableHits) { entry in
                        let hit = entry.value
                        let hostLabel = compactHostLabels[hit.hostId]
                            ?? OrbitFormatters.compactHostLabel(
                                hostId: hit.hostId,
                                displayName: hit.hostName,
                                in: hosts
                            )
                        hitCard(hit, hostLabel: hostLabel)
                    }
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, OrbitSpacing.md)
            }
            .opacity(isSearching ? 0.65 : 1.0)
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private func hitCard(_ hit: ConversationSearchHit, hostLabel: String) -> some View {
        let titleText = hit.title.isEmpty ? hit.projectName : hit.title
        let roleText = localizedRoleLabel(hit.role)
        let updatedText = OrbitFormatters.relativeUpdatedTime(rfc3339: hit.updatedAtRfc3339)

        return Button {
            OrbitHaptics.trigger(.selection)
            dismiss()
            store.stageState.isStageHydrating = true
            store.selectAgent(hostId: hit.hostId, agentId: hit.agentId)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(titleText)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Text(hostLabel)
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                }

                highlightedSnippetText(hit.snippet)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 6) {
                    Text(roleText)
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .fixedSize()
                    if !hit.projectName.isEmpty {
                        Text("·")
                            .foregroundStyle(palette.fgFaint)
                            .accessibilityHidden(true)
                        Text(hit.projectName)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                    if !updatedText.isEmpty {
                        Text(updatedText)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .monospacedDigit()
                            .fixedSize()
                    }
                }
            }
            .padding(OrbitSpacing.md)
            .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
            .orbitGroupedInsetCard(cornerRadius: 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func localizedRoleLabel(_ rawRole: String) -> String {
        switch rawRole.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "user", "user_prompt":
            return OrbitL10n.tr("User")
        case "assistant", "assistant_message":
            return OrbitL10n.tr("Assistant")
        case "system":
            return OrbitL10n.tr("System")
        case "tool", "tool_call", "tool_result":
            return OrbitL10n.tr("Tool")
        case "thinking", "reasoning":
            return OrbitL10n.tr("Thinking")
        case "plan":
            return OrbitL10n.tr("Plan")
        default:
            return rawRole.capitalized
        }
    }

    private func highlightedSnippetText(_ raw: String) -> Text {
        let segments = OrbitSearchHighlightLogic.segments(from: raw)
        if segments.isEmpty {
            return Text(raw)
        }
        return segments.reduce(Text("")) { acc, seg in
            var piece = Text(seg.text)
            if seg.highlighted {
                piece = piece.bold().foregroundStyle(palette.primary)
            }
            return acc + piece
        }
    }

    private func triggerSearch(_ text: String, immediate: Bool = false) {
        debounceTask?.cancel()
        debounceTask = nil
        localSearchToken &+= 1
        let token = localSearchToken
        let hostId = selectedHostFilter
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty {
            isDebouncing = false
            retainedHits = []
            if !store.globalSearchQuery.isEmpty || !store.globalSearchHits.isEmpty || store.isSearchingGlobal {
                store.performGlobalSearch(query: "", hostId: hostId)
            }
            return
        }

        if immediate {
            isDebouncing = false
            store.performGlobalSearch(query: text, hostId: hostId)
            return
        }

        // Keep typing draft strictly in local `@State` during debounce to avoid
        // broadcasting keystroke-level `ObservableObject` updates across the app.
        isDebouncing = true
        debounceTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 240_000_000) } catch { return }
            guard !Task.isCancelled,
                  localSearchToken == token,
                  queryText == text,
                  selectedHostFilter == hostId else { return }
            isDebouncing = false
            store.performGlobalSearch(query: text, hostId: hostId)
        }
    }
}

private struct GlobalSearchableModifier: ViewModifier {
    @Binding var text: String
    @Binding var isPresented: Bool
    let prompt: String

    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.searchable(
                text: $text,
                isPresented: $isPresented,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: Text(prompt)
            )
        } else {
            content.searchable(
                text: $text,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: Text(prompt)
            )
        }
    }
}
