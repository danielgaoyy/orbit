import AppKit
import Foundation
import SwiftUI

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
            // Serene top chrome: minimal 4-segment progress indicator + quiet close button
            ZStack {
                HStack(spacing: 6) {
                    ForEach(0..<4, id: \.self) { idx in
                        let isCurrent = idx == step
                        let isDone = idx < step
                        Button {
                            withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                                step = idx
                            }
                        } label: {
                            Capsule()
                                .fill(
                                    isCurrent
                                        ? palette.fgPrimary
                                        : (isDone ? palette.direct.opacity(0.75) : palette.fgFaint.opacity(0.28))
                                )
                                .frame(width: isCurrent ? 28 : 10, height: 4)
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .orbitPointingHandCursor()
                        .help(stepLabel(for: idx))
                    }
                }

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
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 6)

            // Main stage content
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let actionError {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 12))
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
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(palette.danger.opacity(0.11), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    Group {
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
                    .id(step)
                    .transition(.opacity)
                }
                .padding(.horizontal, 30)
                .padding(.top, 6)
                .padding(.bottom, 22)
            }
            .orbitGlassScrollEdgeEffect(.vertical)

            // Calm footer action bar
            HStack(spacing: 10) {
                Button(OrbitL10n.tr("Skip Setup")) {
                    finishOnboarding()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.fgMuted)
                .orbitPointingHandCursor()

                Spacer()

                if step > 0 {
                    onboardingActionButton(
                        title: OrbitL10n.tr("Back"),
                        systemImage: nil,
                        isPrimary: false,
                        palette: palette
                    ) {
                        withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                            step = max(0, step - 1)
                        }
                    }
                }

                if step < 3 {
                    onboardingActionButton(
                        title: OrbitL10n.tr("Continue"),
                        systemImage: "arrow.right",
                        isPrimary: true,
                        palette: palette
                    ) {
                        withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                            step = min(3, step + 1)
                        }
                    }
                } else {
                    onboardingActionButton(
                        title: OrbitL10n.tr("Start Using Orbit"),
                        systemImage: "arrow.right",
                        isPrimary: true,
                        palette: palette
                    ) {
                        finishOnboarding()
                        if let firstProject = addedProjects.first {
                            store.startNewSessionDraft(hostId: localHost?.hostId, cwd: firstProject)
                        }
                    }
                }
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 16)
        }
        .frame(width: 640, height: 540)
        .background(palette.canvas)
        .environment(\.orbitPalette, palette)
        .orbitSheetBackdropDismissDisabled(true)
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

    private func onboardingActionButton(
        title: String,
        systemImage: String?,
        isPrimary: Bool,
        palette: OrbitPalette,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 12.5, weight: isPrimary ? .semibold : .medium))
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: .semibold))
                }
            }
            .foregroundStyle(isPrimary ? palette.onPrimary : palette.fgPrimary)
            .padding(.horizontal, isPrimary ? 16 : 14)
            .frame(height: 30)
            .background(
                Capsule().fill(isPrimary ? palette.primary : palette.subtleFill)
            )
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
    }

    private func onboardingHeroHeader(
        icon: String? = nil,
        usesAppIcon: Bool = false,
        title: String,
        subtitle: String,
        palette: OrbitPalette
    ) -> some View {
        VStack(spacing: 10) {
            if usesAppIcon, let appIcon = NSApp?.applicationIconImage {
                Image(nsImage: appIcon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 58, height: 58)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .shadow(color: Color.black.opacity(palette.isDark ? 0.35 : 0.12), radius: 14, x: 0, y: 6)
            } else if let icon {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(palette.subtleFill)
                        .frame(width: 48, height: 48)
                    Image(systemName: icon)
                        .font(.system(size: 21, weight: .light))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(palette.fgPrimary.opacity(0.9))
                }
            }

            VStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 22, weight: .semibold))
                    .tracking(-0.4)
                    .foregroundStyle(palette.fgPrimary)
                    .multilineTextAlignment(.center)
                Text(subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgMuted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 2)
    }

    private func onboardingGroupedContainer<Content: View>(
        palette: OrbitPalette,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(spacing: 0) {
            content()
        }
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.isDark ? Color.white.opacity(0.045) : Color.black.opacity(0.028))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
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
        VStack(spacing: 18) {
            onboardingHeroHeader(
                usesAppIcon: true,
                title: OrbitL10n.tr("Welcome to Orbit"),
                subtitle: stepSubtitle(for: 0),
                palette: palette
            )

            // Live local daemon status capsule (or one-click connect)
            HStack(spacing: 8) {
                if isLocalHostOnline {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(palette.direct)
                            .frame(width: 7, height: 7)
                        Text(localHost?.displayName ?? localMachineInfo?.hostname ?? OrbitL10n.tr("This Mac"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                        if let version = localHost?.daemonVersion, !version.isEmpty {
                            Text("· v\(version)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(palette.direct.opacity(palette.isDark ? 0.14 : 0.09), in: Capsule())
                } else {
                    Button {
                        Task { @MainActor in await connectLocalMachine() }
                    } label: {
                        HStack(spacing: 6) {
                            if isPairingLocal {
                                OrbitMacActivitySpinner(.inline)
                            } else {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            Text(isPairingLocal ? OrbitL10n.tr("Connecting…") : OrbitL10n.tr("Connect This Mac"))
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(palette.onPrimary)
                        .padding(.horizontal, 14)
                        .frame(height: 28)
                        .background(palette.primary, in: Capsule())
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                    .orbitPointingHandCursor()
                }
            }
            .frame(maxWidth: .infinity)

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(OrbitL10n.tr("Detected AI CLI Harnesses"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                    if isProbingReadiness {
                        OrbitMacActivitySpinner(.inline)
                    } else {
                        Button {
                            Task { @MainActor in await probeLocalEnvironment(force: true) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 22, height: 22)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .orbitPointingHandCursor()
                        .help(OrbitL10n.tr("Re-check"))
                    }
                }
                .padding(.horizontal, 4)

                onboardingGroupedContainer(palette: palette) {
                    if readinessRows.isEmpty {
                        Text(
                            isProbingReadiness
                                ? OrbitL10n.tr("Scanning local CLI harnesses…")
                                : OrbitL10n.tr("Install Claude Code, Codex, Antigravity, or Gemini CLI to launch local agents.")
                        )
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 18)
                        .frame(maxWidth: .infinity, alignment: .center)
                    } else {
                        ForEach(Array(readinessRows.enumerated()), id: \.element.id) { idx, row in
                            if idx > 0 {
                                OrbitMacHairline()
                                    .padding(.leading, 44)
                            }
                            readinessRowCard(row, palette: palette)
                        }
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
            if !row.installed { return palette.fgFaint }
            if row.isAuthenticated { return palette.direct }
            if row.isUnauthenticated { return palette.warning }
            return palette.accentSky
        }()
        let commandHint = row.installed ? row.login_hint : row.install_hint
        let showHintButton = (!row.installed || row.isUnauthenticated) && !commandHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return HStack(spacing: 12) {
            Group {
                if let provider = OrbitMacModalFormat.parseProviderKind(row.kind) {
                    OrbitProviderIcon(provider: provider, size: 17)
                } else {
                    Image(systemName: "terminal")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                }
            }
            .frame(width: 20, height: 20)

            Text(row.display_name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)

            if let path = row.executable_path, !path.isEmpty {
                Text(OrbitPathLogic.shortPath(path))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgFaint)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            if showHintButton {
                let isCopied = copiedHintId == row.id
                Button {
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
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .medium))
                        Text(isCopied ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy Cmd"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(isCopied ? palette.direct : palette.fgSecondary)
                    .padding(.horizontal, 9)
                    .frame(height: 22)
                    .background(palette.subtleFill, in: Capsule())
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .orbitPointingHandCursor()
            }

            HStack(spacing: 5) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 6, height: 6)
                Text(statusLabel)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(row.installed ? statusColor : palette.fgMuted)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
    }

    @ViewBuilder
    private func stepTwoAddProject(palette: OrbitPalette) -> some View {
        VStack(spacing: 18) {
            onboardingHeroHeader(
                icon: "folder.badge.plus",
                title: OrbitL10n.tr("Add Your First Project Folder"),
                subtitle: stepSubtitle(for: 1),
                palette: palette
            )

            HStack(spacing: 10) {
                onboardingActionButton(
                    title: OrbitL10n.tr("Choose Folder…"),
                    systemImage: "folder",
                    isPrimary: true,
                    palette: palette
                ) {
                    chooseProjectFolder()
                }

                onboardingActionButton(
                    title: isInstallingCli ? OrbitL10n.tr("Installing…") : OrbitL10n.tr("Install `orbit` CLI to PATH"),
                    systemImage: "terminal",
                    isPrimary: false,
                    palette: palette
                ) {
                    Task { @MainActor in await installBundledCli() }
                }
            }

            if let cliInstallStatus {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.direct)
                    Text(cliInstallStatus)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            if !addedProjects.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(OrbitL10n.tr("Added Projects"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 4)
                    onboardingGroupedContainer(palette: palette) {
                        ForEach(Array(addedProjects.enumerated()), id: \.element) { idx, dir in
                            if idx > 0 {
                                OrbitMacHairline()
                                    .padding(.leading, 38)
                            }
                            HStack(spacing: 10) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(palette.direct)
                                    .frame(width: 16)
                                Text(OrbitPathLogic.basename(dir))
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                Text(OrbitPathLogic.shortPath(dir))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgFaint)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .frame(height: 38)
                        }
                    }
                }
            }

            if let hostId = localHost?.hostId,
               let discovered = store.fleet.hostDetailsById[hostId]?.discoveredProjects,
               !discovered.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(OrbitL10n.tr("Discovered Repositories"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 4)
                    onboardingGroupedContainer(palette: palette) {
                        let visibleRepos = Array(discovered.prefix(5))
                        ForEach(Array(visibleRepos.enumerated()), id: \.element.path) { idx, proj in
                            let alreadyAdded = addedProjects.contains(proj.path)
                            if idx > 0 {
                                OrbitMacHairline()
                                    .padding(.leading, 38)
                            }
                            HStack(spacing: 10) {
                                Image(systemName: proj.isGitRepo ? "arrow.triangle.branch" : "folder")
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgMuted)
                                    .frame(width: 16)
                                Text(proj.name)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                Text(OrbitPathLogic.shortPath(proj.path))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgFaint)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 8)
                                Button {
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
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: alreadyAdded ? "checkmark" : "plus")
                                            .font(.system(size: 10, weight: .semibold))
                                        Text(alreadyAdded ? OrbitL10n.tr("Added") : OrbitL10n.tr("Add"))
                                            .font(.system(size: 11, weight: .medium))
                                    }
                                    .foregroundStyle(alreadyAdded ? palette.direct : palette.fgSecondary)
                                    .padding(.horizontal, 9)
                                    .frame(height: 22)
                                    .background(alreadyAdded ? palette.direct.opacity(0.12) : palette.subtleFill, in: Capsule())
                                }
                                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                                .orbitPointingHandCursor(!alreadyAdded)
                            }
                            .padding(.horizontal, 14)
                            .frame(height: 40)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func stepThreeShortcutsAndGestures(palette: OrbitPalette) -> some View {
        let items: [(title: String, chord: String)] = [
            (
                OrbitL10n.tr("Command Palette"),
                store.shortcuts.effectiveChord(for: .commandPalette).macDisplayString
            ),
            (
                OrbitL10n.tr("Quick Open File"),
                store.shortcuts.effectiveChord(for: .quickOpenFile).macDisplayString
            ),
            (
                OrbitL10n.tr("Workspace Directory"),
                store.shortcuts.effectiveChord(for: .openWorkspaceDirectory).macDisplayString
            ),
            (
                OrbitL10n.tr("Next Attention"),
                store.shortcuts.effectiveChord(for: .nextAttention).macDisplayString
            ),
            (
                OrbitL10n.tr("Toggle Inspector"),
                store.shortcuts.effectiveChord(for: .toggleSidePanel).macDisplayString
            ),
            (
                OrbitL10n.tr("Ask Side Question (/btw)"),
                store.shortcuts.effectiveChord(for: .toggleSideQuestion).macDisplayString
            ),
            (
                OrbitL10n.tr("Cycle Permission Mode"),
                store.shortcuts.effectiveChord(for: .cycleMode).macDisplayString
            ),
            (
                OrbitL10n.tr("Global Quick Dispatch"),
                preferences.globalHotkeyPreset.label
            ),
        ]

        VStack(spacing: 18) {
            onboardingHeroHeader(
                icon: "command",
                title: OrbitL10n.tr("Shortcuts"),
                subtitle: stepSubtitle(for: 2),
                palette: palette
            )

            onboardingGroupedContainer(palette: palette) {
                ForEach(0..<4, id: \.self) { rowIdx in
                    if rowIdx > 0 {
                        OrbitMacHairline()
                    }
                    HStack(spacing: 0) {
                        let left = items[rowIdx * 2]
                        let right = items[rowIdx * 2 + 1]
                        shortcutRowCell(title: left.title, chord: left.chord, palette: palette)
                        OrbitMacHairline(axis: .vertical)
                            .frame(height: 22)
                        shortcutRowCell(title: right.title, chord: right.chord, palette: palette)
                    }
                    .frame(height: 44)
                }
            }

            HStack(spacing: 8) {
                Image(systemName: "hand.draw")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgMuted)
                Text(OrbitL10n.tr("Drag files or paste screenshots directly into the Composer. Use ⌘= / ⌘- / ⌘0 anytime to scale the interface."))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                    .multilineTextAlignment(.leading)
            }
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func shortcutRowCell(title: String, chord: String, palette: OrbitPalette) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
            Spacer(minLength: 6)
            OrbitMacKbdBadge(chord, compact: true)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func stepFourMobilePairingAndReady(palette: OrbitPalette) -> some View {
        VStack(spacing: 18) {
            onboardingHeroHeader(
                icon: "iphone.and.arrow.forward",
                title: OrbitL10n.tr("Pair & Ready"),
                subtitle: stepSubtitle(for: 3),
                palette: palette
            )

            if let host = localHost {
                VStack(spacing: 12) {
                    OrbitMacPairingQrCard(store: store, hostId: host.hostId, qrSize: 168)
                }
                .frame(maxWidth: 440)
            } else {
                onboardingGroupedContainer(palette: palette) {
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
        .frame(maxWidth: .infinity)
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
