import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Shared Modal Chrome & Formatting Helpers

private enum OrbitMacModalFormat {
    static func byteSize(_ bytes: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))))
    }

    static func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    @MainActor
    static func resolvedPalette(store: OrbitMacAppStore, colorScheme: ColorScheme) -> OrbitPalette {
        if let prefs = store.windowPreferences {
            return prefs.resolvedPalette(for: colorScheme)
        }
        return colorScheme == .dark ? .raycastObsidian : .light
    }

    static func parseProviderKind(_ raw: String) -> FfiProviderKind? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude_code", "claude", "claude-code": return .claudeCode
        case "codex", "openai": return .codex
        case "antigravity", "agy": return .antigravity
        case "opencode", "open_code", "open-code": return .openCode
        case "gemini_cli", "gemini", "gemini-cli": return .geminiCli
        case "cursor_agent", "cursor", "cursor-agent": return .cursorAgent
        case "copilot", "github_copilot", "github-copilot": return .copilot
        case "goose": return .goose
        case "pi", "pi-coding-agent", "pi_coding_agent": return .pi
        case "kimi", "kimi_cli", "kimi-cli": return .kimi
        case "cline": return .cline
        case "mistral_vibe", "mistral-vibe", "vibe": return .mistralVibe
        case "augment": return .augment
        case "acp": return .acp
        default: return nil
        }
    }
}

private struct OrbitMacSheetHeader: View {
    let icon: String
    let title: String
    let subtitle: String?
    let onDismiss: () -> Void

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(palette.fgPrimary)
                .frame(width: 30, height: 30)
                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 8)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 24, height: 24)
                    .background(palette.subtleFill, in: Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel(OrbitL10n.tr("Close"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }
}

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
                        Task { @MainActor in
                            do {
                                try await Task.sleep(nanoseconds: 1_800_000_000)
                            } catch {
                                return
                            }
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

            // Step indicator track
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

            // Footer controls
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
                        Task { @MainActor in
                            do {
                                try await Task.sleep(nanoseconds: 1_600_000_000)
                            } catch {
                                return
                            }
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
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = OrbitL10n.tr("Add Project")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = url.path
        Task { @MainActor in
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

// MARK: - 3. Worktree Handoff Modal Sheet (Bidirectional Dry-Run Preview & Execution)

public struct OrbitMacWorktreeHandoffSheet: View {
    @Bindable var store: OrbitMacAppStore
    let request: OrbitMacWorktreeHandoffRequest
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var direction: FfiWorktreeHandoffDirection
    @State private var mode: FfiWorktreeHandoffMode = .apply
    @State private var includeCommitted: Bool = false
    @State private var branchName: String = ""
    @State private var allowThreeWayConflicts: Bool = false
    @State private var preview: FfiWorktreeHandoffPreview?
    @State private var outcome: FfiWorktreeHandoffOutcome?
    @State private var isLoadingPreview: Bool = false
    @State private var isExecuting: Bool = false
    @State private var errorMessage: String?

    public init(
        store: OrbitMacAppStore,
        request: OrbitMacWorktreeHandoffRequest,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.request = request
        self.onDismiss = onDismiss
        self._direction = State(initialValue: request.direction)
    }

    private var resolvedWorkspaceId: String {
        if let explicit = request.workspaceId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return explicit
        }
        if let agent = store.fleet.hostDetailsById[request.hostId]?.agents.first(where: { $0.agentId == request.agentId }) {
            let wsId = agent.workspaceId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !wsId.isEmpty {
                return wsId
            }
        }
        if let sidebar = store.fleet.sidebar {
            func matchedWorkspaceId(in items: [FfiSidebarConversation], fallbackWorkspaceId: String? = nil) -> String? {
                guard let matched = items.first(where: {
                    $0.hostId == request.hostId && $0.agent.agentId == request.agentId
                }) else {
                    return nil
                }
                let agentWs = matched.agent.workspaceId.trimmingCharacters(in: .whitespacesAndNewlines)
                if !agentWs.isEmpty { return agentWs }
                if let fallback = fallbackWorkspaceId?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !fallback.isEmpty {
                    return fallback
                }
                return nil
            }

            if let wsId = matchedWorkspaceId(in: sidebar.needsAttention)
                ?? matchedWorkspaceId(in: sidebar.pinnedConversations) {
                return wsId
            }
            for project in sidebar.projects where project.hostId == request.hostId {
                if let wsId = matchedWorkspaceId(in: project.conversations)
                    ?? matchedWorkspaceId(in: project.unclassifiedConversations) {
                    return wsId
                }
                for ws in project.workspaces {
                    if let wsId = matchedWorkspaceId(in: ws.conversations, fallbackWorkspaceId: ws.workspaceId) {
                        return wsId
                    }
                }
            }
        }
        return ""
    }

    private var hasUntrackedConflict: Bool {
        preview?.files.contains(where: { $0.isUntracked && $0.hasConflict }) ?? false
    }

    private var canExecute: Bool {
        guard !isLoadingPreview, !isExecuting, !resolvedWorkspaceId.isEmpty, let preview else { return false }
        if preview.files.isEmpty && !(includeCommitted && preview.commitCount > 0) {
            return false
        }
        if !preview.conflicts.isEmpty {
            if hasUntrackedConflict { return false }
            return allowThreeWayConflicts
        }
        return true
    }

    private var previewReloadKey: String {
        "\(request.id)::\(direction)::\(includeCommitted)"
    }

    public var body: some View {
        let palette = OrbitMacModalFormat.resolvedPalette(store: store, colorScheme: colorScheme)

        VStack(spacing: 0) {
            OrbitMacSheetHeader(
                icon: "arrow.triangle.merge",
                title: OrbitL10n.tr("Worktree Handoff"),
                subtitle: request.title,
                onDismiss: {
                    if !isExecuting { onDismiss() }
                }
            )

            OrbitMacHairline()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Direction & Mode controls
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(OrbitL10n.tr("Direction"))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                Picker("", selection: $direction) {
                                    Text(OrbitL10n.tr("Worktree → Local")).tag(FfiWorktreeHandoffDirection.worktreeToLocal)
                                    Text(OrbitL10n.tr("Local → Worktree")).tag(FfiWorktreeHandoffDirection.localToWorktree)
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                Text(OrbitL10n.tr("Mode"))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                Picker("", selection: $mode) {
                                    Text(OrbitL10n.tr("Apply (Keep Source)")).tag(FfiWorktreeHandoffMode.apply)
                                    Text(OrbitL10n.tr("Move (Reset Source)")).tag(FfiWorktreeHandoffMode.move)
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                            }
                        }

                        if direction == .localToWorktree {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(OrbitL10n.tr("Target Branch (optional)"))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                TextField(OrbitL10n.tr("e.g. feat/handoff-branch"), text: $branchName)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12, design: .monospaced))
                            }
                        }

                        if direction == .worktreeToLocal || (preview?.commitCount ?? 0) > 0 {
                            Toggle(isOn: $includeCommitted) {
                                let commitSuffix = (preview?.commitCount ?? 0) > 0
                                    ? " (\(preview?.commitCount ?? 0) \(OrbitL10n.tr("commits ahead")))"
                                    : ""
                                Text(OrbitL10n.tr("Include committed changes") + commitSuffix)
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgPrimary)
                            }
                            .toggleStyle(.checkbox)
                        }
                    }

                    if let errorMessage {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "xmark.octagon.fill")
                                .foregroundStyle(palette.danger)
                            Text(errorMessage)
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgPrimary)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.danger.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    if let outcome {
                        OrbitMacSurfaceCard(cornerRadius: 11, fill: palette.direct.opacity(0.10)) {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(palette.direct)
                                    Text(outcome.summary.isEmpty ? OrbitL10n.tr("Handoff completed") : outcome.summary)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(palette.fgPrimary)
                                }
                                if let backup = outcome.backupRef, !backup.isEmpty {
                                    Text(OrbitL10n.fmt("Backup ref: %@", backup))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.fgSecondary)
                                }
                                if outcome.hadConflicts && !outcome.conflictFiles.isEmpty {
                                    Text(OrbitL10n.fmt("Conflict markers written to %d file(s)", outcome.conflictFiles.count))
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(palette.warning)
                                }
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    // Live dry-run preview
                    if isLoadingPreview {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(OrbitL10n.tr("Calculating dry-run diff preview…"))
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .frame(maxWidth: .infinity, minHeight: 120)
                    } else if let preview {
                        // Branch & path summary
                        OrbitMacSurfaceCard(cornerRadius: 11, fill: palette.recessed) {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 8) {
                                    branchChip(preview.sourceBranch ?? OrbitPathLogic.basename(preview.sourceCwd), palette: palette)
                                    Image(systemName: "arrow.right")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(palette.fgFaint)
                                    branchChip(preview.targetBranch ?? OrbitPathLogic.basename(preview.targetCwd), palette: palette)
                                    Spacer()
                                    if preview.targetDirty {
                                        Text(OrbitL10n.tr("Target dirty"))
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(palette.warning)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(palette.warning.opacity(0.16), in: Capsule())
                                    }
                                }

                                HStack(spacing: 12) {
                                    Text("\(preview.files.count) \(OrbitL10n.tr("files"))")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(palette.fgSecondary)
                                    Text("+\(preview.totalInsertions)")
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(palette.added)
                                    Text("-\(preview.totalDeletions)")
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(palette.removed)
                                    Spacer()
                                    Text(OrbitPathLogic.shortPath(preview.targetCwd))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.fgFaint)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            .padding(12)
                        }

                        if let warning = preview.warning, !warning.isEmpty {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(palette.warning)
                                Text(warning)
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgPrimary)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.warning.opacity(0.13), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }

                        if !preview.conflicts.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(palette.warning)
                                    Text(
                                        hasUntrackedConflict
                                            ? OrbitL10n.tr("Untracked file collision detected — resolve target files before handoff.")
                                            : OrbitL10n.fmt("%d file(s) would conflict with target working tree.", preview.conflicts.count)
                                    )
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                }

                                if !hasUntrackedConflict {
                                    Toggle(isOn: $allowThreeWayConflicts) {
                                        Text(OrbitL10n.tr("Apply with 3-way conflict markers"))
                                            .font(.system(size: 12))
                                            .foregroundStyle(palette.fgPrimary)
                                    }
                                    .toggleStyle(.checkbox)
                                }
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.warning.opacity(0.13), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }

                        // Changed files list
                        VStack(alignment: .leading, spacing: 4) {
                            Text(OrbitL10n.tr("Changed Files"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)

                            if preview.files.isEmpty {
                                Text(OrbitL10n.tr("No uncommitted file differences found."))
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgMuted)
                                    .padding(12)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            } else {
                                OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
                                    VStack(spacing: 0) {
                                        ForEach(Array(preview.files.enumerated()), id: \.offset) { idx, file in
                                            if idx > 0 { OrbitMacHairline() }
                                            HStack(spacing: 8) {
                                                Text(file.status.isEmpty ? "M" : file.status)
                                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                                    .foregroundStyle(fileStatusColor(file, palette: palette))
                                                    .frame(width: 22, alignment: .center)
                                                Text(file.path)
                                                    .font(.system(size: 11.5, design: .monospaced))
                                                    .foregroundStyle(palette.fgPrimary)
                                                    .lineLimit(1)
                                                    .truncationMode(.middle)
                                                Spacer(minLength: 8)
                                                if file.hasConflict {
                                                    Text(OrbitL10n.tr("Conflict"))
                                                        .font(.system(size: 10, weight: .semibold))
                                                        .foregroundStyle(palette.warning)
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 1)
                                                        .background(palette.warning.opacity(0.16), in: Capsule())
                                                }
                                                Text("+\(file.insertions)")
                                                    .font(.system(size: 10.5, design: .monospaced))
                                                    .foregroundStyle(palette.added)
                                                Text("-\(file.deletions)")
                                                    .font(.system(size: 10.5, design: .monospaced))
                                                    .foregroundStyle(palette.removed)
                                            }
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 7)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(20)
            }

            OrbitMacHairline()

            HStack {
                HStack(spacing: 5) {
                    Image(systemName: "shield.checkered")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.direct)
                    Text(OrbitL10n.tr("Automatic Git backup snapshot created before applying."))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                }
                Spacer()
                OrbitMacPillButton(title: OrbitL10n.tr("Cancel")) {
                    if !isExecuting { onDismiss() }
                }
                OrbitMacPillButton(
                    title: isExecuting
                        ? OrbitL10n.tr("Applying…")
                        : (mode == .apply ? OrbitL10n.tr("Apply Changes") : OrbitL10n.tr("Move Changes")),
                    systemImage: "arrow.triangle.merge",
                    isProminent: true
                ) {
                    guard canExecute else { return }
                    Task { @MainActor in await executeHandoff() }
                }
                .opacity(canExecute ? 1.0 : 0.45)
                .disabled(!canExecute)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 600, height: 560)
        .background(palette.canvas)
        .environment(\.orbitPalette, palette)
        .task(id: previewReloadKey) {
            await loadPreview()
        }
    }

    private func branchChip(_ label: String, palette: OrbitPalette) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 10))
            Text(label)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .lineLimit(1)
        }
        .foregroundStyle(palette.fgPrimary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(palette.elevated, in: Capsule())
        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
    }

    private func fileStatusColor(_ file: FfiHandoffFileChange, palette: OrbitPalette) -> Color {
        if file.hasConflict { return palette.warning }
        switch file.status.trimmingCharacters(in: .whitespaces).uppercased() {
        case "A", "??": return palette.added
        case "D": return palette.removed
        case "M", "R": return palette.warning
        default: return palette.fgMuted
        }
    }

    private func loadPreview() async {
        guard let core = store.session?.core else {
            errorMessage = OrbitL10n.tr("Orbit Core is not ready yet")
            return
        }
        let wsId = resolvedWorkspaceId
        guard !wsId.isEmpty else {
            preview = nil
            errorMessage = OrbitL10n.tr("Workspace ID unavailable for this conversation")
            return
        }
        isLoadingPreview = true
        errorMessage = nil
        allowThreeWayConflicts = false
        defer { isLoadingPreview = false }
        do {
            let fetched: FfiWorktreeHandoffPreview = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.previewWorktreeHandoff(
                    req: FfiPreviewWorktreeHandoffRequest(
                        hostId: request.hostId,
                        workspaceId: wsId,
                        sourceAgentId: request.agentId,
                        direction: direction,
                        targetWorkspaceId: nil,
                        includeCommitted: includeCommitted
                    )
                )
            }
            preview = fetched
        } catch {
            preview = nil
            errorMessage = error.localizedDescription
        }
    }

    private func executeHandoff() async {
        guard let core = store.session?.core else { return }
        let wsId = resolvedWorkspaceId
        guard !wsId.isEmpty else {
            errorMessage = OrbitL10n.tr("Workspace ID unavailable for this conversation")
            return
        }
        isExecuting = true
        errorMessage = nil
        defer { isExecuting = false }
        let trimmedBranch = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let result: FfiWorktreeHandoffOutcome = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.executeWorktreeHandoff(
                    req: FfiExecuteWorktreeHandoffRequest(
                        hostId: request.hostId,
                        workspaceId: wsId,
                        sourceAgentId: request.agentId,
                        direction: direction,
                        mode: mode,
                        targetWorkspaceId: nil,
                        includeCommitted: includeCommitted,
                        branch: trimmedBranch.isEmpty ? nil : trimmedBranch,
                        allowThreeWayConflicts: allowThreeWayConflicts
                    )
                )
            }
            outcome = result
            await store.refreshGitReview(staged: false)
            await store.fleet.refreshHostDetail(hostId: request.hostId, core: core)
            let toastMsg: String = {
                if let backup = result.backupRef, !backup.isEmpty {
                    return "\(result.summary) (\(backup))"
                }
                return result.summary.isEmpty ? OrbitL10n.tr("Worktree handoff applied") : result.summary
            }()
            store.showToast(toastMsg, style: result.hadConflicts ? .warning : .success)
            if !result.hadConflicts {
                onDismiss()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - 4. Export Transcript Modal Sheet (Markdown / HTML / JSON + NSSavePanel)

public struct OrbitMacExportTranscriptSheet: View {
    @Bindable var store: OrbitMacAppStore
    let request: OrbitMacScopedSessionSheetRequest
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var format: FfiExportFormat = .markdown
    @State private var includeThinking: Bool = false
    @State private var includeToolCalls: Bool = true
    @State private var includeTimestamps: Bool = true
    @State private var exported: FfiExportedTranscript?
    @State private var isLoading: Bool = false
    @State private var isSaving: Bool = false
    @State private var copiedFeedback: Bool = false
    @State private var errorMessage: String?

    public init(
        store: OrbitMacAppStore,
        request: OrbitMacScopedSessionSheetRequest,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.request = request
        self.onDismiss = onDismiss
    }

    private var exportOptions: FfiExportOptions {
        FfiExportOptions(
            format: format,
            includeThinking: includeThinking,
            includeToolCalls: includeToolCalls,
            includeTimestamps: includeTimestamps
        )
    }

    private var reloadKey: String {
        "\(request.id)::\(format)::\(includeThinking)::\(includeToolCalls)::\(includeTimestamps)"
    }

    public var body: some View {
        let palette = OrbitMacModalFormat.resolvedPalette(store: store, colorScheme: colorScheme)

        VStack(spacing: 0) {
            OrbitMacSheetHeader(
                icon: "square.and.arrow.up",
                title: OrbitL10n.tr("Export Transcript"),
                subtitle: request.title,
                onDismiss: onDismiss
            )

            OrbitMacHairline()

            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Text(OrbitL10n.tr("Format"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                    Picker("", selection: $format) {
                        Text("Markdown").tag(FfiExportFormat.markdown)
                        Text("HTML").tag(FfiExportFormat.html)
                        Text("JSON").tag(FfiExportFormat.json)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 280)
                    Spacer()
                }

                HStack(spacing: 18) {
                    Toggle(OrbitL10n.tr("Include Thinking"), isOn: $includeThinking)
                    Toggle(OrbitL10n.tr("Include Tool Calls"), isOn: $includeToolCalls)
                    Toggle(OrbitL10n.tr("Include Timestamps"), isOn: $includeTimestamps)
                }
                .toggleStyle(.checkbox)
                .font(.system(size: 12))

                if let errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(palette.danger)
                        Text(errorMessage)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgPrimary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.danger.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                // Live Preview Well
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(OrbitL10n.tr("Preview"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                        Spacer()
                        if let exported {
                            Text(
                                "\(exported.turnCount) \(OrbitL10n.tr("turns")) · \(OrbitMacModalFormat.byteSize(exported.byteLen)) · \(exported.suggestedFilename)"
                            )
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgFaint)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        }
                    }

                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(palette.code)
                        if isLoading {
                            ProgressView()
                                .controlSize(.small)
                        } else if let exported {
                            let excerpt = exported.content.count > 24_000
                                ? String(exported.content.prefix(24_000)) + "\n\n… (\(OrbitL10n.tr("preview truncated for speed; full transcript exported on Copy / Save")))"
                                : exported.content
                            ScrollView {
                                Text(excerpt)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(palette.fgSecondary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(12)
                            }
                        } else {
                            Text(OrbitL10n.tr("No transcript content available"))
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgMuted)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                    )
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            OrbitMacHairline()

            HStack(spacing: 10) {
                OrbitMacPillButton(
                    title: copiedFeedback ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy to Clipboard"),
                    systemImage: copiedFeedback ? "checkmark" : "doc.on.doc",
                    tint: copiedFeedback ? palette.direct : nil
                ) {
                    guard let content = exported?.content else { return }
                    OrbitMacModalFormat.copyToPasteboard(content)
                    copiedFeedback = true
                    store.showToast(OrbitL10n.tr("Copied transcript to clipboard"), style: .success)
                    Task { @MainActor in
                        do {
                            try await Task.sleep(nanoseconds: 1_600_000_000)
                        } catch {
                            return
                        }
                        copiedFeedback = false
                    }
                }
                .disabled(exported == nil || isLoading)

                Spacer()

                OrbitMacPillButton(title: OrbitL10n.tr("Close"), action: onDismiss)

                OrbitMacPillButton(
                    title: isSaving ? OrbitL10n.tr("Saving…") : OrbitL10n.tr("Save to File…"),
                    systemImage: "arrow.down.doc",
                    isProminent: true
                ) {
                    saveWithNativePanel()
                }
                .disabled(exported == nil || isLoading || isSaving)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 620, height: 520)
        .background(palette.canvas)
        .environment(\.orbitPalette, palette)
        .task(id: reloadKey) {
            await refreshPreview()
        }
    }

    private func refreshPreview() async {
        guard let core = store.session?.core else {
            errorMessage = OrbitL10n.tr("Orbit Core is not ready yet")
            return
        }
        let options = exportOptions
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let result: FfiExportedTranscript = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.exportAgentTranscript(
                    hostId: request.hostId,
                    agentId: request.agentId,
                    options: options
                )
            }
            exported = result
        } catch {
            exported = nil
            errorMessage = error.localizedDescription
        }
    }

    private func saveWithNativePanel() {
        guard let exported, !isSaving else { return }
        let suggestedFilename = exported.suggestedFilename
        let fallbackContent = exported.content
        let selectedFormat = format
        let rawCwd = request.cwd
        let options = exportOptions
        let desktop = store.session?.desktop
        let hostId = request.hostId
        let agentId = request.agentId

        isSaving = true
        errorMessage = nil

        Task { @MainActor in
            let initialDirectoryURL: URL? = await Task.detached(priority: .userInitiated) {
                let expandedCwd = (rawCwd as NSString).expandingTildeInPath
                var isDir: ObjCBool = false
                if !expandedCwd.isEmpty,
                   FileManager.default.fileExists(atPath: expandedCwd, isDirectory: &isDir),
                   isDir.boolValue {
                    return URL(fileURLWithPath: expandedCwd, isDirectory: true)
                }
                return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            }.value

            let panel = NSSavePanel()
            panel.nameFieldStringValue = suggestedFilename
            panel.canCreateDirectories = true
            panel.isExtensionHidden = false
            switch selectedFormat {
            case .markdown:
                panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
            case .html:
                panel.allowedContentTypes = [.html]
            case .json:
                panel.allowedContentTypes = [.json]
            }
            if let initialDirectoryURL {
                panel.directoryURL = initialDirectoryURL
            }

            guard panel.runModal() == .OK, let destURL = panel.url else {
                isSaving = false
                return
            }

            defer { isSaving = false }
            do {
                if let desktop {
                    _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        try desktop.saveExportedTranscriptToPath(
                            hostId: hostId,
                            agentId: agentId,
                            options: options,
                            destinationPath: destURL.path
                        )
                    }
                } else {
                    try await Task.detached(priority: .userInitiated) {
                        try fallbackContent.write(to: destURL, atomically: true, encoding: .utf8)
                    }.value
                }
                store.showToast(
                    OrbitL10n.fmt("Saved %@", destURL.lastPathComponent),
                    style: .success,
                    actionLabel: OrbitL10n.tr("Reveal"),
                    actionKind: .revealInFinder(destURL.path),
                    durationSeconds: 5.0
                )
                onDismiss()
            } catch {
                errorMessage = error.localizedDescription
                store.showToast(error.localizedDescription, style: .error)
            }
        }
    }
}

// MARK: - 5. Copy Code Blocks Modal Sheet

private struct OrbitMacCopyableCodeBlock: Identifiable, Equatable {
    let id: String
    let index: Int
    let turnNumber: Int
    let language: String
    let lineCount: Int
    let preview: String
    let code: String
}

public struct OrbitMacCopyCodeBlocksSheet: View {
    @Bindable var store: OrbitMacAppStore
    let request: OrbitMacScopedSessionSheetRequest
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var blocks: [OrbitMacCopyableCodeBlock] = []
    @State private var selectedIds: Set<String> = []
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?

    public init(
        store: OrbitMacAppStore,
        request: OrbitMacScopedSessionSheetRequest,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.request = request
        self.onDismiss = onDismiss
    }

    public var body: some View {
        let palette = OrbitMacModalFormat.resolvedPalette(store: store, colorScheme: colorScheme)

        VStack(spacing: 0) {
            OrbitMacSheetHeader(
                icon: "doc.on.clipboard",
                title: OrbitL10n.tr("Copy Code Blocks"),
                subtitle: request.title,
                onDismiss: onDismiss
            )

            OrbitMacHairline()

            if isLoading {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(OrbitL10n.tr("Extracting code blocks…"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if blocks.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "curlybraces")
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(palette.fgFaint)
                    Text(OrbitL10n.tr("No fenced code blocks in this conversation"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.danger)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 10) {
                    Text(OrbitL10n.fmt("%d code block(s) · newest first", blocks.count))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                    Button(selectedIds.count == blocks.count ? OrbitL10n.tr("Deselect All") : OrbitL10n.tr("Select All")) {
                        if selectedIds.count == blocks.count {
                            selectedIds.removeAll()
                        } else {
                            selectedIds = Set(blocks.map(\.id))
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.accentSky)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)

                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(Array(blocks.enumerated()), id: \.element.id) { idx, block in
                            let isChecked = selectedIds.contains(block.id)
                            OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 8) {
                                        Button {
                                            toggleSelection(block.id)
                                        } label: {
                                            Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                                                .font(.system(size: 14))
                                                .foregroundStyle(isChecked ? palette.fgPrimary : palette.fgFaint)
                                        }
                                        .buttonStyle(.plain)

                                        Text(block.language.isEmpty ? "text" : block.language)
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(palette.fgPrimary)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(palette.subtleFill, in: Capsule())

                                        Text("\(block.lineCount) \(OrbitL10n.tr("lines"))")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)

                                        Text("\(OrbitL10n.tr("Turn")) \(block.turnNumber)")
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgFaint)

                                        Spacer()

                                        if idx < 9 {
                                            Text("\(idx + 1)")
                                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                                .foregroundStyle(palette.fgFaint)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                        }

                                        OrbitMacPillButton(
                                            title: OrbitL10n.tr("Copy"),
                                            systemImage: "doc.on.doc"
                                        ) {
                                            copyBlocks([block])
                                        }
                                    }

                                    Text(block.preview)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(palette.fgSecondary)
                                        .lineLimit(4)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(10)
                                        .background(palette.code, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                }
                                .padding(12)
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                toggleSelection(block.id)
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
                }
            }

            OrbitMacHairline()

            HStack(spacing: 8) {
                if let latest = blocks.first {
                    OrbitMacPillButton(
                        title: OrbitL10n.tr("Copy Last Block"),
                        systemImage: "bolt"
                    ) {
                        copyBlocks([latest])
                    }
                }

                Spacer()

                OrbitMacPillButton(title: OrbitL10n.tr("Copy All")) {
                    copyBlocks(blocks)
                }
                .disabled(blocks.isEmpty)

                OrbitMacPillButton(
                    title: selectedIds.isEmpty
                        ? OrbitL10n.tr("Copy Selected")
                        : OrbitL10n.fmt("Copy Selected (%d)", selectedIds.count),
                    systemImage: "doc.on.doc",
                    isProminent: true
                ) {
                    let chosen = blocks.filter { selectedIds.contains($0.id) }
                    copyBlocks(chosen)
                }
                .disabled(selectedIds.isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 600, height: 520)
        .background(palette.canvas)
        .environment(\.orbitPalette, palette)
        .task(id: request.id) {
            await loadCodeBlocks()
        }
    }

    private func toggleSelection(_ id: String) {
        if selectedIds.contains(id) {
            selectedIds.remove(id)
        } else {
            selectedIds.insert(id)
        }
    }

    private func copyBlocks(_ list: [OrbitMacCopyableCodeBlock]) {
        guard !list.isEmpty else { return }
        let combined = list.map(\.code).joined(separator: "\n\n")
        OrbitMacModalFormat.copyToPasteboard(combined)
        if list.count == 1 {
            store.showToast(OrbitL10n.tr("Copied code block to clipboard"), style: .success)
        } else {
            store.showToast(OrbitL10n.fmt("Copied %d code blocks to clipboard", list.count), style: .success)
        }
        onDismiss()
    }

    private func loadCodeBlocks() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        if let core = store.session?.core {
            do {
                let ffiBlocks: [FfiExtractedCodeBlock] = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.listAgentCodeBlocks(hostId: request.hostId, agentId: request.agentId)
                }
                if !ffiBlocks.isEmpty {
                    let mapped = ffiBlocks.reversed().map { blk in
                        OrbitMacCopyableCodeBlock(
                            id: "ffi:\(blk.turnIndex):\(blk.index)",
                            index: Int(blk.index),
                            turnNumber: Int(blk.turnIndex) + 1,
                            language: blk.language,
                            lineCount: Int(blk.lineCount),
                            preview: blk.preview.isEmpty ? Self.makePreview(blk.code) : blk.preview,
                            code: blk.code
                        )
                    }
                    blocks = mapped
                    if let first = mapped.first {
                        selectedIds = [first.id]
                    }
                    return
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }

        // Local fallback from loaded `OrbitStageStore.turns` strictly for this request's scope.
        let scope = OrbitSessionScopeKey(hostId: request.hostId, agentId: request.agentId)
        let turns: [FfiStageTurn] = {
            if let scopedTurns = store.stagePool.existingStore(for: scope)?.turns {
                return scopedTurns
            }
            if store.activeScope == scope, let activeTurns = store.activeStageStore?.turns {
                return activeTurns
            }
            return []
        }()
        let extracted = Self.extractBlocks(from: turns)
        blocks = extracted
        if let first = extracted.first {
            selectedIds = [first.id]
        }
    }

    private static func makePreview(_ code: String) -> String {
        code.split(separator: "\n", omittingEmptySubsequences: false)
            .prefix(4)
            .joined(separator: "\n")
    }

    private static func extractBlocks(from turns: [FfiStageTurn]) -> [OrbitMacCopyableCodeBlock] {
        var collected: [OrbitMacCopyableCodeBlock] = []
        var counter = 0

        func collectRichBlocks(_ richBlocks: [FfiRichBlock], turnNumber: Int) {
            for block in richBlocks {
                if case let .codeBlock(language, rawCode, _, _, _) = block {
                    let trimmed = rawCode.trimmingCharacters(in: .newlines)
                    guard !trimmed.isEmpty else { continue }
                    counter += 1
                    let lineCount = max(1, trimmed.split(separator: "\n", omittingEmptySubsequences: false).count)
                    collected.append(
                        OrbitMacCopyableCodeBlock(
                            id: "local:\(turnNumber):\(counter)",
                            index: counter,
                            turnNumber: turnNumber,
                            language: language,
                            lineCount: lineCount,
                            preview: makePreview(trimmed),
                            code: trimmed
                        )
                    )
                }
            }
        }

        func collectFromItem(_ item: FfiTimelineItem?, turnNumber: Int) {
            guard let item else { return }
            switch item {
            case let .assistantMessage(_, _, text, _, richBlocks, _):
                if !richBlocks.isEmpty {
                    collectRichBlocks(richBlocks, turnNumber: turnNumber)
                } else {
                    collectFencedCode(in: text, turnNumber: turnNumber)
                }
            case let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, text, _, _, _, _, _, _, _, _, _, richBlocks, _):
                if !richBlocks.isEmpty {
                    collectRichBlocks(richBlocks, turnNumber: turnNumber)
                } else {
                    collectFencedCode(in: text, turnNumber: turnNumber)
                }
            default:
                break
            }
        }

        func collectFencedCode(in markdown: String, turnNumber: Int) {
            guard markdown.contains("```") else { return }
            let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            var inFence = false
            var lang = ""
            var buffer: [String] = []
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("```") {
                    if !inFence {
                        inFence = true
                        lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                        buffer = []
                    } else {
                        inFence = false
                        let code = buffer.joined(separator: "\n")
                        if !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            counter += 1
                            collected.append(
                                OrbitMacCopyableCodeBlock(
                                    id: "fence:\(turnNumber):\(counter)",
                                    index: counter,
                                    turnNumber: turnNumber,
                                    language: lang,
                                    lineCount: max(1, buffer.count),
                                    preview: makePreview(code),
                                    code: code
                                )
                            )
                        }
                        buffer = []
                    }
                } else if inFence {
                    buffer.append(line)
                }
            }
        }

        for turn in turns {
            let turnNum = Int(turn.turnIndex) + 1
            let segments = turn.displaySegments ?? turn.liveSegments
            var foundSegmentMessage = false
            for seg in segments {
                switch seg {
                case let .assistantMessage(_, item), let .agentMessage(_, item):
                    foundSegmentMessage = true
                    collectFromItem(item, turnNumber: turnNum)
                default:
                    break
                }
            }
            if !foundSegmentMessage {
                collectFromItem(turn.terminalReply ?? turn.lastAssistantReply ?? turn.agentMessage, turnNumber: turnNum)
            }
        }

        return collected.reversed()
    }
}

// MARK: - 6. Archived Conversations Modal Sheet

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

    public init(store: OrbitMacAppStore, onDismiss: @escaping () -> Void) {
        self.store = store
        self.onDismiss = onDismiss
    }

    private var allArchivedItems: [OrbitMacArchivedRowItem] {
        let hostNameById = Dictionary(uniqueKeysWithValues: store.fleet.hosts.map { ($0.hostId, $0.displayName) })
        var rows: [OrbitMacArchivedRowItem] = []
        for (hostId, detail) in store.fleet.hostDetailsById {
            let hostName = hostNameById[hostId] ?? detail.host.displayName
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

    private var filteredItems: [OrbitMacArchivedRowItem] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = allArchivedItems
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
        let rows = filteredItems

        VStack(spacing: 0) {
            OrbitMacSheetHeader(
                icon: "archivebox",
                title: OrbitL10n.tr("Archived Conversations"),
                subtitle: OrbitL10n.fmt("%d archived across fleet", allArchivedItems.count),
                onDismiss: onDismiss
            )

            // Search bar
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
                    .buttonStyle(.plain)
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
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Delete Permanently"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
    }
}
