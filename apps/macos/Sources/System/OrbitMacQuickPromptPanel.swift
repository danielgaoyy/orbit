import AppKit
import Observation
import SwiftUI

// MARK: - Raycast-Style Global Quick Prompt Floating NSPanel (< 50ms Wake, `canBecomeKey = true`)

@MainActor
@Observable
private final class OrbitQuickPromptFocusBox {
    var focusNonce: Int = 0
    var isVisible: Bool = false
}

@MainActor
final class OrbitMacQuickPromptPanel: NSPanel {
    private let focusBox = OrbitQuickPromptFocusBox()
    private weak var previousOrbitKeyWindow: NSWindow?
    private var previousExternalApp: NSRunningApplication?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        onOpenMainWindow: @escaping () -> Void
    ) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 624, height: 168),
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        hidesOnDeactivate = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true

        // Mount SwiftUI hierarchy ONCE so repeated hotkey wakes stay well under 5ms.
        let hostingController = NSHostingController(
            rootView: OrbitMacQuickPromptContentView(
                store: store,
                preferences: preferences,
                focusBox: focusBox,
                onCancel: { [weak self] in self?.cancelAndRestoreFocus() },
                onSubmittedDismiss: { [weak self] in
                    self?.clearSavedFocusTargets()
                    self?.orderOut(nil)
                },
                onOpenWorkspace: { [weak self] in
                    self?.clearSavedFocusTargets()
                    self?.orderOut(nil)
                    onOpenMainWindow()
                }
            )
        )
        hostingController.sizingOptions = []
        contentViewController = hostingController
        contentView?.wantsLayer = true
        contentView?.layer?.cornerRadius = 16
        contentView?.layer?.masksToBounds = true
    }

    func toggleCentered() {
        if isVisible {
            cancelAndRestoreFocus()
            return
        }
        presentCentered()
    }

    func presentCentered() {
        capturePreviousFocusTarget()
        focusBox.isVisible = true
        let pointer = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(pointer) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        if let screen = targetScreen {
            let visible = screen.visibleFrame
            let x = visible.midX - frame.width * 0.5
            let y = visible.maxY - frame.height - 130
            setFrameOrigin(NSPoint(x: x, y: max(visible.minY + 40, y)))
        } else {
            center()
        }
        // Keep panel strictly non-activating so Orbit's background windows never cover the user's active app.
        orderFrontRegardless()
        makeKeyAndOrderFront(nil)
        // Trigger focus strictly AFTER the panel becomes key so initial keyboard input never misses.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isVisible else { return }
            self.focusBox.focusNonce &+= 1
        }
    }

    private func capturePreviousFocusTarget() {
        if NSApp.isActive {
            if let keyWin = NSApp.keyWindow, keyWin !== self {
                previousOrbitKeyWindow = keyWin
            }
            previousExternalApp = nil
        } else {
            previousOrbitKeyWindow = nil
            let frontApp = NSWorkspace.shared.frontmostApplication
            if frontApp?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                previousExternalApp = frontApp
            } else {
                previousExternalApp = nil
            }
        }
    }

    private func clearSavedFocusTargets() {
        previousOrbitKeyWindow = nil
        previousExternalApp = nil
    }

    func cancelAndRestoreFocus() {
        let orbitWin = previousOrbitKeyWindow
        let externalApp = previousExternalApp
        clearSavedFocusTargets()
        orderOut(nil)
        if let orbitWin, orbitWin.isVisible {
            orbitWin.makeKeyAndOrderFront(nil)
        } else if let externalApp, !externalApp.isTerminated {
            externalApp.activate()
        }
    }

    override func orderOut(_ sender: Any?) {
        focusBox.isVisible = false
        super.orderOut(sender)
    }

    override func resignKey() {
        super.resignKey()
        clearSavedFocusTargets()
        orderOut(nil)
    }

    override func cancelOperation(_ sender: Any?) {
        cancelAndRestoreFocus()
    }
}

private struct OrbitMacQuickPromptContentView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var focusBox: OrbitQuickPromptFocusBox
    let onCancel: () -> Void
    let onSubmittedDismiss: () -> Void
    let onOpenWorkspace: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var promptText: String = ""
    @State private var targetNewSession: Bool = false
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        // Gate SwiftUI content strictly on `focusBox.isVisible` so the hidden panel tracks ZERO
        // store/fleet properties during background streaming while keeping sub-5ms hotkey wake.
        if !focusBox.isVisible {
            Color.clear
        } else {
            visibleBody
        }
    }

    @ViewBuilder
    private var visibleBody: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let activeLabel = store.activeAgent.map { $0.title.isEmpty ? $0.agentId : $0.title } ?? OrbitL10n.tr("New Session")

        OrbitMacSurfaceCard(cornerRadius: 16, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.accentSky)
                    Text(OrbitL10n.tr("Orbit Quick Dispatch"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)

                    Picker("", selection: $targetNewSession) {
                        Text("\(OrbitL10n.tr("Active")): \(activeLabel)").tag(false)
                        Text(OrbitL10n.tr("New Agent Session")).tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(maxWidth: 260)

                    Spacer()

                    Button(OrbitL10n.tr("Open Workspace")) {
                        onOpenWorkspace()
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                }

                TextField(
                    OrbitL10n.tr("Ask Orbit anything across your fleet… (↵ Send · Esc Close)"),
                    text: $promptText
                )
                .textFieldStyle(.plain)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(palette.fgPrimary)
                .focused($isFieldFocused)
                .onSubmit { dispatchNow() }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(palette.code, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )

                HStack(spacing: 8) {
                    Text(store.fleet.activeHost?.displayName ?? OrbitL10n.tr("Local Fleet"))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                    Text("↵ \(OrbitL10n.tr("Dispatch")) · Esc \(OrbitL10n.tr("Close"))")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.fgFaint)
                    Button(OrbitL10n.tr("Send")) {
                        dispatchNow()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(14)
        }
        .environment(\.orbitPalette, palette)
        .onAppear { isFieldFocused = true }
        .onChange(of: focusBox.focusNonce) { _, _ in isFieldFocused = true }
        .onExitCommand { onCancel() }
    }

    private func dispatchNow() {
        let trimmed = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let startNew = targetNewSession
        promptText = ""
        onSubmittedDismiss()
        Task { @MainActor in
            await store.dispatchQuickPrompt(trimmed, startNewSession: startNew)
            onOpenWorkspace()
        }
    }
}
