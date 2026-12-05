import SwiftUI

/// Approval banner surfaced whenever same-host managed subagents are waiting for permission.
struct SubagentApprovalBanner: View {
    @ObservedObject var store: OrbitIosStore
    @Environment(\.orbitPalette) private var palette

    private var pendingChildren: [FfiAgentCard] {
        store.activePendingSubagentApprovals
    }

    var body: some View {
        if !pendingChildren.isEmpty && !store.isDraftNewSession {
            let childAvatars = OrbitSubagentAvatarRoster.assign(seeds: pendingChildren.map(\.agentId))
            VStack(spacing: 6) {
                ForEach(pendingChildren, id: \.agentId) { child in
                    HStack(spacing: OrbitSpacing.sm) {
                        CachedSubagentAvatarView(
                            seed: child.agentId,
                            size: 26,
                            assetOverride: childAvatars[child.agentId],
                            statusDotColor: palette.warning
                        )

                        VStack(alignment: .leading, spacing: 1) {
                            Text(child.title.isEmpty ? "Subagent awaiting approval" : child.title)
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            Text("\(child.providerLabel) · Needs permission")
                                .font(.system(size: 11, weight: .regular))
                                .foregroundStyle(palette.warning)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        Button {
                            let childHostId = store.hostIdForManagedChild(child.agentId) ?? store.selectedHostId ?? ""
                            store.subagentInspectorTarget = OrbitSubagentInspectorTarget(
                                hostId: childHostId,
                                parentAgentId: store.selectedAgentId ?? "",
                                childAgentId: child.agentId,
                                title: child.title.isEmpty ? "Subagent" : child.title
                            )
                        } label: {
                            Text("Inspect")
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, 10)
                                .frame(height: 26)
                                .background(palette.subtleFill, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            if let hid = store.hostIdForManagedChild(child.agentId) {
                                store.selectAgent(hostId: hid, agentId: child.agentId)
                            }
                        } label: {
                            Text("Open")
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.warning)
                                .padding(.horizontal, 10)
                                .frame(height: 26)
                                .background(palette.warning.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, OrbitSpacing.md)
                    .padding(.vertical, 8)
                    .background(palette.warning.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(palette.warning.opacity(0.35), lineWidth: 0.5)
                    )
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, 4)
        }
    }
}

/// Structured detail sheet for inspecting either a managed child agent or provider native subagent timeline.
struct SubagentInspectorSheet: View {
    @ObservedObject var store: OrbitIosStore
    let target: OrbitSubagentInspectorTarget

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    private var managedChild: FfiAgentCard? {
        guard let childId = target.childAgentId else { return nil }
        return store.detail(forHostId: target.hostId)?.agents.first(where: { $0.agentId == childId })
    }

    private var nativeEvents: [FfiProviderSubagentEvent] {
        guard let subId = target.providerSubagentId else { return [] }
        return store.providerSubagentEvents(parentAgentId: target.parentAgentId, subagentId: subId)
    }

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitSpacing.md) {
                    if let child = managedChild {
                        let childDot: Color? = child.isAwaitingPermission
                            ? palette.warning
                            : (child.isSessionInFlight ? palette.direct : nil)
                        HStack(spacing: OrbitSpacing.sm) {
                            CachedSubagentAvatarView(
                                seed: child.agentId,
                                size: 28,
                                statusDotColor: childDot
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                Text(child.title.isEmpty ? "Subagent" : child.title)
                                    .font(OrbitTypography.subhead(.semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                Text("\(child.providerLabel) · \(child.statusLabel)")
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(child.isAwaitingPermission ? palette.warning : palette.fgMuted)
                            }
                            Spacer()
                            Button("Open Thread") {
                                dismiss()
                                store.selectAgent(hostId: target.hostId, agentId: child.agentId)
                            }
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.primary)
                        }
                        .padding(OrbitSpacing.md)
                        .background(palette.elevated)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    } else if let subId = target.providerSubagentId {
                        if nativeEvents.isEmpty {
                            Text("No recorded subagent events yet for \(subId).")
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .padding(OrbitSpacing.md)
                        } else {
                            ForEach(nativeEvents, id: \.seq) { ev in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(ev.summaryText)
                                        .font(OrbitTypography.subhead(.regular))
                                        .foregroundStyle(palette.fgPrimary)
                                    Text(ev.timestampRfc3339)
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(OrbitSpacing.md)
                                .background(palette.elevated)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                        }
                    }
                }
                .padding(OrbitSpacing.lg)
            }
            .background(palette.groupedCanvas.ignoresSafeArea())
            .navigationTitle(target.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.primary)
                }
            }
            .onAppear {
                if let subId = target.providerSubagentId {
                    store.openProviderSubagentTimeline(parentAgentId: target.parentAgentId, subagentId: subId)
                }
            }
        }
    }
}

/// Floating Liquid Glass Subagents pill docked above the composer + detail sheet
/// for both Orbit Managed Subagents and Provider Native Subagents.
struct SubagentsTrackPill: View {
    @ObservedObject var store: OrbitIosStore

    @Environment(\.orbitPalette) private var palette
    @State private var isSheetPresented = false

    private var managed: [FfiAgentCard] { store.visibleManagedSubagents }
    private var native: [FfiProviderSubagentDescriptor] { store.visibleProviderSubagents }
    private var totalCount: Int { managed.count + native.count }

    private var parentInFlight: Bool {
        store.isActiveAgentTurnBusy || store.activeAgent?.isSessionInFlight == true
    }

    private var runningCount: Int {
        managed.filter { $0.isSessionInFlight && !$0.isAwaitingPermission }.count
            + (parentInFlight ? native.filter { $0.status == .running }.count : 0)
    }

    private var awaitingCount: Int {
        managed.filter { $0.isAwaitingPermission }.count
    }

    var body: some View {
        if totalCount > 0 && !store.isDraftNewSession {
            HStack {
                Button {
                    store.hapticLight()
                    isSheetPresented = true
                } label: {
                    HStack(spacing: 6) {
                        if awaitingCount > 0 {
                            Circle()
                                .fill(palette.warning)
                                .frame(width: 6.5, height: 6.5)
                        } else if runningCount > 0 {
                            OrbitSpinnerRingView(color: palette.primary, size: 11.5)
                        } else {
                            Image(systemName: "square.stack.3d.up")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(palette.fgSecondary)
                        }

                        Text("Subagents · \(totalCount)")
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.fgPrimary)

                        if awaitingCount > 0 {
                            Text("\(awaitingCount) waiting")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.warning)
                        } else if runningCount > 0 {
                            Text("\(runningCount) running")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fgSecondary)
                        }

                        Image(systemName: "chevron.up")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(palette.elevated)
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(awaitingCount > 0 ? palette.warning.opacity(0.45) : palette.hairline, lineWidth: 0.75)
                    )
                    .shadow(color: Color.black.opacity(0.08), radius: 8, y: 2)
                }
                .buttonStyle(.plain)

                Spacer()
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, 4)
            .sheet(isPresented: $isSheetPresented) {
                SubagentsListSheet(store: store)
                    .environment(\.orbitPalette, palette)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
        }
    }
}

struct SubagentsListSheet: View {
    @ObservedObject var store: OrbitIosStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette
    @State private var expandedNativeIds: Set<String> = []
    @State private var localInspectorTarget: OrbitSubagentInspectorTarget? = nil

    private var managed: [FfiAgentCard] { store.visibleManagedSubagents }
    private var native: [FfiProviderSubagentDescriptor] { store.visibleProviderSubagents }

    private var avatarAssignments: [String: OrbitSubagentAvatarAsset] {
        var resolved = OrbitSubagentAvatarRoster.assign(
            seeds: managed.map(\.agentId) + native.map(\.subagentId)
        )
        for entry in store.agentStage?.insights.subagents ?? [] {
            guard let asset = OrbitSubagentAvatarRoster.asset(forSlug: entry.avatarSlug) else {
                continue
            }
            if let childId = entry.childAgentId, !childId.isEmpty {
                resolved[childId] = asset
            }
            if let nativeId = entry.providerSubagentId, !nativeId.isEmpty {
                resolved[nativeId] = asset
            }
            if !entry.id.isEmpty {
                resolved[entry.id] = asset
            }
        }
        return resolved
    }

    private var parentInFlight: Bool {
        store.isActiveAgentTurnBusy || store.activeAgent?.isSessionInFlight == true
    }

    private var hasFinished: Bool {
        managed.contains { !$0.isSessionInFlight && !$0.isAwaitingPermission }
            || native.contains { !(parentInFlight && $0.status == .running) }
    }

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
                    if managed.isEmpty && native.isEmpty {
                        VStack(spacing: OrbitSpacing.sm) {
                            Image(systemName: "square.stack.3d.up")
                                .font(.system(size: 24, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                            Text("No active subagents")
                                .font(OrbitTypography.subhead(.medium))
                                .foregroundStyle(palette.fgSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                    } else {
                        if !managed.isEmpty {
                            sectionBlock(title: "Orbit Managed Subagents (\(managed.count))") {
                                ForEach(managed, id: \.agentId) { child in
                                    managedSubagentCard(child)
                                }
                            }
                        }

                        if !native.isEmpty {
                            sectionBlock(title: "Provider Native Subagents (\(native.count))") {
                                ForEach(native, id: \.subagentId) { sub in
                                    nativeSubagentCard(sub)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, OrbitSpacing.md)
            }
            .background(palette.groupedCanvas.ignoresSafeArea())
            .navigationTitle("Subagents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if hasFinished {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Archive Finished") {
                            store.archiveFinishedSubagents()
                        }
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgSecondary)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.primary)
                }
            }
            .sheet(item: $localInspectorTarget) { target in
                SubagentInspectorSheet(store: store, target: target)
                    .environment(\.orbitPalette, palette)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
        }
    }

    private func sectionBlock<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            Text(title)
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 4)

            VStack(spacing: OrbitSpacing.sm) {
                content()
            }
        }
    }

    private func managedSubagentCard(_ child: FfiAgentCard) -> some View {
        let dotColor: Color? = {
            if child.isAwaitingPermission { return palette.warning }
            if child.isSessionInFlight { return palette.direct }
            return nil
        }()
        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.sm) {
                CachedSubagentAvatarView(
                    seed: child.agentId,
                    size: 28,
                    assetOverride: avatarAssignments[child.agentId],
                    statusDotColor: dotColor
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(child.title.isEmpty ? "Subagent" : child.title)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    Text("\(child.providerLabel) · \(child.statusLabel)")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(child.isAwaitingPermission ? palette.warning : palette.fgMuted)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button {
                    let childHostId = store.hostIdForManagedChild(child.agentId) ?? store.selectedHostId ?? ""
                    localInspectorTarget = OrbitSubagentInspectorTarget(
                        hostId: childHostId,
                        parentAgentId: store.selectedAgentId ?? "",
                        childAgentId: child.agentId,
                        title: child.title.isEmpty ? "Subagent" : child.title
                    )
                } label: {
                    Text("Inspect")
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(palette.subtleFill, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    let childHostId = store.hostIdForManagedChild(child.agentId) ?? store.selectedHostId ?? ""
                    dismiss()
                    store.selectAgent(hostId: childHostId, agentId: child.agentId)
                } label: {
                    Text("Open")
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(palette.subtleFill, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: OrbitSpacing.sm) {
                let childHostId = store.hostIdForManagedChild(child.agentId)
                if child.isForegroundRunning || child.isAwaitingPermission {
                    Button {
                        store.interruptAgent(agentId: child.agentId, hostId: childHostId)
                    } label: {
                        Label(OrbitL10n.tr("Stop"), systemImage: "stop.circle")
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.warning)
                            .frame(minHeight: 34)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    store.detachAgent(child.agentId, hostId: childHostId)
                } label: {
                    Label("Detach", systemImage: "arrow.up.right.square")
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(minHeight: 34)
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    store.archiveManagedSubagent(child.agentId)
                } label: {
                    Label("Archive", systemImage: "archivebox")
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.danger)
                        .frame(minHeight: 34)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(OrbitSpacing.md)
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(child.isAwaitingPermission ? palette.warning.opacity(0.4) : palette.hairline, lineWidth: 0.5)
        )
    }

    private func nativeSubagentCard(_ sub: FfiProviderSubagentDescriptor) -> some View {
        let isExpanded = expandedNativeIds.contains(sub.subagentId)
        let hostId = store.selectedHostId

        let nativeDotColor: Color? = {
            switch sub.status {
            case .running: return palette.primary
            case .completed: return palette.direct
            case .failed: return palette.danger
            case .canceled: return nil
            }
        }()

        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.sm) {
                CachedSubagentAvatarView(
                    seed: sub.subagentId,
                    size: 26,
                    assetOverride: avatarAssignments[sub.subagentId],
                    statusDotColor: nativeDotColor
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(sub.title.isEmpty ? sub.subagentId : sub.title)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    if let subtitle = sub.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                Button {
                    store.hapticLight()
                    withAnimation(.easeInOut(duration: 0.18)) {
                        if isExpanded {
                            expandedNativeIds.remove(sub.subagentId)
                        } else {
                            expandedNativeIds.insert(sub.subagentId)
                        }
                    }
                } label: {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 28, height: 28)
                        .background(palette.subtleFill, in: Circle())
                }
                .buttonStyle(.plain)

                if store.isActiveAgentTurnBusy && sub.status == .running {
                    Button {
                        store.interruptActiveAgent()
                    } label: {
                        Label(OrbitL10n.tr("Stop"), systemImage: "stop.circle")
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.warning)
                            .padding(.horizontal, 8)
                            .frame(height: 28)
                            .background(palette.warning.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop Running Subagent")
                } else {
                    Button {
                        store.archiveNativeSubagent(sub.subagentId)
                    } label: {
                        Image(systemName: "archivebox")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Archive Native Subagent")
                }
            }

            if isExpanded {
                let events = store.providerSubagentEvents(
                    parentAgentId: sub.parentAgentId,
                    subagentId: sub.subagentId,
                    hostId: hostId
                )
                OrbitHairline()
                if events.isEmpty {
                    Text("No live events captured yet.")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                } else {
                    let dedupedEvents = deduplicatedNativeEvents(events)
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(dedupedEvents.suffix(30)), id: \.seq) { ev in
                                HStack(alignment: .top, spacing: 6) {
                                    Text("#\(ev.seq)")
                                        .font(OrbitTypography.code(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                    Text(ev.summaryText)
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgSecondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 240)
                }
            }
        }
        .task(id: NativeTimelineScope(
            hostId: hostId, parentAgentId: sub.parentAgentId, subagentId: sub.subagentId, isExpanded: isExpanded
        )) {
            guard isExpanded, let hostId, store.selectedHostId == hostId else { return }
            store.openProviderSubagentTimeline(parentAgentId: sub.parentAgentId, subagentId: sub.subagentId)
            store.scheduleProviderSubagentEventsRefresh(
                parentAgentId: sub.parentAgentId, subagentId: sub.subagentId, hostId: hostId
            )
        }
        .padding(OrbitSpacing.md)
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    private struct NativeTimelineScope: Equatable {
        let hostId: String?
        let parentAgentId: String
        let subagentId: String
        let isExpanded: Bool
    }

    private func deduplicatedNativeEvents(_ raw: [FfiProviderSubagentEvent]) -> [FfiProviderSubagentEvent] {
        var out: [FfiProviderSubagentEvent] = []
        var lastText: String? = nil
        for ev in raw {
            let trimmed = ev.summaryText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if let prev = lastText, prev == trimmed {
                if !out.isEmpty { out[out.count - 1] = ev }
                continue
            }
            lastText = trimmed
            out.append(ev)
        }
        return out
    }

    @ViewBuilder
    private func statusBadge(_ status: FfiProviderSubagentStatus) -> some View {
        switch status {
        case .running:
            if store.isActiveAgentTurnBusy {
                OrbitSpinnerRingView(color: palette.primary, size: 12.5)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgMuted)
            }
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(palette.direct)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(palette.danger)
        case .canceled:
            Image(systemName: "minus.circle")
                .font(.system(size: 13))
                .foregroundStyle(palette.fgMuted)
        }
    }
}

// MARK: - Subagent Lineage Strip (Parent <-> Child / Sibling Navigation)

struct SubagentLineageStripView: View {
    @ObservedObject var store: OrbitIosStore
    @Environment(\.orbitPalette) private var palette

    private var activeAgent: FfiAgentCard? {
        store.activeAgent
    }

    private var parentAgent: FfiAgentCard? {
        guard let parentId = activeAgent?.parentAgentId, !parentId.isEmpty else { return nil }
        let parentHostId = activeAgent?.parentHostId ?? store.selectedHostId
        return store.detail(forHostId: parentHostId)?.agents.first(where: { $0.agentId == parentId })
    }

    private var childSubagents: [FfiAgentCard] {
        store.visibleManagedSubagents
    }

    private var shouldShowStrip: Bool {
        guard !store.isShowingGlobalOverview else { return false }
        return activeAgent?.parentAgentId != nil || !childSubagents.isEmpty
    }

    var body: some View {
        if shouldShowStrip {
            VStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        if let parentId = activeAgent?.parentAgentId, !parentId.isEmpty {
                            let targetHostId = activeAgent?.parentHostId ?? store.selectedHostId ?? ""
                            Button {
                                store.hapticLight()
                                store.selectAgent(hostId: targetHostId, agentId: parentId)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.turn.left.up")
                                        .font(.system(size: 10.5, weight: .semibold))
                                    Text(parentAgent?.title.isEmpty == false ? parentAgent!.title : OrbitL10n.tr("Parent"))
                                        .font(OrbitTypography.meta(.semibold))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, 9)
                                .frame(height: 26)
                                .background(palette.subtleFill, in: Capsule())
                            }
                            .buttonStyle(.plain)

                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(palette.fgFaint)

                            if let current = activeAgent {
                                Text(current.title.isEmpty ? OrbitL10n.tr("Subagents") : current.title)
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(1)
                            }
                        } else if !childSubagents.isEmpty {
                            HStack(spacing: 4) {
                                Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(palette.fgMuted)
                                Text(OrbitL10n.tr("Lineage"))
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(palette.fgMuted)
                            }

                            let childAvatars = OrbitSubagentAvatarRoster.assign(seeds: childSubagents.map(\.agentId))
                            ForEach(childSubagents.prefix(6), id: \.agentId) { child in
                                let pillDotColor: Color? = {
                                    if child.isAwaitingPermission { return palette.warning }
                                    if child.isSessionInFlight { return palette.direct }
                                    return nil
                                }()
                                Button {
                                    store.hapticLight()
                                    if let pid = store.selectedAgentId {
                                        let childHostId = store.hostIdForManagedChild(child.agentId) ?? store.selectedHostId ?? ""
                                        store.subagentInspectorTarget = OrbitSubagentInspectorTarget(
                                            hostId: childHostId,
                                            parentAgentId: pid,
                                            childAgentId: child.agentId,
                                            title: child.title.isEmpty ? OrbitL10n.tr("Subagents") : child.title
                                        )
                                    }
                                } label: {
                                    HStack(spacing: 5) {
                                        CachedSubagentAvatarView(
                                            seed: child.agentId,
                                            size: 18,
                                            assetOverride: childAvatars[child.agentId],
                                            statusDotColor: pillDotColor
                                        )
                                        Text(OrbitFormatters.semanticAgentTabLabel(
                                            handle: child.handle,
                                            title: child.title,
                                            taskSummary: child.taskSummary,
                                            agentId: child.agentId
                                        ))
                                        .font(OrbitTypography.meta(.medium))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    }
                                    .padding(.horizontal, 9)
                                    .frame(height: 26)
                                    .background(palette.elevated, in: Capsule())
                                    .overlay(
                                        Capsule().strokeBorder(
                                            child.isAwaitingPermission ? palette.warning.opacity(0.45) : palette.hairline,
                                            lineWidth: 0.5
                                        )
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, 6)
                }
                .background(palette.recessed.opacity(0.6))

                OrbitHairline()
            }
        }
    }
}

