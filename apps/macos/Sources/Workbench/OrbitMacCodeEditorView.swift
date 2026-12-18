import AppKit
import Foundation
import SwiftUI

// MARK: - Native AppKit Code Editor + Line-Number Gutter + ETag Save + LSP Diagnostics + FIM Ghost Text

public struct OrbitEditorDiagnostic: Identifiable, Equatable, Sendable {
    public let id: String
    public let line: Int
    public let severity: String
    public let message: String

    public init(id: String = UUID().uuidString, line: Int, severity: String, message: String) {
        self.id = id
        self.line = line
        self.severity = severity
        self.message = message
    }

    public static func parse(fromLspJson json: String) -> [OrbitEditorDiagnostic] {
        guard let data = json.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }
        let items: [[String: Any]]
        if let arr = raw as? [[String: Any]] {
            items = arr
        } else if let dict = raw as? [String: Any], let arr = dict["diagnostics"] as? [[String: Any]] {
            items = arr
        } else {
            return []
        }
        return items.enumerated().compactMap { idx, entry in
            let msg = (entry["message"] as? String) ?? ""
            guard !msg.isEmpty else { return nil }
            let line = (entry["line"] as? Int)
                ?? ((entry["range"] as? [String: Any])?["start"] as? [String: Any])?["line"] as? Int
                ?? 0
            let sev = (entry["severity"] as? String) ?? "warning"
            return OrbitEditorDiagnostic(id: "diag-\(idx)-\(line)", line: line + 1, severity: sev.lowercased(), message: msg)
        }
    }
}

public enum OrbitFimResponseParser {
    public static func extractCompletionText(fromJson json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        for key in ["completion", "insertText", "text", "suggestion", "replacement"] {
            if let s = obj[key] as? String, !s.isEmpty {
                return s
            }
        }
        return nil
    }
}

@MainActor
private final class OrbitCodeEditorTextView: NSTextView {
    var onSaveRequested: (() -> Void)?
    var onAcceptFim: (() -> Bool)?
    var onDismissFim: (() -> Bool)?

    convenience init() {
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        let tc = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        tc.widthTracksTextView = false
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)
        self.init(frame: .zero, textContainer: tc)
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        isRichText = false
        allowsUndo = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        textContainerInset = NSSize(width: 8, height: 10)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "s" {
            onSaveRequested?()
            return
        }
        if !hasMarkedText() && flags.intersection([.command, .control, .option, .shift]).isEmpty {
            if event.keyCode == 48, onAcceptFim?() == true { // Tab accepts FIM ghost text
                return
            }
            if event.keyCode == 53, onDismissFim?() == true { // Esc dismisses FIM ghost text
                return
            }
        }
        super.keyDown(with: event)
    }
}

private struct OrbitCodeEditorTextViewBridge: NSViewRepresentable {
    @Binding var text: String
    @Binding var cursorLine: Int
    @Binding var cursorColumn: Int
    @Binding var cursorUtf16Offset: Int
    @Binding var pendingCursorOffset: Int?
    let isDark: Bool
    let isWritable: Bool
    let fontSize: CGFloat
    let onEdited: () -> Void
    let onSave: () -> Void
    let onAcceptFim: () -> Bool
    let onDismissFim: () -> Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true

        let textView = OrbitCodeEditorTextView()
        textView.delegate = context.coordinator
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        applyStyle(to: textView, scrollView: scrollView)
        scrollView.documentView = textView
        context.coordinator.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? OrbitCodeEditorTextView else { return }
        applyStyle(to: textView, scrollView: scrollView)
        if textView.string != text && !textView.hasMarkedText() {
            context.coordinator.isApplyingUpdate = true
            let newLen = (text as NSString).length
            let clamped = textView.selectedRanges.map { val -> NSValue in
                let r = val.rangeValue
                let loc = min(max(0, r.location), newLen)
                let len = min(max(0, r.length), max(0, newLen - loc))
                return NSValue(range: NSRange(location: loc, length: len))
            }
            textView.string = text
            if let requested = pendingCursorOffset {
                let safePos = min(max(0, requested), newLen)
                textView.setSelectedRange(NSRange(location: safePos, length: 0))
                context.coordinator.isApplyingUpdate = false
                DispatchQueue.main.async {
                    self.pendingCursorOffset = nil
                    self.cursorUtf16Offset = safePos
                }
            } else {
                textView.selectedRanges = clamped.isEmpty ? [NSValue(range: NSRange(location: 0, length: 0))] : clamped
                context.coordinator.isApplyingUpdate = false
            }
        } else if let requested = pendingCursorOffset, !textView.hasMarkedText() {
            let newLen = (textView.string as NSString).length
            let safePos = min(max(0, requested), newLen)
            context.coordinator.isApplyingUpdate = true
            textView.setSelectedRange(NSRange(location: safePos, length: 0))
            context.coordinator.isApplyingUpdate = false
            DispatchQueue.main.async {
                self.pendingCursorOffset = nil
                self.cursorUtf16Offset = safePos
            }
        }
    }

    private func applyStyle(to textView: OrbitCodeEditorTextView, scrollView: NSScrollView) {
        let bg = isDark ? NSColor.orbitHex("#0B0C10") : NSColor.orbitHex("#FCFCFE")
        let fg = isDark ? NSColor.orbitHex("#E6E8F0") : NSColor.orbitHex("#14161D")
        scrollView.backgroundColor = bg
        textView.backgroundColor = bg
        textView.textColor = fg
        textView.insertionPointColor = fg
        textView.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
        textView.isEditable = isWritable
        textView.onSaveRequested = onSave
        textView.onAcceptFim = onAcceptFim
        textView.onDismissFim = onDismissFim
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: OrbitCodeEditorTextViewBridge
        weak var textView: OrbitCodeEditorTextView?
        var isApplyingUpdate = false

        init(parent: OrbitCodeEditorTextViewBridge) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingUpdate, let tv = textView, !tv.hasMarkedText() else { return }
            if parent.text != tv.string {
                parent.text = tv.string
                parent.onEdited()
            }
            updateCursorLocation(from: tv)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isApplyingUpdate, let tv = textView, !tv.hasMarkedText() else { return }
            updateCursorLocation(from: tv)
        }

        private func updateCursorLocation(from tv: NSTextView) {
            let ns = tv.string as NSString
            let offset = min(max(0, tv.selectedRange().location), ns.length)
            let prefix = ns.substring(to: offset)
            let lines = prefix.components(separatedBy: "\n")
            let line = max(1, lines.count)
            let col = (lines.last?.count ?? 0) + 1
            if parent.cursorLine != line { parent.cursorLine = line }
            if parent.cursorColumn != col { parent.cursorColumn = col }
            if parent.cursorUtf16Offset != offset { parent.cursorUtf16Offset = offset }
        }
    }
}

struct OrbitMacCodeEditorView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let path: String

    @Environment(\.colorScheme) private var colorScheme
    @State private var draftContent: String = ""
    @State private var loadedEtag: String?
    @State private var isDirty: Bool = false
    @State private var isSaving: Bool = false
    @State private var conflictBanner: String?
    @State private var cursorLine: Int = 1
    @State private var cursorColumn: Int = 1
    @State private var cursorUtf16Offset: Int = 0
    @State private var pendingCursorOffset: Int?
    @State private var fimSuggestion: String?
    @State private var diagnostics: [OrbitEditorDiagnostic] = []

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let file = store.activeFilePreview
        let isMatchingFile = file?.path == path

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "doc.text")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text(OrbitPathLogic.basename(path))
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                if isDirty {
                    Circle()
                        .fill(palette.warning)
                        .frame(width: 6, height: 6)
                        .help(OrbitL10n.tr("Unsaved changes"))
                }
                if let lang = file?.language, !lang.isEmpty, isMatchingFile {
                    Text(lang)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                }
                Spacer(minLength: 4)

                OrbitMacPillButton(title: "FIM", systemImage: "sparkles") {
                    requestFimCompletion()
                }
                OrbitMacPillButton(title: "LSP", systemImage: "stethoscope") {
                    refreshDiagnostics()
                }
                if isMatchingFile && (file?.writable == true) {
                    OrbitMacPillButton(
                        title: isSaving ? OrbitL10n.tr("Saving…") : OrbitL10n.tr("Save"),
                        systemImage: "square.and.arrow.down"
                    ) {
                        saveFile(forceOverwrite: false)
                    }
                    .disabled(!isDirty || isSaving)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.drawer)

            OrbitMacHairline()

            if let conflictBanner {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(palette.warning)
                    Text(conflictBanner)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(2)
                    Spacer()
                    Button(OrbitL10n.tr("Reload")) {
                        self.conflictBanner = nil
                        Task { @MainActor in
                            await store.loadFilePreview(path: path)
                            hydrateFromLoadedFile()
                        }
                    }
                    .controlSize(.small)
                    Button(OrbitL10n.tr("Overwrite")) {
                        saveFile(forceOverwrite: true)
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(palette.warning.opacity(0.14))
                OrbitMacHairline()
            }

            if let fimSuggestion, !fimSuggestion.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.accentSky)
                    Text(fimSuggestion.replacingOccurrences(of: "\n", with: " ↵ "))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                    Spacer()
                    Button(OrbitL10n.tr("Accept (Tab)")) {
                        _ = acceptFimSuggestion()
                    }
                    .controlSize(.mini)
                    Button(OrbitL10n.tr("Dismiss")) {
                        self.fimSuggestion = nil
                    }
                    .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(palette.accentSky.opacity(0.12))
                OrbitMacHairline()
            }

            if isMatchingFile {
                OrbitCodeEditorTextViewBridge(
                    text: $draftContent,
                    cursorLine: $cursorLine,
                    cursorColumn: $cursorColumn,
                    cursorUtf16Offset: $cursorUtf16Offset,
                    pendingCursorOffset: $pendingCursorOffset,
                    isDark: palette.isDark,
                    isWritable: file?.writable ?? false,
                    fontSize: preferences.density.codeFontSize,
                    onEdited: { isDirty = true },
                    onSave: { saveFile(forceOverwrite: false) },
                    onAcceptFim: { acceptFimSuggestion() },
                    onDismissFim: {
                        guard fimSuggestion != nil else { return false }
                        fimSuggestion = nil
                        return true
                    }
                )
            } else {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(OrbitL10n.tr("Loading file…"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if !diagnostics.isEmpty {
                OrbitMacHairline()
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(diagnostics.prefix(6)) { diag in
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(diag.severity.contains("err") ? palette.danger : palette.warning)
                                    .frame(width: 6, height: 6)
                                Text("L\(diag.line)")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                                Text(diag.message)
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
                .frame(maxHeight: 96)
                .background(palette.drawer)
            }

            OrbitMacHairline()
            HStack(spacing: 10) {
                Text("Ln \(cursorLine), Col \(cursorColumn)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                if !diagnostics.isEmpty {
                    Text("\(diagnostics.count) LSP")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.warning)
                }
                Spacer()
                Text(OrbitPathLogic.shortPath(path))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(palette.fgFaint)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(palette.drawer)
        }
        .task(id: path) {
            await store.loadFilePreview(path: path)
            hydrateFromLoadedFile()
            refreshDiagnostics()
        }
    }

    private func hydrateFromLoadedFile() {
        guard let file = store.activeFilePreview, file.path == path else { return }
        draftContent = file.content
        loadedEtag = file.etag
        isDirty = false
        conflictBanner = nil
        fimSuggestion = nil
    }

    private func saveFile(forceOverwrite: Bool) {
        let isWritable = store.activeFilePreview?.path == path && (store.activeFilePreview?.writable == true)
        guard isWritable, isDirty || forceOverwrite, !isSaving else { return }
        isSaving = true
        let contentToSave = draftContent
        let expectedEtag = forceOverwrite ? nil : loadedEtag
        Task { @MainActor in
            defer { isSaving = false }
            let outcome = await store.writeWorkspaceFile(
                path: path,
                content: contentToSave,
                expectedEtag: expectedEtag
            )
            switch outcome {
            case let .saved(newEtag):
                loadedEtag = newEtag
                // Only clear `isDirty` if user didn't continue editing while save was in flight.
                if draftContent == contentToSave {
                    isDirty = false
                }
                conflictBanner = nil
            case let .conflict(message):
                conflictBanner = message
            case let .failed(message):
                store.showToast(message)
            }
        }
    }

    private func refreshDiagnostics() {
        Task { @MainActor in
            let list = await store.fetchLspDiagnostics(path: path)
            diagnostics = list
        }
    }

    private func requestFimCompletion() {
        let content = draftContent
        let line = cursorLine
        let col = cursorColumn
        Task { @MainActor in
            let suggestion = await store.requestFimPrediction(
                path: path,
                content: content,
                line: line,
                column: col
            )
            if let suggestion, !suggestion.isEmpty {
                fimSuggestion = suggestion
            } else {
                store.showToast(OrbitL10n.tr("No inline edit suggestion available"))
            }
        }
    }

    private func acceptFimSuggestion() -> Bool {
        guard let suggestion = fimSuggestion, !suggestion.isEmpty else { return false }
        let ns = draftContent as NSString
        let safeLoc = min(max(0, cursorUtf16Offset), ns.length)
        draftContent = ns.replacingCharacters(in: NSRange(location: safeLoc, length: 0), with: suggestion)
        let nextPos = safeLoc + (suggestion as NSString).length
        cursorUtf16Offset = nextPos
        pendingCursorOffset = nextPos
        isDirty = true
        fimSuggestion = nil
        return true
    }
}
