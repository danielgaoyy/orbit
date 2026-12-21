import AppKit
import Foundation
import OrbitAppleCore
import OrbitAppleLogic
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Rich Side Question Composer (Persisted Drafts + Clipboard Image Paste + Remote-Staged Attachments)

struct OrbitSideQuestionRichComposerView: View {
    @Bindable var store: OrbitMacAppStore
    let palette: OrbitPalette
    let hostId: String
    let scopeMatchesActiveHost: Bool
    let validCwd: String?
    let storageKey: String
    let recentSessionFiles: [FfiSessionTouchedFile]
    let isBusy: Bool
    let sendOnEnter: Bool
    let fontSize: CGFloat
    let focusNonce: Int
    let onSubmit: (String) -> Void
    let onStop: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draftText: String
    @State private var hydratedStorageKey: String
    @State private var draftPersistTask: Task<Void, Never>? = nil
    @State private var hasMarkedText: Bool = false
    @State private var measuredHeight: CGFloat = 28
    @State private var isDropTargeted: Bool = false
    @State private var isWorkspacePickerOpen: Bool = false
    @State private var workspaceSearchQuery: String = ""
    @State private var promptHistory: [String] = []
    @State private var historyCursor: Int? = nil
    @State private var savedDraftBeforeHistory: String? = nil

    private let minHeight: CGFloat = 28
    private let maxHeight: CGFloat = 132

    init(
        store: OrbitMacAppStore,
        palette: OrbitPalette,
        hostId: String,
        scopeMatchesActiveHost: Bool,
        validCwd: String?,
        storageKey: String,
        recentSessionFiles: [FfiSessionTouchedFile],
        isBusy: Bool,
        sendOnEnter: Bool,
        fontSize: CGFloat,
        focusNonce: Int,
        onSubmit: @escaping (String) -> Void,
        onStop: @escaping () -> Void
    ) {
        self.store = store
        self.palette = palette
        self.hostId = hostId
        self.scopeMatchesActiveHost = scopeMatchesActiveHost
        self.validCwd = validCwd
        self.storageKey = storageKey
        self.recentSessionFiles = recentSessionFiles
        self.isBusy = isBusy
        self.sendOnEnter = sendOnEnter
        self.fontSize = fontSize
        self.focusNonce = focusNonce
        self.onSubmit = onSubmit
        self.onStop = onStop
        let initialDraft = store.workbench.sideQuestionDraftByThreadKey[storageKey] ?? ""
        self._draftText = State(initialValue: initialDraft)
        self._hydratedStorageKey = State(initialValue: storageKey)
    }

    private var combinedQuotes: [String] {
        var out: [String] = []
        if let legacy = store.workbench.pendingSideQuestionContextByThreadKey[storageKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !legacy.isEmpty
        {
            out.append(legacy)
        }
        for q in store.workbench.sideQuestionPendingQuotesByThreadKey[storageKey] ?? [] {
            let clean = q.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && !out.contains(clean) {
                out.append(clean)
            }
        }
        return out
    }

    private var pendingAttachments: [OrbitSideQuestionAttachmentDraft] {
        store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] ?? []
    }

    private var activeOverride: OrbitSideQuestionModelOverride? {
        store.workbench.sideQuestionModelOverrideByThreadKey[storageKey]
    }

    private var availableCatalogs: [FfiProviderModelCatalog] {
        if !hostId.isEmpty,
           let hostCatalogs = store.fleet.hostDetailsById[hostId]?.providerCatalogs,
           !hostCatalogs.isEmpty
        {
            return hostCatalogs
        }
        if scopeMatchesActiveHost {
            if let activeHostCatalogs = store.fleet.activeHostDetail?.providerCatalogs, !activeHostCatalogs.isEmpty {
                return activeHostCatalogs
            }
            if !store.activeProviderCatalogs.isEmpty {
                return store.activeProviderCatalogs
            }
        }
        let standard: [FfiProviderKind] = [.claudeCode, .codex, .geminiCli, .antigravity]
        return standard.map { fallbackProviderCatalog(provider: $0) }
    }

    private var overridePillLabel: String {
        guard let override = activeOverride, !override.isInherit else {
            return OrbitL10n.tr("Inherit session")
        }
        let prov = override.provider.map { OrbitStageFailoverLogic.displayProviderLabel(for: $0) } ?? ""
        if let model = override.model, !model.isEmpty {
            return prov.isEmpty ? model : "\(prov) · \(model)"
        }
        return prov.isEmpty ? OrbitL10n.tr("Inherit session") : prov
    }

    var body: some View {
        let quotes = combinedQuotes
        let attachments = pendingAttachments
        let canSend = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
        let showStop = isBusy && draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty
        let clampedHeight = clampHeight(draftText.isEmpty && !hasMarkedText ? minHeight : measuredHeight)
        let sendHint = sendOnEnter
            ? "↵ \(OrbitL10n.tr("Send")) · ⇧↵ \(OrbitL10n.tr("Newline"))"
            : "⌘↵ \(OrbitL10n.tr("Send"))"

        VStack(alignment: .leading, spacing: 6) {
            if !quotes.isEmpty || !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(Array(quotes.enumerated()), id: \.offset) { _, snippet in
                            HStack(spacing: 4) {
                                Image(systemName: "text.quote")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                Text(snippet.replacingOccurrences(of: "\n", with: " "))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(1)
                                    .frame(maxWidth: 160, alignment: .leading)
                                Button {
                                    removeQuote(snippet)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(palette.hairline, lineWidth: 0.5)
                            )
                        }

                        ForEach(attachments) { item in
                            let isImg = (item.mimeType ?? "").lowercased().hasPrefix("image/")
                            HStack(spacing: 4) {
                                Image(systemName: item.isWorkspaceFile ? "doc.text" : (isImg ? "photo" : "paperclip"))
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.fgMuted)
                                Text(item.displayName)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                    .frame(maxWidth: 140, alignment: .leading)
                                Button {
                                    removeAttachment(id: item.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(palette.hairline, lineWidth: 0.5)
                            )
                        }
                    }
                    .padding(.horizontal, 9)
                }
                .padding(.top, 7)
            }

            ZStack(alignment: .topLeading) {
                if draftText.isEmpty && !hasMarkedText {
                    Text(OrbitL10n.tr("Ask /btw without interrupting the active turn…"))
                        .font(.system(size: fontSize, weight: .regular))
                        .foregroundStyle(palette.fgFaint)
                        .padding(.leading, OrbitMacComposerLogic.editorCaretClearancePadding)
                        .padding(.top, 4)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                }

                OrbitSideQuestionComposerTextViewBridge(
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
                    onEscapeKey: returnFocusToMainStageComposer,
                    onHistoryNavigate: handleHistoryNavigate,
                    onDropFiles: attachLocalURLs,
                    onPastePngImage: { pngData, filename in
                        attachInlineImageBytes(pngData: pngData, filename: filename)
                    },
                    onPasteTiffImage: { tiffData, filename in
                        if let rep = NSBitmapImageRep(data: tiffData),
                           let pngData = rep.representation(using: .png, properties: [:])
                        {
                            attachInlineImageBytes(pngData: pngData, filename: filename)
                        }
                    },
                    onDragTargetedChanged: { targeted in
                        if isDropTargeted != targeted {
                            isDropTargeted = targeted
                        }
                    }
                )
                .frame(height: clampedHeight)
            }
            .padding(.horizontal, 8)
            .padding(.top, (quotes.isEmpty && attachments.isEmpty) ? 6 : 0)

            HStack(spacing: 6) {
                Menu {
                    Button {
                        presentLocalAttachmentPicker()
                    } label: {
                        Label(OrbitL10n.tr("Attach Local File or Image…"), systemImage: "paperclip")
                    }

                    Button {
                        pasteClipboardImage()
                    } label: {
                        Label(OrbitL10n.tr("Paste Clipboard Image"), systemImage: "photo.on.rectangle")
                    }

                    if let validCwd, !validCwd.isEmpty {
                        Button {
                            store.requestWorkspaceFiles(hostId: hostId, cwd: validCwd)
                            workspaceSearchQuery = ""
                            isWorkspacePickerOpen = true
                        } label: {
                            Label(OrbitL10n.tr("Attach Workspace File…"), systemImage: "folder.badge.plus")
                        }
                    }

                    if !recentSessionFiles.isEmpty {
                        Divider()
                        Section(OrbitL10n.tr("Recent Session Files")) {
                            ForEach(recentSessionFiles, id: \.path) { touched in
                                Button {
                                    attachWorkspaceFile(path: touched.path)
                                } label: {
                                    Label(OrbitPathLogic.basename(touched.path), systemImage: "doc.text")
                                }
                            }
                        }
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
                .help(OrbitL10n.tr("Attach file, image, or workspace context"))
                .popover(isPresented: $isWorkspacePickerOpen, arrowEdge: .top) {
                    workspaceFilePickerPopover
                }

                Menu {
                    Button {
                        store.workbench.sideQuestionModelOverrideByThreadKey.removeValue(forKey: storageKey)
                    } label: {
                        HStack {
                            Text(OrbitL10n.tr("Inherit session"))
                            if activeOverride == nil || activeOverride?.isInherit == true {
                                Image(systemName: "checkmark")
                            }
                        }
                    }

                    Divider()

                    ForEach(availableCatalogs, id: \.provider) { catalog in
                        let provSlug = OrbitStageFailoverLogic.wireProviderSlug(for: catalog.provider)
                        let provTitle = OrbitMacComposerLogic.providerDisplayName(catalog.provider)
                        Menu(provTitle) {
                            Button {
                                store.workbench.sideQuestionModelOverrideByThreadKey[storageKey] =
                                    OrbitSideQuestionModelOverride(provider: provSlug, model: nil)
                            } label: {
                                Text(OrbitL10n.tr("Provider Default"))
                            }
                            if !catalog.models.isEmpty {
                                Divider()
                                ForEach(catalog.models, id: \.id) { spec in
                                    Button {
                                        store.workbench.sideQuestionModelOverrideByThreadKey[storageKey] =
                                            OrbitSideQuestionModelOverride(provider: provSlug, model: spec.id)
                                    } label: {
                                        Text(spec.label.isEmpty ? spec.id : spec.label)
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "cpu")
                            .font(.system(size: 11, weight: .medium))
                        Text(overridePillLabel)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(
                        (activeOverride == nil || activeOverride?.isInherit == true)
                            ? palette.fgMuted
                            : palette.fgPrimary
                    )
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(palette.subtleFill.opacity(0.75), in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(maxWidth: 185, alignment: .leading)
                .help(OrbitL10n.tr("Override provider or model for this /btw thread"))

                Spacer(minLength: 4)

                Group {
                    if showStop {
                        Button(action: onStop) {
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
                        .help(OrbitL10n.tr("Stop /btw"))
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
                        .help("\(OrbitL10n.tr("Send")) (\(sendHint))")
                    }
                }
                .contentTransition(.symbolEffect(.replace))
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 7)
        }
        .orbitLiquidGlassSurface(cornerRadius: 14)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(palette.borderStrong, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL, .png, .tiff, .image], isTargeted: $isDropTargeted) { providers in
            handleDropProviders(providers)
        }
        .onAppear {
            hydrateDraftIfNeeded(for: storageKey)
        }
        .onChange(of: storageKey) { oldKey, nextKey in
            flushDraftToStore(text: draftText, forKey: oldKey)
            hydratedStorageKey = nextKey
            draftText = store.workbench.sideQuestionDraftByThreadKey[nextKey] ?? ""
            historyCursor = nil
            savedDraftBeforeHistory = nil
        }
        .onChange(of: draftText) { _, nextText in
            scheduleDraftPersist(nextText, forKey: storageKey)
        }
        .onDisappear {
            draftPersistTask?.cancel()
            draftPersistTask = nil
            flushDraftToStore(text: draftText, forKey: hydratedStorageKey)
        }
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: showStop)
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isDropTargeted)
    }

    private func hydrateDraftIfNeeded(for key: String) {
        hydratedStorageKey = key
        let persisted = store.workbench.sideQuestionDraftByThreadKey[key] ?? ""
        if draftText != persisted {
            draftText = persisted
        }
    }

    private func scheduleDraftPersist(_ text: String, forKey key: String) {
        draftPersistTask?.cancel()
        draftPersistTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 180_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            flushDraftToStore(text: text, forKey: key)
        }
    }

    private func flushDraftToStore(text: String, forKey key: String) {
        guard !key.isEmpty else { return }
        if text.isEmpty {
            if store.workbench.sideQuestionDraftByThreadKey[key] != nil {
                store.workbench.sideQuestionDraftByThreadKey.removeValue(forKey: key)
            }
        } else if store.workbench.sideQuestionDraftByThreadKey[key] != text {
            store.workbench.sideQuestionDraftByThreadKey[key] = text
        }
    }

    @ViewBuilder
    private var workspaceFilePickerPopover: some View {
        let allFiles = store.workspaceFiles(hostId: hostId, cwd: validCwd)
        let phase = store.workspaceFilesPhase(hostId: hostId, cwd: validCwd)
        let query = workspaceSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered: [String] = {
            if query.isEmpty {
                return Array(allFiles.prefix(40))
            }
            return Array(allFiles.filter { $0.lowercased().contains(query) }.prefix(40))
        }()

        VStack(alignment: .leading, spacing: 8) {
            OrbitInspectorFilterBar(
                placeholder: OrbitL10n.tr("Filter workspace files…"),
                text: $workspaceSearchQuery,
                palette: palette
            )

            if filtered.isEmpty {
                Text(
                    phase == .loading
                        ? OrbitL10n.tr("Loading workspace files…")
                        : OrbitL10n.tr("No matching workspace files")
                )
                .font(.system(size: 11))
                .foregroundStyle(palette.fgMuted)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filtered, id: \.self) { path in
                            Button {
                                attachWorkspaceFile(path: path)
                                isWorkspacePickerOpen = false
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(path)))
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgMuted)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(OrbitPathLogic.basename(path))
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        Text(path)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgFaint)
                                            .lineLimit(1)
                                            .truncationMode(.head)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.drawer)
    }

    private func clampHeight(_ raw: CGFloat) -> CGFloat {
        guard raw.isFinite, raw > 0 else { return minHeight }
        return min(maxHeight, max(minHeight, ceil(raw)))
    }

    private func submitNow() {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !pendingAttachments.isEmpty else { return }
        if !trimmed.isEmpty && promptHistory.last != trimmed {
            promptHistory.append(trimmed)
            if promptHistory.count > 32 {
                promptHistory.removeFirst(promptHistory.count - 32)
            }
        }
        historyCursor = nil
        savedDraftBeforeHistory = nil
        draftPersistTask?.cancel()
        draftPersistTask = nil
        draftText = ""
        flushDraftToStore(text: "", forKey: storageKey)
        measuredHeight = minHeight
        onSubmit(trimmed)
    }

    private func returnFocusToMainStageComposer() -> Bool {
        guard !isBusy, draftText.isEmpty, pendingAttachments.isEmpty else {
            return false
        }
        if let controller = (NSApp.keyWindow?.windowController as? MainWorkspaceWindowController)
            ?? (NSApp.mainWindow?.windowController as? MainWorkspaceWindowController)
        {
            controller.focusComposer()
            return true
        }
        return false
    }

    private func handleHistoryNavigate(_ delta: Int) -> Bool {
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

    private func removeQuote(_ snippet: String) {
        if let legacy = store.workbench.pendingSideQuestionContextByThreadKey[storageKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           legacy == snippet
        {
            store.workbench.pendingSideQuestionContextByThreadKey.removeValue(forKey: storageKey)
        }
        if var list = store.workbench.sideQuestionPendingQuotesByThreadKey[storageKey] {
            list.removeAll { $0.trimmingCharacters(in: .whitespacesAndNewlines) == snippet }
            if list.isEmpty {
                store.workbench.sideQuestionPendingQuotesByThreadKey.removeValue(forKey: storageKey)
            } else {
                store.workbench.sideQuestionPendingQuotesByThreadKey[storageKey] = list
            }
        }
    }

    private func removeAttachment(id: String) {
        guard var list = store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] else { return }
        list.removeAll { $0.id == id }
        if list.isEmpty {
            store.workbench.sideQuestionPendingAttachmentsByThreadKey.removeValue(forKey: storageKey)
        } else {
            store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] = list
        }
    }

    private func attachInlineImageBytes(pngData: Data, filename: String) {
        guard !pngData.isEmpty else { return }
        guard pngData.count <= OrbitMacComposerParityLogic.maxAttachmentUploadBytes else {
            store.showToast(OrbitL10n.tr("Attachment exceeds 50 MB upload limit"), style: .warning)
            return
        }
        var list = store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] ?? []
        let cleanName = filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "clipboard-\(Int(Date().timeIntervalSince1970)).png"
            : filename
        list.append(
            OrbitSideQuestionAttachmentDraft(
                displayName: cleanName,
                path: nil,
                mimeType: "image/png",
                isWorkspaceFile: false,
                inlineBytes: pngData
            )
        )
        store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] = list
    }

    private func pasteClipboardImage() {
        if let png = OrbitClipboardAndDropExtractor.extractClipboardPngData(), !png.isEmpty {
            attachInlineImageBytes(pngData: png, filename: "clipboard-\(Int(Date().timeIntervalSince1970)).png")
            return
        }
        store.showToast(OrbitL10n.tr("No image found on clipboard"), style: .info)
    }

    private func attachWorkspaceFile(path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] ?? []
        guard !list.contains(where: { $0.path == trimmed && $0.isWorkspaceFile }) else { return }
        let ext = (trimmed as NSString).pathExtension
        let mime = ext.isEmpty ? nil : UTType(filenameExtension: ext)?.preferredMIMEType
        list.append(
            OrbitSideQuestionAttachmentDraft(
                displayName: OrbitPathLogic.basename(trimmed),
                path: trimmed,
                mimeType: mime,
                isWorkspaceFile: true
            )
        )
        store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] = list
    }

    private func attachLocalURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        var list = store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] ?? []
        for url in urls where url.isFileURL {
            let path = url.path
            guard !path.isEmpty, !list.contains(where: { $0.path == path && !$0.isWorkspaceFile }) else { continue }
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
            list.append(
                OrbitSideQuestionAttachmentDraft(
                    displayName: url.lastPathComponent,
                    path: path,
                    mimeType: mime,
                    isWorkspaceFile: false
                )
            )
        }
        store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] = list
    }

    private func presentLocalAttachmentPicker() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = OrbitL10n.tr("Attach")
        let handleSelection: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            attachLocalURLs(panel.urls)
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window) { response in
                Task { @MainActor in handleSelection(response) }
            }
        } else {
            panel.begin { response in
                Task { @MainActor in handleSelection(response) }
            }
        }
    }

    private func handleDropProviders(_ providers: [NSItemProvider]) -> Bool {
        OrbitClipboardAndDropExtractor.extractDroppedItems(
            from: providers,
            allowInlineImages: true,
            onFileURLs: { urls in
                attachLocalURLs(urls)
            },
            onPngImage: { pngBytes, filename in
                attachInlineImageBytes(pngData: pngBytes, filename: filename)
            }
        )
    }
}

private struct OrbitSideQuestionComposerTextViewBridge: NSViewRepresentable {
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
    let onDropFiles: ([URL]) -> Void
    let onPastePngImage: (Data, String) -> Void
    let onPasteTiffImage: (Data, String) -> Void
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
        textView.onFilesDropped = { [weak coordinator] urls in
            coordinator?.parent.onDropFiles(urls)
        }
        textView.onImagePasted = { [weak coordinator] data, filename in
            coordinator?.parent.onPastePngImage(data, filename)
        }
        textView.onTiffImagePasted = { [weak coordinator] tiffData, filename in
            coordinator?.parent.onPasteTiffImage(tiffData, filename)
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
        var parent: OrbitSideQuestionComposerTextViewBridge
        weak var textView: OrbitMacComposerTextView?
        var lastFocusNonce: Int = 0
        var lastSyncedText: String = ""
        var wasMarkedTextActive: Bool = false
        var isApplyingUpdate: Bool = false

        init(parent: OrbitSideQuestionComposerTextViewBridge) {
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
