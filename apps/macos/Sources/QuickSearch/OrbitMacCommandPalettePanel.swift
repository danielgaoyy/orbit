import AppKit
import SwiftUI

// MARK: - Raycast-Inspired Floating Glass Command Palette (`⌘K`)

enum OrbitMacPaletteAction: Equatable {
    case newSession
    case toggleSidebar
    case toggleInspector
    case openSettings
    case refreshFleet
    case selectSession(hostId: String, agentId: String)
    case selectHost(hostId: String)
}

@MainActor
final class OrbitMacCommandPalettePanel: NSPanel {
    private let store: OrbitMacAppStore
    private let preferences: OrbitMacWindowPreferences
    private let onAction: (OrbitMacPaletteAction) -> Void
    private var openNonce: Int = 0
    private var hostingView: NSHostingView<OrbitMacCommandPaletteContentView>?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        onAction: @escaping (OrbitMacPaletteAction) -> Void
    ) {
        self.store = store
        self.preferences = preferences
        self.onAction = onAction

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 390),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let visualEffect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 620, height: 390))
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = 14
        visualEffect.layer?.masksToBounds = true

        let content = NSHostingView(rootView: makeContentView())
        content.translatesAutoresizingMaskIntoConstraints = false
        visualEffect.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor),
            content.topAnchor.constraint(equalTo: visualEffect.topAnchor),
            content.bottomAnchor.constraint(equalTo: visualEffect.bottomAnchor),
        ])
        hostingView = content
        contentView = visualEffect
    }

    func presentCentered() {
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            let x = visible.midX - frame.width * 0.5
            let y = visible.minY + visible.height * 0.62 - frame.height * 0.5
            setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            center()
        }
        makeKeyAndOrderFront(nil)
        // Bump openNonce AFTER `makeKeyAndOrderFront` so AppKit first-responder focus always succeeds.
        openNonce &+= 1
        hostingView?.rootView = makeContentView()
    }

    override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }

    override func resignKey() {
        super.resignKey()
        orderOut(nil)
    }

    private func makeContentView() -> OrbitMacCommandPaletteContentView {
        OrbitMacCommandPaletteContentView(
            store: store,
            preferences: preferences,
            openNonce: openNonce,
            onSelect: onAction,
            onDismiss: { [weak self] in self?.orderOut(nil) }
        )
    }
}

/// AppKit `NSTextField` bridge intercepting `↑`/`↓`/`↵`/`Esc` via `control(_:textView:doCommandBy:)`
/// so keyboard navigation works reliably while typing (unlike SwiftUI `TextField` which eats arrows!).
private struct OrbitMacPaletteSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let isDark: Bool
    let focusNonce: Int
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 16, weight: .regular)
        field.placeholderString = placeholder
        field.textColor = isDark ? .orbitHex("#F3F4F8") : .orbitHex("#14161D")
        context.coordinator.field = field
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        field.placeholderString = placeholder
        field.textColor = isDark ? .orbitHex("#F3F4F8") : .orbitHex("#14161D")
        if field.stringValue != text {
            field.stringValue = text
        }
        if context.coordinator.lastFocusNonce != focusNonce {
            context.coordinator.lastFocusNonce = focusNonce
            DispatchQueue.main.async {
                field.window?.makeFirstResponder(field)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: OrbitMacPaletteSearchField
        weak var field: NSTextField?
        var lastFocusNonce: Int = 0

        init(parent: OrbitMacPaletteSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.moveUp(_:)) {
                parent.onMoveUp()
                return true
            }
            if commandSelector == #selector(NSResponder.moveDown(_:)) {
                parent.onMoveDown()
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit()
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

private struct OrbitMacCommandPaletteItem: Identifiable, Equatable {
    let id: String
    let title: String
    let subtitle: String
    let icon: String
    let shortcutHint: String?
    let action: OrbitMacPaletteAction
}

private struct OrbitMacCommandPaletteContentView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let openNonce: Int
    let onSelect: (OrbitMacPaletteAction) -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var query: String = ""
    @State private var selectedIndex: Int = 0

    private var filteredItems: [OrbitMacCommandPaletteItem] {
        var items: [OrbitMacCommandPaletteItem] = [
            OrbitMacCommandPaletteItem(
                id: "cmd.new",
                title: OrbitL10n.tr("New Session"),
                subtitle: OrbitL10n.tr("Start a new conversation"),
                icon: "square.and.pencil",
                shortcutHint: "⌘N",
                action: .newSession
            ),
            OrbitMacCommandPaletteItem(
                id: "cmd.inspector",
                title: OrbitL10n.tr("Toggle Inspector"),
                subtitle: OrbitL10n.tr("Show or hide the right workbench panel"),
                icon: "sidebar.right",
                shortcutHint: "⌘\\",
                action: .toggleInspector
            ),
            OrbitMacCommandPaletteItem(
                id: "cmd.sidebar",
                title: OrbitL10n.tr("Toggle Sidebar"),
                subtitle: OrbitL10n.tr("Show or hide the fleet sidebar"),
                icon: "sidebar.left",
                shortcutHint: "⌥⌘S",
                action: .toggleSidebar
            ),
            OrbitMacCommandPaletteItem(
                id: "cmd.refresh",
                title: OrbitL10n.tr("Refresh Fleet"),
                subtitle: OrbitL10n.tr("Reload hosts, sidebar, and active timeline"),
                icon: "arrow.clockwise",
                shortcutHint: "⌘R",
                action: .refreshFleet
            ),
            OrbitMacCommandPaletteItem(
                id: "cmd.settings",
                title: OrbitL10n.tr("Settings"),
                subtitle: OrbitL10n.tr("Open native Orbit preferences"),
                icon: "gearshape",
                shortcutHint: "⌘,",
                action: .openSettings
            ),
        ]

        // Include paired fleet hosts so multi-host switching is instant via `⌘K`.
        for host in store.fleet.hosts {
            let stateText = (host.connectionState == .onlineDirect || host.connectionState == .onlineRelay)
                ? OrbitL10n.tr("Online")
                : OrbitL10n.tr("Offline")
            items.append(
                OrbitMacCommandPaletteItem(
                    id: "host:\(host.hostId)",
                    title: host.displayName,
                    subtitle: "\(host.hostname) · \(stateText)",
                    icon: "desktopcomputer",
                    shortcutHint: nil,
                    action: .selectHost(hostId: host.hostId)
                )
            )
        }

        if let sidebar = store.fleet.sidebar {
            let allSessions = sidebar.needsAttention
                + sidebar.pinnedConversations
                + sidebar.projects.flatMap { $0.conversations + $0.workspaces.flatMap(\.conversations) }
            var seen: Set<String> = []
            for conv in allSessions where seen.insert(conv.id).inserted {
                let hostName = store.fleet.hosts.first(where: { $0.hostId == conv.hostId })?.displayName ?? conv.hostId
                items.append(
                    OrbitMacCommandPaletteItem(
                        id: "session:\(conv.id)",
                        title: conv.agent.title.isEmpty ? conv.agent.agentId : conv.agent.title,
                        subtitle: "\(hostName) · \(OrbitPathLogic.shortPath(conv.agent.cwd))",
                        icon: "bubble.left.and.text.bubble.right",
                        shortcutHint: nil,
                        action: .selectSession(hostId: conv.hostId, agentId: conv.agent.agentId)
                    )
                )
            }
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Array(items.prefix(15)) }
        return items.filter {
            $0.title.localizedCaseInsensitiveContains(trimmed)
                || $0.subtitle.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let rows = filteredItems

        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                OrbitMacPaletteSearchField(
                    text: $query,
                    placeholder: OrbitL10n.tr("Search sessions, hosts, or commands…"),
                    isDark: palette.isDark,
                    focusNonce: openNonce,
                    onMoveUp: {
                        if !rows.isEmpty {
                            selectedIndex = (selectedIndex - 1 + rows.count) % rows.count
                        }
                    },
                    onMoveDown: {
                        if !rows.isEmpty {
                            selectedIndex = (selectedIndex + 1) % rows.count
                        }
                    },
                    onSubmit: {
                        if rows.indices.contains(selectedIndex) {
                            onSelect(rows[selectedIndex].action)
                        }
                    },
                    onCancel: onDismiss
                )
                .frame(height: 24)
                Text("ESC")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgFaint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 4))
            }
            .padding(.horizontal, 16)
            .frame(height: 50)

            OrbitMacHairline()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { idx, item in
                            let isSelected = idx == selectedIndex
                            Button {
                                onSelect(item.action)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: item.icon)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
                                        .frame(width: 20)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.title)
                                            .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        Text(item.subtitle)
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgMuted)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 8)
                                    if let hint = item.shortcutHint {
                                        Text(hint)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgFaint)
                                    }
                                }
                                .padding(.horizontal, 12)
                                .frame(height: 40)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(isSelected ? palette.activeRowFill : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(item.id)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: selectedIndex) { _, nextIdx in
                    if rows.indices.contains(nextIdx) {
                        proxy.scrollTo(rows[nextIdx].id, anchor: .center)
                    }
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
        )
        .environment(\.orbitPalette, palette)
        .onAppear {
            query = ""
            selectedIndex = 0
        }
        .onChange(of: openNonce) { _, _ in
            query = ""
            selectedIndex = 0
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
    }
}
