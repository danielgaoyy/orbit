import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - Orbital Quiet Precision Shared Inspector Chrome Primitives (`docs/design/side-panel.md`)

/// Canonical 32pt lightweight secondary utility ribbon for Right Inspector workbench panes.
/// Blends seamlessly into `palette.canvas` beneath the unified 52pt Liquid Glass `NSToolbar`
/// tab strip (zero heavy gray slab stacking).
struct OrbitInspectorPaneHeader<Content: View>: View {
    let palette: OrbitPalette
    var height: CGFloat = 32
    var horizontalPadding: CGFloat = 12
    var showBottomHairline: Bool = true
    @ViewBuilder let content: () -> Content

    init(
        palette: OrbitPalette,
        height: CGFloat = 32,
        horizontalPadding: CGFloat = 12,
        showBottomHairline: Bool = true,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.palette = palette
        self.height = height
        self.horizontalPadding = horizontalPadding
        self.showBottomHairline = showBottomHairline
        self.content = content
    }

    init<Leading: View, Trailing: View>(
        palette: OrbitPalette,
        height: CGFloat = 32,
        horizontalPadding: CGFloat = 12,
        showBottomHairline: Bool = true,
        @ViewBuilder leading: @escaping () -> Leading,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) where Content == HStack<TupleView<(Leading, Spacer, Trailing)>> {
        self.palette = palette
        self.height = height
        self.horizontalPadding = horizontalPadding
        self.showBottomHairline = showBottomHairline
        self.content = {
            HStack(spacing: 6) {
                leading()
                Spacer(minLength: 4)
                trailing()
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                content()
            }
            .padding(.horizontal, horizontalPadding)
            .frame(height: height)
            .background(palette.canvas)

            if showBottomHairline {
                OrbitMacHairline()
            }
        }
    }
}

/// Quiet 24×24pt monochrome icon action button (hover-aware, zero resting chrome clutter).
struct OrbitInspectorIconButton: View {
    let systemName: String
    let palette: OrbitPalette
    var isActive: Bool = false
    var isDisabled: Bool = false
    var activeColor: Color? = nil
    var restingTint: Color? = nil
    var hoverTint: Color? = nil
    var size: CGFloat = 24
    var iconSize: CGFloat = 11
    var tooltip: String? = nil
    let action: () -> Void

    @State private var isHovered: Bool = false

    init(
        systemName: String,
        palette: OrbitPalette,
        isActive: Bool = false,
        activeColor: Color? = nil,
        hoverTint: Color? = nil,
        size: CGFloat = 24,
        iconSize: CGFloat = 11,
        isDisabled: Bool = false,
        tooltip: String? = nil,
        action: @escaping () -> Void
    ) {
        self.systemName = systemName
        self.palette = palette
        self.isActive = isActive
        self.activeColor = activeColor
        self.restingTint = nil
        self.hoverTint = hoverTint
        self.size = size
        self.iconSize = iconSize
        self.isDisabled = isDisabled
        self.tooltip = tooltip
        self.action = action
    }

    init(
        systemName: String,
        help: String? = nil,
        isActive: Bool = false,
        isDisabled: Bool = false,
        tint: Color? = nil,
        hoverTint: Color? = nil,
        size: CGFloat = 24,
        iconSize: CGFloat = 11,
        palette: OrbitPalette,
        action: @escaping () -> Void
    ) {
        self.systemName = systemName
        self.palette = palette
        self.isActive = isActive
        self.isDisabled = isDisabled
        self.activeColor = tint
        self.restingTint = tint
        self.hoverTint = hoverTint
        self.size = size
        self.iconSize = iconSize
        self.tooltip = help
        self.action = action
    }

    var body: some View {
        let fg: Color = {
            if isDisabled { return palette.fgFaint.opacity(0.6) }
            if isActive { return activeColor ?? palette.fgPrimary }
            if isHovered, let hoverTint { return hoverTint }
            if let restingTint { return restingTint }
            if isHovered { return palette.fgPrimary }
            return palette.fgMuted
        }()
        let bg: Color = {
            if isActive { return palette.activeRowFill }
            if isHovered && !isDisabled {
                if let hoverTint {
                    return hoverTint.opacity(0.11)
                }
                return palette.subtleFill
            }
            return .clear
        }()

        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: isActive ? .semibold : .medium))
                .foregroundStyle(fg)
                .frame(width: size, height: size)
                .background(bg, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
        .help(tooltip ?? "")
    }
}

/// Quiet compact 24pt segmented pill bar using integer 11pt typography (never clips at 320pt).
struct OrbitInspectorSegmentedControl<Option: Hashable>: View {
    struct Segment: Identifiable {
        var id: Option { value }
        let value: Option
        let label: String
        var countBadge: String? = nil

        init(
            id: Option? = nil,
            value: Option,
            label: String,
            countBadge: String? = nil
        ) {
            _ = id
            self.value = value
            self.label = label
            self.countBadge = countBadge
        }
    }

    let segments: [Segment]
    @Binding var selection: Option
    let palette: OrbitPalette

    init(
        segments: [Segment],
        selection: Binding<Option>,
        palette: OrbitPalette
    ) {
        self.segments = segments
        self._selection = selection
        self.palette = palette
    }

    init(
        options: [(value: Option, label: String)],
        selection: Binding<Option>,
        palette: OrbitPalette
    ) {
        self.segments = options.map { Segment(value: $0.value, label: $0.label) }
        self._selection = selection
        self.palette = palette
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(segments) { seg in
                let isSelected = selection == seg.value
                Button {
                    selection = seg.value
                } label: {
                    HStack(spacing: 4) {
                        Text(seg.label)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                        if let badge = seg.countBadge, !badge.isEmpty {
                            Text(badge)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(isSelected ? palette.fgSecondary : palette.fgFaint)
                        }
                    }
                    .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
                    .padding(.horizontal, 9)
                    .frame(height: 20)
                    .background(
                        isSelected ? palette.elevated : Color.clear,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(isSelected ? palette.hairline : Color.clear, lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(palette.subtleFill, in: Capsule())
    }
}

/// Borderless quiet filter field replacing system `NSSearchField` rounded bezels.
struct OrbitInspectorFilterBar: View {
    let placeholder: String
    @Binding var text: String
    let palette: OrbitPalette
    var isFocused: FocusState<Bool>.Binding? = nil
    var onSubmit: (() -> Void)? = nil
    var onEscape: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgMuted)

            Group {
                if let focusBinding = isFocused {
                    TextField(placeholder, text: $text)
                        .focused(focusBinding)
                } else {
                    TextField(placeholder, text: $text)
                }
            }
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .foregroundStyle(palette.fgPrimary)
            .onSubmit {
                onSubmit?()
            }
            .onKeyPress(.escape) {
                if !text.isEmpty {
                    text = ""
                    return .handled
                }
                if let onEscape {
                    onEscape()
                    return .handled
                }
                return .ignored
            }

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgFaint)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Clear Filter"))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(palette.subtleFill, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }
}

/// Non-blocking inline confirmation strip replacing modal `NSAlert` dialogs inside the Inspector.
/// Adapts cleanly to 320pt narrow panes via `ViewThatFits` so action buttons never clip.
struct OrbitInspectorInlineConfirmBar: View {
    let message: String
    let confirmTitle: String
    var secondaryActionTitle: String? = nil
    var cancelTitle: String? = nil
    var isDestructive: Bool = true
    var isSecondaryDestructive: Bool = false
    let palette: OrbitPalette
    var onSecondaryAction: (() -> Void)? = nil
    let onConfirm: () -> Void
    let onCancel: () -> Void

    @ViewBuilder
    private var messageRow: some View {
        HStack(spacing: 6) {
            Image(systemName: isDestructive ? "exclamationmark.triangle.fill" : "questionmark.circle")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isDestructive ? palette.danger : palette.warning)

            Text(message)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        HStack(spacing: 6) {
            Button(cancelTitle ?? OrbitL10n.tr("Cancel"), action: onCancel)
                .buttonStyle(.bordered)
                .controlSize(.mini)

            if let secondaryActionTitle, let onSecondaryAction {
                Button(secondaryActionTitle, action: onSecondaryAction)
                    .buttonStyle(.bordered)
                    .tint(isSecondaryDestructive ? palette.danger : nil)
                    .controlSize(.mini)
            }

            Button(confirmTitle, action: onConfirm)
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle(tint: isDestructive ? palette.danger : palette.primary))
        }
        .fixedSize()
    }

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    messageRow
                    Spacer(minLength: 8)
                    actionButtons
                }

                VStack(alignment: .leading, spacing: 6) {
                    messageRow
                    HStack(spacing: 6) {
                        Spacer(minLength: 0)
                        actionButtons
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background((isDestructive ? palette.danger : palette.warning).opacity(0.09))

            OrbitMacHairline()
        }
    }
}

/// Calm loading / empty / error + Retry state view adhering strictly to the 15/13/11pt integer ramp.
struct OrbitInspectorStateView: View {
    enum Kind {
        case loading
        case empty(systemImage: String)
        case error

        static var empty: Kind {
            .empty(systemImage: "tray")
        }
    }

    let kind: Kind
    let title: String
    var detail: String? = nil
    var retryTitle: String? = nil
    let palette: OrbitPalette
    var onRetry: (() -> Void)? = nil

    init(
        kind: Kind,
        systemImage: String? = nil,
        title: String,
        detail: String? = nil,
        message: String? = nil,
        retryTitle: String? = nil,
        palette: OrbitPalette,
        onRetry: (() -> Void)? = nil
    ) {
        if let systemImage, case .empty = kind {
            self.kind = .empty(systemImage: systemImage)
        } else {
            self.kind = kind
        }
        self.title = title
        self.detail = detail ?? message
        self.retryTitle = retryTitle
        self.palette = palette
        self.onRetry = onRetry
    }

    var body: some View {
        VStack(spacing: 12) {
            switch kind {
            case .loading:
                OrbitMacActivitySpinner(.compact)
            case let .empty(systemImage):
                Image(systemName: systemImage)
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(palette.fgFaint)
            case .error:
                Image(systemName: "exclamationmark.circle")
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(palette.danger)
            }

            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.fgPrimary)
                .multilineTextAlignment(.center)

            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 260)
            }

            if let onRetry {
                Button(retryTitle ?? OrbitL10n.tr("Retry"), action: onRetry)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.top, 4)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
    }
}

// MARK: - Shared Off-Main Async Markdown Preview Helper (Zero Main-Thread FFI)

struct OrbitInspectorAsyncMarkdownView: View {
    let markdown: String
    let density: OrbitPlatformDensity
    let compact: Bool
    let store: OrbitMacAppStore
    var cacheKey: String = ""
    var scope: OrbitInspectorTabScopeContext? = nil
    var streaming: Bool = false
    var virtualized: Bool = false
    var preferLightweightTables: Bool? = nil
    var externalRouter: OrbitMacStageActionRouter? = nil

    @State private var parsedBlocks: [FfiRichBlock] = []
    @State private var parsedRevision: UInt64 = 0
    @State private var fallbackDirectivesText: String = ""
    @State private var lastParsedKey: String = ""
    @State private var lastStreamingParseAt: CFAbsoluteTime = 0
    @State private var router: OrbitMacStageActionRouter

    init(
        markdown: String,
        density: OrbitPlatformDensity,
        compact: Bool = true,
        store: OrbitMacAppStore,
        cacheKey: String = "",
        scope: OrbitInspectorTabScopeContext? = nil,
        streaming: Bool = false,
        virtualized: Bool = false,
        preferLightweightTables: Bool? = nil,
        externalRouter: OrbitMacStageActionRouter? = nil
    ) {
        self.markdown = markdown
        self.density = density
        self.compact = compact
        self.store = store
        self.cacheKey = cacheKey
        self.scope = scope
        self.streaming = streaming
        self.virtualized = virtualized
        self.preferLightweightTables = preferLightweightTables
        self.externalRouter = externalRouter
        self._router = State(initialValue: externalRouter ?? Self.makeRouter(store: store, scope: scope))
    }

    var body: some View {
        let baseKey = cacheKey.isEmpty ? "\(markdown.utf8.count)::\(markdown.hashValue)" : cacheKey
        let taskKey = "\(baseKey)::\(streaming ? 1 : 0)"
        let resolvedFallback: String = {
            if !parsedBlocks.isEmpty || !fallbackDirectivesText.isEmpty {
                return fallbackDirectivesText
            }
            return (streaming || lastParsedKey == taskKey) ? markdown : ""
        }()
        let resolvedContentVersion: UInt64? = (!streaming && lastParsedKey == taskKey && !parsedBlocks.isEmpty)
            ? OrbitMacStageMarkdownView.stableContentVersion(
                scopeKey: "inspector-md::\(taskKey)",
                seq: 0,
                text: markdown,
                blockCount: parsedBlocks.count
            )
            : nil
        OrbitMacStageMarkdownView(
            blocks: parsedBlocks,
            fallbackText: resolvedFallback,
            density: density,
            compact: compact,
            highlightQuery: "",
            isStreaming: streaming,
            virtualized: virtualized,
            preferLightweightTables: preferLightweightTables,
            contentVersion: resolvedContentVersion,
            router: externalRouter ?? router
        )
        .equatable()
        .onChange(of: scope) { _, nextScope in
            if externalRouter == nil {
                router = Self.makeRouter(store: store, scope: nextScope)
            }
        }
        .task(id: taskKey) {
            guard taskKey != lastParsedKey else { return }
            let raw = markdown
            let isStreaming = streaming
            guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                parsedBlocks = []
                fallbackDirectivesText = ""
                parsedRevision &+= 1
                lastParsedKey = taskKey
                return
            }
            if isStreaming && !parsedBlocks.isEmpty {
                let throttleInterval: CFAbsoluteTime = 0.060
                let elapsed = CFAbsoluteTimeGetCurrent() - lastStreamingParseAt
                if elapsed < throttleInterval {
                    let sleepNs = UInt64(max(1.0, (throttleInterval - elapsed) * 1_000_000_000))
                    do {
                        try await Task.sleep(nanoseconds: sleepNs)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                }
            }
            if isStreaming {
                lastStreamingParseAt = CFAbsoluteTimeGetCurrent()
            }
            let blocks: [FfiRichBlock] = await OrbitCoreExecutor.shared.run(lane: .utility) {
                parseMarkdownPreview(markdown: raw, streaming: isStreaming)
            }
            guard !Task.isCancelled else { return }
            fallbackDirectivesText = OrbitMacStageMarkdownView.containsInlineDirectiveOpenTag(raw) ? raw : ""
            parsedBlocks = blocks
            parsedRevision &+= 1
            lastParsedKey = taskKey
        }
    }

    @MainActor
    static func makeRouter(
        store: OrbitMacAppStore,
        scope: OrbitInspectorTabScopeContext?
    ) -> OrbitMacStageActionRouter {
        OrbitMacStageActionRouter(
            onOpenFile: { [weak store] path in
                guard let store else { return }
                if let scope {
                    scope.openInspectorTab(.fileViewer, title: OrbitPathLogic.basename(path), targetId: path, store: store)
                } else {
                    store.openInspectorTab(.fileViewer, title: OrbitPathLogic.basename(path), targetId: path)
                }
            },
            onOpenDiff: { [weak store] path in
                guard let store else { return }
                if let scope {
                    scope.openInspectorTab(.review, title: OrbitL10n.tr("sidePanel.actionReview", defaultValue: "Review"), targetId: path, store: store)
                } else {
                    store.openInspectorTab(.review, title: OrbitL10n.tr("sidePanel.actionReview", defaultValue: "Review"), targetId: path)
                }
            },
            onOpenSubagent: { [weak store] hostId, agentId in
                guard let store else { return }
                if let scope {
                    scope.openInspectorTab(.subagent, title: OrbitL10n.tr("Subagent"), targetId: "\(hostId)::\(agentId)", store: store)
                } else {
                    store.openInspectorTab(.subagent, title: OrbitL10n.tr("Subagent"), targetId: "\(hostId)::\(agentId)")
                }
            },
            onOpenLink: { raw in
                if let url = URL(string: raw), OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
                    NSWorkspace.shared.open(url)
                }
            },
            onOpenMedia: { [weak store] pathOrUrl, alt, kind in
                guard let store else { return }
                store.openMediaPreview(
                    pathOrUrl: pathOrUrl,
                    alt: alt,
                    mediaKind: kind,
                    hostId: scope?.hostId,
                    cwd: scope?.effectiveCwd
                )
            },
            onResolveMediaURL: { [weak store] pathOrUrl in
                guard let store else { return nil }
                return await store.resolveMediaURLAsync(
                    pathOrUrl: pathOrUrl,
                    hostId: scope?.hostId,
                    cwd: scope?.effectiveCwd
                )
            },
            store: store,
            onOpenFileAtLine: { [weak store] path, line, endLine, col in
                guard let store else { return }
                if let scope {
                    scope.openFileAtLocation(path: path, line: line, endLine: endLine, column: col, store: store)
                } else {
                    store.openFileAtLocation(path: path, line: line, endLine: endLine, column: col)
                }
            },
            onOpenBrowser: { [weak store] raw in
                guard let store else { return }
                if let scope {
                    scope.openInspectorTab(.browser, title: OrbitL10n.tr("Browser"), targetId: raw, store: store)
                } else {
                    store.openInspectorTab(.browser, title: OrbitL10n.tr("Browser"), targetId: raw)
                }
            }
        )
    }
}

@MainActor
func orbitAppendInspectorTextToComposer(
    _ text: String,
    store: OrbitMacAppStore,
    toastMessage: String? = nil
) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    if store.composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        store.composer.text = trimmed
    } else {
        store.composer.text = "\(store.composer.text)\n\n\(trimmed)"
    }
    store.scheduleComposerDraftPersist()
    if let toastMessage {
        store.showToast(toastMessage, style: .success)
    }
}

func orbitFormatInspectorByteSize(_ bytes: UInt64) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    if bytes < 1024 * 1024 {
        return String(format: "%.1f KB", Double(bytes) / 1024.0)
    }
    return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
}
