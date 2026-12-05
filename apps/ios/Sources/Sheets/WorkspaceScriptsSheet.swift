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

    private var scripts: [FfiWorkspaceScriptInfo] {
        confirmedScripts ?? scriptSnapshot ?? []
    }

    private var scriptSnapshot: [FfiWorkspaceScriptInfo]? {
        guard let hostId = effectiveHostId else { return nil }
        return store.hostDetailsByHostId[hostId]?.workspaceScripts?[workspaceId]
    }

    private var resolvedWorkspaceTitle: String {
        let trimmed = workspaceTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if let hid = effectiveHostId,
           let ws = store.hostDetailsByHostId[hid]?.workspaces.first(where: { $0.workspaceId == workspaceId }),
           !ws.title.isEmpty {
            return ws.title
        }
        return workspaceId
    }

    public var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitSpacing.md) {
                    if let err = errorMessage, !err.isEmpty {
                        HStack(spacing: OrbitSpacing.sm) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(palette.danger)
                            Text(err)
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.danger)
                                .lineLimit(3)
                            Spacer()
                            Button(OrbitL10n.tr("Refresh")) {
                                Task { await refreshScripts() }
                            }
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.primary)
                            .buttonStyle(.plain)
                            .disabled(isLoading)
                        }
                        .padding(OrbitSpacing.md)
                        .background(palette.danger.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    if isLoading || (scripts.isEmpty && hasConfirmedList && errorMessage == nil) {
                        VStack(spacing: OrbitSpacing.sm) {
                            if isLoading {
                                OrbitSpinnerRingView(color: palette.fgSecondary, size: 18)
                                Text(OrbitL10n.tr("Loading dev scripts…"))
                                    .font(OrbitTypography.subhead(.regular))
                                    .foregroundStyle(palette.fgMuted)
                            } else if errorMessage == nil {
                                Image(systemName: "terminal")
                                    .font(.system(size: 26, weight: .medium))
                                    .foregroundStyle(palette.fgMuted)
                                Text(OrbitL10n.tr("No dev scripts configured for this workspace."))
                                    .font(OrbitTypography.subhead(.regular))
                                    .foregroundStyle(palette.fgSecondary)
                                    .multilineTextAlignment(.center)
                                Text(OrbitL10n.tr("Pull down to refresh workspace scripts."))
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                            }
                        }
                        .padding(OrbitSpacing.xl)
                        .frame(maxWidth: .infinity)
                        .orbitGroupedInsetCard(cornerRadius: 14)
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
            .refreshable {
                OrbitHaptics.trigger(.selection)
                await refreshScripts()
            }
            .background(palette.groupedCanvas.ignoresSafeArea())
            .navigationTitle(OrbitL10n.tr("Dev Scripts"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Text(resolvedWorkspaceTitle)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Done")) {
                        dismiss()
                    }
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.primary)
                }
            }
            .task(id: "\(effectiveHostId ?? "")::\(workspaceId)::\(store.hostSelectionEpoch)") {
                confirmedScripts = nil
                hasConfirmedList = false
                toggleRequestId = nil
                busyScriptName = nil
                await refreshScripts()
            }
            .onChange(of: scriptSnapshot) { snapshot in
                if hasConfirmedList, let snapshot {
                    confirmedScripts = snapshot
                }
            }
            .onDisappear {
                refreshGeneration &+= 1
                toggleRequestId = nil
                busyScriptName = nil
                isLoading = false
            }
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
        let summaryText = Self.formatStatusSummary(script)
        let proxyUrlString = script.proxyUrl?.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
            HStack(spacing: OrbitSpacing.md) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 9, height: 9)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(script.name)
                            .font(OrbitTypography.rowTitle(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Text(statusText)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(dotColor)
                            .lineLimit(1)

                        Text(kindLabel)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(palette.subtleFill, in: Capsule())
                    }

                    Text(summaryText)
                        .font(OrbitTypography.code(.regular))
                        .foregroundStyle(hasError ? palette.danger : palette.fgMuted)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    Task { await toggleScript(script) }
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
                            }
                        } else {
                            Text(script.status == .running ? OrbitL10n.tr("Stop") : OrbitL10n.tr("Start"))
                                .font(OrbitTypography.meta(.semibold))
                        }
                    }
                    .foregroundStyle(script.status == .running ? palette.danger : palette.onPrimary)
                    .padding(.horizontal, 14)
                    .frame(minWidth: 64, minHeight: 32)
                    .background(
                        script.status == .running ? palette.danger.opacity(0.14) : palette.primary,
                        in: Capsule()
                    )
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(busyScriptName != nil)
            }

            // Optional Port / Proxy Endpoint Quick Action Bar
            if script.status == .running, let urlStr = proxyUrlString, let url = URL(string: urlStr) {
                OrbitHairline()
                HStack(spacing: OrbitSpacing.sm) {
                    if let port = script.port, port > 0 {
                        Text(":\(port)")
                            .font(OrbitTypography.code(.semibold))
                            .foregroundStyle(palette.direct)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.direct.opacity(0.12), in: Capsule())
                    }
                    Text(urlStr)
                        .font(OrbitTypography.code(.regular))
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
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(palette.accentSky)
                    }
                    .buttonStyle(.plain)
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
                .padding(.top, 2)
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 14)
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
        defer {
            if toggleRequestId == requestId {
                toggleRequestId = nil
                busyScriptName = nil
            }
        }

        func isCurrent() -> Bool {
            !Task.isCancelled && toggleRequestId == requestId && store.isScopeCurrent(scope)
                && effectiveHostId == scope.hostId
        }

        let outcome = stopping
            ? await store.stopWorkspaceScript(hostId: scope.hostId, workspaceId: targetWorkspace, scriptName: script.name)
            : await store.startWorkspaceScript(hostId: scope.hostId, workspaceId: targetWorkspace, scriptName: script.name)

        guard isCurrent() else { return }
        switch outcome {
        case .stale: return
        case let .failure(error):
            errorMessage = error
            OrbitHaptics.trigger(.warning)
            return
        case .success:
            break
        }

        let expectedStatus: FfiWorkspaceScriptStatus = stopping ? .stopped : .running
        for _ in 0..<30 {
            if let updated = scripts.first(where: { $0.name == script.name }), updated != script {
                if updated.status == expectedStatus {
                    OrbitHaptics.trigger(stopping ? .action : .success)
                    store.showToast(stopping ? OrbitL10n.fmt("Stopped %@", script.name) : OrbitL10n.fmt("Started %@", script.name))
                    return
                }
                if updated.status == .failed {
                    errorMessage = updated.lastError ?? OrbitL10n.fmt("Script failed: %@", script.name)
                    OrbitHaptics.trigger(.warning)
                    return
                }
            }
            do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
            guard isCurrent() else { return }
        }
        errorMessage = OrbitL10n.fmt("Waiting for %@ to report its new status.", script.name)
    }

    private static func formatStatusSummary(_ script: FfiWorkspaceScriptInfo) -> String {
        if let err = script.lastError?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty {
            return err
        }
        if let url = script.proxyUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty {
            return url
        }
        if let port = script.port, port > 0 {
            return ":\(port) · \(script.command)"
        }
        return script.command
    }
}
