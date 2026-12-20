import AppKit
import SwiftUI

// MARK: - Visibility-Gated Shared 60s Relative Clock (Zero Per-Row Tasks)

/// Shared 60-second clock observed directly by `OrbitSidebarRelativeTimeText` without spawning
/// per-row `AsyncStream` / `.task` allocations. Automatically pauses when all sidebar views unmount
/// or when `OrbitMacAppVisibilityState.shared.isVisible` becomes `false` (hidden, minimized,
/// occluded, or tray-only), and refreshes immediately on become-visible and Mac wake.
@MainActor
@Observable
final class OrbitSidebarRelativeClock {
    static let shared = OrbitSidebarRelativeClock()

    var nowEpochSec: TimeInterval = Date().timeIntervalSince1970

    @ObservationIgnored private var activeSidebarCount: Int = 0
    @ObservationIgnored private var timerTask: Task<Void, Never>?
    @ObservationIgnored private let wakeObserver = OrbitNotificationObserverHolder()

    private init() {
        OrbitMacAppVisibilityState.shared.addListener(self) { [weak self] _ in
            self?.syncRunningState()
        }
    }

    func sidebarDidAppear() {
        activeSidebarCount += 1
        syncRunningState()
    }

    func sidebarDidDisappear() {
        activeSidebarCount = max(0, activeSidebarCount - 1)
        syncRunningState()
    }

    private func syncRunningState() {
        let shouldRun = activeSidebarCount > 0 && OrbitMacAppVisibilityState.shared.isVisible
        if shouldRun {
            nowEpochSec = Date().timeIntervalSince1970
            if timerTask == nil {
                startObserving()
            }
        } else {
            stopObserving()
        }
    }

    private func startObserving() {
        stopObserving()
        wakeObserver.observe(
            center: NSWorkspace.shared.notificationCenter,
            name: NSWorkspace.didWakeNotification,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.activeSidebarCount > 0,
                      OrbitMacAppVisibilityState.shared.isVisible else {
                    return
                }
                self.nowEpochSec = Date().timeIntervalSince1970
            }
        }
        timerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 60_000_000_000)
                } catch {
                    return
                }
                guard let self,
                      self.activeSidebarCount > 0,
                      OrbitMacAppVisibilityState.shared.isVisible else {
                    return
                }
                self.nowEpochSec = Date().timeIntervalSince1970
            }
        }
    }

    private func stopObserving() {
        timerTask?.cancel()
        timerTask = nil
        wakeObserver.invalidate()
    }
}

struct OrbitSidebarRelativeTimeText: View {
    let epochSec: TimeInterval
    var fontSize: CGFloat = 11

    @Environment(\.orbitPalette) private var palette
    private let clock = OrbitSidebarRelativeClock.shared

    var body: some View {
        let label = OrbitMacSidebarPresentation.formatCompactRelativeTime(
            epochSec: epochSec,
            nowEpochSec: clock.nowEpochSec
        )
        Text(label)
            .font(.system(size: fontSize))
            .monospacedDigit()
            .foregroundStyle(palette.fgFaint)
    }
}

// MARK: - Zero-Shift AppKit Inline Rename Field & Native NSSearchField Filter Bar

/// Native AppKit `NSTextField` bridge matching sidebar row typography/insets with zero vertical
/// layout shift, auto-focus + select-all, CJK IME composition safety, Enter/blur commit, and Esc cancel.
struct OrbitMacInlineRenameField: NSViewRepresentable {
    let initialText: String
    let placeholder: String
    let fontSize: CGFloat
    let fontWeight: NSFont.Weight
    let textColor: NSColor
    let onCommit: (String) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.stringValue = initialText
        field.placeholderString = placeholder
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.font = NSFont.systemFont(ofSize: fontSize, weight: fontWeight)
        field.textColor = textColor
        context.coordinator.field = field
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
            field.currentEditor()?.selectAll(nil)
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        field.font = NSFont.systemFont(ofSize: fontSize, weight: fontWeight)
        field.textColor = textColor
        field.placeholderString = placeholder
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: OrbitMacInlineRenameField
        weak var field: NSTextField?
        private var didFinish: Bool = false

        init(parent: OrbitMacInlineRenameField) {
            self.parent = parent
        }

        private func finishCommit() {
            guard !didFinish else { return }
            didFinish = true
            let value = field?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if value.isEmpty {
                parent.onCancel()
            } else {
                parent.onCommit(value)
            }
        }

        private func finishCancel() {
            guard !didFinish else { return }
            didFinish = true
            parent.onCancel()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() {
                return false
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                finishCommit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                finishCancel()
                return true
            }
            return false
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard !didFinish else { return }
            // If the field was detached from its window mid-edit (e.g. unmounted because inlineRenameTarget
            // moved to another row or the parent collapsed), do not fire a stale blur commit/cancel.
            guard field?.window != nil else {
                didFinish = true
                return
            }
            finishCommit()
        }
    }
}

/// Native AppKit `NSSearchField` bridge for the collapsible sidebar inline filter bar (`⌘⇧F`),
/// intercepting `↑`/`↓`/`↵`/`Esc` cleanly with CJK IME composition safety and nonce-based auto-focus.
struct OrbitMacSidebarSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusNonce: UInt64
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onSubmit: (_ openInSplit: Bool) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.delegate = context.coordinator
        field.controlSize = .small
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        field.placeholderString = placeholder
        field.stringValue = text
        if let cell = field.cell as? NSSearchFieldCell {
            cell.searchButtonCell = nil
            cell.cancelButtonCell = nil
        }
        context.coordinator.field = field
        context.coordinator.lastFocusNonce = focusNonce
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
        }
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        field.placeholderString = placeholder
        if field.stringValue != text {
            field.stringValue = text
        }
        if context.coordinator.lastFocusNonce != focusNonce {
            context.coordinator.lastFocusNonce = focusNonce
            DispatchQueue.main.async { [weak field] in
                guard let field, let window = field.window else { return }
                window.makeFirstResponder(field)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: OrbitMacSidebarSearchField
        weak var field: NSSearchField?
        var lastFocusNonce: UInt64 = 0

        init(parent: OrbitMacSidebarSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() {
                return false
            }
            if commandSelector == #selector(NSResponder.moveUp(_:)) {
                parent.onMoveUp()
                return true
            }
            if commandSelector == #selector(NSResponder.moveDown(_:)) {
                parent.onMoveDown()
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let openSplit = NSApp.currentEvent?.modifierFlags.contains(.command) == true
                parent.onSubmit(openSplit)
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onCancel()
                return true
            }
            return false
        }
    }
}

// MARK: - Inline Finder-Style "New Group" Creation Row

struct OrbitMacInlineCreateGroupRow: View {
    let hostId: String
    let projectRoot: String
    let moveAgentId: String?
    let sizing: OrbitMacNativeSidebarSizing
    let router: OrbitMacSidebarActionRouter

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "square.stack.3d.up")
                .font(.system(size: sizing.secondaryFontSize, weight: .medium))
                .foregroundStyle(palette.accentSky)
                .frame(width: 16, height: 16)

            OrbitMacInlineRenameField(
                initialText: "",
                placeholder: OrbitL10n.tr("New group name…"),
                fontSize: sizing.titleFontSize,
                fontWeight: .medium,
                textColor: NSColor(palette.fgPrimary),
                onCommit: { title in
                    router.commitInlineCreateGroup(
                        hostId: hostId,
                        projectRoot: projectRoot,
                        title: title,
                        moveAgentId: moveAgentId
                    )
                },
                onCancel: {
                    router.cancelInlineCreateGroup()
                }
            )
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.65))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(palette.accentSky.opacity(0.75), lineWidth: 1)
            )
        }
        .padding(.leading, sizing.horizontalInnerPadding + 10)
        .padding(.trailing, sizing.horizontalInnerPadding)
        .frame(height: sizing.rowHeight)
    }
}
