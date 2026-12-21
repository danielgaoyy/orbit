import AppKit
import Observation
import OrbitAppleDesign
import os
import SwiftUI

// MARK: - Native Diagram Lightbox NSWindow (`25%–400%` Pinch/Scroll Zoom + Drag Pan + Source View)

@MainActor
@Observable
final class OrbitDiagramLightboxInteractionState {
    var zoom: CGFloat = 1.0
    var pan: CGSize = .zero
    var showSource: Bool = false
    var highResImage: NSImage?
    var logicalSize: CGSize = CGSize(width: 720, height: 420)
}

@MainActor
public final class OrbitMacDiagramLightboxWindow: NSWindow, NSWindowDelegate {
    @MainActor
    public final class Presenter {
        fileprivate init() {}

        public func present(
            title: String,
            language: String,
            svg: String,
            rawSource: String,
            previewImage: NSImage?,
            naturalSize: CGSize,
            palette: OrbitPalette,
            onToast: ((String, Bool) -> Void)? = nil
        ) {
            OrbitMacDiagramLightboxWindow.present(
                title: title,
                language: language,
                svg: svg,
                rawSource: rawSource,
                previewImage: previewImage,
                naturalSize: naturalSize,
                palette: palette,
                onToast: onToast
            )
        }
    }

    public static let shared = Presenter()
    private static var activeWindow: OrbitMacDiagramLightboxWindow?

    private let interactionState = OrbitDiagramLightboxInteractionState()
    private let svgMarkup: String
    private let diagramLanguage: String
    private let onToast: ((String, Bool) -> Void)?
    private var highResSnapshotTask: Task<Void, Never>?
    private let eventMonitorBox = OrbitDiagramEventMonitorBox()

    public static func present(
        title: String,
        language: String,
        svg: String,
        rawSource: String,
        previewImage: NSImage?,
        naturalSize: CGSize,
        palette: OrbitPalette,
        onToast: ((String, Bool) -> Void)? = nil
    ) {
        activeWindow?.close()
        let window = OrbitMacDiagramLightboxWindow(
            title: title,
            language: language,
            svg: svg,
            rawSource: rawSource,
            previewImage: previewImage,
            naturalSize: naturalSize,
            palette: palette,
            onToast: onToast
        )
        activeWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    private init(
        title: String,
        language: String,
        svg: String,
        rawSource: String,
        previewImage: NSImage?,
        naturalSize: CGSize,
        palette: OrbitPalette,
        onToast: ((String, Bool) -> Void)?
    ) {
        self.svgMarkup = svg
        self.diagramLanguage = language
        self.onToast = onToast
        self.interactionState.highResImage = previewImage
        self.interactionState.logicalSize = naturalSize

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        self.title = title
        self.titleVisibility = .hidden
        self.titlebarAppearsTransparent = true
        self.minSize = NSSize(width: 560, height: 420)
        self.isReleasedWhenClosed = false
        self.center()
        self.delegate = self

        let rootView = OrbitMacDiagramLightboxContentView(
            title: title,
            svg: svg,
            rawSource: rawSource,
            palette: palette,
            state: interactionState,
            onSaveSVG: { [weak self] in self?.promptSaveSVG() },
            onClose: { [weak self] in self?.close() }
        )
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = []
        self.contentViewController = hosting

        installMonitors()

        // Upgrade to a 2x high-resolution Retina snapshot so 400% zoom remains razor-sharp.
        highResSnapshotTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if let snap = await OrbitOffscreenWebKitSnapshotter.shared.snapshotSVG(
                svg,
                maxWidth: 1600,
                maxHeight: 1200,
                isDark: palette.isDark,
                scaleBoost: 2.0
            ) {
                guard !Task.isCancelled else { return }
                self.interactionState.highResImage = snap.image
                self.interactionState.logicalSize = snap.logicalSize
            }
        }
    }

    deinit {
        eventMonitorBox.invalidate()
    }

    public func windowWillClose(_ notification: Notification) {
        highResSnapshotTask?.cancel()
        highResSnapshotTask = nil
        removeMonitors()
        contentViewController = nil
        if OrbitMacDiagramLightboxWindow.activeWindow === self {
            OrbitMacDiagramLightboxWindow.activeWindow = nil
        }
    }

    private func installMonitors() {
        removeMonitors()
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.isKeyWindow else { return event }
                switch event.type {
                case .magnify:
                    guard !self.interactionState.showSource else { return event }
                    let factor = max(0.25, 1.0 + event.magnification)
                    self.interactionState.zoom = min(4.0, max(0.25, self.interactionState.zoom * factor))
                    return nil

                case .scrollWheel:
                    // Allow normal scrolling when viewing raw diagram source.
                    guard !self.interactionState.showSource else { return event }
                    let flags = event.modifierFlags.intersection([.command, .option])
                    if !flags.isEmpty {
                        let rawDelta = event.hasPreciseScrollingDeltas
                            ? event.scrollingDeltaY
                            : (event.scrollingDeltaY * 10.0)
                        if abs(rawDelta) > 0.01 {
                            let factor = exp(rawDelta * 0.005)
                            self.interactionState.zoom = min(4.0, max(0.25, self.interactionState.zoom * factor))
                        }
                        return nil
                    } else {
                        let dx = event.hasPreciseScrollingDeltas
                            ? event.scrollingDeltaX
                            : (event.scrollingDeltaX * 8.0)
                        let dy = event.hasPreciseScrollingDeltas
                            ? event.scrollingDeltaY
                            : (event.scrollingDeltaY * 8.0)
                        if abs(dx) > 0.01 || abs(dy) > 0.01 {
                            self.interactionState.pan = CGSize(
                                width: self.interactionState.pan.width + dx,
                                height: self.interactionState.pan.height + dy
                            )
                        }
                        return nil
                    }

                case .keyDown:
                    let mods = event.modifierFlags.intersection([.command, .control, .option])
                    guard mods.isEmpty else { return event }
                    if event.keyCode == 53 { // Esc
                        self.close()
                        return nil
                    }
                    guard !self.interactionState.showSource else { return event }
                    if let chars = event.charactersIgnoringModifiers {
                        switch chars {
                        case "+", "=":
                            self.interactionState.zoom = min(4.0, self.interactionState.zoom + 0.25)
                            return nil
                        case "-", "_":
                            self.interactionState.zoom = max(0.25, self.interactionState.zoom - 0.25)
                            return nil
                        case "0":
                            self.interactionState.zoom = 1.0
                            self.interactionState.pan = .zero
                            return nil
                        default:
                            break
                        }
                    }
                    return event

                default:
                    return event
                }
            }
        }
        eventMonitorBox.store(monitor)
    }

    private func removeMonitors() {
        eventMonitorBox.invalidate()
    }

    private func promptSaveSVG() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "orbit-\(diagramLanguage)-diagram.svg"
        panel.canCreateDirectories = true
        if let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            panel.directoryURL = downloads
        }
        let svgToSave = svgMarkup
        panel.beginSheetModal(for: self) { [weak self] response in
            guard response == .OK, let destURL = panel.url else { return }
            Task { @MainActor [weak self] in
                do {
                    guard let data = svgToSave.data(using: .utf8) else {
                        self?.onToast?(OrbitL10n.tr("Failed to encode SVG as UTF-8"), true)
                        return
                    }
                    try await Task.detached(priority: .utility) {
                        try data.write(to: destURL, options: .atomic)
                    }.value
                    self?.onToast?("\(OrbitL10n.tr("Saved")) \(destURL.lastPathComponent)", false)
                } catch {
                    self?.onToast?(error.localizedDescription, true)
                }
            }
        }
    }
}

private final class OrbitDiagramEventMonitorBox: Sendable {
    private struct TokenBox: @unchecked Sendable {
        let token: Any
    }

    private let lock = OSAllocatedUnfairLock<TokenBox?>(initialState: nil)

    func store(_ monitor: Any?) {
        let next = monitor.map(TokenBox.init)
        let prev = lock.withLock { state -> TokenBox? in
            defer { state = next }
            return state
        }
        Self.remove(prev)
    }

    func invalidate() {
        let prev = lock.withLock { state -> TokenBox? in
            defer { state = nil }
            return state
        }
        Self.remove(prev)
    }

    deinit {
        invalidate()
    }

    private static func remove(_ box: TokenBox?) {
        guard let box else { return }
        if Thread.isMainThread {
            NSEvent.removeMonitor(box.token)
        } else {
            DispatchQueue.main.async {
                NSEvent.removeMonitor(box.token)
            }
        }
    }
}

private struct OrbitMacDiagramLightboxContentView: View {
    let title: String
    let svg: String
    let rawSource: String
    let palette: OrbitPalette
    @Bindable var state: OrbitDiagramLightboxInteractionState
    let onSaveSVG: () -> Void
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var gestureMagnification: CGFloat = 1.0
    @State private var dragDelta: CGSize = .zero
    @State private var copiedMode: String?
    @State private var resetCopyTask: Task<Void, Never>?

    private var effectiveZoom: CGFloat {
        min(4.0, max(0.25, state.zoom * gestureMagnification))
    }

    private var effectivePan: CGSize {
        CGSize(width: state.pan.width + dragDelta.width, height: state.pan.height + dragDelta.height)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Spacer()

                if !state.showSource {
                    HStack(spacing: 4) {
                        Button {
                            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                                state.zoom = max(0.25, state.zoom - 0.25)
                            }
                        } label: {
                            Image(systemName: "minus.magnifyingglass")
                        }
                        .buttonStyle(.borderless)
                        .help(OrbitL10n.tr("Zoom Out (-)"))

                        Button {
                            fitToWindow()
                        } label: {
                            Text("\(Int((effectiveZoom * 100).rounded()))%")
                                .font(.system(size: 11, design: .monospaced).monospacedDigit())
                                .foregroundStyle(palette.fgSecondary)
                                .frame(minWidth: 44)
                        }
                        .buttonStyle(.borderless)
                        .help(OrbitL10n.tr("Reset Zoom (0)"))

                        Button {
                            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                                state.zoom = min(4.0, state.zoom + 0.25)
                            }
                        } label: {
                            Image(systemName: "plus.magnifyingglass")
                        }
                        .buttonStyle(.borderless)
                        .help(OrbitL10n.tr("Zoom In (+)"))

                        Button(OrbitL10n.tr("Fit")) {
                            fitToWindow()
                        }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11, weight: .medium))
                    }

                    Rectangle()
                        .fill(palette.hairline)
                        .frame(width: 0.5, height: 14)
                        .padding(.horizontal, 4)
                }

                Button {
                    copyText(svg, tag: "svg")
                } label: {
                    Label(
                        copiedMode == "svg" ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy SVG"),
                        systemImage: copiedMode == "svg" ? "checkmark" : "doc.on.doc"
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(copiedMode == "svg" ? palette.added : palette.fgSecondary)
                }
                .buttonStyle(.borderless)

                Button(action: onSaveSVG) {
                    Label(OrbitL10n.tr("Save SVG…"), systemImage: "square.and.arrow.down")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderless)

                if state.showSource {
                    Button {
                        copyText(rawSource, tag: "source")
                    } label: {
                        Label(
                            copiedMode == "source" ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy Source"),
                            systemImage: copiedMode == "source" ? "checkmark" : "doc.on.doc"
                        )
                        .font(.system(size: 12))
                        .foregroundStyle(copiedMode == "source" ? palette.added : palette.fgSecondary)
                    }
                    .buttonStyle(.borderless)
                }

                Button {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                        state.showSource.toggle()
                    }
                } label: {
                    Label(
                        state.showSource ? OrbitL10n.tr("Diagram") : OrbitL10n.tr("sidePanel.viewSource", defaultValue: "Source"),
                        systemImage: state.showSource ? "eye" : "chevron.left.forwardslash.chevron.right"
                    )
                    .font(.system(size: 12, weight: state.showSource ? .semibold : .regular))
                    .foregroundStyle(state.showSource ? palette.fgPrimary : palette.fgSecondary)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(palette.drawer)

            Rectangle()
                .fill(palette.hairline)
                .frame(height: 0.5)

            if state.showSource {
                ScrollView([.vertical, .horizontal], showsIndicators: true) {
                    Text(rawSource)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(20)
                }
                .background(palette.code)
            } else {
                GeometryReader { proxy in
                    ZStack {
                        palette.canvas

                        if let image = state.highResImage {
                            let baseSize = fittedSize(contentSize: state.logicalSize, in: proxy.size, padding: 48)
                            Image(nsImage: image)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: baseSize.width, height: baseSize.height)
                                .padding(24)
                                .background(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(palette.elevated)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                                )
                                .scaleEffect(effectiveZoom)
                                .offset(effectivePan)
                                .frame(width: proxy.size.width, height: proxy.size.height)
                        } else {
                            OrbitMacActivitySpinner(.regular)
                        }
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        MagnificationGesture()
                            .onChanged { value in
                                gestureMagnification = value
                            }
                            .onEnded { value in
                                state.zoom = min(4.0, max(0.25, state.zoom * value))
                                gestureMagnification = 1.0
                            }
                    )
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 2)
                            .onChanged { value in
                                dragDelta = value.translation
                            }
                            .onEnded { value in
                                state.pan = CGSize(
                                    width: state.pan.width + value.translation.width,
                                    height: state.pan.height + value.translation.height
                                )
                                dragDelta = .zero
                            }
                    )
                    .onTapGesture(count: 2) {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            if abs(state.zoom - 1.0) > 0.05 || state.pan != .zero {
                                state.zoom = 1.0
                                state.pan = .zero
                            } else {
                                state.zoom = 1.85
                            }
                        }
                    }
                    .clipped()
                }
            }
        }
        .environment(\.orbitPalette, palette)
        .onExitCommand { onClose() }
        .onDisappear {
            resetCopyTask?.cancel()
        }
    }

    private func fitToWindow() {
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            state.zoom = 1.0
            gestureMagnification = 1.0
            state.pan = .zero
            dragDelta = .zero
        }
    }

    private func copyText(_ text: String, tag: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        copiedMode = tag
        resetCopyTask?.cancel()
        resetCopyTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 1_500_000_000)
            } catch {
                return
            }
            if !Task.isCancelled {
                copiedMode = nil
            }
        }
    }

    private func fittedSize(contentSize: CGSize, in viewport: CGSize, padding: CGFloat) -> CGSize {
        let availW = max(180, viewport.width - padding * 2)
        let availH = max(140, viewport.height - padding * 2)
        guard contentSize.width > 0, contentSize.height > 0 else {
            return CGSize(width: min(720, availW), height: min(440, availH))
        }
        let scale = min(availW / contentSize.width, availH / contentSize.height, 1.5)
        return CGSize(width: contentSize.width * scale, height: contentSize.height * scale)
    }
}
