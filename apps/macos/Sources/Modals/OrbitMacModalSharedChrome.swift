import AppKit
import Foundation
import SwiftUI

// MARK: - Shared Modal Chrome & Formatting Helpers

enum OrbitMacModalFormat {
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

    static func copySecret(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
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
        case "dsh", "deepseek", "deepseek-harness", "deepseek_harness": return .dsh
        case "acp": return .acp
        default: return nil
        }
    }
}

struct OrbitMacSheetHeader: View {
    let icon: String
    let title: String
    let subtitle: String?
    var isCloseDisabled: Bool = false
    let onDismiss: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var isCloseHovered: Bool = false

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(palette.fgPrimary.opacity(0.9))
                .frame(width: 28, height: 28)
                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .tracking(-0.2)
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
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(isCloseHovered ? palette.fgPrimary : palette.fgMuted)
                    .frame(width: 24, height: 24)
                    .background(isCloseHovered ? palette.activeRowFill : Color.clear, in: Circle())
            }
            .buttonStyle(OrbitMacTactilePlainButtonStyle())
            .onHover { isCloseHovered = $0 }
            .disabled(isCloseDisabled)
            .opacity(isCloseDisabled ? 0.4 : 1.0)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel(OrbitL10n.tr("Close"))
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 12)
    }
}

// MARK: - Unified Sheet Backdrop Click-to-Dismiss Monitor & Opt-Out Guard

/// Tracks per-window backdrop-dismiss opt-outs (e.g. Onboarding, in-flight save/execute sheets)
/// using weak window keys so dismissed sheets automatically reclaim their entries with zero leaks.
@MainActor
final class OrbitSheetBackdropDismissPolicy {
    static let shared = OrbitSheetBackdropDismissPolicy()

    private let disabledReasonsByWindow = NSMapTable<NSWindow, NSMutableSet>.weakToStrongObjects()

    func setDisabled(_ disabled: Bool, reason: ObjectIdentifier, on window: NSWindow?) {
        guard let window else { return }
        if disabled {
            let set = disabledReasonsByWindow.object(forKey: window) ?? NSMutableSet()
            set.add(reason)
            disabledReasonsByWindow.setObject(set, forKey: window)
        } else if let set = disabledReasonsByWindow.object(forKey: window) {
            set.remove(reason)
            if set.count == 0 {
                disabledReasonsByWindow.removeObject(forKey: window)
            }
        }
    }

    func isDisabled(for window: NSWindow) -> Bool {
        guard let set = disabledReasonsByWindow.object(forKey: window) else {
            return false
        }
        return set.count > 0
    }
}

@MainActor
private final class OrbitSheetBackdropDismissProbeNSView: NSView {
    let reasonToken = NSObject()
    private weak var registeredWindow: NSWindow?
    var isDismissDisabled: Bool = false {
        didSet {
            syncRegistration()
        }
    }

    var reasonId: ObjectIdentifier {
        ObjectIdentifier(reasonToken)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncRegistration()
    }

    func syncRegistration() {
        if let prev = registeredWindow, prev !== window {
            OrbitSheetBackdropDismissPolicy.shared.setDisabled(false, reason: reasonId, on: prev)
            registeredWindow = nil
        }
        if let window {
            registeredWindow = window
            OrbitSheetBackdropDismissPolicy.shared.setDisabled(isDismissDisabled, reason: reasonId, on: window)
        }
    }

    func clearRegistration() {
        if let prev = registeredWindow {
            OrbitSheetBackdropDismissPolicy.shared.setDisabled(false, reason: reasonId, on: prev)
            registeredWindow = nil
        }
    }
}

private struct OrbitSheetBackdropDismissProbe: NSViewRepresentable {
    let isDisabled: Bool

    func makeNSView(context: Context) -> OrbitSheetBackdropDismissProbeNSView {
        let view = OrbitSheetBackdropDismissProbeNSView(frame: .zero)
        view.isHidden = true
        view.isDismissDisabled = isDisabled
        return view
    }

    func updateNSView(_ nsView: OrbitSheetBackdropDismissProbeNSView, context: Context) {
        if nsView.isDismissDisabled != isDisabled {
            nsView.isDismissDisabled = isDisabled
        } else {
            nsView.syncRegistration()
        }
    }

    static func dismantleNSView(_ nsView: OrbitSheetBackdropDismissProbeNSView, coordinator: ()) {
        nsView.clearRegistration()
    }
}

extension View {
    /// Prevents clicking the dimmed parent-window backdrop from dismissing the hosting sheet
    /// (for example, Onboarding or sheets with in-flight save/execute mutations).
    func orbitSheetBackdropDismissDisabled(_ disabled: Bool = true) -> some View {
        background(
            OrbitSheetBackdropDismissProbe(isDisabled: disabled)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        )
    }
}

/// Global AppKit local mouse-down monitor enabling click-on-dimmed-backdrop dismissal uniformly
/// across `OrbitMacSettingsSheetWindow` and all SwiftUI `.sheet(...)` modals while preserving:
/// - nested modal stack ordering (never skips a child sheet or closes its parent),
/// - system panels (`NSOpenPanel` / `NSSavePanel` / `NSAlert`),
/// - explicit opt-outs (`.orbitSheetBackdropDismissDisabled(...)`, e.g. Onboarding),
/// - SwiftUI `.interactiveDismissDisabled(...)` (via `cancelOperation(nil)`), and
/// - click consumption (`return nil`) so clicks never leak through to controls underneath.
@MainActor
final class OrbitSheetBackdropDismissMonitor {
    static let shared = OrbitSheetBackdropDismissMonitor()

    private let monitorHolder = OrbitEventMonitorHolder()

    func start() {
        guard !monitorHolder.isActive else { return }
        monitorHolder.installLocal(matching: .leftMouseDown) { [weak self] event in
            guard let self else { return event }
            return self.handleMouseDown(event)
        }
    }

    func stop() {
        monitorHolder.invalidate()
    }

    func handleMouseDown(_ event: NSEvent) -> NSEvent? {
        guard event.type == .leftMouseDown,
              let clickedWindow = event.window,
              let attachedSheet = clickedWindow.attachedSheet,
              attachedSheet.isVisible,
              !attachedSheet.isMiniaturized else {
            return event
        }

        // Ignore clicks whose screen coordinate lands inside the sheet itself.
        let screenPoint = clickedWindow.convertPoint(toScreen: event.locationInWindow)
        if attachedSheet.frame.contains(screenPoint) {
            return event
        }

        // Never auto-dismiss native system panels (`NSOpenPanel`, `NSSavePanel`, `NSAlert`).
        if Self.isSystemModalPanel(attachedSheet) {
            return event
        }

        // When a nested sheet is stacked on top of `attachedSheet`, swallow grandparent backdrop
        // clicks without bypassing or closing the intermediate sheet (matches Tauri Desktop).
        if attachedSheet.attachedSheet != nil {
            return nil
        }

        // Respect explicit opt-outs (Onboarding) and in-flight save/execute guards.
        if OrbitSheetBackdropDismissPolicy.shared.isDisabled(for: attachedSheet) {
            return nil
        }

        if let settingsSheet = attachedSheet as? OrbitMacSettingsSheetWindow {
            guard settingsSheet.isPresentedAsSheet else { return event }
            if settingsSheet.canDismissOnBackdropClick?() == false {
                return nil
            }
            settingsSheet.onDismissSheet?()
            return nil
        }

        // `cancelOperation(nil)` updates SwiftUI `.sheet` bindings, fires `.onDismiss`, and
        // honors `.interactiveDismissDisabled(true)` natively without leaving stale sheet state.
        attachedSheet.cancelOperation(nil)
        return nil
    }

    private static func isSystemModalPanel(_ window: NSWindow) -> Bool {
        if window is NSOpenPanel || window is NSSavePanel {
            return true
        }
        let className = NSStringFromClass(type(of: window))
        return className.contains("Alert")
            || className.contains("OpenPanel")
            || className.contains("SavePanel")
    }
}
