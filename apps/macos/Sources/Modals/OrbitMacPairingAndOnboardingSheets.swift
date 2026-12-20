import AppKit
import Foundation
import SwiftUI

// MARK: - 1. Reusable Pairing QR Card & Native Pairing QR Sheet

public struct OrbitMacPairingQrCard: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    var qrSize: CGFloat = 200

    @Environment(\.orbitPalette) private var palette
    @State private var pairingUri: String?
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?
    @State private var copiedFeedback: Bool = false
    @State private var copiedResetTask: Task<Void, Never>?

    public init(store: OrbitMacAppStore, hostId: String, qrSize: CGFloat = 200) {
        self.store = store
        self.hostId = hostId
        self.qrSize = qrSize
    }

    public var body: some View {
        VStack(spacing: 14) {
            if isLoading && pairingUri == nil {
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.regular)
                    Text(OrbitL10n.tr("Generating zero-knowledge pairing code…"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(width: qrSize + 28, height: qrSize + 28)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if let errorMessage {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 22))
                        .foregroundStyle(palette.warning)
                    Text(errorMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                    OrbitMacPillButton(
                        title: OrbitL10n.tr("Retry"),
                        systemImage: "arrow.clockwise"
                    ) {
                        Task { @MainActor in await loadPairingUri() }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if let pairingUri {
                OrbitQRCodeView(payload: pairingUri, size: qrSize, correctionLevel: "M", quietZone: 14, cornerRadius: 14)
                    .shadow(color: Color.black.opacity(palette.isDark ? 0.28 : 0.08), radius: 12, x: 0, y: 4)

                HStack(spacing: 8) {
                    Text(pairingUri)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    OrbitMacPillButton(
                        title: copiedFeedback ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy URI"),
                        systemImage: copiedFeedback ? "checkmark" : "doc.on.doc",
                        tint: copiedFeedback ? palette.direct : nil
                    ) {
                        OrbitMacModalFormat.copyToPasteboard(pairingUri)
                        copiedFeedback = true
                        store.showToast(OrbitL10n.tr("Copied pairing URI"), style: .success)
                        copiedResetTask?.cancel()
                        copiedResetTask = Task { @MainActor in
                            do {
                                try await Task.sleep(nanoseconds: 1_800_000_000)
                            } catch {
                                return
                            }
                            guard !Task.isCancelled else { return }
                            copiedFeedback = false
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )

                HStack(spacing: 6) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.direct)
                    Text(OrbitL10n.tr("End-to-end encrypted with Noise_NKpsk0 — relay never sees plaintext."))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                }
            }
        }
        .task(id: hostId) {
            await loadPairingUri()
        }
        .onDisappear {
            copiedResetTask?.cancel()
            copiedResetTask = nil
        }
    }

    private func loadPairingUri() async {
        guard let core = store.session?.core else {
            errorMessage = OrbitL10n.tr("Orbit Core is not ready yet")
            return
        }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let uri: String = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.exportHostPairingUri(hostId: hostId)
            }
            if uri.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                errorMessage = OrbitL10n.tr("Host did not return a pairing URI")
            } else {
                pairingUri = uri
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

public struct OrbitMacPairingQrSheet: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    public init(store: OrbitMacAppStore, hostId: String, onDismiss: @escaping () -> Void) {
        self.store = store
        self.hostId = hostId
        self.onDismiss = onDismiss
    }

    private var hostName: String {
        store.fleet.hosts.first(where: { $0.hostId == hostId })?.displayName ?? hostId
    }

    public var body: some View {
        let palette = OrbitMacModalFormat.resolvedPalette(store: store, colorScheme: colorScheme)
        VStack(spacing: 0) {
            OrbitMacSheetHeader(
                icon: "qrcode",
                title: OrbitL10n.tr("Pair Mobile or Remote Client"),
                subtitle: hostName,
                onDismiss: onDismiss
            )

            OrbitMacHairline()

            ScrollView {
                VStack(spacing: 16) {
                    OrbitMacPairingQrCard(store: store, hostId: hostId, qrSize: 220)

                    OrbitMacSurfaceCard(cornerRadius: 11, fill: palette.recessed) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(OrbitL10n.tr("How to pair"))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                            instructionRow(number: "1", text: OrbitL10n.tr("Open Orbit on your iPhone, iPad, or another Mac."), palette: palette)
                            instructionRow(number: "2", text: OrbitL10n.tr("Tap Add Host → Scan Pairing QR Code (or paste the URI)."), palette: palette)
                            instructionRow(number: "3", text: OrbitL10n.tr("Orbit verifies the daemon public key and establishes an encrypted Noise tunnel."), palette: palette)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(20)
            }

            OrbitMacHairline()

            HStack {
                Spacer()
                OrbitMacPillButton(title: OrbitL10n.tr("Done"), isProminent: true, action: onDismiss)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 460, height: 540)
        .background(palette.canvas)
        .environment(\.orbitPalette, palette)
    }

    private func instructionRow(number: String, text: String, palette: OrbitPalette) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(number)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.fgSecondary)
                .frame(width: 18, height: 18)
                .background(palette.subtleFill, in: Circle())
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(palette.fgSecondary)
        }
    }
}

// MARK: - 2. 4-Step Native macOS Onboarding Guide Sheet

private struct OrbitLocalReadinessRow: Decodable, Identifiable, Equatable {
    let kind: String
    let display_name: String
    let installed: Bool
    let executable_path: String?
    let auth_status: String
    let install_hint: String
    let login_hint: String

    var id: String { kind }

    var isAuthenticated: Bool {
        auth_status.lowercased() == "authenticated"
    }

    var isUnauthenticated: Bool {
        auth_status.lowercased() == "unauthenticated"
    }
}

public struct OrbitMacOnboardingSheet: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var step: Int = 0
    @State private var localMachineInfo: FfiLocalMachineInfo?
    @State private var readinessRows: [OrbitLocalReadinessRow] = []
    @State private var isProbingReadiness: Bool = false
    @State private var isPairingLocal: Bool = false
    @State private var isInstallingCli: Bool = false
    @State private var cliInstallStatus: String?
    @State private var addedProjects: [String] = []
    @State private var copiedHintId: String?
    @State private var copiedHintResetTask: Task<Void, Never>?
    @State private var lastReprobeAt: Date = .distantPast
    @State private var actionError: String?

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
        store.fleet.hosts.first(where: { $0.isLocal }) ?? store.fleet.hosts.first
    }

    private var isLocalHostOnline: Bool {
        guard let host = localHost else { return false }
        return host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)

        VStack(spacing: 0) {
            OrbitMacSheetHeader(
                icon: "sparkles.rectangle.stack",
                title: OrbitL10n.tr("Welcome to Orbit"),
                subtitle: stepSubtitle(for: step),
                onDismiss: finishOnboarding
            )

            HStack(spacing: 8) {
                ForEach(0..<4, id: \.self) { idx in
                    let isCurrent = idx == step
                    let isDone = idx < step
                    Button {
                        withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                            step = idx
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isDone ? "checkmark.circle.fill" : "\(idx + 1).circle.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(
                                    isCurrent ? palette.fgPrimary : (isDone ? palette.direct : palette.fgFaint)
                                )
                            Text(stepLabel(for: idx))
                                .font(.system(size: 11, weight: isCurrent ? .semibold : .medium))
                                .foregroundStyle(isCurrent ? palette.fgPrimary : palette.fgMuted)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            Capsule().fill(isCurrent ? palette.activeRowFill : Color.clear)
                        )
                        .overlay(
                            Capsule().strokeBorder(isCurrent ? palette.borderDefault : Color.clear, lineWidth: 0.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)

            OrbitMacHairline()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let actionError {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(palette.danger)
                            Text(actionError)
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgPrimary)
                            Spacer()
                            Button {
                                self.actionError = nil
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(10)
                        .background(palette.danger.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }

                    switch step {
                    case 0:
                        stepOneDaemonAndHarnesses(palette: palette)
                    case 1:
                        stepTwoAddProject(palette: palette)
                    case 2:
                        stepThreeShortcutsAndGestures(palette: palette)
                    default:
                        stepFourMobilePairingAndReady(palette: palette)
                    }
                }
                .padding(20)
            }

            OrbitMacHairline()

            HStack(spacing: 10) {
                Button(OrbitL10n.tr("Skip Setup")) {
                    finishOnboarding()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.fgMuted)

                Spacer()

                if step > 0 {
                    OrbitMacPillButton(title: OrbitL10n.tr("Back")) {
                        withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                            step = max(0, step - 1)
                        }
                    }
                }

                if step < 3 {
                    OrbitMacPillButton(title: OrbitL10n.tr("Continue"), isProminent: true) {
                        withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                            step = min(3, step + 1)
                        }
                    }
                } else {
                    OrbitMacPillButton(
                        title: OrbitL10n.tr("Start Using Orbit"),
                        systemImage: "arrow.right",
                        isProminent: true
                    ) {
                        finishOnboarding()
                        if let firstProject = addedProjects.first {
                            store.startNewSessionDraft(hostId: localHost?.hostId, cwd: firstProject)
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 660, height: 570)
        .background(palette.canvas)
        .environment(\.orbitPalette, palette)
        .task {
            await probeLocalEnvironment(force: true)
        }
        .onDisappear {
            copiedHintResetTask?.cancel()
            copiedHintResetTask = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard step == 0 else { return }
            Task { @MainActor in
                await probeLocalEnvironment(force: false)
            }
        }
    }

    private func stepLabel(for idx: Int) -> String {
        switch idx {
        case 0: return OrbitL10n.tr("Daemon & CLIs")
        case 1: return OrbitL10n.tr("Project")
        case 2: return OrbitL10n.tr("Shortcuts")
        default: return OrbitL10n.tr("Pair & Ready")
        }
    }

    private func stepSubtitle(for idx: Int) -> String {
        switch idx {
        case 0: return OrbitL10n.tr("Connect your Mac daemon and inspect installed AI coding CLIs")
        case 1: return OrbitL10n.tr("Choose your first workspace repository and optional CLI tools")
        case 2: return OrbitL10n.tr("Keyboard-first navigation tuned for native macOS")
        default: return OrbitL10n.tr("Pair Orbit on iOS or Android and start orchestrating agents")
        }
    }

    @ViewBuilder
    private func stepOneDaemonAndHarnesses(palette: OrbitPalette) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 12, fill: palette.elevated) {
            HStack(spacing: 12) {
                Circle()
                    .fill(isLocalHostOnline ? palette.direct : palette.warning)
                    .frame(width: 9, height: 9)

                VStack(alignment: .leading, spacing: 3) {
                    Text(localHost?.displayName ?? localMachineInfo?.hostname ?? OrbitL10n.tr("This Mac"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                    let rawDetailParts: [String?] = [
                        isLocalHostOnline ? OrbitL10n.tr("Local daemon connected") : OrbitL10n.tr("Local daemon not paired yet"),
                        localHost?.daemonVersion.map { "v\($0)" },
                        localMachineInfo?.osArch,
                    ]
                    let detailParts = rawDetailParts.compactMap { $0 }.filter { !$0.isEmpty }
                    Text(detailParts.joined(separator: " · "))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                }

                Spacer()

                if !isLocalHostOnline {
                    OrbitMacPillButton(
                        title: isPairingLocal ? OrbitL10n.tr("Connecting…") : OrbitL10n.tr("Connect This Mac"),
                        systemImage: "bolt.fill",
                        isProminent: true
                    ) {
                        Task { @MainActor in await connectLocalMachine() }
                    }
                } else {
                    Text(OrbitL10n.tr("Online"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.direct)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(palette.direct.opacity(0.14), in: Capsule())
                }
            }
            .padding(14)
        }

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(OrbitL10n.tr("Detected AI CLI Harnesses"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                if isProbingReadiness {
                    ProgressView().controlSize(.mini)
                } else {
                    Button {
                        Task { @MainActor in await probeLocalEnvironment(force: true) }
                    } label: {
                        Label(OrbitL10n.tr("Re-check"), systemImage: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                }
            }

            if readinessRows.isEmpty {
                OrbitMacSurfaceCard(cornerRadius: 11, fill: palette.recessed) {
                    Text(
                        isProbingReadiness
                            ? OrbitL10n.tr("Scanning local CLI harnesses…")
                            : OrbitL10n.tr("Install Claude Code, Codex, Antigravity, or Gemini CLI to launch local agents.")
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                VStack(spacing: 6) {
                    ForEach(readinessRows) { row in
                        readinessRowCard(row, palette: palette)
                    }
                }
            }
        }
    }

    private func readinessRowCard(_ row: OrbitLocalReadinessRow, palette: OrbitPalette) -> some View {
        let statusLabel: String = {
            if !row.installed { return OrbitL10n.tr("Not Installed") }
            if row.isAuthenticated { return OrbitL10n.tr("Ready") }
            if row.isUnauthenticated { return OrbitL10n.tr("Login Required") }
            return OrbitL10n.tr("Installed")
        }()
        let statusColor: Color = {
            if !row.installed { return palette.fgMuted }
            if row.isAuthenticated { return palette.direct }
            if row.isUnauthenticated { return palette.warning }
            return palette.accentSky
        }()
        let commandHint = row.installed ? row.login_hint : row.install_hint
        let showHintButton = (!row.installed || row.isUnauthenticated) && !commandHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
            HStack(spacing: 10) {
                if let provider = OrbitMacModalFormat.parseProviderKind(row.kind) {
                    OrbitProviderIcon(provider: provider, size: 18)
                } else {
                    Image(systemName: "terminal")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 18, height: 18)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(row.display_name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                    if let path = row.executable_path, !path.isEmpty {
                        Text(OrbitPathLogic.shortPath(path))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgFaint)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else if !commandHint.isEmpty {
                        Text(commandHint)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                Spacer(minLength: 8)

                if showHintButton {
                    let isCopied = copiedHintId == row.id
                    OrbitMacPillButton(
                        title: isCopied ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy Cmd"),
                        systemImage: isCopied ? "checkmark" : "doc.on.doc",
                        tint: isCopied ? palette.direct : nil
                    ) {
                        OrbitMacModalFormat.copyToPasteboard(commandHint)
                        copiedHintId = row.id
                        copiedHintResetTask?.cancel()
                        copiedHintResetTask = Task { @MainActor in
                            do {
                                try await Task.sleep(nanoseconds: 1_600_000_000)
                            } catch {
                                return
                            }
                            guard !Task.isCancelled else { return }
                            if copiedHintId == row.id { copiedHintId = nil }
                        }
                    }
                }

                Text(statusLabel)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(statusColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(statusColor.opacity(0.14), in: Capsule())
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
    }

    @ViewBuilder
    private func stepTwoAddProject(palette: OrbitPalette) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 12, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Add Your First Project Folder"))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                        Text(OrbitL10n.tr("Pin any Git repository or workspace folder so Orbit organizes conversations and worktrees automatically."))
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgMuted)
                    }
                }

                HStack(spacing: 10) {
                    OrbitMacPillButton(
                        title: OrbitL10n.tr("Choose Folder…"),
                        systemImage: "folder",
                        isProminent: true
                    ) {
                        chooseProjectFolder()
                    }

                    OrbitMacPillButton(
                        title: isInstallingCli ? OrbitL10n.tr("Installing…") : OrbitL10n.tr("Install `orbit` CLI to PATH"),
                        systemImage: "terminal"
                    ) {
                        Task { @MainActor in await installBundledCli() }
                    }
                }

                if let cliInstallStatus {
                    Text(cliInstallStatus)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.direct)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        if !addedProjects.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(OrbitL10n.tr("Added Projects"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                ForEach(addedProjects, id: \.self) { dir in
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(palette.direct)
                        Text(OrbitPathLogic.basename(dir))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                        Text(OrbitPathLogic.shortPath(dir))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
        }

        if let hostId = localHost?.hostId,
           let discovered = store.fleet.hostDetailsById[hostId]?.discoveredProjects,
           !discovered.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(OrbitL10n.tr("Discovered Repositories"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                ForEach(Array(discovered.prefix(5)), id: \.path) { proj in
                    let alreadyAdded = addedProjects.contains(proj.path)
                    HStack(spacing: 8) {
                        Image(systemName: proj.isGitRepo ? "arrow.triangle.branch" : "folder")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgMuted)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(proj.name)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.fgPrimary)
                            Text(OrbitPathLogic.shortPath(proj.path))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                        }
                        Spacer()
                        OrbitMacPillButton(
                            title: alreadyAdded ? OrbitL10n.tr("Added") : OrbitL10n.tr("Add"),
                            systemImage: alreadyAdded ? "checkmark" : "plus",
                            tint: alreadyAdded ? palette.direct : nil
                        ) {
                            guard !alreadyAdded else { return }
                            actionError = nil
                            Task { @MainActor in
                                let ok = await store.addProjectDirectory(hostId: hostId, directory: proj.path)
                                guard ok else {
                                    actionError = store.lastActionError ?? OrbitL10n.tr("Failed to add project directory")
                                    return
                                }
                                store.draftCwd = proj.path
                                if !addedProjects.contains(proj.path) {
                                    addedProjects.append(proj.path)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
            }
        }
    }

    @ViewBuilder
    private func stepThreeShortcutsAndGestures(palette: OrbitPalette) -> some View {
        let items: [(title: String, chord: String, detail: String)] = [
            (
                OrbitL10n.tr("Command Palette"),
                store.shortcuts.effectiveChord(for: .commandPalette).macDisplayString,
                OrbitL10n.tr("Use > commands, @ sessions, # files")
            ),
            (
                OrbitL10n.tr("Quick Open File"),
                store.shortcuts.effectiveChord(for: .quickOpenFile).macDisplayString,
                OrbitL10n.tr("Jump directly to file:line in Inspector")
            ),
            (
                OrbitL10n.tr("Workspace Directory"),
                store.shortcuts.effectiveChord(for: .openWorkspaceDirectory).macDisplayString,
                OrbitL10n.tr("Switch peers or spawn collaborators")
            ),
            (
                OrbitL10n.tr("Next Attention"),
                store.shortcuts.effectiveChord(for: .nextAttention).macDisplayString,
                OrbitL10n.tr("Jump straight to pending approvals")
            ),
            (
                OrbitL10n.tr("Toggle Inspector"),
                store.shortcuts.effectiveChord(for: .toggleSidePanel).macDisplayString,
                OrbitL10n.tr("Diff Review, Files, Terminal & Board")
            ),
            (
                OrbitL10n.tr("Ask Side Question (/btw)"),
                store.shortcuts.effectiveChord(for: .toggleSideQuestion).macDisplayString,
                OrbitL10n.tr("Non-blocking context Q&A side pane")
            ),
            (
                OrbitL10n.tr("Cycle Permission Mode"),
                store.shortcuts.effectiveChord(for: .cycleMode).macDisplayString,
                OrbitL10n.tr("Step Ask / Auto / Accept Edits / Full")
            ),
            (
                OrbitL10n.tr("Global Quick Dispatch"),
                preferences.globalHotkeyPreset.label,
                OrbitL10n.tr("Dispatch prompts from any macOS app")
            ),
        ]

        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
            ForEach(items, id: \.title) { entry in
                OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(entry.title)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                            Spacer()
                            Text(entry.chord)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                        Text(entry.detail)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(2)
                    }
                    .padding(12)
                }
            }
        }

        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.recessed) {
            HStack(spacing: 10) {
                Image(systemName: "hand.draw")
                    .font(.system(size: 15))
                    .foregroundStyle(palette.fgMuted)
                Text(OrbitL10n.tr("Drag files or paste screenshots directly into the Composer. Use ⌘= / ⌘- / ⌘0 anytime to scale the interface."))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgSecondary)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func stepFourMobilePairingAndReady(palette: OrbitPalette) -> some View {
        if let host = localHost {
            VStack(spacing: 12) {
                OrbitMacPairingQrCard(store: store, hostId: host.hostId, qrSize: 176)
                Text(OrbitL10n.tr("Scan with Orbit for iPhone or iPad to monitor running agents, review diffs, and approve tool calls on the go."))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
            }
            .frame(maxWidth: .infinity)
        } else {
            OrbitMacSurfaceCard(cornerRadius: 12, fill: palette.elevated) {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(palette.direct)
                    Text(OrbitL10n.tr("Orbit is ready"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                    Text(OrbitL10n.tr("Connect this Mac or add a remote SSH host in Settings → Hosts anytime to generate a mobile pairing QR code."))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func probeLocalEnvironment(force: Bool) async {
        if !force && Date().timeIntervalSince(lastReprobeAt) < 2.5 {
            return
        }
        lastReprobeAt = Date()
        guard let desktop = store.session?.desktop else { return }
        isProbingReadiness = true
        defer { isProbingReadiness = false }

        async let machineInfoTask: FfiLocalMachineInfo? = OrbitCoreExecutor.shared.run(lane: .utility) {
            try? desktop.getLocalMachineInfo()
        }
        async let readinessJsonTask: String? = OrbitCoreExecutor.shared.run(lane: .utility) {
            try? desktop.probeLocalProviderReadinessJson()
        }
        let (info, json) = await (machineInfoTask, readinessJsonTask)
        localMachineInfo = info
        if let json, let data = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([OrbitLocalReadinessRow].self, from: data) {
            readinessRows = decoded
        }
    }

    private func connectLocalMachine() async {
        guard let desktop = store.session?.desktop else {
            actionError = OrbitL10n.tr("Orbit Core is not ready yet")
            return
        }
        isPairingLocal = true
        actionError = nil
        defer { isPairingLocal = false }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.pairLocalHost()
            }
            await store.refreshAllOnlineHostsAndActiveStage()
            store.showToast(OrbitL10n.tr("Connected this Mac to Orbit"), style: .success)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func installBundledCli() async {
        guard let desktop = store.session?.desktop else {
            actionError = OrbitL10n.tr("Orbit Core is not ready yet")
            return
        }
        isInstallingCli = true
        actionError = nil
        defer { isInstallingCli = false }
        do {
            let installedPath: String = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.installBundledCliToPath()
            }
            cliInstallStatus = OrbitL10n.fmt("Installed CLI at %@", installedPath)
            store.showToast(OrbitL10n.tr("Installed orbit CLI to PATH"), style: .success)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func chooseProjectFolder() {
        guard let hostId = localHost?.hostId else {
            actionError = OrbitL10n.tr("Connect this Mac in Step 1 before adding a project folder")
            return
        }
        actionError = nil
        Task { @MainActor in
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.canCreateDirectories = true
            panel.prompt = OrbitL10n.tr("Add Project")

            let response: NSApplication.ModalResponse
            if let hostWindow = NSApp.keyWindow ?? NSApp.mainWindow {
                response = await panel.beginSheetModal(for: hostWindow)
            } else {
                response = panel.runModal()
            }
            guard response == .OK, let url = panel.url else { return }
            let path = url.path
            let ok = await store.addProjectDirectory(hostId: hostId, directory: path)
            guard ok else {
                actionError = store.lastActionError ?? OrbitL10n.tr("Failed to add project directory")
                return
            }
            store.draftCwd = path
            if !addedProjects.contains(path) {
                addedProjects.append(path)
            }
        }
    }

    private func finishOnboarding() {
        preferences.hasCompletedOnboarding = true
        onDismiss()
    }
}
