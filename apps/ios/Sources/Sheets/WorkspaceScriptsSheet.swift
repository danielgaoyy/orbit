import SwiftUI
import UIKit

// MARK: - Scoped Workspace Dev Scripts Sheet (H-45, H-47, H-59)

public struct WorkspaceScriptsSheet: View {
    @ObservedObject var store: OrbitIosStore
    public let hostId: String?
    public let workspaceId: String
    public let workspaceTitle: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    @State private var confirmedScripts: [FfiWorkspaceScriptInfo]? = nil
    @State private var hasConfirmedList = false
    @State private var isLoading: Bool = false
    @State private var busyScriptName: String? = nil
    @State private var errorMessage: String? = nil
    @State private var refreshGeneration: UInt64 = 0
    @State private var toggleRequestId: UUID?
    @State private var pendingToggle: PendingScriptToggle?
    @State private var refreshTask: Task<Void, Never>?
    @State private var toggleTask: Task<Void, Never>?
    @State private var toggleTimeoutTask: Task<Void, Never>?

    private struct PendingScriptToggle: Equatable {
        let requestId: UUID
        let hostId: String
        let workspaceId: String
        let previousScript: FfiWorkspaceScriptInfo
        let stopping: Bool

        var expectedStatus: FfiWorkspaceScriptStatus {
            stopping ? .stopped : .running
        }
    }

    public init(
        store: OrbitIosStore,
        hostId: String? = nil,
        workspaceId: String,
        workspaceTitle: String = ""
    ) {
        self.store = store
        self.hostId = hostId
        self.workspaceId = workspaceId
        self.workspaceTitle = workspaceTitle
    }

    private var effectiveHostId: String? {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let explicit, !explicit.isEmpty {
            return explicit
        }
        return store.selectedHostId
    }

    private var isExplicitHostScoped: Bool {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        return explicit?.isEmpty == false
    }

    private var scriptsLoadTaskKey: String {
        let epochKey: UInt64 = isExplicitHostScoped ? 0 : store.hostSelectionEpoch
        return "\(effectiveHostId ?? "")::\(workspaceId)::\(epochKey)"
    }

    private var scripts: [FfiWorkspaceScriptInfo] {
        confirmedScripts ?? scriptSnapshot ?? []
    }

    private var scriptSnapshot: [FfiWorkspaceScriptInfo]? {
        guard let hostId = effectiveHostId else { return nil }
        return store.detail(forHostId: hostId)?.workspaceScripts?[workspaceId]
    }

    private var resolvedWorkspaceTitle: String {
        let trimmed = workspaceTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if let hid = effectiveHostId,
           let ws = store.detail(forHostId: hid)?.workspaces.first(where: { $0.workspaceId == workspaceId }),
           !ws.title.isEmpty {
            return ws.title
        }
        return workspaceId
    }

    private var resolvedCompactHostLabel: String? {
        guard let hid = effectiveHostId, !hid.isEmpty else { return nil }
        if let host = store.hosts.first(where: { $0.hostId == hid }) {
            let label = OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
            return label.isEmpty ? nil : label
        }
        if let detailHost = store.detail(forHostId: hid)?.host {
            let label = OrbitFormatters.compactHostLabel(for: detailHost, in: store.hosts)
            return label.isEmpty ? nil : label
        }
        return nil
    }

    private var headerSubtitle: String {
        let workspace = resolvedWorkspaceTitle
        if let hostLabel = resolvedCompactHostLabel,
           hostLabel.caseInsensitiveCompare(workspace) != .orderedSame {
            return "\(workspace) · \(hostLabel)"
        }
        return workspace
    }

    public var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitSpacing.md) {
                    if let err = errorMessage, !err.isEmpty {
                        HStack(spacing: OrbitSpacing.sm) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.danger)
                                .accessibilityHidden(true)
                            Text(err)
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.danger)
                                .lineLimit(3)
                            Spacer(minLength: OrbitSpacing.xs)
                            Button {
                                OrbitHaptics.trigger(.selection)
                                startRefreshTask()
                            } label: {
                                Text(OrbitL10n.tr("Refresh"))
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(palette.primary)
                                    .padding(.horizontal, OrbitSpacing.xs)
                                    .orbitHitTarget()
                            }
                            .buttonStyle(.plain)
                            .disabled(isLoading)
                            .accessibilityLabel(OrbitL10n.tr("Refresh dev scripts"))
                        }
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, OrbitSpacing.xs)
                        .background(
                            palette.danger.opacity(palette.isDark ? 0.16 : 0.10),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                    }

                    if isLoading && scripts.isEmpty {
                        VStack(spacing: OrbitSpacing.sm) {
                            OrbitSpinnerRingView(color: palette.fgSecondary, size: 18)
                            Text(OrbitL10n.tr("Loading dev scripts…"))
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .padding(OrbitSpacing.xl)
                        .frame(maxWidth: .infinity)
                        .orbitGroupedInsetCard(cornerRadius: 14)
                        .accessibilityElement(children: .combine)
                    } else if scripts.isEmpty && hasConfirmedList && errorMessage == nil {
                        emptyStateCard
                    }

                    if !scripts.isEmpty {
                        LazyVStack(spacing: OrbitSpacing.sm) {
                            ForEach(scripts, id: \.name) { script in
                                scriptCard(script)
                            }
                        }
                    }
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, OrbitSpacing.md)
            }
            .orbitSoftScrollEdgeEffect()
            .refreshable {
                OrbitHaptics.trigger(.selection)
                refreshTask?.cancel()
                refreshTask = nil
                await refreshScripts()
            }
            .background(palette.groupedCanvas.ignoresSafeArea())
            .navigationTitle(OrbitL10n.tr("Dev Scripts"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text(OrbitL10n.tr("Dev Scripts"))
                            .font(OrbitTypography.subhead(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        Text(headerSubtitle)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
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
            .task(id: scriptsLoadTaskKey) {
                cancelInFlightTasks()
                confirmedScripts = nil
                hasConfirmedList = false
                clearPendingToggle()
                await refreshScripts()
            }
            .onChange(of: scriptSnapshot) { _, snapshot in
                if hasConfirmedList, let snapshot {
                    confirmedScripts = snapshot
                }
                if let snapshot {
                    reconcilePendingToggle(with: snapshot)
                }
            }
            .onDisappear {
                refreshGeneration &+= 1
                cancelInFlightTasks()
                clearPendingToggle()
                isLoading = false
            }
        }
    }

    @ViewBuilder
    private var emptyStateCard: some View {
        if #available(iOS 17.0, *) {
            ContentUnavailableView {
                Label(OrbitL10n.tr("No Dev Scripts"), systemImage: "terminal")
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
            } description: {
                VStack(spacing: 4) {
                    Text(OrbitL10n.tr("No dev scripts configured for this workspace."))
                    Text(OrbitL10n.tr("Pull down to refresh workspace scripts."))
                        .foregroundStyle(palette.fgMuted)
                }
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgSecondary)
            }
            .padding(.vertical, OrbitSpacing.md)
            .frame(maxWidth: .infinity)
            .orbitGroupedInsetCard(cornerRadius: 14)
        } else {
            VStack(spacing: OrbitSpacing.sm) {
                Image(systemName: "terminal")
                    .font(OrbitTypography.title)
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)
                Text(OrbitL10n.tr("No dev scripts configured for this workspace."))
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgSecondary)
                    .multilineTextAlignment(.center)
                Text(OrbitL10n.tr("Pull down to refresh workspace scripts."))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .multilineTextAlignment(.center)
            }
            .padding(OrbitSpacing.xl)
            .frame(maxWidth: .infinity)
            .orbitGroupedInsetCard(cornerRadius: 14)
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: - Script Row Card

    private func scriptCard(_ script: FfiWorkspaceScriptInfo) -> some View {
        let dotColor: Color = {
            switch script.status {
            case .running: return palette.direct
            case .failed: return palette.danger
            case .stopped: return palette.fgMuted
            }
        }()

        let statusTextColor: Color = {
            switch script.status {
            case .running: return palette.direct
            case .failed: return palette.danger
            case .stopped: return palette.fgSecondary
            }
        }()

        let statusText: String = {
            switch script.status {
            case .running: return OrbitL10n.tr("Running")
            case .failed: return OrbitL10n.tr("Failed")
            case .stopped: return OrbitL10n.tr("Stopped")
            }
        }()

        let kindLabel: String = {
            switch script.kind {
            case .service: return OrbitL10n.tr("Service")
            case .command: return OrbitL10n.tr("Command")
            }
        }()

        let isBusy = busyScriptName == script.name
        let hasError = !(script.lastError?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let proxyUrlString = script.proxyUrl?.trimmingCharacters(in: .whitespacesAndNewlines)
        let proxyUrl: URL? = {
            guard script.status == .running, let urlStr = proxyUrlString, !urlStr.isEmpty else { return nil }
            return URL(string: urlStr)
        }()
        let showsProxyBar = proxyUrl != nil
        let summaryText = Self.formatStatusSummary(script, hidesProxyUrl: showsProxyBar)

        let actionAccessibilityLabel: String = {
            if isBusy {
                return OrbitL10n.fmt("Waiting for %@", script.name)
            }
            return script.status == .running
                ? OrbitL10n.fmt("Stop %@", script.name)
                : OrbitL10n.fmt("Start %@", script.name)
        }()

        return VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
            HStack(alignment: .top, spacing: OrbitSpacing.md) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 9, height: 9)
                    .padding(.top, 5)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(script.name)
                        .font(OrbitTypography.rowTitle(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)

                    HStack(spacing: 6) {
                        Text(statusText)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(statusTextColor)
                            .lineLimit(1)

                        Text(kindLabel)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(palette.subtleFill, in: Capsule())
                    }

                    Text(summaryText)
                        .font(OrbitTypography.code(.regular))
                        .monospacedDigit()
                        .foregroundStyle(hasError ? palette.danger : palette.fgMuted)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)

                Button {
                    startToggleTask(for: script)
                } label: {
                    Group {
                        if isBusy {
                            HStack(spacing: OrbitSpacing.xs) {
                                OrbitSpinnerRingView(
                                    color: script.status == .running ? palette.danger : palette.onPrimary,
                                    size: 12
                                )
                                Text(OrbitL10n.tr("Waiting…"))
                                    .font(OrbitTypography.meta(.semibold))
                                    .lineLimit(1)
                            }
                        } else {
                            Text(script.status == .running ? OrbitL10n.tr("Stop") : OrbitL10n.tr("Start"))
                                .font(OrbitTypography.meta(.semibold))
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(script.status == .running ? palette.danger : palette.onPrimary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .frame(minWidth: 64, minHeight: 32)
                    .background(
                        script.status == .running
                            ? palette.danger.opacity(palette.isDark ? 0.20 : 0.14)
                            : palette.primary,
                        in: Capsule()
                    )
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(busyScriptName != nil)
                .accessibilityLabel(actionAccessibilityLabel)
            }

            // Optional Port / Proxy Endpoint Quick Action Bar
            if let urlStr = proxyUrlString, let url = proxyUrl {
                OrbitHairline()
                HStack(spacing: OrbitSpacing.sm) {
                    if let port = script.port, port > 0 {
                        Text(":\(port)")
                            .font(OrbitTypography.code(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(palette.direct)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                palette.direct.opacity(palette.isDark ? 0.18 : 0.12),
                                in: Capsule()
                            )
                    }
                    Text(urlStr)
                        .font(OrbitTypography.code(.regular))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button {
                        OrbitHaptics.trigger(.selection)
                        OrbitExternalLinkRouter.open(url)
                    } label: {
                        HStack(spacing: 3) {
                            Text(OrbitL10n.tr("Open"))
                                .font(OrbitTypography.meta(.semibold))
                            Image(systemName: "arrow.up.right")
                                .font(OrbitTypography.iconMicro)
                                .accessibilityHidden(true)
                        }
                        .foregroundStyle(palette.accentSky)
                        .padding(.horizontal, OrbitSpacing.xs)
                        .orbitHitTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.fmt("Open %@ endpoint", script.name))
                    .contextMenu {
                        Button {
                            OrbitExternalLinkRouter.open(url, mode: .externalBrowser)
                        } label: {
                            Label(OrbitL10n.tr("Open in Browser"), systemImage: "safari")
                        }
                        Button {
                            UIPasteboard.general.string = urlStr
                            OrbitHaptics.trigger(.selection)
                            store.showToast(OrbitL10n.tr("Link copied"))
                        } label: {
                            Label(OrbitL10n.tr("Copy Link"), systemImage: "doc.on.doc")
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 14)
    }

    // MARK: - Task Lifecycle Helpers

    private func startRefreshTask() {
        refreshTask?.cancel()
        refreshTask = Task {
            await refreshScripts()
        }
    }

    private func startToggleTask(for script: FfiWorkspaceScriptInfo) {
        toggleTask?.cancel()
        toggleTimeoutTask?.cancel()
        toggleTimeoutTask = nil
        toggleTask = Task {
            await toggleScript(script)
        }
    }

    private func cancelInFlightTasks() {
        refreshTask?.cancel()
        refreshTask = nil
        toggleTask?.cancel()
        toggleTask = nil
        toggleTimeoutTask?.cancel()
        toggleTimeoutTask = nil
    }

    private func clearPendingToggle() {
        pendingToggle = nil
        toggleRequestId = nil
        busyScriptName = nil
    }

    @discardableResult
    private func reconcilePendingToggle(with snapshot: [FfiWorkspaceScriptInfo]) -> Bool {
        guard let pending = pendingToggle,
              pending.requestId == toggleRequestId,
              effectiveHostId == pending.hostId,
              workspaceId == pending.workspaceId else {
            return false
        }
        guard let updated = snapshot.first(where: { $0.name == pending.previousScript.name }),
              updated != pending.previousScript else {
            return false
        }
        if updated.status == pending.expectedStatus {
            toggleTimeoutTask?.cancel()
            toggleTimeoutTask = nil
            clearPendingToggle()
            OrbitHaptics.trigger(pending.stopping ? .action : .success)
            store.showToast(
                pending.stopping
                    ? OrbitL10n.fmt("Stopped %@", pending.previousScript.name)
                    : OrbitL10n.fmt("Started %@", pending.previousScript.name)
            )
            return true
        }
        if updated.status == .failed {
            toggleTimeoutTask?.cancel()
            toggleTimeoutTask = nil
            clearPendingToggle()
            errorMessage = updated.lastError ?? OrbitL10n.fmt("Script failed: %@", pending.previousScript.name)
            OrbitHaptics.trigger(.warning)
            return true
        }
        return false
    }

    // MARK: - Scoped RPC Actions (H-45, H-47)

    private func refreshScripts() async {
        refreshGeneration &+= 1
        let expectedGen = refreshGeneration
        guard let scope = store.captureHostScope(hostId: effectiveHostId) else {
            isLoading = false
            errorMessage = OrbitL10n.tr("No host connected")
            return
        }
        let targetWorkspace = workspaceId
        isLoading = true
        errorMessage = nil
        defer {
            if expectedGen == refreshGeneration {
                isLoading = false
            }
        }

        let outcome = await store.fetchWorkspaceScriptsConfirmed(
            hostId: scope.hostId,
            workspaceId: targetWorkspace
        )
        guard !Task.isCancelled, expectedGen == refreshGeneration, store.isScopeCurrent(scope),
              effectiveHostId == scope.hostId else { return }

        switch outcome {
        case .stale: return
        case let .failure(error):
            errorMessage = error
        case let .success(fetched):
            confirmedScripts = fetched
            hasConfirmedList = true
            reconcilePendingToggle(with: fetched)
        }
    }

    private func toggleScript(_ script: FfiWorkspaceScriptInfo) async {
        guard busyScriptName == nil, let scope = store.captureHostScope(hostId: effectiveHostId) else { return }
        let targetWorkspace = workspaceId
        let stopping = (script.status == .running)
        let requestId = UUID()
        toggleRequestId = requestId
        busyScriptName = script.name
        errorMessage = nil

        func isCurrent() -> Bool {
            !Task.isCancelled && toggleRequestId == requestId && store.isScopeCurrent(scope)
                && effectiveHostId == scope.hostId
        }

        let outcome = stopping
            ? await store.stopWorkspaceScript(hostId: scope.hostId, workspaceId: targetWorkspace, scriptName: script.name)
            : await store.startWorkspaceScript(hostId: scope.hostId, workspaceId: targetWorkspace, scriptName: script.name)

        guard isCurrent() else {
            if toggleRequestId == requestId {
                clearPendingToggle()
            }
            return
        }
        switch outcome {
        case .stale:
            clearPendingToggle()
            return
        case let .failure(error):
            clearPendingToggle()
            errorMessage = error
            OrbitHaptics.trigger(.warning)
            return
        case .success:
            break
        }

        let pending = PendingScriptToggle(
            requestId: requestId,
            hostId: scope.hostId,
            workspaceId: targetWorkspace,
            previousScript: script,
            stopping: stopping
        )
        pendingToggle = pending

        // Resolve immediately if a live snapshot already arrived while the RPC completed.
        if reconcilePendingToggle(with: scripts) {
            return
        }

        // Wait reactively for `scriptSnapshot` updates with bounded fallback re-polls at 1.5s, 3.0s, and 4.5s.
        toggleTimeoutTask?.cancel()
        toggleTimeoutTask = Task {
            for _ in 0..<3 {
                do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
                guard !Task.isCancelled,
                      pendingToggle?.requestId == requestId,
                      store.isScopeCurrent(scope),
                      effectiveHostId == scope.hostId else { return }

                let refetch = await store.fetchWorkspaceScriptsConfirmed(
                    hostId: scope.hostId,
                    workspaceId: targetWorkspace
                )
                guard !Task.isCancelled,
                      pendingToggle?.requestId == requestId,
                      store.isScopeCurrent(scope),
                      effectiveHostId == scope.hostId else { return }

                if case let .success(fetched) = refetch {
                    confirmedScripts = fetched
                    hasConfirmedList = true
                    if reconcilePendingToggle(with: fetched) {
                        return
                    }
                }
            }

            guard !Task.isCancelled,
                  pendingToggle?.requestId == requestId,
                  store.isScopeCurrent(scope),
                  effectiveHostId == scope.hostId else { return }

            clearPendingToggle()
            errorMessage = OrbitL10n.fmt("Waiting for %@ to report its new status.", script.name)
        }
    }

    private static func formatStatusSummary(_ script: FfiWorkspaceScriptInfo, hidesProxyUrl: Bool = false) -> String {
        if let err = script.lastError?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty {
            return err
        }
        if !hidesProxyUrl, let url = script.proxyUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty {
            return url
        }
        if !hidesProxyUrl, let port = script.port, port > 0 {
            return ":\(port) · \(script.command)"
        }
        return script.command
    }
}
