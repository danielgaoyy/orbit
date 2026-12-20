import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Unified Split Sash Without NSCursor Stack Leaks (`P2-ARCH-04`, `P2-PERF-06`)

struct OrbitInspectorSplitSash: View {
    let axis: Axis
    @Binding var ratio: Double
    let containerLength: CGFloat
    let palette: OrbitPalette
    var minRatio: Double = 0.2
    var maxRatio: Double = 0.8
    var defaultRatio: Double = 0.5
    var hitThickness: CGFloat = 7
    var tooltip: String = ""

    @State private var isHovered: Bool = false
    @State private var dragStartRatio: Double? = nil

    var body: some View {
        let isHorizontalSplit = axis == .horizontal
        ZStack {
            Color.clear
            OrbitSplitSashCursorRectRepresentable(isHorizontalSplit: isHorizontalSplit)
                .allowsHitTesting(false)

            if isHorizontalSplit {
                Rectangle()
                    .fill(
                        isHovered || dragStartRatio != nil
                            ? palette.fgMuted.opacity(0.45)
                            : palette.hairline
                    )
                    .frame(width: isHovered || dragStartRatio != nil ? 2 : 0.5)
            } else {
                Rectangle()
                    .fill(
                        isHovered || dragStartRatio != nil
                            ? palette.fgMuted.opacity(0.45)
                            : palette.hairline
                    )
                    .frame(height: isHovered || dragStartRatio != nil ? 2 : 0.5)
            }
        }
        .frame(
            width: isHorizontalSplit ? hitThickness : nil,
            height: isHorizontalSplit ? nil : hitThickness
        )
        .frame(
            maxWidth: isHorizontalSplit ? nil : .infinity,
            maxHeight: isHorizontalSplit ? .infinity : nil
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture(count: 2) {
            withAnimation(.easeOut(duration: 0.14)) {
                ratio = defaultRatio
            }
        }
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { value in
                    if dragStartRatio == nil {
                        dragStartRatio = ratio
                    }
                    let base = dragStartRatio ?? ratio
                    let span = max(1, containerLength)
                    let delta = isHorizontalSplit ? value.translation.width : value.translation.height
                    let next = base + Double(delta / span)
                    ratio = min(maxRatio, max(minRatio, next))
                }
                .onEnded { _ in
                    dragStartRatio = nil
                }
        )
        .help(tooltip)
    }
}

private struct OrbitSplitSashCursorRectRepresentable: NSViewRepresentable {
    let isHorizontalSplit: Bool

    func makeNSView(context: Context) -> OrbitSplitSashCursorRectNSView {
        let view = OrbitSplitSashCursorRectNSView()
        view.isHorizontalSplit = isHorizontalSplit
        return view
    }

    func updateNSView(_ nsView: OrbitSplitSashCursorRectNSView, context: Context) {
        if nsView.isHorizontalSplit != isHorizontalSplit {
            nsView.isHorizontalSplit = isHorizontalSplit
            nsView.window?.invalidateCursorRects(for: nsView)
        }
    }
}

private final class OrbitSplitSashCursorRectNSView: NSView {
    var isHorizontalSplit: Bool = true

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard bounds.width > 0, bounds.height > 0 else { return }
        addCursorRect(bounds, cursor: isHorizontalSplit ? .resizeLeftRight : .resizeUpDown)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        window?.invalidateCursorRects(for: self)
    }
}

// MARK: - Unified SGR ANSI Attributed Line Renderer (`P2-ARCH-04`)

enum OrbitAnsiAttributedRenderer {
    static func render(
        line: OrbitParsedAnsiLogLine,
        fontSize: CGFloat = 11,
        palette: OrbitPalette
    ) -> AttributedString {
        let baseFont = Font.system(size: fontSize, design: .monospaced)
        guard let spans = line.spans, !spans.isEmpty else {
            var plain = AttributedString(line.plain.isEmpty ? " " : line.plain)
            plain.swiftUI.font = baseFont
            plain.swiftUI.foregroundColor = palette.fgPrimary
            return plain
        }
        var out = AttributedString()
        for span in spans where !span.text.isEmpty {
            var piece = AttributedString(span.text)
            if let style = span.style {
                if style.bold && style.italic {
                    piece.swiftUI.font = Font.system(size: fontSize, weight: .bold, design: .monospaced).italic()
                } else if style.bold {
                    piece.swiftUI.font = Font.system(size: fontSize, weight: .bold, design: .monospaced)
                } else if style.italic {
                    piece.swiftUI.font = baseFont.italic()
                } else {
                    piece.swiftUI.font = baseFont
                }
                if let fg = style.fg {
                    let hex = OrbitAnsiParser.resolveColorHex(fg, isDark: palette.isDark)
                    piece.swiftUI.foregroundColor = Color(hex: hex).opacity(style.dim ? 0.62 : 1.0)
                } else {
                    piece.swiftUI.foregroundColor = style.dim ? palette.fgMuted : palette.fgPrimary
                }
                if let bg = style.bg {
                    let hex = OrbitAnsiParser.resolveColorHex(bg, isDark: palette.isDark)
                    piece.swiftUI.backgroundColor = Color(hex: hex).opacity(0.32)
                }
                if style.underline {
                    piece.swiftUI.underlineStyle = .single
                }
                if style.strike {
                    piece.swiftUI.strikethroughStyle = .single
                }
            } else {
                piece.swiftUI.font = baseFont
                piece.swiftUI.foregroundColor = palette.fgPrimary
            }
            out.append(piece)
        }
        return out
    }
}

// MARK: - Unified Clipboard Image & NSItemProvider Drop Extractor (`P2-ARCH-04`)

enum OrbitClipboardAndDropExtractor {
    static func extractClipboardPngData(pasteboard: NSPasteboard = .general) -> Data? {
        if let directPng = pasteboard.data(forType: .png), !directPng.isEmpty {
            return directPng
        }
        if let tiff = pasteboard.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiff),
           let converted = rep.representation(using: .png, properties: [:]) {
            return converted
        }
        return nil
    }

    static func convertImageDataToPng(_ rawData: Data, isAlreadyPng: Bool = false) -> Data? {
        guard !rawData.isEmpty else { return nil }
        if isAlreadyPng {
            return rawData
        }
        guard let rep = NSBitmapImageRep(data: rawData) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    @MainActor
    static func extractDroppedItems(
        from providers: [NSItemProvider],
        allowInlineImages: Bool = true,
        onFileURLs: @escaping @MainActor ([URL]) -> Void,
        onPngImage: (@MainActor (Data, String) -> Void)? = nil
    ) -> Bool {
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        let imgProviders: [NSItemProvider] = allowInlineImages
            ? providers.filter {
                !$0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                    && ($0.hasItemConformingToTypeIdentifier(UTType.png.identifier)
                        || $0.hasItemConformingToTypeIdentifier(UTType.tiff.identifier)
                        || $0.hasItemConformingToTypeIdentifier(UTType.image.identifier))
            }
            : []

        guard !fileProviders.isEmpty || !imgProviders.isEmpty else { return false }

        if !fileProviders.isEmpty {
            Task { @MainActor in
                var urls: [URL] = []
                for provider in fileProviders {
                    if let resolved = await loadFileURL(from: provider), resolved.isFileURL {
                        urls.append(resolved)
                    }
                }
                if !urls.isEmpty {
                    onFileURLs(urls)
                }
            }
        }

        if let onPngImage, !imgProviders.isEmpty {
            for provider in imgProviders {
                let isPng = provider.hasItemConformingToTypeIdentifier(UTType.png.identifier)
                let targetType = isPng ? UTType.png.identifier : UTType.image.identifier
                provider.loadDataRepresentation(forTypeIdentifier: targetType) { rawData, _ in
                    guard let rawData,
                          let pngBytes = convertImageDataToPng(rawData, isAlreadyPng: isPng) else {
                        return
                    }
                    let filename = "dropped-\(Int(Date().timeIntervalSince1970)).png"
                    Task { @MainActor in
                        onPngImage(pngBytes, filename)
                    }
                }
            }
        }

        return true
    }

    static func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let nsurl = item as? NSURL {
                    continuation.resume(returning: nsurl as URL)
                } else if let rawString = item as? String,
                          let url = URL(string: rawString) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

// MARK: - Quiet Borderless Text Field Chrome (*Orbital Quiet Precision* — Replaces Aqua `.roundedBorder`)

extension View {
    func orbitQuietFieldChrome(
        palette: OrbitPalette,
        height: CGFloat? = 26,
        cornerRadius: CGFloat = 6,
        horizontalPadding: CGFloat = 8,
        verticalPadding: CGFloat = 0,
        isFocused: Bool = false
    ) -> some View {
        self
            .textFieldStyle(.plain)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .frame(height: height)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(isFocused ? palette.borderStrong : palette.hairline, lineWidth: 0.5)
            )
    }
}
