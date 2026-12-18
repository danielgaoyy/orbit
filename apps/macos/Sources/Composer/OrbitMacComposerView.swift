import AppKit
import SwiftUI

// MARK: - AppKit NSTextView Composer (CJK IME-Safe, Enter/Shift+Enter, Real Image Staging, Drag-Drop)

@MainActor
final class OrbitMacComposerTextView: NSTextView {
    var sendOnEnter: Bool = true
    var onSubmitRequested: (() -> Void)?
    var onNavigationKey: ((UInt16) -> Bool)?
    var onFilesDropped: (([URL]) -> Void)?
    var onImagePasted: ((Data, String) -> Void)?
    var onMarkedTextStateChanged: ((Bool) -> Void)?

    convenience init() {
        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        self.init(frame: .zero, textContainer: textContainer)
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticSpellingCorrectionEnabled = true
        drawsBackground = false
        textContainerInset = NSSize(width: 2, height: 6)
        registerForDraggedTypes([.fileURL])
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onMarkedTextStateChanged?(hasMarkedText())
    }

    override func unmarkText() {
        super.unmarkText()
        onMarkedTextStateChanged?(false)
    }

    override func keyDown(with event: NSEvent) {
        // Never intercept navigation or Return/Enter while a CJK/dead-key IME composition is active!
        if !hasMarkedText() {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let hasNoModifiers = flags.intersection([.shift, .command, .option, .control]).isEmpty
            let interceptedCodes: Set<UInt16> = [36, 76, 48, 53, 125, 126]
            if hasNoModifiers, interceptedCodes.contains(event.keyCode), onNavigationKey?(event.keyCode) == true {
                return
            }
            let isReturnKey = event.keyCode == 36 || event.keyCode == 76
            if isReturnKey {
                let wantsNewline = flags.contains(.shift) || flags.contains(.option) || flags.contains(.control)
                let wantsSubmit = sendOnEnter ? !wantsNewline : flags.contains(.command)
                if wantsSubmit {
                    onSubmitRequested?()
                    return
                }
            }
        }
        super.keyDown(with: event)
        onMarkedTextStateChanged?(hasMarkedText())
    }

    override func paste(_ sender: Any?) {
        let pb = NSPasteboard.general
        // Check explicit image pasteboard representations BEFORE plain text (Finder / browsers
        // often place both a filename `.string` and image bytes on the pasteboard simultaneously).
        if let pngData = pb.data(forType: .png) {
            onImagePasted?(pngData, "clipboard-\(Int(Date().timeIntervalSince1970)).png")
            return
        }
        if let tiffData = pb.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiffData),
           let pngData = rep.representation(using: .png, properties: [:]) {
            onImagePasted?(pngData, "clipboard-\(Int(Date().timeIntervalSince1970)).png")
            return
        }
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            onFilesDropped?(urls)
            return
        }
        // Always paste plain text so web/IDE styling never pollutes the coding prompt.
        pasteAsPlainText(sender)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty {
            onFilesDropped?(urls)
            return true
        }
        return super.performDragOperation(sender)
    }
}

private struct OrbitMacComposerTextViewBridge: NSViewRepresentable {
    @Binding var text: String
    @Binding var hasMarkedText: Bool
    @Binding var cursorUtf16Offset: Int
    @Binding var pendingCursorOffset: Int?
    let isDark: Bool
    let fontSize: CGFloat
    let sendOnEnter: Bool
    let focusNonce: Int
    let onTextEdited: () -> Void
    let onSubmit: () -> Void
    let onNavigationKey: (UInt16) -> Bool
    let onDropFiles: ([URL]) -> Void
    let onPasteImage: (Data, String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay

        let textView = OrbitMacComposerTextView()
        textView.delegate = context.coordinator
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        applyStyling(to: textView)

        scrollView.documentView = textView
        context.coordinator.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? OrbitMacComposerTextView else { return }
        applyStyling(to: textView)
        if textView.string != text && !textView.hasMarkedText() {
            let newLength = (text as NSString).length
            let clampedRanges: [NSValue] = textView.selectedRanges.map { val in
                let raw = val.rangeValue
                let loc = min(max(0, raw.location), newLength)
                let len = min(max(0, raw.length), max(0, newLength - loc))
                return NSValue(range: NSRange(location: loc, length: len))
            }
            context.coordinator.isApplyingUpdate = true
            textView.string = text
            if let requested = pendingCursorOffset {
                let safePos = min(max(0, requested), newLength)
                textView.setSelectedRange(NSRange(location: safePos, length: 0))
                context.coordinator.isApplyingUpdate = false
                DispatchQueue.main.async {
                    self.pendingCursorOffset = nil
                    self.cursorUtf16Offset = safePos
                }
            } else {
                textView.selectedRanges = clampedRanges.isEmpty
                    ? [NSValue(range: NSRange(location: newLength, length: 0))]
                    : clampedRanges
                context.coordinator.isApplyingUpdate = false
            }
        } else if let requested = pendingCursorOffset, !textView.hasMarkedText() {
            let newLength = (textView.string as NSString).length
            let safePos = min(max(0, requested), newLength)
            context.coordinator.isApplyingUpdate = true
            textView.setSelectedRange(NSRange(location: safePos, length: 0))
            context.coordinator.isApplyingUpdate = false
            DispatchQueue.main.async {
                self.pendingCursorOffset = nil
                self.cursorUtf16Offset = safePos
            }
        }
        if context.coordinator.lastFocusNonce != focusNonce {
            context.coordinator.lastFocusNonce = focusNonce
            DispatchQueue.main.async {
                textView.window?.makeFirstResponder(textView)
            }
        }
    }

    private func applyStyling(to textView: OrbitMacComposerTextView) {
        textView.sendOnEnter = sendOnEnter
        textView.onSubmitRequested = onSubmit
        textView.onNavigationKey = onNavigationKey
        textView.onFilesDropped = onDropFiles
        textView.onImagePasted = onPasteImage
        textView.onMarkedTextStateChanged = { [self] marked in
            if hasMarkedText != marked {
                hasMarkedText = marked
            }
        }
        textView.font = .systemFont(ofSize: fontSize, weight: .regular)
        textView.textColor = isDark ? .orbitHex("#F3F4F8") : .orbitHex("#14161D")
        textView.insertionPointColor = isDark ? .orbitHex("#F3F4F8") : .orbitHex("#14161D")
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: OrbitMacComposerTextViewBridge
        weak var textView: OrbitMacComposerTextView?
        var lastFocusNonce: Int = 0
        var isApplyingUpdate: Bool = false

        init(parent: OrbitMacComposerTextViewBridge) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingUpdate, let tv = textView else { return }
            let marked = tv.hasMarkedText()
            if parent.hasMarkedText != marked {
                parent.hasMarkedText = marked
            }
            guard !marked else { return }
            if parent.text != tv.string {
                parent.text = tv.string
                parent.onTextEdited()
            }
            let loc = tv.selectedRange().location
            if parent.cursorUtf16Offset != loc {
                parent.cursorUtf16Offset = loc
            }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isApplyingUpdate, let tv = textView, !tv.hasMarkedText() else { return }
            let loc = tv.selectedRange().location
            if parent.cursorUtf16Offset != loc {
                parent.cursorUtf16Offset = loc
            }
        }
    }
}

// MARK: - Raycast-Inspired Floating Glass OmniComposer Bar

struct OrbitMacComposerBarView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let focusNonce: Int

    @Environment(\.orbitPalette) private var palette
    @State private var hasActiveMarkedText: Bool = false
    @State private var cursorUtf16Offset: Int = 0
    @State private var pendingCursorOffset: Int?
    @State private var autocompleteSelectedIndex: Int = 0
    @State private var dismissedTokenRange: NSRange?

    var body: some View {
        let isBusy = store.isActiveAgentBusy
        let isSubmitting = store.inFlightSubmitKeys.contains(store.composer.activeDraftKey)
        let attachments = store.activeAttachments
        let canSend = !isSubmitting
            && (!store.composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty)
        let lineCount = max(1, min(6, store.composer.text.split(separator: "\n", omittingEmptySubsequences: false).count))
        let editorHeight = CGFloat(lineCount) * 20 + 18

        let activeToken: OrbitComposerActiveToken? = hasActiveMarkedText
            ? nil
            : OrbitComposerCompletionParser.activeToken(in: store.composer.text, cursorUtf16Offset: cursorUtf16Offset)
        let completionItems: [OrbitComposerCompletionItem] = {
            guard let token = activeToken, token.replaceRange != dismissedTokenRange else { return [] }
            return OrbitComposerCompletionRanker.rank(
                trigger: token.trigger,
                query: token.query,
                slashCommands: store.slashCommands,
                workspaceFiles: store.activeWorkspaceFiles,
                agentHandles: store.autocompleteAgentHandles,
                limit: 8
            )
        }()
        let clampedSelection = completionItems.isEmpty ? 0 : min(max(0, autocompleteSelectedIndex), completionItems.count - 1)

        VStack(alignment: .leading, spacing: 6) {
            if !completionItems.isEmpty, let token = activeToken {
                OrbitMacComposerAutocompleteStrip(
                    items: completionItems,
                    selectedIndex: clampedSelection,
                    preferences: preferences,
                    onSelect: { item in
                        acceptCompletion(item, replacing: token)
                    }
                )
            }

            OrbitMacSurfaceCard(cornerRadius: 14, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 6) {
                if !attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(attachments) { item in
                                HStack(spacing: 4) {
                                    Image(systemName: item.isImage ? "photo" : "doc.text")
                                        .font(.system(size: 10, weight: .medium))
                                    Text(item.displayName)
                                        .font(.system(size: 11, weight: .medium))
                                        .lineLimit(1)
                                    Button {
                                        store.removeAttachment(id: item.id)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9, weight: .bold))
                                    }
                                    .buttonStyle(.plain)
                                }
                                .foregroundStyle(palette.fgSecondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(palette.subtleFill, in: Capsule())
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                }

                ZStack(alignment: .topLeading) {
                    if store.composer.text.isEmpty && !hasActiveMarkedText {
                        Text(
                            store.isDraftNewSession
                                ? OrbitL10n.tr("Ask an agent to build, debug, or review…")
                                : OrbitL10n.tr("Reply or type / for commands, @ for files…")
                        )
                        .font(.system(size: preferences.density.readingFontSize, weight: .regular))
                        .foregroundStyle(palette.fgFaint)
                        .padding(.horizontal, 14)
                        .padding(.top, 9)
                        .allowsHitTesting(false)
                    }

                    OrbitMacComposerTextViewBridge(
                        text: Binding(
                            get: { store.composer.text },
                            set: { store.composer.text = $0 }
                        ),
                        hasMarkedText: $hasActiveMarkedText,
                        cursorUtf16Offset: $cursorUtf16Offset,
                        pendingCursorOffset: $pendingCursorOffset,
                        isDark: palette.isDark,
                        fontSize: preferences.density.readingFontSize,
                        sendOnEnter: preferences.sendOnEnter,
                        focusNonce: focusNonce,
                        onTextEdited: {
                            dismissedTokenRange = nil
                            autocompleteSelectedIndex = 0
                            store.scheduleComposerDraftPersist()
                        },
                        onSubmit: submitNow,
                        onNavigationKey: { keyCode in
                            guard let token = activeToken, !completionItems.isEmpty else { return false }
                            switch keyCode {
                            case 126: // Up Arrow
                                autocompleteSelectedIndex = (clampedSelection - 1 + completionItems.count) % completionItems.count
                                return true
                            case 125: // Down Arrow
                                autocompleteSelectedIndex = (clampedSelection + 1) % completionItems.count
                                return true
                            case 48, 36, 76: // Tab or Return
                                acceptCompletion(completionItems[clampedSelection], replacing: token)
                                return true
                            case 53: // Escape
                                dismissedTokenRange = token.replaceRange
                                return true
                            default:
                                return false
                            }
                        },
                        onDropFiles: { store.addDroppedFileAttachments($0) },
                        onPasteImage: { data, filename in
                            store.stageClipboardImageAttachment(pngData: data, filename: filename)
                        }
                    )
                    .frame(height: min(148, max(36, editorHeight)))
                    .padding(.horizontal, 10)
                    .padding(.top, 3)
                }

                OrbitMacHairline()
                    .padding(.horizontal, 10)

                HStack(spacing: 8) {
                    Menu {
                        Button {
                            pickFilesFromDisk()
                        } label: {
                            Label(OrbitL10n.tr("Attach File…"), systemImage: "paperclip")
                        }
                        Button {
                            attachClipboardImageFromMenu()
                        } label: {
                            Label(OrbitL10n.tr("Paste Clipboard Image"), systemImage: "photo.on.rectangle")
                        }
                        Divider()
                        Button {
                            attachLatestScreenshot()
                        } label: {
                            Label(OrbitL10n.tr("Attach Latest Screenshot"), systemImage: "camera.viewfinder")
                        }
                        Button {
                            attachActiveWindowsContext()
                        } label: {
                            Label(OrbitL10n.tr("Attach Active Windows Context"), systemImage: "macwindow.on.rectangle")
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgSecondary)
                            .frame(width: 24, height: 24)
                            .background(palette.subtleFill, in: Circle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(OrbitL10n.tr("Attach Context (Files, Screenshot, Active Windows)"))

                    if let agent = store.activeAgent {
                        HStack(spacing: 5) {
                            OrbitProviderIcon(provider: agent.provider, size: 13)
                            Text(agent.model ?? agent.providerLabel)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(palette.subtleFill, in: Capsule())
                    } else {
                        Picker("", selection: $store.draftProvider) {
                            Text("Claude Code").tag(FfiProviderKind.claudeCode)
                            Text("Codex").tag(FfiProviderKind.codex)
                            Text("Antigravity").tag(FfiProviderKind.antigravity)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .controlSize(.small)
                    }

                    if isBusy && !store.isActiveAgentAwaitingDecision {
                        Picker("", selection: Binding(
                            get: { store.composer.deliveryMode },
                            set: { store.composer.deliveryMode = $0 }
                        )) {
                            Text(OrbitL10n.tr("Queue")).tag(OrbitComposerDeliveryMode.queue)
                            Text(OrbitL10n.tr("Steer")).tag(OrbitComposerDeliveryMode.steer)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .frame(width: 116)
                    }

                    Spacer(minLength: 8)

                    Text(preferences.sendOnEnter ? "↵ \(OrbitL10n.tr("Send")) · ⇧↵ \(OrbitL10n.tr("Newline"))" : "⌘↵ \(OrbitL10n.tr("Send"))")
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(palette.fgFaint)

                    if isBusy && !canSend {
                        Button {
                            store.stopActiveAgent()
                        } label: {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(palette.onPrimary)
                                .frame(width: 26, height: 26)
                                .background(palette.danger, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.tr("Stop Agent"))
                    } else {
                        Button(action: submitNow) {
                            Image(systemName: isBusy ? "arrow.up.circle.fill" : "arrow.up")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(canSend ? palette.onPrimary : palette.fgFaint)
                                .frame(width: 26, height: 26)
                                .background(
                                    canSend ? palette.primary : palette.subtleFill,
                                    in: Circle()
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(!canSend)
                        .help(OrbitL10n.tr("Send Prompt"))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
        }
        .shadow(color: Color.black.opacity(palette.isDark ? 0.42 : 0.08), radius: 18, x: 0, y: 8)
        }
    }

    private func acceptCompletion(_ item: OrbitComposerCompletionItem, replacing token: OrbitComposerActiveToken) {
        let applied = OrbitComposerCompletionParser.apply(
            item: item,
            replacing: token,
            in: store.composer.text
        )
        store.composer.text = applied.text
        pendingCursorOffset = applied.cursorUtf16Offset
        dismissedTokenRange = nil
        autocompleteSelectedIndex = 0
        store.scheduleComposerDraftPersist()
    }

    private func pickFilesFromDisk() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            store.addDroppedFileAttachments(panel.urls)
        }
    }

    private func attachClipboardImageFromMenu() {
        let pb = NSPasteboard.general
        if let png = pb.data(forType: .png) {
            store.stageClipboardImageAttachment(pngData: png, filename: "clipboard-\(Int(Date().timeIntervalSince1970)).png")
            return
        }
        if let tiff = pb.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            store.stageClipboardImageAttachment(pngData: png, filename: "clipboard-\(Int(Date().timeIntervalSince1970)).png")
            return
        }
        store.showToast(OrbitL10n.tr("No image found on clipboard"))
    }

    private func attachLatestScreenshot() {
        store.attachLatestScreenshotAsync()
    }

    private func attachActiveWindowsContext() {
        let windows = OrbitMacContextCaptureService.activeVisibleWindowSummaries()
        guard !windows.isEmpty else {
            store.showToast(OrbitL10n.tr("No visible desktop windows found"))
            return
        }
        let snippet = "[Active macOS Windows: \(windows.joined(separator: "; "))]\n"
        if store.composer.text.isEmpty {
            store.composer.text = snippet
        } else {
            store.composer.text += "\n" + snippet
        }
        pendingCursorOffset = (store.composer.text as NSString).length
        store.scheduleComposerDraftPersist()
    }

    private func submitNow() {
        Task { @MainActor in
            await store.submitComposerPrompt()
        }
    }
}
