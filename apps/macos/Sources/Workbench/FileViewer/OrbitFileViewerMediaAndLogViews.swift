import AppKit
import AVFoundation
import AVKit
import Foundation
import OrbitAppleLogic
import PDFKit
import SwiftUI

// MARK: - Native PDFKit & AVKit Inline Bridges

struct OrbitEditorPDFKitView: NSViewRepresentable {
    let document: PDFDocument
    @Binding var currentPage: Int
    @Binding var pageCount: Int
    @Binding var pageNavToken: Int
    @Binding var pageNavDelta: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displaysPageBreaks = true
        view.displayMode = .singlePageContinuous
        view.backgroundColor = .clear
        view.document = document
        context.coordinator.observe(pdfView: view)
        return view
    }

    func updateNSView(_ nsView: PDFView, context: Context) {
        context.coordinator.parent = self
        if nsView.document !== document {
            nsView.document = document
            context.coordinator.syncPageState(from: nsView)
        }
        if context.coordinator.lastNavToken != pageNavToken {
            context.coordinator.lastNavToken = pageNavToken
            if pageNavDelta < 0 {
                nsView.goToPreviousPage(nil)
            } else if pageNavDelta > 0 {
                nsView.goToNextPage(nil)
            }
            context.coordinator.syncPageState(from: nsView)
        }
    }

    static func dismantleNSView(_ nsView: PDFView, coordinator: Coordinator) {
        coordinator.stopObserving()
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: OrbitEditorPDFKitView
        var lastNavToken: Int = 0
        private var observer: NSObjectProtocol?

        init(parent: OrbitEditorPDFKitView) {
            self.parent = parent
        }

        func observe(pdfView: PDFView) {
            stopObserving()
            syncPageState(from: pdfView)
            observer = NotificationCenter.default.addObserver(
                forName: Notification.Name.PDFViewPageChanged,
                object: pdfView,
                queue: .main
            ) { [weak self, weak pdfView] _ in
                MainActor.assumeIsolated {
                    guard let self, let pdfView else { return }
                    self.syncPageState(from: pdfView)
                }
            }
        }

        func syncPageState(from pdfView: PDFView) {
            guard let doc = pdfView.document else { return }
            let count = doc.pageCount
            let pageIdx: Int
            if let page = pdfView.currentPage {
                pageIdx = doc.index(for: page) + 1
            } else {
                pageIdx = count > 0 ? 1 : 0
            }
            if parent.pageCount != count { parent.pageCount = count }
            if parent.currentPage != pageIdx { parent.currentPage = pageIdx }
        }

        func stopObserving() {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
        }
    }
}

struct OrbitEditorAVPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.player = player
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }
}

// MARK: - Responsive LSP Server Status Popover (`<= 280pt` Width)

struct OrbitMacLspServersPopoverView: View {
    let servers: [OrbitLspServerStatusItem]
    let isLoading: Bool
    let restartingServerIds: Set<String>
    let palette: OrbitPalette
    let onRefresh: () -> Void
    let onRestart: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "stethoscope")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                Text(OrbitL10n.tr("LSP Language Servers"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                if isLoading {
                    ProgressView().controlSize(.mini)
                }
            }

            OrbitMacHairline()

            if servers.isEmpty {
                Text(isLoading ? OrbitL10n.tr("Checking language servers…") : OrbitL10n.tr("No language servers configured for this workspace"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(servers) { server in
                            let isRestarting = restartingServerIds.contains(server.id)
                            HStack(alignment: .top, spacing: 8) {
                                Circle()
                                    .fill(statusDotColor(for: server))
                                    .frame(width: 6, height: 6)
                                    .padding(.top, 5)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(server.name)
                                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        Text(server.stateDisplayLabel)
                                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                                            .foregroundStyle(statusDotColor(for: server))
                                    }
                                    if !server.languageIds.isEmpty {
                                        Text(server.languageIds.joined(separator: ", "))
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                            .lineLimit(1)
                                    }
                                    if let err = server.error, !err.isEmpty {
                                        Text(err)
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.danger)
                                            .lineLimit(2)
                                    }
                                }

                                Spacer(minLength: 4)

                                Button {
                                    onRestart(server.id)
                                } label: {
                                    if isRestarting {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Text(OrbitL10n.tr("Restart"))
                                            .font(.system(size: 11, weight: .medium))
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .disabled(isRestarting || server.state.lowercased() == "unavailable")
                            }
                            .padding(8)
                            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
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

    private func statusDotColor(for server: OrbitLspServerStatusItem) -> Color {
        if server.isReady { return palette.added }
        if server.isStarting { return palette.warning }
        if server.isError { return palette.danger }
        return palette.fgFaint
    }
}

// MARK: - ANSI Log Viewer Subview

struct OrbitMacAnsiLogViewerView: View {
    let rawText: String
    var contentRevisionKey: String? = nil
    let isDark: Bool
    let palette: OrbitPalette
    let fontSize: CGFloat
    @Binding var isTailFollowEnabled: Bool
    let onRefreshNow: () -> Void

    @State private var searchQuery: String = ""
    @State private var wrapLines: Bool = true
    @State private var parsedLines: [OrbitParsedAnsiLogLine] = []
    @State private var cachedRenderedLines: [AttributedString] = []
    @State private var renderedCacheKey: String = ""
    @State private var scrollToBottomNonce: UInt64 = 0

    private var effectiveRevisionKey: String {
        if let contentRevisionKey, !contentRevisionKey.isEmpty {
            return contentRevisionKey
        }
        return "\(rawText.utf8.count)::\(rawText.prefix(48).hashValue)::\(rawText.suffix(48).hashValue)"
    }

    private var filteredIndexedLines: [(index: Int, line: OrbitParsedAnsiLogLine, rendered: AttributedString?)] {
        let needle = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasValidCache = cachedRenderedLines.count == parsedLines.count
        if needle.isEmpty {
            return parsedLines.enumerated().map { idx, item in
                (idx + 1, item, hasValidCache ? cachedRenderedLines[idx] : nil)
            }
        }
        return parsedLines.enumerated().compactMap { idx, item in
            guard item.plain.lowercased().contains(needle) else { return nil }
            return (idx + 1, item, hasValidCache ? cachedRenderedLines[idx] : nil)
        }
    }

    var body: some View {
        let rows = filteredIndexedLines
        let renderStyleKey = "\(effectiveRevisionKey)::\(palette.isDark)::\(Int(fontSize.rounded()))::\(parsedLines.count)"

        VStack(spacing: 0) {
            HStack(spacing: 6) {
                OrbitInspectorFilterBar(
                    placeholder: OrbitL10n.tr("Filter log lines…"),
                    text: $searchQuery,
                    palette: palette
                )

                OrbitInspectorIconButton(
                    systemName: wrapLines ? "text.word.spacing" : "arrow.left.and.right.text.vertical",
                    palette: palette,
                    isActive: wrapLines,
                    tooltip: OrbitL10n.tr("Toggle Line Wrap")
                ) {
                    wrapLines.toggle()
                }

                Button {
                    isTailFollowEnabled.toggle()
                    if isTailFollowEnabled {
                        scrollToBottomNonce &+= 1
                        onRefreshNow()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(isTailFollowEnabled ? palette.added : palette.fgFaint)
                            .frame(width: 6, height: 6)
                        Text(OrbitL10n.tr("Follow"))
                            .font(.system(size: 11, weight: isTailFollowEnabled ? .semibold : .medium))
                    }
                    .foregroundStyle(isTailFollowEnabled ? palette.fgPrimary : palette.fgMuted)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        isTailFollowEnabled ? palette.added.opacity(0.14) : palette.subtleFill,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)

                OrbitInspectorIconButton(
                    systemName: "arrow.down.to.line",
                    palette: palette,
                    tooltip: OrbitL10n.tr("Jump to Bottom")
                ) {
                    scrollToBottomNonce &+= 1
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(palette.drawer)

            OrbitMacHairline()

            ScrollViewReader { proxy in
                ScrollView(wrapLines ? [.vertical] : [.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(rows, id: \.index) { entry in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text("\(entry.index)")
                                    .font(.system(size: 11, design: .monospaced).monospacedDigit())
                                    .foregroundStyle(palette.fgFaint)
                                    .frame(minWidth: 34, alignment: .trailing)

                                Text(entry.rendered ?? OrbitAnsiAttributedRenderer.render(line: entry.line, fontSize: fontSize, palette: palette))
                                    .font(.system(size: fontSize, design: .monospaced))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: !wrapLines, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 1)
                            .id(entry.index)
                        }
                        Color.clear.frame(height: 1).id("ansi-log-bottom")
                    }
                    .padding(.vertical, 8)
                }
                .background(palette.code)
                .onChange(of: scrollToBottomNonce) { _, _ in
                    proxy.scrollTo("ansi-log-bottom", anchor: .bottom)
                }
                .onChange(of: parsedLines.count) { _, _ in
                    if isTailFollowEnabled {
                        proxy.scrollTo("ansi-log-bottom", anchor: .bottom)
                    }
                }
            }
        }
        .task(id: effectiveRevisionKey) {
            let textSnapshot = rawText
            let stylePalette = palette
            let styleFontSize = fontSize
            let targetStyleKey = "\(effectiveRevisionKey)::\(stylePalette.isDark)::\(Int(styleFontSize.rounded()))"
            let result: ([OrbitParsedAnsiLogLine], [AttributedString]) = await Task.detached(priority: .utility) {
                let parsed = OrbitAnsiParser.parseLogLines(textSnapshot)
                let rendered = parsed.map {
                    OrbitAnsiAttributedRenderer.render(line: $0, fontSize: styleFontSize, palette: stylePalette)
                }
                return (parsed, rendered)
            }.value
            if !Task.isCancelled {
                parsedLines = result.0
                cachedRenderedLines = result.1
                renderedCacheKey = "\(targetStyleKey)::\(result.0.count)"
            }
        }
        .task(id: renderStyleKey) {
            guard renderedCacheKey != renderStyleKey, !parsedLines.isEmpty else { return }
            let linesSnapshot = parsedLines
            let stylePalette = palette
            let styleFontSize = fontSize
            let rendered = await Task.detached(priority: .utility) {
                linesSnapshot.map {
                    OrbitAnsiAttributedRenderer.render(line: $0, fontSize: styleFontSize, palette: stylePalette)
                }
            }.value
            if !Task.isCancelled {
                cachedRenderedLines = rendered
                renderedCacheKey = renderStyleKey
            }
        }
    }
}

// MARK: - Responsive FIM Settings Popover (`<= 280pt` Width)

struct OrbitMacFimSettingsPopoverView: View {
    @Binding var settings: OrbitFimSettingsModel
    let lastLatencyMs: Int?
    let lastSource: String?
    let isSaving: Bool
    let palette: OrbitPalette
    let onSave: (OrbitFimSettingsModel) -> Void

    @State private var showAdvanced: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                Text(OrbitL10n.tr("FIM Autocomplete"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                if let ms = lastLatencyMs {
                    Text("\(ms)ms")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                }
            }

            Toggle(
                OrbitL10n.tr("Enable FIM Autocomplete"),
                isOn: Binding(
                    get: { settings.isEnabled },
                    set: { enabled in
                        settings.mode = enabled ? (settings.mode == .off ? .subtle : settings.mode) : .off
                    }
                )
            )
            .toggleStyle(.switch)
            .controlSize(.small)
            .font(.system(size: 13, weight: .medium))

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("Trigger Mode"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                Picker("", selection: $settings.mode) {
                    ForEach(OrbitFimTriggerMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: settings.mode) { _, nextMode in
                    if nextMode != .off {
                        settings.debounceMs = nextMode.defaultDebounceMs
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("Endpoint URL"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                TextField("http://127.0.0.1:11434/api/generate", text: $settings.endpointUrl)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .orbitQuietFieldChrome(palette: palette, height: 24, cornerRadius: 5, horizontalPadding: 7)
            }

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(OrbitL10n.tr("Model"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    TextField("qwen2.5-coder:7b", text: $settings.model)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .orbitQuietFieldChrome(palette: palette, height: 24, cornerRadius: 5, horizontalPadding: 7)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(OrbitL10n.tr("Delay"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    TextField("350", value: $settings.debounceMs, format: .number)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .orbitQuietFieldChrome(palette: palette, height: 24, cornerRadius: 5, horizontalPadding: 7)
                        .frame(width: 64)
                }
            }

            DisclosureGroup(OrbitL10n.tr("Advanced"), isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(OrbitL10n.tr("API Key Env Var"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                        TextField("ORBIT_FIM_API_KEY", text: $settings.apiKeyEnv)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgPrimary)
                            .orbitQuietFieldChrome(palette: palette, height: 24, cornerRadius: 5, horizontalPadding: 7)
                    }
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(OrbitL10n.tr("Max Tokens"))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                            TextField("128", value: $settings.maxTokens, format: .number)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgPrimary)
                                .orbitQuietFieldChrome(palette: palette, height: 24, cornerRadius: 5, horizontalPadding: 7)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(OrbitL10n.tr("Timeout (ms)"))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                            TextField("1800", value: $settings.timeoutMs, format: .number)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgPrimary)
                                .orbitQuietFieldChrome(palette: palette, height: 24, cornerRadius: 5, horizontalPadding: 7)
                        }
                    }
                    Toggle(OrbitL10n.tr("Allow Fast CLI Fallback"), isOn: $settings.allowFastCliFallback)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.system(size: 11))
                }
                .padding(.top, 6)
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(palette.fgSecondary)

            HStack {
                Text(OrbitL10n.tr("Tab accept · ⌘→ word"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgFaint)
                Spacer()
                Button {
                    onSave(settings)
                } label: {
                    if isSaving {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text(OrbitL10n.tr("Save"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isSaving)
            }
        }
        .padding(12)
        .frame(width: 280)
        .background(palette.drawer)
    }
}

// MARK: - Inline AI Edit Diff Line Model

struct OrbitInlineEditDiffRow: Identifiable, Equatable {
    enum Kind {
        case context
        case removed
        case added
    }
    let id: Int
    let kind: Kind
    let text: String

    static func compute(original: String, proposed: String) -> [OrbitInlineEditDiffRow] {
        let oldLines = original.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let newLines = proposed.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var prefixCount = 0
        while prefixCount < oldLines.count && prefixCount < newLines.count && oldLines[prefixCount] == newLines[prefixCount] {
            prefixCount += 1
        }
        var oldEnd = oldLines.count
        var newEnd = newLines.count
        while oldEnd > prefixCount && newEnd > prefixCount && oldLines[oldEnd - 1] == newLines[newEnd - 1] {
            oldEnd -= 1
            newEnd -= 1
        }

        var rows: [OrbitInlineEditDiffRow] = []
        var nextId = 0
        for i in 0..<prefixCount {
            rows.append(OrbitInlineEditDiffRow(id: nextId, kind: .context, text: oldLines[i]))
            nextId += 1
        }
        for i in prefixCount..<oldEnd {
            rows.append(OrbitInlineEditDiffRow(id: nextId, kind: .removed, text: oldLines[i]))
            nextId += 1
        }
        for i in prefixCount..<newEnd {
            rows.append(OrbitInlineEditDiffRow(id: nextId, kind: .added, text: newLines[i]))
            nextId += 1
        }
        for i in oldEnd..<oldLines.count {
            rows.append(OrbitInlineEditDiffRow(id: nextId, kind: .context, text: oldLines[i]))
            nextId += 1
        }
        return rows
    }
}
