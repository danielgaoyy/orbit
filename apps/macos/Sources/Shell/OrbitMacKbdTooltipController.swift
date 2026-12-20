import AppKit
import SwiftUI

// MARK: - Linear-Grade Floating Shortcut Tooltip Controller & Modifier

extension View {
    /// Linear-style floating dark/light tooltip displaying a concise action label alongside
    /// structured keycap badges (`⌘K`, `⇧Tab`, etc.) without clipping inside scroll views or stealing focus.
    func orbitKbdTooltip(_ title: String, shortcut: String? = nil) -> some View {
        modifier(OrbitMacKbdTooltipModifier(title: title, shortcut: shortcut))
    }
}

/// Non-activating AppKit floating panel displaying Linear-style action + keycap tooltips
/// that never clip inside ScrollViews and never steal keyboard focus.
@MainActor
final class OrbitMacKbdTooltipController {
    static let shared = OrbitMacKbdTooltipController()

    private var panel: NSPanel?
    private var showTask: Task<Void, Never>?
    private var activeToken: UUID?
    private let dismissalObservers = OrbitNotificationObserverHolder()
    private let transientInputMonitor = OrbitEventMonitorHolder()

    private init() {
        installDismissalObservers()
    }

    private func installDismissalObservers() {
        let names: [Notification.Name] = [
            NSScrollView.willStartLiveScrollNotification,
            NSWindow.willMoveNotification,
            NSWindow.didResizeNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.willCloseNotification,
            NSApplication.didResignActiveNotification,
        ]
        for name in names {
            dismissalObservers.observe(name: name, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.hide()
                }
            }
        }
    }

    private func installTransientInputMonitorIfNeeded() {
        guard !transientInputMonitor.isActive else { return }
        transientInputMonitor.installLocal(
            matching: [.keyDown, .scrollWheel, .leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            self?.hide()
            return event
        }
    }

    private func removeTransientInputMonitor() {
        transientInputMonitor.invalidate()
    }

    private struct TooltipContentView: View {
        let title: String
        let shortcut: String?
        let palette: OrbitPalette

        var body: some View {
            HStack(spacing: 7) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                if let shortcut, !shortcut.isEmpty {
                    OrbitMacKbdBadge(shortcut, compact: true)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(palette.overlay)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(palette.borderDefault, lineWidth: 0.5)
            )
            .shadow(color: Color.black.opacity(palette.isDark ? 0.42 : 0.14), radius: 10, y: 4)
            .environment(\.orbitPalette, palette)
            .fixedSize()
        }
    }

    func scheduleShow(
        token: UUID,
        title: String,
        shortcut: String?,
        anchorScreenRect: NSRect,
        palette: OrbitPalette
    ) {
        if OrbitMacScrollPhysicsController.shared.isActivelyScrolling
            || OrbitStageLiveScrollTracker.shared.hasActiveLiveScroll {
            return
        }
        showTask?.cancel()
        activeToken = token
        showTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 420_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled,
                  activeToken == token,
                  NSApp.isActive,
                  !OrbitMacScrollPhysicsController.shared.isActivelyScrolling,
                  !OrbitStageLiveScrollTracker.shared.hasActiveLiveScroll else {
                return
            }
            present(title: title, shortcut: shortcut, anchorScreenRect: anchorScreenRect, palette: palette)
        }
    }

    func hide(token: UUID? = nil) {
        if let token, activeToken != token {
            return
        }
        showTask?.cancel()
        showTask = nil
        activeToken = nil
        removeTransientInputMonitor()
        panel?.orderOut(nil)
    }

    private func present(
        title: String,
        shortcut: String?,
        anchorScreenRect: NSRect,
        palette: OrbitPalette
    ) {
        let hosting = NSHostingView(rootView: TooltipContentView(title: title, shortcut: shortcut, palette: palette))
        let fitting = hosting.fittingSize
        let size = NSSize(width: ceil(fitting.width) + 2, height: ceil(fitting.height) + 2)
        hosting.frame = NSRect(origin: .zero, size: size)

        let tipPanel: NSPanel
        if let existing = panel {
            tipPanel = existing
        } else {
            let created = NSPanel(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            created.isOpaque = false
            created.backgroundColor = .clear
            created.hasShadow = false
            created.ignoresMouseEvents = true
            created.level = .statusBar
            created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            created.hidesOnDeactivate = true
            panel = created
            tipPanel = created
        }

        tipPanel.contentView = hosting
        tipPanel.setContentSize(size)

        let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchorScreenRect) }) ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let gap: CGFloat = 6
        var originX = anchorScreenRect.midX - size.width * 0.5
        originX = max(visibleFrame.minX + 8, min(originX, visibleFrame.maxX - size.width - 8))
        var originY = anchorScreenRect.maxY + gap
        if originY + size.height > visibleFrame.maxY - 8 {
            originY = anchorScreenRect.minY - size.height - gap
        }
        originY = max(visibleFrame.minY + 8, originY)

        tipPanel.setFrameOrigin(NSPoint(x: round(originX), y: round(originY)))
        installTransientInputMonitorIfNeeded()
        tipPanel.orderFront(nil)
    }
}

private struct OrbitMacTooltipAnchorReader: NSViewRepresentable {
    let onFrameProvider: (@escaping @MainActor () -> NSRect?) -> Void

    final class ProbeView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView(frame: .zero)
        DispatchQueue.main.async { [weak view] in
            onFrameProvider { [weak view] in
                guard let view, let window = view.window else { return nil }
                let rectInWindow = view.convert(view.bounds, to: nil)
                return window.convertToScreen(rectInWindow)
            }
        }
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {}
}

private struct OrbitMacKbdTooltipModifier: ViewModifier {
    let title: String
    let shortcut: String?

    @Environment(\.orbitPalette) private var palette
    @State private var token = UUID()
    @State private var screenRectProvider: (@MainActor () -> NSRect?)?

    func body(content: Content) -> some View {
        content
            .background(
                OrbitMacTooltipAnchorReader { provider in
                    screenRectProvider = provider
                }
            )
            .onHover { hovering in
                if hovering, let rect = screenRectProvider?() {
                    OrbitMacKbdTooltipController.shared.scheduleShow(
                        token: token,
                        title: title,
                        shortcut: shortcut,
                        anchorScreenRect: rect,
                        palette: palette
                    )
                } else {
                    OrbitMacKbdTooltipController.shared.hide(token: token)
                }
            }
            .simultaneousGesture(
                TapGesture().onEnded {
                    OrbitMacKbdTooltipController.shared.hide(token: token)
                }
            )
            .onDisappear {
                OrbitMacKbdTooltipController.shared.hide(token: token)
            }
            .accessibilityHint(shortcut.map { "\(title) (\($0))" } ?? title)
    }
}
