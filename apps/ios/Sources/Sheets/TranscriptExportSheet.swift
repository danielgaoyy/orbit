import SwiftUI

/// Native Transcript Export sheet powered by `exportAgentTranscript` + native `ShareLink`.
struct TranscriptExportSheet: View {
    @ObservedObject var store: OrbitIosStore
    var hostId: String? = nil
    var agentId: String? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    @State private var format: FfiExportFormat = .markdown
    @State private var includeThinking: Bool = false
    @State private var includeToolCalls: Bool = true
    @State private var includeTimestamps: Bool = true
    @State private var isExporting: Bool = false
    @State private var exportGeneration: UInt64 = 0
    @State private var export: ExportResult?

    private struct ExportScope: Equatable {
        let hostId: String?
        let agentId: String?
        let options: FfiExportOptions
    }

    private struct ExportResult {
        let scope: ExportScope
        let generation: UInt64
        let info: FfiExportedTranscript
        let url: URL
    }

    private var resolvedHostId: String? {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (explicit?.isEmpty == false) ? explicit : store.selectedHostId
    }

    private var resolvedAgentId: String? {
        let explicit = agentId?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (explicit?.isEmpty == false) ? explicit : store.selectedAgentId
    }

    private var exportScope: ExportScope {
        ExportScope(
            hostId: resolvedHostId,
            agentId: resolvedAgentId,
            options: FfiExportOptions(
                format: format,
                includeThinking: includeThinking,
                includeToolCalls: includeToolCalls,
                includeTimestamps: includeTimestamps
            )
        )
    }

    private var currentExport: ExportResult? {
        guard !isExporting, let export, export.generation == exportGeneration,
              export.scope == exportScope else { return nil }
        return export
    }

    @State private var exportError: String? = nil
    @State private var showCopiedBanner: Bool = false
    @State private var exportTask: Task<Void, Never>? = nil
    @State private var copiedResetTask: Task<Void, Never>? = nil

    var body: some View {
        let activeExport = currentExport
        let canTriggerExport = resolvedAgentId != nil || store.hasDemoStageOverlay || store.isDemoChatMode
        let isRefreshSecondary = activeExport != nil
        let isActionDisabled = isExporting || !canTriggerExport

        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
                    VStack(spacing: 0) {
                        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                            Text(OrbitL10n.tr("Format"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)

                            Picker(OrbitL10n.tr("Format"), selection: $format) {
                                Text("Markdown").tag(FfiExportFormat.markdown)
                                Text("JSON").tag(FfiExportFormat.json)
                                Text("HTML").tag(FfiExportFormat.html)
                            }
                            .pickerStyle(.segmented)
                            .onChange(of: format) {
                                OrbitHaptics.trigger(.selection)
                            }
                        }
                        .padding(OrbitSpacing.md)

                        OrbitHairline().padding(.leading, OrbitSpacing.md)

                        Toggle(OrbitL10n.tr("Include Thinking"), isOn: $includeThinking)
                            .font(OrbitTypography.subhead(.regular))
                            .tint(palette.direct)
                            .padding(.horizontal, OrbitSpacing.md)
                            .padding(.vertical, 10)
                            .frame(minHeight: OrbitSpacing.hitTarget)

                        OrbitHairline().padding(.leading, OrbitSpacing.md)

                        Toggle(OrbitL10n.tr("Include Tool Calls"), isOn: $includeToolCalls)
                            .font(OrbitTypography.subhead(.regular))
                            .tint(palette.direct)
                            .padding(.horizontal, OrbitSpacing.md)
                            .padding(.vertical, 10)
                            .frame(minHeight: OrbitSpacing.hitTarget)

                        OrbitHairline().padding(.leading, OrbitSpacing.md)

                        Toggle(OrbitL10n.tr("Include Timestamps"), isOn: $includeTimestamps)
                            .font(OrbitTypography.subhead(.regular))
                            .tint(palette.direct)
                            .padding(.horizontal, OrbitSpacing.md)
                            .padding(.vertical, 10)
                            .frame(minHeight: OrbitSpacing.hitTarget)
                    }
                    .orbitGroupedInsetCard(cornerRadius: 14)

                    if let result = activeExport {
                        let info = result.info
                        let url = result.url
                        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                            HStack(spacing: OrbitSpacing.sm) {
                                Image(systemName: "doc.text.fill")
                                    .foregroundStyle(palette.direct)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(info.suggestedFilename)
                                        .font(OrbitTypography.code(.semibold))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    let turns = info.turnCount == 1
                                        ? OrbitL10n.fmt("%llu turn", info.turnCount)
                                        : OrbitL10n.fmt("%llu turns", info.turnCount)
                                    let size = ByteCountFormatter.string(fromByteCount: Int64(info.byteLen), countStyle: .file)
                                    Text("\(turns) · \(size)")
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                        .monospacedDigit()
                                }
                                Spacer(minLength: OrbitSpacing.xs)
                            }

                            ShareLink(item: url) {
                                HStack(spacing: 6) {
                                    Image(systemName: "square.and.arrow.up")
                                        .accessibilityHidden(true)
                                    Text(OrbitL10n.tr("Share Transcript"))
                                        .font(OrbitTypography.subhead(.semibold))
                                }
                                .foregroundStyle(palette.onPrimary)
                                .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                                .background(palette.primary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                guard currentExport?.generation == result.generation else { return }
                                UIPasteboard.general.string = info.content
                                store.hapticSuccess()
                                store.showToast(OrbitL10n.tr("Copied transcript to clipboard"))
                                OrbitMotion.withResolvedAnimation(.easeOut(duration: 0.16)) {
                                    showCopiedBanner = true
                                }
                                copiedResetTask?.cancel()
                                copiedResetTask = Task { @MainActor in
                                    do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
                                    guard !Task.isCancelled, exportGeneration == result.generation else { return }
                                    OrbitMotion.withResolvedAnimation(.easeIn(duration: 0.2)) {
                                        showCopiedBanner = false
                                    }
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: showCopiedBanner ? "checkmark.circle.fill" : "square.on.square")
                                        .accessibilityHidden(true)
                                    Text(showCopiedBanner ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy"))
                                        .font(OrbitTypography.subhead(.medium))
                                }
                                .foregroundStyle(showCopiedBanner ? palette.direct : palette.fgPrimary)
                                .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                                .background(
                                    showCopiedBanner ? palette.direct.opacity(0.12) : palette.subtleFill,
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(
                                showCopiedBanner
                                    ? OrbitL10n.tr("Copied transcript to clipboard")
                                    : OrbitL10n.tr("Copy")
                            )
                        }
                        .padding(OrbitSpacing.md)
                        .orbitGroupedInsetCard(cornerRadius: 14)
                    }

                    if let err = exportError {
                        Text(err)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.danger)
                    }

                    Button {
                        OrbitHaptics.trigger(.selection)
                        runExport()
                    } label: {
                        let usePrimaryFill = !isRefreshSecondary && !isActionDisabled
                        HStack(spacing: 8) {
                            if isExporting {
                                ProgressView()
                                    .tint(usePrimaryFill ? palette.onPrimary : palette.fgSecondary)
                            }
                            Text(activeExport == nil ? OrbitL10n.tr("Export Transcript") : OrbitL10n.tr("Refresh"))
                                .font(OrbitTypography.subhead(.semibold))
                        }
                        .foregroundStyle(
                            usePrimaryFill
                                ? palette.onPrimary
                                : (isActionDisabled ? palette.fgSecondary : palette.fgPrimary)
                        )
                        .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                        .background(
                            usePrimaryFill ? palette.primary : palette.elevated,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(usePrimaryFill ? Color.clear : palette.hairline, lineWidth: 0.6)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isActionDisabled)
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, OrbitSpacing.md)
            }
            .background(palette.groupedCanvas.ignoresSafeArea())
            .navigationTitle(OrbitL10n.tr("Export Transcript"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Done")) {
                        OrbitHaptics.trigger(.selection)
                        dismiss()
                    }
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.primary)
                }
            }
            .onAppear {
                let activeDirectory = export?.url.deletingLastPathComponent()
                Task.detached(priority: .utility) {
                    Self.cleanStaleExports(excluding: activeDirectory)
                }
                runExport()
            }
            .onChange(of: exportScope) { runExport() }
            .onDisappear {
                exportTask?.cancel()
                exportTask = nil
                copiedResetTask?.cancel()
                copiedResetTask = nil
                exportGeneration &+= 1
                isExporting = false
                if let dirToRemove = export?.url.deletingLastPathComponent() {
                    export = nil
                    Task.detached(priority: .utility) {
                        try? FileManager.default.removeItem(at: dirToRemove)
                    }
                }
            }
        }
    }

    nonisolated private static var exportsDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("orbit-exports", isDirectory: true)
    }

    nonisolated private static func cleanStaleExports(excluding activeDirectory: URL?) {
        let manager = FileManager.default
        let resourceKeys: Set<URLResourceKey> = [.isDirectoryKey, .contentModificationDateKey]
        guard let entries = try? manager.contentsOfDirectory(
            at: exportsDirectory, includingPropertiesForKeys: Array(resourceKeys), options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-300)
        for directory in entries where directory != activeDirectory {
            guard let values = try? directory.resourceValues(forKeys: resourceKeys),
                  values.isDirectory == true,
                  let modified = values.contentModificationDate, modified < cutoff else { continue }
            try? manager.removeItem(at: directory)
        }
    }

    private func runExport() {
        exportTask?.cancel()
        exportTask = nil
        copiedResetTask?.cancel()
        copiedResetTask = nil
        if let directory = export?.url.deletingLastPathComponent() {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: directory)
            }
        }
        exportGeneration &+= 1
        let generation = exportGeneration
        let scope = exportScope
        let canExportDemo = scope.agentId == nil && (store.hasDemoStageOverlay || store.isDemoChatMode)
        export = nil
        exportError = nil
        showCopiedBanner = false
        isExporting = scope.agentId != nil || canExportDemo
        guard isExporting else { return }

        let demoTranscript: FfiExportedTranscript?
        if canExportDemo {
            let content = buildDemoTranscriptExport()
            let ext = format == .json ? "json" : (format == .html ? "html" : "md")
            demoTranscript = FfiExportedTranscript(
                suggestedFilename: "orbit-demo-transcript.\(ext)",
                mimeType: format == .json ? "application/json" : (format == .html ? "text/html" : "text/markdown"),
                content: content,
                turnCount: UInt64(max(1, store.stageState.agentStage?.turns.count ?? 1)),
                byteLen: UInt64(content.utf8.count)
            )
        } else {
            demoTranscript = nil
        }

        exportTask = Task { @MainActor in
            defer {
                if generation == exportGeneration { isExporting = false }
            }

            let info: FfiExportedTranscript
            if let demoTranscript {
                info = demoTranscript
            } else if let hostId = scope.hostId, let agentId = scope.agentId {
                let options = scope.options
                let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
                    try core.exportAgentTranscript(hostId: hid, agentId: agentId, options: options)
                }
                guard !Task.isCancelled, generation == exportGeneration, scope == exportScope else { return }
                switch outcome {
                case let .success(transcript): info = transcript
                case let .failure(error):
                    exportError = error
                    return
                case .stale: return
                }
            } else {
                exportError = OrbitL10n.tr("No host connected")
                return
            }

            do {
                let url = try await Task.detached(priority: .userInitiated) {
                    // Keep the suggested filename while isolating each share from later exports.
                    let dir = Self.exportsDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    let name = (info.suggestedFilename as NSString).lastPathComponent
                    let safeName = name.isEmpty || name == "." || name == ".." || name == "/"
                        ? "orbit-transcript.md" : name
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let url = dir.appendingPathComponent(safeName)
                    do {
                        try Data(info.content.utf8).write(to: url, options: [.atomic, .completeFileProtection])
                        return url
                    } catch {
                        try? FileManager.default.removeItem(at: dir)
                        throw error
                    }
                }.value
                guard !Task.isCancelled, generation == exportGeneration, scope == exportScope else {
                    let staleDir = url.deletingLastPathComponent()
                    Task.detached(priority: .utility) {
                        try? FileManager.default.removeItem(at: staleDir)
                    }
                    return
                }
                export = ExportResult(scope: scope, generation: generation, info: info, url: url)
            } catch {
                guard !Task.isCancelled, generation == exportGeneration, scope == exportScope else { return }
                exportError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    private func buildDemoTranscriptExport() -> String {
        let turns = store.stageState.agentStage?.turns ?? []
        if format == .json {
            let items = turns.map { ["turn": $0.key] }
            let data = (try? JSONSerialization.data(withJSONObject: ["demo": true, "turns": items], options: [.prettyPrinted])) ?? Data("{}".utf8)
            return String(decoding: data, as: UTF8.self)
        }
        var lines: [String] = ["# Orbit Demo Transcript", ""]
        for turn in turns {
            if let prompt = turn.userPrompt,
               case let .userPrompt(_, _, text, displayText, slashDirective, _, _, _, _) = prompt {
                let resolved = OrbitAgentLogic.resolvedUserPromptText(
                    displayText: displayText,
                    slashDirective: slashDirective,
                    rawText: text
                )
                if !resolved.isEmpty {
                    lines.append("## User\n\(resolved)\n")
                }
            }
            if let reply = turn.terminalReply ?? turn.lastAssistantReply,
               case let .assistantMessage(_, _, text, _, _, _) = reply {
                lines.append("## Assistant\n\(text)\n")
            }
        }
        return lines.joined(separator: "\n")
    }
}
