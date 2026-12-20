import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Shared Subagent & Peer Crew Models

struct OrbitSubagentCrewEntry: Identifiable, Equatable {
    let id: String
    let hostId: String
    let managedAgentId: String?
    let providerSubagentId: String?
    let parentAgentId: String?
    let parentHostId: String?
    let title: String
    let subtitle: String?
    let provider: FfiProviderKind?
    let isRunning: Bool
    let isAwaitingPermission: Bool
    let isFailed: Bool
    let isCanceled: Bool
    let avatarSlug: String?
    let worktreeBranch: String?

    var avatarSeed: String {
        if let managed = managedAgentId, !managed.isEmpty { return managed }
        if let providerSub = providerSubagentId, !providerSub.isEmpty { return providerSub }
        return id
    }

    var avatarStatus: OrbitSubagentAvatarStatus {
        if isAwaitingPermission { return .awaitingPermission }
        if isRunning { return .running }
        if isFailed { return .failed }
        if isCanceled { return .canceled }
        return .completed
    }
}

func orbitPeerAvatarStatus(for card: FfiAgentCard?) -> OrbitSubagentAvatarStatus {
    guard let card else { return .idle }
    if card.isAwaitingPermission { return .awaitingPermission }
    if card.isForegroundRunning || card.isRunning { return .running }
    let lower = card.statusLabel.lowercased()
    if lower.contains("err") || lower.contains("fail") { return .failed }
    if lower.contains("cancel") || lower.contains("stop") { return .canceled }
    return .idle
}

// MARK: - Unified Scope-Isolated Agent Composer Dock (Subagent & PeerSplit Parity)

struct OrbitScopedAgentComposerDock: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let scope: OrbitSessionScopeKey
    let placeholder: String
    let isBusy: Bool
    let palette: OrbitPalette

    @State private var stagedAttachments: [OrbitMacComposerAttachment] = []
    @State private var inFlightStagingCount: Int = 0

    private var isStagingAttachment: Bool {
        inFlightStagingCount > 0
    }

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp", "svg",
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !stagedAttachments.isEmpty || isStagingAttachment {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(stagedAttachments) { item in
                            HStack(spacing: 5) {
                                Image(systemName: item.isImage ? "photo" : "doc")
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                                Text(item.displayName)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                Button {
                                    stagedAttachments.removeAll { $0.id == item.id }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                            )
                        }

                        if isStagingAttachment {
                            HStack(spacing: 4) {
                                ProgressView().controlSize(.mini)
                                Text(OrbitL10n.tr("Staging…"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .padding(.horizontal, 6)
                        }
                    }
                }
            }

            HStack(alignment: .bottom, spacing: 6) {
                Menu {
                    Button {
                        pickFilesToAttach()
                    } label: {
                        Label(OrbitL10n.tr("Attach File or Image…"), systemImage: "paperclip")
                    }

                    Button {
                        pasteClipboardImage()
                    } label: {
                        Label(OrbitL10n.tr("Paste Clipboard Image"), systemImage: "photo.on.rectangle")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 28, height: 28)
                        .background(palette.elevated, in: Circle())
                        .overlay(Circle().strokeBorder(palette.borderDefault, lineWidth: 0.5))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(isStagingAttachment)
                .padding(.bottom, 5)
                .help(OrbitL10n.tr("Attach files or clipboard image"))

                OrbitMacMiniComposerView(
                    scopeKey: scope.storageKey,
                    placeholder: placeholder,
                    isBusy: isBusy,
                    onSubmit: { text in
                        submitMessage(text)
                    },
                    onStop: {
                        interruptScopedAgent()
                    },
                    sendOnEnter: preferences.sendOnEnter,
                    fontSize: 13,
                    onDropFiles: { urls in
                        stageLocalFileURLs(urls)
                    }
                )
                .id(scope.storageKey)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(palette.drawer)
        .onChange(of: scope.storageKey) { _, _ in
            stagedAttachments.removeAll()
            inFlightStagingCount = 0
        }
    }

    private func submitMessage(_ rawText: String) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !stagedAttachments.isEmpty else { return }

        let attachmentsSnapshot = stagedAttachments
        stagedAttachments = []

        let prefixLines = attachmentsSnapshot.map { att -> String in
            OrbitMacFilesExplorerTreeLogic.formatQuotedFileMention(att.referencePath)
        }
        let composedPrompt: String = {
            if prefixLines.isEmpty { return trimmed }
            let joinedRefs = prefixLines.joined(separator: " ")
            return trimmed.isEmpty ? joinedRefs : "\(joinedRefs)\n\n\(trimmed)"
        }()

        Task { @MainActor in
            await store.sendDirectMessage(to: scope, prompt: composedPrompt)
        }
    }

    private func interruptScopedAgent() {
        guard let core = store.session?.core else { return }
        let targetScope = scope
        Task {
            await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                core.interruptAgent(hostId: targetScope.hostId, agentId: targetScope.agentId)
            }
        }
    }

    private func pickFilesToAttach() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = OrbitL10n.tr("Attach")
        let expectedScopeKey = scope.storageKey
        let handleSelection: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK,
                  expectedScopeKey == scope.storageKey,
                  !panel.urls.isEmpty else
            {
                return
            }
            stageLocalFileURLs(panel.urls)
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

    private func pasteClipboardImage() {
        guard let pngData = OrbitClipboardAndDropExtractor.extractClipboardPngData(),
              !pngData.isEmpty else
        {
            store.showToast(OrbitL10n.tr("No image found on clipboard"), style: .info)
            return
        }
        let filename = "clipboard-\(Int(Date().timeIntervalSince1970)).png"
        stageBytesToHost(data: pngData, filename: filename, isImage: true)
    }

    private func stageLocalFileURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let targetHostId = scope.hostId
        let expectedScopeKey = scope.storageKey
        let isLocal = store.isHostLocal(targetHostId)

        for url in urls where url.isFileURL {
            let filename = url.lastPathComponent
            let ext = url.pathExtension.lowercased()
            let isImg = Self.imageExtensions.contains(ext)

            if isLocal {
                stagedAttachments.append(
                    OrbitMacComposerAttachment(
                        displayName: filename,
                        referencePath: url.path,
                        isImage: isImg
                    )
                )
            } else {
                inFlightStagingCount += 1
                Task { @MainActor in
                    defer {
                        if expectedScopeKey == scope.storageKey {
                            inFlightStagingCount = max(0, inFlightStagingCount - 1)
                        }
                    }
                    do {
                        let data = try await Task.detached(priority: .userInitiated) {
                            let values = try url.resourceValues(forKeys: [.fileSizeKey])
                            if let size = values.fileSize, size > OrbitMacComposerParityLogic.maxAttachmentUploadBytes {
                                throw OrbitWorkbenchFileError.operationFailed("Attachment exceeds 50 MB upload limit")
                            }
                            return try Data(contentsOf: url, options: [.mappedIfSafe])
                        }.value
                        guard expectedScopeKey == scope.storageKey else { return }
                        await stageBytesAsync(
                            data: data,
                            filename: filename,
                            isImage: isImg,
                            targetHost: targetHostId,
                            expectedScopeKey: expectedScopeKey
                        )
                    } catch {
                        guard expectedScopeKey == scope.storageKey else { return }
                        store.showToast(error.localizedDescription, style: .error)
                    }
                }
            }
        }
    }

    private func stageBytesToHost(data: Data, filename: String, isImage: Bool) {
        let targetHostId = scope.hostId
        let expectedScopeKey = scope.storageKey
        inFlightStagingCount += 1
        Task { @MainActor in
            defer {
                if expectedScopeKey == scope.storageKey {
                    inFlightStagingCount = max(0, inFlightStagingCount - 1)
                }
            }
            await stageBytesAsync(
                data: data,
                filename: filename,
                isImage: isImage,
                targetHost: targetHostId,
                expectedScopeKey: expectedScopeKey
            )
        }
    }

    private func stageBytesAsync(
        data: Data,
        filename: String,
        isImage: Bool,
        targetHost: String,
        expectedScopeKey: String
    ) async {
        guard let desktop = store.desktopBridge, !targetHost.isEmpty else {
            store.showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        guard data.count <= OrbitMacComposerParityLogic.maxAttachmentUploadBytes else {
            store.showToast(OrbitL10n.tr("Attachment exceeds 50 MB upload limit"), style: .warning)
            return
        }
        do {
            let staged: FfiStagedAttachmentInfo = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.stageHostAttachmentBytes(hostId: targetHost, filename: filename, bytes: data)
            }
            guard expectedScopeKey == scope.storageKey else { return }
            stagedAttachments.append(
                OrbitMacComposerAttachment(
                    displayName: filename,
                    referencePath: staged.path,
                    isImage: isImage
                )
            )
        } catch {
            guard expectedScopeKey == scope.storageKey else { return }
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}
