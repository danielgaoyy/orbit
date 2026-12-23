import AppKit
import Foundation
import SwiftUI

// MARK: - Shared One-Click CLI Setup Card (Welcome Sheet + Launchpad 0-CLI Inline Card)

struct OrbitWireCliInstallJob: Decodable, Equatable, Identifiable, Sendable {
    var id: String { harness_id }
    let job_id: String
    let harness_id: String
    let display_name: String
    let stage: String
    let progress_pct: UInt8?
    let stage_detail: String?
    let installed_version: String?
    let executable_path: String?
    let user_bin_link: String?
    let error: String?

    var isActive: Bool {
        stage != "completed" && stage != "failed" && stage != "cancelled"
    }
}

private let orbitFeaturedMacHarnessIds: [String] = [
    "claude_code",
    "codex",
    "antigravity",
    "opencode",
    "pi",
    "gemini_cli",
    "acp:hermes",
]

struct OrbitMacCliSetupListView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    let palette: OrbitPalette

    @State private var harnesses: [WireCliHarnessStatus] = []
    @State private var isLoading: Bool = false
    @State private var showMore: Bool = false
    @State private var startingHarnessIds: Set<String> = []
    @State private var copiedHintId: String?
    @State private var actionError: String?

    private var activeDetail: FfiHostDetail? {
        guard let hostId else { return nil }
        return store.fleet.detail(forHostId: hostId)
    }

    private var activeInstallJobs: [String: OrbitWireCliInstallJob] {
        guard let raw = activeDetail?.cliInstallJobsJson,
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([OrbitWireCliInstallJob].self, from: data) else {
            return [:]
        }
        return Dictionary(uniqueKeysWithValues: decoded.map { ($0.harness_id, $0) })
    }

    private var sortedHarnesses: [WireCliHarnessStatus] {
        harnesses.sorted { a, b in
            let ta = a.installed ? 0 : ((a.can_install ?? false) ? 1 : 2)
            let tb = b.installed ? 0 : ((b.can_install ?? false) ? 1 : 2)
            if ta != tb { return ta < tb }
            let ra = orbitFeaturedMacHarnessIds.firstIndex(of: a.harness_id) ?? 100
            let rb = orbitFeaturedMacHarnessIds.firstIndex(of: b.harness_id) ?? 100
            if ra != rb { return ra < rb }
            return a.display_name.localizedCaseInsensitiveCompare(b.display_name) == .orderedAscending
        }
    }

    private var primaryRows: [WireCliHarnessStatus] {
        sortedHarnesses.filter { item in
            item.installed
                || orbitFeaturedMacHarnessIds.contains(item.harness_id)
                || (activeInstallJobs[item.harness_id]?.isActive == true)
        }
    }

    private var extraRows: [WireCliHarnessStatus] {
        let primaryIds = Set(primaryRows.map(\.harness_id))
        return sortedHarnesses.filter { !primaryIds.contains($0.harness_id) }
    }

    var body: some View {
        let visible = showMore ? (primaryRows + extraRows) : primaryRows

        VStack(alignment: .leading, spacing: 10) {
            if let actionError {
                Text(actionError)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.danger)
            }

            VStack(spacing: 0) {
                if isLoading && visible.isEmpty {
                    HStack(spacing: 8) {
                        OrbitMacActivitySpinner(.inline)
                        Text(OrbitL10n.tr("Scanning CLI harnesses…"))
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
                } else if visible.isEmpty {
                    Text(OrbitL10n.tr("Install Claude Code, Codex, OpenCode, or Pi to start coding."))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 18)
                } else {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { idx, row in
                        if idx > 0 {
                            OrbitMacHairline()
                                .padding(.leading, 44)
                        }
                        harnessRowView(row)
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(palette.isDark ? Color.white.opacity(0.045) : Color.black.opacity(0.028))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06), lineWidth: 0.5)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            HStack {
                if !extraRows.isEmpty {
                    Button(showMore ? OrbitL10n.tr("Show fewer CLIs") : OrbitL10n.fmt("Show more CLIs (%d)", extraRows.count)) {
                        showMore.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                }
                Spacer()
                Button {
                    Task { @MainActor in await reloadHarnesses(forceRefresh: true) }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10.5))
                        Text(OrbitL10n.tr("Re-check"))
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
                .disabled(isLoading)
            }
        }
        .task(id: hostId ?? "local") {
            await reloadHarnesses(forceRefresh: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { @MainActor in await reloadHarnesses(forceRefresh: true) }
        }
        .onChange(of: activeDetail?.cliInstallJobsJson) { _, _ in
            if activeInstallJobs.values.contains(where: { $0.stage == "completed" }) {
                Task { @MainActor in await reloadHarnesses(forceRefresh: false) }
            }
        }
    }

    @ViewBuilder
    private func harnessRowView(_ row: WireCliHarnessStatus) -> some View {
        let job = activeInstallJobs[row.harness_id]
        let isInstalling = startingHarnessIds.contains(row.harness_id) || (job?.isActive == true)
        let provider = row.provider.flatMap(OrbitMacModalFormat.parseProviderKind) ?? .acp
        let auth = (row.auth_status ?? "unknown").lowercased()

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 11) {
                OrbitProviderIcon(provider: provider, size: 17)
                    .frame(width: 20, height: 20)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(row.display_name)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        if row.installed, let ver = row.installed_version, !ver.isEmpty {
                            Text("v\(ver.replacingOccurrences(of: "^v", with: "", options: .regularExpression))")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                        }
                    }
                    if isInstalling, let detail = job?.stage_detail, !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                    } else if job?.stage == "failed", let err = job?.error, !err.isEmpty {
                        Text(err)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.danger)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if isInstalling {
                    HStack(spacing: 6) {
                        OrbitMacActivitySpinner(.inline)
                        if let pct = job?.progress_pct {
                            Text("\(pct)%")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                        }
                        if let jobId = job?.job_id, let hostId {
                            Button {
                                Task { @MainActor in await cancelInstall(hostId: hostId, jobId: jobId) }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else if row.installed {
                    if auth == "authenticated" {
                        statusPill(OrbitL10n.tr("Ready"), color: palette.direct)
                    } else if auth == "unauthenticated" {
                        if let loginHint = row.login_hint, !loginHint.isEmpty {
                            copyButton(id: "login:\(row.harness_id)", title: OrbitL10n.tr("Copy Login"), text: loginHint)
                        } else {
                            statusPill(OrbitL10n.tr("Login Required"), color: palette.warning)
                        }
                    } else {
                        statusPill(OrbitL10n.tr("Installed"), color: palette.fgSecondary)
                    }
                } else if let hostId, (row.can_install ?? false) {
                    Button {
                        Task { @MainActor in await installHarness(hostId: hostId, harnessId: row.harness_id) }
                    } label: {
                        Text(OrbitL10n.tr("Install"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(palette.onPrimary)
                            .padding(.horizontal, 11)
                            .frame(height: 24)
                            .background(palette.primary, in: Capsule())
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                } else if let hint = row.install_hint, !hint.isEmpty {
                    copyButton(id: "install:\(row.harness_id)", title: OrbitL10n.tr("Copy Cmd"), text: hint)
                } else {
                    statusPill(OrbitL10n.tr("Not Installed"), color: palette.fgFaint)
                }
            }
            if isInstalling, let pct = job?.progress_pct {
                ProgressView(value: Double(pct), total: 100)
                    .progressViewStyle(.linear)
                    .controlSize(.mini)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private func statusPill(_ label: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(color)
        }
    }

    private func copyButton(id: String, title: String, text: String) -> some View {
        let isCopied = copiedHintId == id
        return Button {
            OrbitMacModalFormat.copyToPasteboard(text)
            copiedHintId = id
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if copiedHintId == id { copiedHintId = nil }
            }
        } label: {
            Text(isCopied ? OrbitL10n.tr("Copied") : title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isCopied ? palette.direct : palette.fgSecondary)
                .padding(.horizontal, 9)
                .frame(height: 22)
                .background(palette.subtleFill, in: Capsule())
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
    }

    private func reloadHarnesses(forceRefresh: Bool) async {
        guard let core = store.session?.core else { return }
        isLoading = true
        defer { isLoading = false }
        if let hostId {
            if forceRefresh {
                _ = await OrbitCoreExecutor.shared.run(lane: .utility) {
                    try? core.refreshHostCapabilitiesJson(hostId: hostId, force: true)
                }
            }
            if let raw = await OrbitCoreExecutor.shared.run(lane: .utility, {
                try? core.listCliHarnessesJson(hostId: hostId, includeAcp: false)
            }),
               let data = raw.data(using: .utf8),
               let decoded = try? JSONDecoder().decode([WireCliHarnessStatus].self, from: data) {
                harnesses = decoded
                actionError = nil
                return
            }
        }
        // Fallback while local daemon is still booting
        if let desktop = store.session?.desktop,
           let raw = await OrbitCoreExecutor.shared.run(lane: .utility, {
               try? desktop.probeLocalProviderReadinessJson()
           }),
           let data = raw.data(using: .utf8),
           let rows = try? JSONDecoder().decode([OrbitLocalReadinessRowFallback].self, from: data) {
            harnesses = rows.map {
                WireCliHarnessStatus(
                    harness_id: $0.kind,
                    provider: $0.kind,
                    acp_agent_id: nil,
                    display_name: $0.display_name,
                    binary_name: $0.kind,
                    installed: $0.installed,
                    executable_path: $0.executable_path,
                    installed_version: nil,
                    update_method: nil,
                    can_update: false,
                    update_command_preview: nil,
                    install_hint: $0.install_hint,
                    auth_status: $0.auth_status,
                    can_guided_login: false,
                    login_hint: $0.login_hint,
                    can_install: false,
                    install_method: nil,
                    install_preview: nil,
                    managed_by_orbit: false,
                    can_uninstall: false
                )
            }
        }
    }

    private func installHarness(hostId: String, harnessId: String) async {
        guard let core = store.session?.core else { return }
        startingHarnessIds.insert(harnessId)
        actionError = nil
        defer { startingHarnessIds.remove(harnessId) }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.installCliHarnessJson(
                    hostId: hostId,
                    harnessId: harnessId,
                    exposeInLocalBin: true
                )
            }
            await store.fleet.refreshHostDetail(hostId: hostId, core: core)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func cancelInstall(hostId: String, jobId: String) async {
        guard let core = store.session?.core else { return }
        _ = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            try? core.cancelCliHarnessInstall(hostId: hostId, jobId: jobId)
        }
    }
}

private struct OrbitLocalReadinessRowFallback: Decodable {
    let kind: String
    let display_name: String
    let installed: Bool
    let executable_path: String?
    let auth_status: String
    let install_hint: String
    let login_hint: String
}

/// Inline Launchpad 0-CLI Install Card shown on macOS whenever the active online host has 0 CLIs.
struct OrbitMacZeroCliInstallCard: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let palette: OrbitPalette

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("Install a coding agent CLI to start"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(OrbitL10n.tr("One-click install into your user folder (also available in your terminal via ~/.local/bin)."))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
            }
            OrbitMacCliSetupListView(store: store, hostId: hostId, palette: palette)
        }
        .padding(18)
        .frame(maxWidth: 500)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }
}

// MARK: - Minimalist 1-Step Native macOS Welcome Sheet

public struct OrbitMacOnboardingSheet: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isRetryingLocal: Bool = false

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.preferences = preferences
        self.onDismiss = onDismiss
    }

    private var localHost: FfiHostCard? {
        store.fleet.hosts.first(where: { $0.isLocal })
    }

    private var activeHost: FfiHostCard? {
        if let sel = store.fleet.selectedHostId,
           let found = store.fleet.hosts.first(where: { $0.hostId == sel }) {
            return found
        }
        return localHost ?? store.fleet.hosts.first
    }

    private var isLocalOnline: Bool {
        guard let localHost else { return false }
        return localHost.connectionState == .onlineDirect || localHost.connectionState == .onlineRelay
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let bootstrap = store.fleet.localBootstrap
        let stage = bootstrap?.stage ?? "idle"
        let failed = !isLocalOnline && stage == "failed"
        let optedOut = !isLocalOnline && (bootstrap?.optedOut ?? false)

        VStack(spacing: 0) {
            VStack(spacing: 12) {
                HStack {
                    Spacer()
                    OrbitMacGhostActionButton(cornerRadius: 12, horizontalPadding: 0, minSize: CGSize(width: 24, height: 24)) {
                        finishOnboarding()
                    } label: { isHovered in
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgMuted)
                    }
                    .help(OrbitL10n.tr("Skip Setup"))
                }

                if let appIcon = NSApp?.applicationIconImage {
                    Image(nsImage: appIcon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 48, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                VStack(spacing: 4) {
                    Text(OrbitL10n.tr("Welcome to Orbit"))
                        .font(.system(size: 19, weight: .semibold))
                        .tracking(-0.3)
                        .foregroundStyle(palette.fgPrimary)
                    Text(OrbitL10n.tr("Your local engine connects automatically. Install or sign in to a coding CLI to start."))
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.fgMuted)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                }

                // Quiet local engine status capsule
                HStack(spacing: 8) {
                    if isLocalOnline {
                        Circle().fill(palette.direct).frame(width: 7, height: 7)
                        Text(OrbitL10n.tr("This Mac · Connected"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                    } else if failed || optedOut {
                        Image(systemName: "laptopcomputer")
                            .font(.system(size: 12))
                            .foregroundStyle(failed ? palette.danger : palette.fgMuted)
                        Text(failed ? OrbitL10n.tr("Couldn't start local Orbit engine") : OrbitL10n.tr("This Mac is disconnected"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer(minLength: 4)
                        Button(optedOut ? OrbitL10n.tr("Connect This Mac") : OrbitL10n.tr("Retry")) {
                            retryLocal()
                        }
                        .controlSize(.mini)
                        .disabled(isRetryingLocal)
                    } else {
                        OrbitMacActivitySpinner(.inline)
                        Text(OrbitL10n.tr("Starting local Orbit engine…"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .padding(.horizontal, 24)
            .padding(.top, 14)
            .padding(.bottom, 12)

            OrbitMacHairline()

            ScrollView {
                OrbitMacCliSetupListView(
                    store: store,
                    hostId: activeHost?.hostId,
                    palette: palette
                )
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
            }
            .orbitGlassScrollEdgeEffect(.vertical)

            OrbitMacHairline()

            HStack(spacing: 10) {
                Button(OrbitL10n.tr("Skip")) {
                    finishOnboarding()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.fgMuted)

                Spacer()

                Button {
                    finishOnboarding()
                    store.startNewSessionDraft(hostId: activeHost?.hostId)
                } label: {
                    HStack(spacing: 5) {
                        Text(OrbitL10n.tr("Start Coding"))
                            .font(.system(size: 12.5, weight: .semibold))
                        Image(systemName: "arrow.right")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(palette.onPrimary)
                    .padding(.horizontal, 16)
                    .frame(height: 30)
                    .background(Capsule().fill(palette.primary))
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
        .frame(width: 520, height: 490)
        .background(palette.canvas)
        .environment(\.orbitPalette, palette)
        .orbitSheetBackdropDismissDisabled(true)
    }

    private func retryLocal() {
        guard let desktop = store.session?.desktop else { return }
        isRetryingLocal = true
        Task { @MainActor in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                try? desktop.ensureLocalDaemonReady(forceRetry: true)
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
            isRetryingLocal = false
        }
    }

    private func finishOnboarding() {
        preferences.hasCompletedOnboarding = true
        onDismiss()
    }
}
