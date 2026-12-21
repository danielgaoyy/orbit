import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Export Transcript Modal Sheet (Markdown / HTML / JSON + Sheet-Modal NSSavePanel)

public struct OrbitMacExportTranscriptSheet: View {
    @Bindable var store: OrbitMacAppStore
    let request: OrbitMacScopedSessionSheetRequest
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var format: FfiExportFormat = .markdown
    @State private var includeThinking: Bool = false
    @State private var includeToolCalls: Bool = true
    @State private var includeTimestamps: Bool = true
    @State private var exported: FfiExportedTranscript?
    @State private var isLoading: Bool = false
    @State private var isSaving: Bool = false
    @State private var copiedFeedback: Bool = false
    @State private var copiedResetTask: Task<Void, Never>?
    @State private var errorMessage: String?

    public init(
        store: OrbitMacAppStore,
        request: OrbitMacScopedSessionSheetRequest,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.request = request
        self.onDismiss = onDismiss
    }

    private var exportOptions: FfiExportOptions {
        FfiExportOptions(
            format: format,
            includeThinking: includeThinking,
            includeToolCalls: includeToolCalls,
            includeTimestamps: includeTimestamps
        )
    }

    private var reloadKey: String {
        "\(request.id)::\(format)::\(includeThinking)::\(includeToolCalls)::\(includeTimestamps)"
    }

    public var body: some View {
        let palette = OrbitMacModalFormat.resolvedPalette(store: store, colorScheme: colorScheme)

        VStack(spacing: 0) {
            OrbitMacSheetHeader(
                icon: "square.and.arrow.up",
                title: OrbitL10n.tr("Export Transcript"),
                subtitle: request.title,
                isCloseDisabled: isSaving,
                onDismiss: {
                    if !isSaving { onDismiss() }
                }
            )

            OrbitMacHairline()

            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Text(OrbitL10n.tr("Format"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                    Picker("", selection: $format) {
                        Text("Markdown").tag(FfiExportFormat.markdown)
                        Text("HTML").tag(FfiExportFormat.html)
                        Text("JSON").tag(FfiExportFormat.json)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 280)
                    Spacer()
                }

                HStack(spacing: 18) {
                    Toggle(OrbitL10n.tr("Include Thinking"), isOn: $includeThinking)
                    Toggle(OrbitL10n.tr("Include Tool Calls"), isOn: $includeToolCalls)
                    Toggle(OrbitL10n.tr("Include Timestamps"), isOn: $includeTimestamps)
                }
                .toggleStyle(.checkbox)
                .font(.system(size: 12))

                if let errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(palette.danger)
                        Text(errorMessage)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgPrimary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.danger.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                // Live Preview Well
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(OrbitL10n.tr("Preview"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                        Spacer()
                        if let exported {
                            Text(
                                "\(exported.turnCount) \(OrbitL10n.tr("turns")) · \(OrbitMacModalFormat.byteSize(exported.byteLen)) · \(exported.suggestedFilename)"
                            )
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgFaint)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        }
                    }

                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(palette.code)
                        if isLoading {
                            OrbitMacActivitySpinner(.compact)
                        } else if let exported {
                            let excerpt = exported.content.count > 24_000
                                ? String(exported.content.prefix(24_000)) + "\n\n… (\(OrbitL10n.tr("preview truncated for speed; full transcript exported on Copy / Save")))"
                                : exported.content
                            ScrollView {
                                Text(excerpt)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(palette.fgSecondary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(12)
                            }
                        } else {
                            Text(OrbitL10n.tr("No transcript content available"))
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgMuted)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                    )
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            OrbitMacHairline()

            HStack(spacing: 10) {
                OrbitMacPillButton(
                    title: copiedFeedback ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy to Clipboard"),
                    systemImage: copiedFeedback ? "checkmark" : "doc.on.doc",
                    tint: copiedFeedback ? palette.direct : nil
                ) {
                    guard let content = exported?.content else { return }
                    OrbitMacModalFormat.copyToPasteboard(content)
                    copiedFeedback = true
                    store.showToast(OrbitL10n.tr("Copied transcript to clipboard"), style: .success)
                    copiedResetTask?.cancel()
                    copiedResetTask = Task { @MainActor in
                        do {
                            try await Task.sleep(nanoseconds: 1_600_000_000)
                        } catch {
                            return
                        }
                        guard !Task.isCancelled else { return }
                        copiedFeedback = false
                    }
                }
                .disabled(exported == nil || isLoading)

                Spacer()

                OrbitMacPillButton(title: OrbitL10n.tr("Close")) {
                    if !isSaving { onDismiss() }
                }
                .disabled(isSaving)

                OrbitMacPillButton(
                    title: isSaving ? OrbitL10n.tr("Saving…") : OrbitL10n.tr("Save to File…"),
                    systemImage: "arrow.down.doc",
                    isProminent: true
                ) {
                    saveWithNativePanel()
                }
                .disabled(exported == nil || isLoading || isSaving)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 620, height: 520)
        .background(palette.canvas)
        .environment(\.orbitPalette, palette)
        .interactiveDismissDisabled(isSaving)
        .orbitSheetBackdropDismissDisabled(isSaving)
        .onDisappear {
            copiedResetTask?.cancel()
            copiedResetTask = nil
        }
        .task(id: reloadKey) {
            await refreshPreview()
        }
    }

    private func refreshPreview() async {
        guard let core = store.session?.core else {
            errorMessage = OrbitL10n.tr("Orbit Core is not ready yet")
            return
        }
        let options = exportOptions
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let result: FfiExportedTranscript = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.exportAgentTranscript(
                    hostId: request.hostId,
                    agentId: request.agentId,
                    options: options
                )
            }
            guard !Task.isCancelled else { return }
            exported = result
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            exported = nil
            errorMessage = error.localizedDescription
        }
    }

    private func saveWithNativePanel() {
        guard let exported, !isSaving else { return }
        let suggestedFilename = exported.suggestedFilename
        let fallbackContent = exported.content
        let selectedFormat = format
        let options = exportOptions
        let desktop = store.session?.desktop
        let hostId = request.hostId
        let agentId = request.agentId

        isSaving = true
        errorMessage = nil

        Task { @MainActor in
            // Always default to local `~/Downloads` — never probe `FileManager.fileExists` on a
            // potentially remote host's `request.cwd`!
            let downloadsDirectoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first

            let panel = NSSavePanel()
            panel.nameFieldStringValue = suggestedFilename
            panel.canCreateDirectories = true
            panel.isExtensionHidden = false
            switch selectedFormat {
            case .markdown:
                panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
            case .html:
                panel.allowedContentTypes = [.html]
            case .json:
                panel.allowedContentTypes = [.json]
            }
            panel.directoryURL = downloadsDirectoryURL

            let response: NSApplication.ModalResponse
            if let hostWindow = NSApp.keyWindow ?? NSApp.mainWindow {
                response = await panel.beginSheetModal(for: hostWindow)
            } else {
                response = panel.runModal()
            }

            guard response == .OK, let destURL = panel.url else {
                isSaving = false
                return
            }

            defer { isSaving = false }
            do {
                if let desktop {
                    _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        try desktop.saveExportedTranscriptToPath(
                            hostId: hostId,
                            agentId: agentId,
                            options: options,
                            destinationPath: destURL.path
                        )
                    }
                } else {
                    try await Task.detached(priority: .userInitiated) {
                        try fallbackContent.write(to: destURL, atomically: true, encoding: .utf8)
                    }.value
                }
                store.showToast(
                    OrbitL10n.fmtKey("media.savedTo", defaultValue: "Saved %@", destURL.lastPathComponent),
                    style: .success,
                    actionLabel: OrbitL10n.tr("Reveal"),
                    actionKind: .revealInFinder(destURL.path),
                    durationSeconds: 5.0
                )
                onDismiss()
            } catch {
                errorMessage = error.localizedDescription
                store.showToast(error.localizedDescription, style: .error)
            }
        }
    }
}

// MARK: - Copy Code Blocks Modal Sheet (`1`–`9` & `⌘1`–`⌘9` Instant Copy + Close Button)

private struct OrbitMacCopyableCodeBlock: Identifiable, Equatable {
    let id: String
    let index: Int
    let turnNumber: Int
    let language: String
    let lineCount: Int
    let preview: String
    let code: String
}

@MainActor
private final class OrbitWeakSheetWindowBox {
    weak var window: NSWindow?
}

public struct OrbitMacCopyCodeBlocksSheet: View {
    @Bindable var store: OrbitMacAppStore
    let request: OrbitMacScopedSessionSheetRequest
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var blocks: [OrbitMacCopyableCodeBlock] = []
    @State private var selectedIds: Set<String> = []
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?
    @State private var keyMonitorHolder = OrbitEventMonitorHolder()
    @State private var sheetWindowBox = OrbitWeakSheetWindowBox()

    public init(
        store: OrbitMacAppStore,
        request: OrbitMacScopedSessionSheetRequest,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.request = request
        self.onDismiss = onDismiss
    }

    public var body: some View {
        let palette = OrbitMacModalFormat.resolvedPalette(store: store, colorScheme: colorScheme)

        VStack(spacing: 0) {
            OrbitMacSheetHeader(
                icon: "doc.on.clipboard",
                title: OrbitL10n.tr("Copy Code Blocks"),
                subtitle: request.title,
                onDismiss: onDismiss
            )

            OrbitMacHairline()

            if isLoading {
                VStack(spacing: 10) {
                    OrbitMacActivitySpinner(.compact)
                    Text(OrbitL10n.tr("Extracting code blocks…"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if blocks.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "curlybraces")
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(palette.fgFaint)
                    Text(OrbitL10n.tr("No fenced code blocks in this conversation"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.danger)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 10) {
                    Text(OrbitL10n.fmt("%d code block(s) · press 1–9 to copy", blocks.count))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                    Button(selectedIds.count == blocks.count ? OrbitL10n.tr("Deselect All") : OrbitL10n.tr("Select All")) {
                        if selectedIds.count == blocks.count {
                            selectedIds.removeAll()
                        } else {
                            selectedIds = Set(blocks.map(\.id))
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.accentSky)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)

                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(Array(blocks.enumerated()), id: \.element.id) { idx, block in
                            let isChecked = selectedIds.contains(block.id)
                            OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 8) {
                                        Button {
                                            toggleSelection(block.id)
                                        } label: {
                                            Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                                                .font(.system(size: 14))
                                                .foregroundStyle(isChecked ? palette.fgPrimary : palette.fgFaint)
                                        }
                                        .buttonStyle(.plain)

                                        Text(block.language.isEmpty ? "text" : block.language)
                                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(palette.fgPrimary)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(palette.subtleFill, in: Capsule())

                                        Text("\(block.lineCount) \(OrbitL10n.tr("lines"))")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)

                                        Text("\(OrbitL10n.tr("Turn")) \(block.turnNumber)")
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgFaint)

                                        Spacer()

                                        if idx < 9 {
                                            OrbitMacKbdBadge("\(idx + 1)", compact: true)
                                        }

                                        OrbitMacPillButton(
                                            title: OrbitL10n.tr("Copy"),
                                            systemImage: "doc.on.doc"
                                        ) {
                                            copyBlocks([block])
                                        }
                                    }

                                    Text(block.preview)
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(palette.fgSecondary)
                                        .lineLimit(4)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(10)
                                        .background(palette.code, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                }
                                .padding(12)
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                toggleSelection(block.id)
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
                }
            }

            OrbitMacHairline()

            HStack(spacing: 8) {
                if let latest = blocks.first {
                    OrbitMacPillButton(
                        title: OrbitL10n.tr("Copy Last Block"),
                        systemImage: "bolt"
                    ) {
                        copyBlocks([latest])
                    }
                }

                Spacer()

                OrbitMacPillButton(title: OrbitL10n.tr("Close"), action: onDismiss)

                OrbitMacPillButton(title: OrbitL10n.tr("Copy All")) {
                    copyBlocks(blocks)
                }
                .disabled(blocks.isEmpty)

                OrbitMacPillButton(
                    title: selectedIds.isEmpty
                        ? OrbitL10n.tr("Copy Selected")
                        : OrbitL10n.fmt("Copy Selected (%d)", selectedIds.count),
                    systemImage: "doc.on.doc",
                    isProminent: true
                ) {
                    let chosen = blocks.filter { selectedIds.contains($0.id) }
                    copyBlocks(chosen)
                }
                .disabled(selectedIds.isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 600, height: 520)
        .background(palette.canvas)
        .background(
            OrbitWindowReaderView { win in
                sheetWindowBox.window = win
            }
        )
        .environment(\.orbitPalette, palette)
        .task(id: request.id) {
            await loadCodeBlocks()
        }
        .onAppear {
            installShortcutMonitor()
        }
        .onDisappear {
            removeShortcutMonitor()
        }
    }

    private func installShortcutMonitor() {
        keyMonitorHolder.installLocal(matching: .keyDown) { event in
            // Scope 1–9 / ⌘1–⌘9 strictly to this sheet's own key window (zero cross-window hijack).
            guard let sheetWindow = sheetWindowBox.window,
                  sheetWindow.isKeyWindow,
                  event.window === sheetWindow,
                  sheetWindow.attachedSheet == nil,
                  !blocks.isEmpty else {
                return event
            }
            if let inputClient = sheetWindow.firstResponder as? NSTextInputClient, inputClient.hasMarkedText() {
                return event
            }
            let mods = event.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
                .intersection([.command, .control, .option, .shift])
            guard mods.isEmpty || mods == [.command] else { return event }
            if mods.isEmpty, sheetWindow.firstResponder is NSTextView {
                return event
            }
            guard let chars = event.charactersIgnoringModifiers,
                  chars.count == 1,
                  let digit = Int(chars),
                  (1...9).contains(digit),
                  digit <= blocks.count else {
                return event
            }
            copyBlocks([blocks[digit - 1]])
            return nil
        }
    }

    private func removeShortcutMonitor() {
        keyMonitorHolder.invalidate()
    }

    private func toggleSelection(_ id: String) {
        if selectedIds.contains(id) {
            selectedIds.remove(id)
        } else {
            selectedIds.insert(id)
        }
    }

    private func copyBlocks(_ list: [OrbitMacCopyableCodeBlock]) {
        guard !list.isEmpty else { return }
        let combined = list.map(\.code).joined(separator: "\n\n")
        OrbitMacModalFormat.copyToPasteboard(combined)
        if list.count == 1 {
            store.showToast(OrbitL10n.tr("Copied code block to clipboard"), style: .success)
        } else {
            store.showToast(OrbitL10n.fmt("Copied %d code blocks to clipboard", list.count), style: .success)
        }
        onDismiss()
    }

    private func loadCodeBlocks() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        if let core = store.session?.core {
            do {
                let ffiBlocks: [FfiExtractedCodeBlock] = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.listAgentCodeBlocks(hostId: request.hostId, agentId: request.agentId)
                }
                guard !Task.isCancelled else { return }
                if !ffiBlocks.isEmpty {
                    let mapped = ffiBlocks.reversed().map { blk in
                        OrbitMacCopyableCodeBlock(
                            id: "ffi:\(blk.turnIndex):\(blk.index)",
                            index: Int(blk.index),
                            turnNumber: Int(blk.turnIndex) + 1,
                            language: blk.language,
                            lineCount: Int(blk.lineCount),
                            preview: blk.preview.isEmpty ? Self.makePreview(blk.code) : blk.preview,
                            code: blk.code
                        )
                    }
                    blocks = mapped
                    if let first = mapped.first {
                        selectedIds = [first.id]
                    }
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }

        let scope = OrbitSessionScopeKey(hostId: request.hostId, agentId: request.agentId)
        let turns: [FfiStageTurn] = {
            if let scopedTurns = store.stagePool.existingStore(for: scope)?.turns {
                return scopedTurns
            }
            if store.activeScope == scope, let activeTurns = store.activeStageStore?.turns {
                return activeTurns
            }
            return []
        }()
        let extracted = Self.extractBlocks(from: turns)
        blocks = extracted
        if let first = extracted.first {
            selectedIds = [first.id]
        }
    }

    private static func makePreview(_ code: String) -> String {
        code.split(separator: "\n", omittingEmptySubsequences: false)
            .prefix(4)
            .joined(separator: "\n")
    }

    private static func extractBlocks(from turns: [FfiStageTurn]) -> [OrbitMacCopyableCodeBlock] {
        var collected: [OrbitMacCopyableCodeBlock] = []
        var counter = 0

        func collectRichBlocks(_ richBlocks: [FfiRichBlock], turnNumber: Int) {
            for block in richBlocks {
                if case let .codeBlock(language, rawCode, _, _, _) = block {
                    let trimmed = rawCode.trimmingCharacters(in: .newlines)
                    guard !trimmed.isEmpty else { continue }
                    counter += 1
                    let lineCount = max(1, trimmed.split(separator: "\n", omittingEmptySubsequences: false).count)
                    collected.append(
                        OrbitMacCopyableCodeBlock(
                            id: "local:\(turnNumber):\(counter)",
                            index: counter,
                            turnNumber: turnNumber,
                            language: language,
                            lineCount: lineCount,
                            preview: makePreview(trimmed),
                            code: trimmed
                        )
                    )
                }
            }
        }

        func collectFromItem(_ item: FfiTimelineItem?, turnNumber: Int) {
            guard let item else { return }
            switch item {
            case let .assistantMessage(_, _, text, _, richBlocks, _):
                if !richBlocks.isEmpty {
                    collectRichBlocks(richBlocks, turnNumber: turnNumber)
                } else {
                    collectFencedCode(in: text, turnNumber: turnNumber)
                }
            case let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, text, _, _, _, _, _, _, _, _, _, richBlocks, _):
                if !richBlocks.isEmpty {
                    collectRichBlocks(richBlocks, turnNumber: turnNumber)
                } else {
                    collectFencedCode(in: text, turnNumber: turnNumber)
                }
            default:
                break
            }
        }

        func collectFencedCode(in markdown: String, turnNumber: Int) {
            guard markdown.contains("```") else { return }
            let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            var inFence = false
            var lang = ""
            var buffer: [String] = []
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("```") {
                    if !inFence {
                        inFence = true
                        lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                        buffer = []
                    } else {
                        inFence = false
                        let code = buffer.joined(separator: "\n")
                        if !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            counter += 1
                            collected.append(
                                OrbitMacCopyableCodeBlock(
                                    id: "fence:\(turnNumber):\(counter)",
                                    index: counter,
                                    turnNumber: turnNumber,
                                    language: lang,
                                    lineCount: max(1, buffer.count),
                                    preview: makePreview(code),
                                    code: code
                                )
                            )
                        }
                        buffer = []
                    }
                } else if inFence {
                    buffer.append(line)
                }
            }
        }

        for turn in turns {
            let turnNum = Int(turn.turnIndex) + 1
            let segments = turn.displaySegments ?? turn.liveSegments
            var foundSegmentMessage = false
            for seg in segments {
                switch seg {
                case let .assistantMessage(_, item), let .agentMessage(_, item):
                    foundSegmentMessage = true
                    collectFromItem(item, turnNumber: turnNum)
                default:
                    break
                }
            }
            if !foundSegmentMessage {
                collectFromItem(turn.terminalReply ?? turn.lastAssistantReply ?? turn.agentMessage, turnNumber: turnNum)
            }
        }

        return collected.reversed()
    }
}
