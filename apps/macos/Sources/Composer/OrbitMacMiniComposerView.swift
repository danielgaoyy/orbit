import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Reusable Compact Liquid Glass MiniComposer (`/btw`, Subagent, Peer Split Panes)

public struct OrbitMacMiniComposerView: View {
    public let scopeKey: String
    public let placeholder: String
    public let isBusy: Bool
    public let onSubmit: (String) -> Void
    public let onStop: (() -> Void)?
    public let sendOnEnter: Bool
    public let fontSize: CGFloat
    public let minHeight: CGFloat
    public let maxHeight: CGFloat
    public let focusNonce: Int
    public let onDropFiles: (([URL]) -> Void)?

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var activeScopeKey: String
    @State private var draftText: String = ""
    @State private var draftsByScopeKey: [String: String] = [:]
    @State private var draftLruKeys: [String] = []
    @State private var hasMarkedText: Bool = false
    @State private var measuredHeight: CGFloat = 28
    @State private var isDropTargeted: Bool = false
    @State private var promptHistoryByScopeKey: [String: [String]] = [:]
    @State private var historyLruKeys: [String] = []
    @State private var historyCursor: Int? = nil
    @State private var savedDraftBeforeHistory: String? = nil
    @State private var lastEscapeTapUptime: TimeInterval = 0

    public init(
        placeholder: String,
        isBusy: Bool,
        onSubmit: @escaping (String) -> Void,
        onStop: (() -> Void)? = nil,
        sendOnEnter: Bool = true,
        fontSize: CGFloat = 13,
        minHeight: CGFloat = 28,
        maxHeight: CGFloat = 132,
        focusNonce: Int = 0,
        onDropFiles: (([URL]) -> Void)? = nil,
        scopeKey: String = "default"
    ) {
        self.scopeKey = scopeKey
        self.placeholder = placeholder
        self.isBusy = isBusy
        self.onSubmit = onSubmit
        self.onStop = onStop
        self.sendOnEnter = sendOnEnter
        self.fontSize = fontSize
        self.minHeight = max(24, minHeight)
        self.maxHeight = max(minHeight, maxHeight)
        self.focusNonce = focusNonce
        self.onDropFiles = onDropFiles
        self._activeScopeKey = State(initialValue: scopeKey)
        self._measuredHeight = State(initialValue: max(24, minHeight))
    }

    public init(
        scopeKey: String,
        placeholder: String,
        isBusy: Bool,
        onSubmit: @escaping (String) -> Void,
        onStop: (() -> Void)? = nil,
        sendOnEnter: Bool = true,
        fontSize: CGFloat = 13,
        minHeight: CGFloat = 28,
        maxHeight: CGFloat = 132,
        focusNonce: Int = 0,
        onDropFiles: (([URL]) -> Void)? = nil
    ) {
        self.init(
            placeholder: placeholder,
            isBusy: isBusy,
            onSubmit: onSubmit,
            onStop: onStop,
            sendOnEnter: sendOnEnter,
            fontSize: fontSize,
            minHeight: minHeight,
            maxHeight: maxHeight,
            focusNonce: focusNonce,
            onDropFiles: onDropFiles,
            scopeKey: scopeKey
        )
    }

    public var body: some View {
        let canSend = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let showStop = isBusy && !canSend && onStop != nil
        let clampedHeight = clampHeight(draftText.isEmpty && !hasMarkedText ? minHeight : measuredHeight)
        let sendShortcutHint = sendOnEnter
            ? "↵ \(OrbitL10n.tr("Send")) · ⇧↵ \(OrbitL10n.tr("Newline"))"
            : "⌘↵ \(OrbitL10n.tr("Send"))"

        HStack(alignment: .bottom, spacing: 6) {
            ZStack(alignment: .topLeading) {
                if draftText.isEmpty && !hasMarkedText {
                    Text(placeholder)
                        .font(.system(size: fontSize, weight: .regular))
                        .foregroundStyle(Color(nsColor: .placeholderTextColor))
                        .padding(.leading, OrbitMacComposerLogic.editorCaretClearancePadding)
                        .padding(.top, 4)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                }

                OrbitMacMiniComposerTextViewBridge(
                    text: $draftText,
                    hasMarkedText: $hasMarkedText,
                    measuredHeight: $measuredHeight,
                    fontSize: fontSize,
                    minHeight: minHeight,
                    maxHeight: maxHeight,
                    sendOnEnter: sendOnEnter,
                    focusNonce: focusNonce,
                    onTextEdited: {
                        historyCursor = nil
                        savedDraftBeforeHistory = nil
                    },
                    onSubmit: submitNow,
                    onEscapeKey: handleEscapeKey,
                    onHistoryNavigate: handleHistoryNavigate,
                    onDropFiles: onDropFiles,
                    onDragTargetedChanged: { targeted in
                        if onDropFiles != nil, isDropTargeted != targeted {
                            isDropTargeted = targeted
                        }
                    }
                )
                .frame(height: clampedHeight)
            }
            .padding(.leading, 8)
            .padding(.vertical, 5)

            Group {
                if showStop {
                    Button {
                        onStop?()
                    } label: {
                        ZStack {
                            Circle()
                                .fill(palette.danger)
                                .frame(width: 24, height: 24)
                            Image(systemName: "stop.fill")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        .contentShape(Circle())
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                    .orbitPointingHandCursor()
                    .help("\(OrbitL10n.tr("Stop")) (Esc Esc)")
                } else {
                    Button(action: submitNow) {
                        ZStack {
                            Circle()
                                .fill(canSend ? palette.primary : palette.subtleFill)
                                .frame(width: 24, height: 24)
                            Image(systemName: "arrow.up")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(canSend ? palette.onPrimary : palette.fgFaint)
                        }
                        .contentShape(Circle())
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                    .disabled(!canSend)
                    .orbitPointingHandCursor(canSend)
                    .help("\(OrbitL10n.tr("Send")) (\(sendShortcutHint))")
                }
            }
            .contentTransition(.symbolEffect(.replace))
            .padding(.trailing, 7)
            .padding(.bottom, 6)
        }
        .orbitLiquidGlassSurface(cornerRadius: 16)
        .overlay {
            if isDropTargeted && onDropFiles != nil {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color(nsColor: .controlAccentColor).opacity(0.75), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            guard let onDropFiles else { return false }
            return loadDroppedFileURLs(from: providers, onLoaded: onDropFiles)
        }
        .onChange(of: scopeKey) { _, nextScopeKey in
            applyScopeSwitch(to: nextScopeKey)
        }
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: showStop)
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isDropTargeted)
    }

    private static let maxScopedEntries = 32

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

    private func applyScopeSwitch(to nextScopeKey: String) {
        guard activeScopeKey != nextScopeKey else { return }
        if draftText.isEmpty {
            draftsByScopeKey.removeValue(forKey: activeScopeKey)
            Self.removeLruKey(activeScopeKey, from: &draftLruKeys)
        } else {
            Self.touchLruKey(activeScopeKey, in: &draftLruKeys)
            draftsByScopeKey[activeScopeKey] = draftText
            while draftLruKeys.count > Self.maxScopedEntries {
                let evicted = draftLruKeys.removeFirst()
                draftsByScopeKey.removeValue(forKey: evicted)
            }
        }
        activeScopeKey = nextScopeKey
        if draftsByScopeKey[nextScopeKey] != nil {
            Self.touchLruKey(nextScopeKey, in: &draftLruKeys)
        }
        let restored = draftsByScopeKey[nextScopeKey] ?? ""
        historyCursor = nil
        savedDraftBeforeHistory = nil
        hasMarkedText = false
        isDropTargeted = false
        lastEscapeTapUptime = 0
        draftText = restored
        if restored.isEmpty {
            measuredHeight = minHeight
        }
    }

    private func clampHeight(_ raw: CGFloat) -> CGFloat {
        guard raw.isFinite, raw > 0 else { return minHeight }
        return min(maxHeight, max(minHeight, ceil(raw)))
    }

    private func submitNow() {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var scopedHistory = promptHistoryByScopeKey[activeScopeKey] ?? []
        if scopedHistory.last != trimmed {
            scopedHistory.append(trimmed)
            if scopedHistory.count > Self.maxScopedEntries {
                scopedHistory.removeFirst(scopedHistory.count - Self.maxScopedEntries)
            }
            Self.touchLruKey(activeScopeKey, in: &historyLruKeys)
            promptHistoryByScopeKey[activeScopeKey] = scopedHistory
            while historyLruKeys.count > Self.maxScopedEntries {
                let evicted = historyLruKeys.removeFirst()
                promptHistoryByScopeKey.removeValue(forKey: evicted)
            }
        } else if promptHistoryByScopeKey[activeScopeKey] != nil {
            Self.touchLruKey(activeScopeKey, in: &historyLruKeys)
        }
        draftsByScopeKey.removeValue(forKey: activeScopeKey)
        Self.removeLruKey(activeScopeKey, from: &draftLruKeys)
        historyCursor = nil
        savedDraftBeforeHistory = nil
        draftText = ""
        measuredHeight = minHeight
        onSubmit(trimmed)
    }

    private func handleEscapeKey() -> Bool {
        guard isBusy, let onStop else {
            lastEscapeTapUptime = 0
            return false
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastEscapeTapUptime < 0.42 {
            lastEscapeTapUptime = 0
            onStop()
            return true
        }
        lastEscapeTapUptime = now
        return true
    }

    private func handleHistoryNavigate(_ delta: Int) -> Bool {
        let promptHistory = promptHistoryByScopeKey[activeScopeKey] ?? []
        guard delta != 0, !promptHistory.isEmpty else { return false }
        if delta < 0 {
            guard draftText.isEmpty || historyCursor != nil else { return false }
            if let current = historyCursor {
                guard current > 0 else { return false }
                let next = max(0, current + delta)
                historyCursor = next
                draftText = promptHistory[next]
                return true
            } else {
                savedDraftBeforeHistory = draftText
                let next = max(0, promptHistory.count + delta)
                historyCursor = next
                draftText = promptHistory[next]
                return true
            }
        } else {
            guard let current = historyCursor else { return false }
            let next = current + delta
            if next >= promptHistory.count {
                historyCursor = nil
                draftText = savedDraftBeforeHistory ?? ""
                savedDraftBeforeHistory = nil
                return true
            }
            historyCursor = next
            draftText = promptHistory[next]
            return true
        }
    }

    private func loadDroppedFileURLs(
        from providers: [NSItemProvider],
        onLoaded: @escaping ([URL]) -> Void
    ) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        Task { @MainActor in
            var urls: [URL] = []
            for provider in fileProviders {
                let resolved: URL? = await withCheckedContinuation { continuation in
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                        if let data = item as? Data,
                           let url = URL(dataRepresentation: data, relativeTo: nil) {
                            continuation.resume(returning: url)
                        } else if let url = item as? URL {
                            continuation.resume(returning: url)
                        } else if let nsurl = item as? NSURL {
                            continuation.resume(returning: nsurl as URL)
                        } else {
                            continuation.resume(returning: nil)
                        }
                    }
                }
                if let resolved {
                    urls.append(resolved)
                }
            }
            if !urls.isEmpty {
                onLoaded(urls)
            }
        }
        return true
    }
}

// MARK: - Compact AppKit NSTextView Bridge (3pt Caret Clearance + CJK IME-Safe + Auto-Grow)

private struct OrbitMacMiniComposerTextViewBridge: NSViewRepresentable {
    @Binding var text: String
    @Binding var hasMarkedText: Bool
    @Binding var measuredHeight: CGFloat
    let fontSize: CGFloat
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let sendOnEnter: Bool
    let focusNonce: Int
    let onTextEdited: () -> Void
    let onSubmit: () -> Void
    let onEscapeKey: () -> Bool
    let onHistoryNavigate: (Int) -> Bool
    let onDropFiles: (([URL]) -> Void)?
    let onDragTargetedChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = OrbitMacComposerScrollView()

        let textView = OrbitMacComposerTextView()
        let coordinator = context.coordinator
        textView.delegate = coordinator
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        _ = textView.updateHeightBounds(minHeight: minHeight, maxHeight: maxHeight)
        textView.sendOnEnter = sendOnEnter
        _ = textView.applyFontIfNeeded(fontSize)

        textView.onSubmitRequested = { [weak coordinator] in
            coordinator?.parent.onSubmit()
        }
        textView.onEscapeKey = { [weak coordinator] in
            coordinator?.parent.onEscapeKey() ?? false
        }
        textView.onHistoryNavigate = { [weak coordinator] delta in
            coordinator?.parent.onHistoryNavigate(delta) ?? false
        }
        textView.onFilesDropped = onDropFiles == nil ? nil : { [weak coordinator] urls in
            coordinator?.parent.onDropFiles?(urls)
        }
        textView.onDragTargetedChanged = { [weak coordinator] targeted in
            coordinator?.parent.onDragTargetedChanged(targeted)
        }
        textView.onMarkedTextStateChanged = { [weak coordinator] marked in
            coordinator?.handleMarkedTextChanged(marked)
        }
        textView.onMeasuredHeightChanged = { [weak coordinator] nextHeight in
            guard let coordinator else { return }
            if abs(coordinator.parent.measuredHeight - nextHeight) > 0.5 {
                coordinator.parent.measuredHeight = nextHeight
            }
        }

        coordinator.lastSyncedText = textView.string
        scrollView.documentView = textView
        coordinator.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let textView = scrollView.documentView as? OrbitMacComposerTextView else { return }

        textView.sendOnEnter = sendOnEnter
        let boundsChanged = textView.updateHeightBounds(minHeight: minHeight, maxHeight: maxHeight)
        if onDropFiles == nil {
            textView.onFilesDropped = nil
        } else if textView.onFilesDropped == nil {
            textView.onFilesDropped = { [weak coordinator] urls in
                coordinator?.parent.onDropFiles?(urls)
            }
        }
        let fontChanged = textView.applyFontIfNeeded(fontSize)

        let storageLength = textView.textStorage?.length ?? 0
        let matchesLastSynced = (text == coordinator.lastSyncedText && storageLength == text.utf16.count)
        let needsTextReplace = !matchesLastSynced && !textView.hasMarkedText() && (textView.string != text)

        if needsTextReplace {
            textView.resetForProgrammaticReplacement()
            let newLength = (text as NSString).length
            coordinator.isApplyingUpdate = true
            textView.string = text
            coordinator.lastSyncedText = text
            textView.setSelectedRange(NSRange(location: newLength, length: 0))
            coordinator.isApplyingUpdate = false
            let measurement = textView.reportMeasuredHeightIfNeeded(
                forAvailableWidth: scrollView.contentSize.width,
                allowMaxHeightFastPath: false
            )
            if let composerScroll = scrollView as? OrbitMacComposerScrollView {
                composerScroll.syncAfterTextChange(
                    targetHeight: measurement.clampedHeight,
                    rawContentHeight: measurement.rawHeight,
                    isEmpty: text.isEmpty
                )
            } else if text.isEmpty {
                scrollView.contentView.setBoundsOrigin(.zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            } else {
                textView.scrollRangeToVisible(textView.selectedRange())
            }
        } else if fontChanged || boundsChanged {
            textView.reportMeasuredHeightIfNeeded(
                forAvailableWidth: scrollView.contentSize.width,
                allowMaxHeightFastPath: false
            )
        }

        if coordinator.lastFocusNonce != focusNonce {
            coordinator.lastFocusNonce = focusNonce
            DispatchQueue.main.async {
                textView.window?.makeFirstResponder(textView)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: OrbitMacMiniComposerTextViewBridge
        weak var textView: OrbitMacComposerTextView?
        var lastFocusNonce: Int = 0
        var lastSyncedText: String = ""
        var wasMarkedTextActive: Bool = false
        var isApplyingUpdate: Bool = false

        init(parent: OrbitMacMiniComposerTextViewBridge) {
            self.parent = parent
        }

        func handleMarkedTextChanged(_ marked: Bool) {
            guard marked != wasMarkedTextActive else { return }
            wasMarkedTextActive = marked
            if parent.hasMarkedText != marked {
                parent.hasMarkedText = marked
            }
            if !marked, let tv = textView {
                let current = tv.string
                lastSyncedText = current
                if parent.text != current {
                    parent.text = current
                    parent.onTextEdited()
                }
            }
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingUpdate, let tv = textView else { return }
            let marked = tv.hasMarkedText()
            wasMarkedTextActive = marked
            if parent.hasMarkedText != marked {
                parent.hasMarkedText = marked
            }
            guard !marked else { return }
            let currentText = tv.string
            lastSyncedText = currentText
            if parent.text != currentText {
                parent.text = currentText
                parent.onTextEdited()
            }
        }
    }
}
