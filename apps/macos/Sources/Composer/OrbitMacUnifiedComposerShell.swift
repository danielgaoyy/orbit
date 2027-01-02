import AppKit
import Observation
import OrbitAppleDesign
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Compact Composer Footer Environment (Unified Main Stage, Subagent, Peer & `/btw`)

private struct OrbitComposerCompactControlsKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    var orbitComposerCompactControls: Bool {
        get { self[OrbitComposerCompactControlsKey.self] }
        set { self[OrbitComposerCompactControlsKey.self] = newValue }
    }
}

private struct OrbitComposerWidthObserverModifier: ViewModifier {
    let onWidthChange: (CGFloat) -> Void

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.onGeometryChange(for: CGFloat.self) { proxy in
                floor(proxy.size.width)
            } action: { nextWidth in
                onWidthChange(nextWidth)
            }
        } else {
            content.background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { onWidthChange(floor(proxy.size.width)) }
                        .onChange(of: floor(proxy.size.width)) { _, nextWidth in
                            onWidthChange(nextWidth)
                        }
                }
            )
        }
    }
}

// MARK: - Canonical Floating Liquid Glass Composer Pill Shell (Main Stage, Subagent, Peer & `/btw` Parity)

/// Single unified Liquid Glass Composer pill shell reused verbatim across **Main Stage**
/// (`OrbitMacComposerBarView`), **Managed Subagent & Mission Peer Split**
/// (`OrbitScopedAgentComposerDock`), and **`/btw` Side Question**
/// (`OrbitSideQuestionRichComposerView`).
/// Guarantees identical `cornerRadius: 20` Tahoe Liquid Glass geometry, editor & bottom toolbar
/// padding, dynamic focus ring, `"Drop files to attach"` overlay, and upward-anchored autocomplete.
struct OrbitMacComposerPillShell<
    TopShelves: View,
    ContextTray: View,
    EditorRow: View,
    RecordingStrip: View,
    ToolbarLeft: View,
    ToolbarRight: View,
    AutocompleteOverlay: View,
    BottomFooter: View
>: View {
    static var pillCornerRadius: CGFloat { 20 }

    let isEditorFocused: Bool
    var isPlanTint: Bool = false
    @Binding var isDropTargeted: Bool
    var dropTypes: [UTType] = [.fileURL]
    let onDropProviders: ([NSItemProvider]) -> Bool
    @ViewBuilder let topShelves: () -> TopShelves
    @ViewBuilder let contextTray: () -> ContextTray
    @ViewBuilder let editorRow: () -> EditorRow
    @ViewBuilder let recordingStrip: () -> RecordingStrip
    @ViewBuilder let toolbarLeft: () -> ToolbarLeft
    @ViewBuilder let toolbarRight: () -> ToolbarRight
    @ViewBuilder let autocompleteOverlay: () -> AutocompleteOverlay
    @ViewBuilder let bottomFooter: (OrbitFooterDensityTier) -> BottomFooter

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isCompactControls: Bool = false
    @State private var footerDensityTier: OrbitFooterDensityTier = .full

    private static var compactControlsEnterWidth: CGFloat { 360 }
    private static var compactControlsExitWidth: CGFloat { 376 }

    private func updateCompactControls(forPillWidth width: CGFloat) {
        guard width.isFinite, width > 1 else { return }
        if isCompactControls {
            if width >= Self.compactControlsExitWidth {
                isCompactControls = false
            }
        } else if width < Self.compactControlsEnterWidth {
            isCompactControls = true
        }
        let nextTier = OrbitComposerTelemetryLogic.resolveDensityTier(forWidth: Double(width))
        if footerDensityTier != nextTier {
            footerDensityTier = nextTier
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topShelves()

            VStack(alignment: .leading, spacing: 0) {
                contextTray()

                editorRow()
                    .padding(
                        .horizontal,
                        OrbitMacComposerLogic.editorHorizontalPadding - OrbitMacComposerLogic.editorCaretClearancePadding
                    )
                    .padding(.top, OrbitMacComposerLogic.editorTopPadding)
                    .padding(.bottom, OrbitMacComposerLogic.editorBottomPadding)

                recordingStrip()

                HStack(spacing: isCompactControls ? 4 : 6) {
                    HStack(spacing: isCompactControls ? 2 : 4) {
                        toolbarLeft()
                    }

                    Spacer(minLength: isCompactControls ? 4 : 8)

                    HStack(spacing: isCompactControls ? 4 : 6) {
                        toolbarRight()
                    }
                }
                .environment(\.orbitComposerCompactControls, isCompactControls)
                .padding(.horizontal, OrbitMacComposerLogic.bottomBarHorizontalPadding)
                .padding(.vertical, OrbitMacComposerLogic.bottomBarVerticalPadding)
            }
            .modifier(OrbitComposerWidthObserverModifier { width in
                updateCompactControls(forPillWidth: width)
            })
            .orbitLiquidGlassSurface(cornerRadius: Self.pillCornerRadius)
            .overlay(alignment: .top) {
                autocompleteOverlay()
            }
            .overlay {
                if !isDropTargeted {
                    let borderColor: Color = {
                        if isPlanTint {
                            return palette.link.opacity(isEditorFocused ? 0.68 : 0.42)
                        }
                        if isEditorFocused {
                            if #available(macOS 26.0, *) {
                                return palette.isDark ? Color.white.opacity(0.18) : Color.black.opacity(0.12)
                            }
                            return palette.focusRing
                        }
                        return Color.clear
                    }()
                    RoundedRectangle(cornerRadius: Self.pillCornerRadius, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: isPlanTint ? 1.0 : (isEditorFocused ? 0.75 : 0.5))
                        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isEditorFocused)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if isDropTargeted {
                    ZStack {
                        RoundedRectangle(cornerRadius: Self.pillCornerRadius, style: .continuous)
                            .fill(palette.primary.opacity(0.08))
                        RoundedRectangle(cornerRadius: Self.pillCornerRadius, style: .continuous)
                            .strokeBorder(palette.primary.opacity(0.8), lineWidth: 1.5)
                        HStack(spacing: 6) {
                            Image(systemName: "tray.and.arrow.down.fill")
                                .font(.system(size: 12, weight: .semibold))
                            Text(OrbitL10n.tr("Drop files to attach"))
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                    }
                    .allowsHitTesting(false)
                }
            }
            .onDrop(of: dropTypes, isTargeted: $isDropTargeted) { providers in
                onDropProviders(providers)
            }

            bottomFooter(footerDensityTier)
        }
        // Keep the Composer pill 100% stationary at the bottom (never animate outer VStack layout
        // across shelves + pill inside AppKit bottom-anchored hosting views).
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isDropTargeted)
    }
}

extension OrbitMacComposerPillShell where BottomFooter == EmptyView {
    init(
        isEditorFocused: Bool,
        isPlanTint: Bool = false,
        isDropTargeted: Binding<Bool>,
        dropTypes: [UTType] = [.fileURL],
        onDropProviders: @escaping ([NSItemProvider]) -> Bool,
        @ViewBuilder topShelves: @escaping () -> TopShelves,
        @ViewBuilder contextTray: @escaping () -> ContextTray,
        @ViewBuilder editorRow: @escaping () -> EditorRow,
        @ViewBuilder recordingStrip: @escaping () -> RecordingStrip,
        @ViewBuilder toolbarLeft: @escaping () -> ToolbarLeft,
        @ViewBuilder toolbarRight: @escaping () -> ToolbarRight,
        @ViewBuilder autocompleteOverlay: @escaping () -> AutocompleteOverlay
    ) {
        self.init(
            isEditorFocused: isEditorFocused,
            isPlanTint: isPlanTint,
            isDropTargeted: isDropTargeted,
            dropTypes: dropTypes,
            onDropProviders: onDropProviders,
            topShelves: topShelves,
            contextTray: contextTray,
            editorRow: editorRow,
            recordingStrip: recordingStrip,
            toolbarLeft: toolbarLeft,
            toolbarRight: toolbarRight,
            autocompleteOverlay: autocompleteOverlay,
            bottomFooter: { _ in EmptyView() }
        )
    }
}

// MARK: - Shared Autocomplete-Aware Shelf Wrapper (Main Stage + Scoped Subagent/Peer)

/// Isolated shelf wrapper that observes ONLY `autocompleteState.isVisible` so opening `/` or `@`
/// fades out top Composer shelves (`PlanShelf`, `GoalShelf`, `QueueStrip`, `HeroHeader`) behind
/// the floating completion menu with zero layout jump and zero per-keystroke invalidation.
struct OrbitMacComposerAutocompleteAwareShelves<Content: View>: View {
    @Bindable var autocompleteState: OrbitMacComposerAutocompleteState
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isHiddenBehindAutocomplete = autocompleteState.isVisible
        content()
            .opacity(isHiddenBehindAutocomplete ? 0 : 1)
            .allowsHitTesting(!isHiddenBehindAutocomplete)
            .accessibilityHidden(isHiddenBehindAutocomplete)
            .animation(
                OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                value: isHiddenBehindAutocomplete
            )
    }
}

// MARK: - Shared Permission Mode Menu (Main Stage + Managed Subagent + Mission Peer)

struct OrbitMacComposerPermissionModeMenu: View {
    let activeMode: FfiSessionMode
    let effectiveProvider: FfiProviderKind
    let onSelectMode: (FfiSessionMode) -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitComposerCompactControls) private var isCompactControls

    var body: some View {
        let normalizedActive = OrbitMacComposerLogic.normalizePermissionMode(activeMode)
        Menu {
            if case let .custom(customName) = normalizedActive {
                Toggle(isOn: Binding(
                    get: { true },
                    set: { _ in onSelectMode(.custom(name: customName)) }
                )) {
                    Label(customName, systemImage: "shield")
                    Text(OrbitMacComposerLogic.permissionModeDescription(normalizedActive))
                }
            }
            ForEach(OrbitMacComposerLogic.standardPermissionModes, id: \.self) { mode in
                let isSelected = normalizedActive == mode
                Toggle(isOn: Binding(
                    get: { isSelected },
                    set: { _ in onSelectMode(mode) }
                )) {
                    Label(
                        OrbitMacComposerLogic.permissionModeLabel(mode),
                        systemImage: OrbitMacComposerLogic.permissionModeSymbol(mode)
                    )
                    Text(OrbitMacComposerLogic.permissionModeDescription(mode))
                }
            }
            if effectiveProvider == .pi {
                Section {
                    Text(OrbitMacComposerLogic.piModeLimitedHint)
                }
            }
        } label: {
            OrbitMacComposerMenuPill {
                Image(systemName: OrbitMacComposerLogic.permissionModeSymbol(normalizedActive))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                if !isCompactControls {
                    Text(OrbitMacComposerLogic.permissionModeLabel(normalizedActive))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .orbitKbdTooltip(
            OrbitL10n.fmt(
                "Access Permissions: %@ — %@",
                OrbitMacComposerLogic.permissionModeLabel(normalizedActive),
                OrbitMacComposerLogic.permissionModeShortDescription(normalizedActive)
            ),
            shortcut: "⇧Tab"
        )
    }
}

// MARK: - Keystroke-Isolated Scoped Composer Draft Store (120Hz Typing Isolation for Subagent, Peer & `/btw`)

@MainActor
@Observable
final class OrbitMacScopedComposerDraftStore {
    var activeScopeKey: String
    var text: String {
        didSet {
            let nextHasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if hasNonWhitespaceText != nextHasText {
                hasNonWhitespaceText = nextHasText
            }
        }
    }
    private(set) var hasNonWhitespaceText: Bool

    @ObservationIgnored private var draftsByScopeKey: [String: String] = [:]
    @ObservationIgnored private var draftLruKeys: [String] = []
    @ObservationIgnored private var historyByScopeKey: [String: [String]] = [:]
    @ObservationIgnored private var historyLruKeys: [String] = []
    @ObservationIgnored private var historyCursor: Int? = nil
    @ObservationIgnored private var savedDraftBeforeHistory: String? = nil

    private static let maxScopedEntries = 32

    init(scopeKey: String, initialText: String = "") {
        self.activeScopeKey = scopeKey
        self.text = initialText
        self.hasNonWhitespaceText = !initialText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func clearHistoryNavigation() {
        historyCursor = nil
        savedDraftBeforeHistory = nil
    }

    func switchScope(to nextScopeKey: String, persistedRestore: String? = nil) {
        guard activeScopeKey != nextScopeKey else { return }
        if text.isEmpty {
            draftsByScopeKey.removeValue(forKey: activeScopeKey)
            Self.removeLruKey(activeScopeKey, from: &draftLruKeys)
        } else {
            Self.touchLruKey(activeScopeKey, in: &draftLruKeys)
            draftsByScopeKey[activeScopeKey] = text
            while draftLruKeys.count > Self.maxScopedEntries {
                let evicted = draftLruKeys.removeFirst()
                draftsByScopeKey.removeValue(forKey: evicted)
            }
        }
        activeScopeKey = nextScopeKey
        if draftsByScopeKey[nextScopeKey] != nil {
            Self.touchLruKey(nextScopeKey, in: &draftLruKeys)
        }
        let restored = persistedRestore ?? draftsByScopeKey[nextScopeKey] ?? ""
        clearHistoryNavigation()
        if text != restored {
            text = restored
        }
    }

    func recordSubmittedPrompt(_ trimmed: String) {
        if !trimmed.isEmpty {
            var scopedHistory = historyByScopeKey[activeScopeKey] ?? []
            if scopedHistory.last != trimmed {
                scopedHistory.append(trimmed)
                if scopedHistory.count > Self.maxScopedEntries {
                    scopedHistory.removeFirst(scopedHistory.count - Self.maxScopedEntries)
                }
                Self.touchLruKey(activeScopeKey, in: &historyLruKeys)
                historyByScopeKey[activeScopeKey] = scopedHistory
                while historyLruKeys.count > Self.maxScopedEntries {
                    let evicted = historyLruKeys.removeFirst()
                    historyByScopeKey.removeValue(forKey: evicted)
                }
            } else if historyByScopeKey[activeScopeKey] != nil {
                Self.touchLruKey(activeScopeKey, in: &historyLruKeys)
            }
        }
        draftsByScopeKey.removeValue(forKey: activeScopeKey)
        Self.removeLruKey(activeScopeKey, from: &draftLruKeys)
        clearHistoryNavigation()
        if !text.isEmpty {
            text = ""
        }
    }

    func navigateHistory(delta: Int) -> String? {
        let promptHistory = historyByScopeKey[activeScopeKey] ?? []
        guard delta != 0, !promptHistory.isEmpty else { return nil }
        if delta < 0 {
            guard text.isEmpty || historyCursor != nil else { return nil }
            if let current = historyCursor {
                guard current > 0 else { return nil }
                let next = max(0, current + delta)
                historyCursor = next
                let value = promptHistory[next]
                text = value
                return value
            } else {
                savedDraftBeforeHistory = text
                let next = max(0, promptHistory.count + delta)
                historyCursor = next
                let value = promptHistory[next]
                text = value
                return value
            }
        } else {
            guard let current = historyCursor else { return nil }
            let next = current + delta
            if next >= promptHistory.count {
                historyCursor = nil
                let restored = savedDraftBeforeHistory ?? ""
                savedDraftBeforeHistory = nil
                text = restored
                return restored
            }
            historyCursor = next
            let value = promptHistory[next]
            text = value
            return value
        }
    }

    private static func touchLruKey(_ key: String, in lru: inout [String]) {
        if let idx = lru.firstIndex(of: key) {
            lru.remove(at: idx)
        }
        lru.append(key)
    }

    private static func removeLruKey(_ key: String, from lru: inout [String]) {
        if let idx = lru.firstIndex(of: key) {
            lru.remove(at: idx)
        }
    }
}

// MARK: - Keystroke-Isolated Scoped Editor Host (Reuses Canonical `OrbitMacComposerTextViewBridge`)

/// Leaf editor view isolating `draftStore.text`, IME marked-text, and auto-grow height so typing
/// at 120Hz in Subagent, Peer Split, or `/btw` never invalidates parent toolbars, model pickers,
/// context rings, or shelves — powered by the exact same `OrbitMacComposerTextViewBridge` as Main Stage.
struct OrbitMacScopedComposerEditorHost: View {
    @Bindable var draftStore: OrbitMacScopedComposerDraftStore
    let placeholderText: String
    let readingFontSize: CGFloat
    var contentFontFamily: String? = nil
    let sendOnEnter: Bool
    let focusNonce: Int
    let cursorRequest: OrbitComposerCursorRequest?
    var inlineMentionTargets: [OrbitInlineMentionTarget] = []
    let onTextEdited: () -> Void
    var onClearDismissal: () -> Void = {}
    var onActiveTokenChanged: (OrbitComposerActiveToken?) -> Void = { _ in }
    let onEnterAction: (NSEvent.ModifierFlags) -> Bool
    var onNavigationKey: (UInt16) -> Bool = { _ in false }
    var onSpaceKey: (NSRange) -> Bool = { _ in false }
    var onCyclePermissionMode: () -> Bool = { false }
    var onAtomicMentionEdit: (Bool, NSRange) -> Bool = { _, _ in false }
    var onBackspaceAtStart: () -> Bool = { false }
    var onEscapeKey: () -> Bool = { false }
    let onHistoryNavigate: (Int) -> Bool
    let onDropFiles: ([URL]) -> Void
    let onDragTargetedChanged: (Bool) -> Void
    let onPasteImage: (Data, String) -> Void
    let onPasteTiffImage: (Data, String) -> Void
    var onLargeTextPasted: (String) -> Bool = { _ in false }
    let onFocusChanged: (Bool) -> Void

    @State private var hasActiveMarkedText: Bool = false
    @State private var measuredEditorHeight: CGFloat = OrbitMacComposerLogic.minEditorHeight

    var body: some View {
        let currentText = draftStore.text
        let showPlaceholder = currentText.isEmpty && !hasActiveMarkedText
        let editorHeightBounds = OrbitMacComposerLogic.scaledEditorHeightBounds(
            forReadingFontSize: readingFontSize
        )
        let fontScale = max(0.85, min(1.35, readingFontSize / 14.0))
        let editorHeight = OrbitMacComposerLogic.clampedEditorHeight(
            measuredHeight: showPlaceholder ? editorHeightBounds.min : measuredEditorHeight,
            fontScale: fontScale
        )

        ZStack(alignment: .topLeading) {
            if showPlaceholder {
                Text(placeholderText)
                    .font(
                        Font(
                            OrbitPlatformDensity.resolveNSFont(
                                family: contentFontFamily,
                                size: readingFontSize,
                                weight: .regular
                            )
                        )
                    )
                    .foregroundStyle(Color(nsColor: .placeholderTextColor))
                    .padding(.leading, OrbitMacComposerLogic.editorCaretClearancePadding)
                    .padding(.top, 4)
                    .lineLimit(1)
                    .allowsHitTesting(false)
            }

            OrbitMacComposerTextViewBridge(
                draftKey: draftStore.activeScopeKey,
                text: Binding(
                    get: { draftStore.text },
                    set: { draftStore.text = $0 }
                ),
                hasMarkedText: $hasActiveMarkedText,
                cursorRequest: cursorRequest,
                measuredHeight: $measuredEditorHeight,
                minHeight: editorHeightBounds.min,
                maxHeight: editorHeightBounds.max,
                fontSize: readingFontSize,
                contentFontFamily: contentFontFamily,
                sendOnEnter: sendOnEnter,
                focusNonce: focusNonce,
                inlineMentionTargets: inlineMentionTargets,
                onTextEdited: onTextEdited,
                onClearDismissal: onClearDismissal,
                onActiveTokenChanged: onActiveTokenChanged,
                onEnterAction: onEnterAction,
                onNavigationKey: onNavigationKey,
                onSpaceKey: onSpaceKey,
                onCyclePermissionMode: onCyclePermissionMode,
                onAtomicMentionEdit: onAtomicMentionEdit,
                onBackspaceAtStart: onBackspaceAtStart,
                onEscapeKey: onEscapeKey,
                onHistoryNavigate: onHistoryNavigate,
                onDropFiles: onDropFiles,
                onDragTargetedChanged: onDragTargetedChanged,
                onPasteImage: onPasteImage,
                onPasteTiffImage: onPasteTiffImage,
                onLargeTextPasted: onLargeTextPasted,
                onFocusChanged: onFocusChanged
            )
            .frame(height: editorHeight)
        }
        .onChange(of: draftStore.activeScopeKey) { _, _ in
            hasActiveMarkedText = false
            if draftStore.text.isEmpty {
                measuredEditorHeight = OrbitMacComposerLogic.scaledEditorHeightBounds(
                    forReadingFontSize: readingFontSize
                ).min
            }
        }
    }
}
