import CoreGraphics
import CoreImage
import Foundation
import OrbitAppleLogic
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Shared Cross-Platform QR Code Renderer (Dark-Mode Safe White Quiet Zone)

private final class OrbitQRCodeCGImageBox: NSObject {
    let cgImage: CGImage

    init(_ cgImage: CGImage) {
        self.cgImage = cgImage
    }
}

private final class OrbitQRCodeCache: @unchecked Sendable {
    static let shared = OrbitQRCodeCache()

    private let context = CIContext(options: [.useSoftwareRenderer: false])
    private let cache: NSCache<NSString, OrbitQRCodeCGImageBox> = {
        let cache = NSCache<NSString, OrbitQRCodeCGImageBox>()
        cache.countLimit = 32
        return cache
    }()

    func cgImage(for payload: String, correctionLevel: String) -> CGImage? {
        OrbitDesignCacheManager.ensureRegistered()
        guard !payload.isEmpty, let data = payload.data(using: .utf8) else {
            return nil
        }
        let normalizedLevel: String
        switch correctionLevel.uppercased() {
        case "L", "M", "Q", "H":
            normalizedLevel = correctionLevel.uppercased()
        default:
            normalizedLevel = "M"
        }

        let cacheKey = "\(normalizedLevel)::\(payload)" as NSString
        if let cached = cache.object(forKey: cacheKey) {
            return cached.cgImage
        }

        guard let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue(normalizedLevel, forKey: "inputCorrectionLevel")
        guard let outputImage = filter.outputImage else {
            return nil
        }
        let extent = outputImage.extent.integral
        guard !extent.isEmpty,
              let cgImage = context.createCGImage(outputImage, from: extent) else {
            return nil
        }
        cache.setObject(OrbitQRCodeCGImageBox(cgImage), forKey: cacheKey)
        return cgImage
    }

    func removeAllObjects() {
        cache.removeAllObjects()
    }
}

/// Shared CoreImage (`CIQRCodeGenerator`) QR code generator & cache controller.
public enum OrbitQRCodeGenerator {
    public static func cgImage(
        for payload: String,
        correctionLevel: String = "M"
    ) -> CGImage? {
        OrbitQRCodeCache.shared.cgImage(for: payload, correctionLevel: correctionLevel)
    }

    public static func purgeCache() {
        OrbitQRCodeCache.shared.removeAllObjects()
    }
}

/// Cross-platform SwiftUI QR code view backed by CoreImage (`CIQRCodeGenerator`) with crisp
/// nearest-neighbor module rendering inside a pure-white quiet-zone card so cameras scan reliably
/// in Light Mode, Dark Mode, and Raycast Obsidian.
public struct OrbitQRCodeView: View, Equatable {
    public let payload: String
    public let size: CGFloat
    public let correctionLevel: String
    public let quietZone: CGFloat
    public let cornerRadius: CGFloat

    public init(
        payload: String,
        size: CGFloat = 180,
        correctionLevel: String = "M",
        quietZone: CGFloat = 14,
        cornerRadius: CGFloat = 12
    ) {
        self.payload = payload
        self.size = max(48, size.isFinite ? size : 180)
        self.correctionLevel = correctionLevel
        self.quietZone = max(8, quietZone.isFinite ? quietZone : 14)
        self.cornerRadius = max(0, cornerRadius.isFinite ? cornerRadius : 12)
    }

    /// Generates a crisp 1px-per-module `CGImage` for `payload` using `CIQRCodeGenerator`.
    public static func cgImage(
        for payload: String,
        correctionLevel: String = "M"
    ) -> CGImage? {
        OrbitQRCodeGenerator.cgImage(for: payload, correctionLevel: correctionLevel)
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        Group {
            if let cgImage = Self.cgImage(for: payload, correctionLevel: correctionLevel) {
                Image(decorative: cgImage, scale: 1.0)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "qrcode")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(Color(hex: "#6E7487"))
                    .padding(size * 0.22)
            }
        }
        .frame(width: size, height: size)
        .padding(quietZone)
        .background(Color.white, in: shape)
        .overlay(
            shape.stroke(Color.black.opacity(0.08), lineWidth: 0.5)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(OrbitL10n.tr("QR Code"))
    }
}

// MARK: - Shared Syntax Highlighting Token Model & Renderer

/// Pure-Swift syntax-highlighted token span matching Rust `FfiHighlightedToken` without tying
/// `OrbitAppleDesign` to UniFFI bindings (`OrbitAppleCore` bridges `FfiHighlightedCode` directly).
public struct OrbitSyntaxToken: Equatable, Hashable, Sendable {
    public let text: String
    public let fgHex: String
    public let bold: Bool
    public let italic: Bool
    public let lightFgHex: String?

    public init(
        text: String,
        fgHex: String,
        bold: Bool = false,
        italic: Bool = false,
        lightFgHex: String? = nil
    ) {
        self.text = text
        self.fgHex = fgHex
        self.bold = bold
        self.italic = italic
        self.lightFgHex = lightFgHex
    }
}

/// Pure-Swift syntax-highlighted source line matching Rust `FfiHighlightedLine`.
public struct OrbitSyntaxLine: Equatable, Hashable, Sendable {
    public let lineNumber: UInt32
    public let tokens: [OrbitSyntaxToken]

    public init(lineNumber: UInt32, tokens: [OrbitSyntaxToken]) {
        self.lineNumber = lineNumber
        self.tokens = tokens
    }
}

/// Pure-Swift highlighted code document matching Rust `FfiHighlightedCode`.
public struct OrbitHighlightedCodeBlock: Equatable, Hashable, Sendable {
    public let language: String
    public let lines: [OrbitSyntaxLine]
    public let totalLines: UInt32
    public let totalLinesExact: Bool
    public let truncated: Bool

    public init(
        language: String = "",
        lines: [OrbitSyntaxLine],
        totalLines: UInt32? = nil,
        totalLinesExact: Bool = true,
        truncated: Bool = false
    ) {
        self.language = language
        self.lines = lines
        self.totalLines = totalLines ?? UInt32(lines.count)
        self.totalLinesExact = totalLinesExact
        self.truncated = truncated
    }
}

/// Converts pre-tokenized syntax highlight spans into SwiftUI `AttributedString` and native
/// AppKit/UIKit `NSAttributedString` calibrated to `OrbitPalette` and `OrbitPlatformDensity`.
public enum OrbitSyntaxHighlightRenderer {
    /// Resolves the theme-appropriate foreground hex color for `token`, returning `nil` when empty
    /// so callers fall back to `palette.fgPrimary`.
    public static func resolveTokenHex(
        _ token: OrbitSyntaxToken,
        palette: OrbitPalette
    ) -> String? {
        let candidate = palette.isDark
            ? token.fgHex
            : (token.lightFgHex ?? token.fgHex)
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private struct SwiftUICodeFonts {
        let regular: Font
        let bold: Font
        let italic: Font
        let boldItalic: Font

        init(density: OrbitPlatformDensity, fontSize: CGFloat?) {
            self.regular = density.codeFont(size: fontSize, weight: .regular, italic: false)
            self.bold = density.codeFont(size: fontSize, weight: .semibold, italic: false)
            self.italic = density.codeFont(size: fontSize, weight: .regular, italic: true)
            self.boldItalic = density.codeFont(size: fontSize, weight: .semibold, italic: true)
        }

        func font(bold isBold: Bool, italic isItalic: Bool) -> Font {
            if isBold && isItalic { return boldItalic }
            if isBold { return bold }
            if isItalic { return italic }
            return regular
        }
    }

    private static func resolveSwiftUIColor(
        for token: OrbitSyntaxToken,
        palette: OrbitPalette,
        cache: inout [String: Color]
    ) -> Color {
        guard let hex = resolveTokenHex(token, palette: palette) else {
            return palette.fgPrimary
        }
        if let cached = cache[hex] {
            return cached
        }
        let resolved: Color
        if let rgba = OrbitTimeLogic.parseHexColor(hex) {
            resolved = Color(.sRGB, red: rgba.red, green: rgba.green, blue: rgba.blue, opacity: rgba.alpha)
        } else {
            resolved = palette.fgPrimary
        }
        cache[hex] = resolved
        return resolved
    }

    private static func appendSwiftUITokens(
        _ tokens: [OrbitSyntaxToken],
        to output: inout AttributedString,
        fonts: SwiftUICodeFonts,
        palette: OrbitPalette,
        colorCache: inout [String: Color]
    ) {
        for token in tokens where !token.text.isEmpty {
            var piece = AttributedString(token.text)
            piece.swiftUI.foregroundColor = resolveSwiftUIColor(for: token, palette: palette, cache: &colorCache)
            piece.swiftUI.font = fonts.font(bold: token.bold, italic: token.italic)
            output.append(piece)
        }
    }

    /// Renders a single line of syntax tokens into a SwiftUI `AttributedString`.
    public static func attributedLine(
        tokens: [OrbitSyntaxToken],
        fallbackText: String = "",
        palette: OrbitPalette,
        density: OrbitPlatformDensity = .platformDefault,
        fontSize: CGFloat? = nil
    ) -> AttributedString {
        if tokens.isEmpty {
            var plain = AttributedString(fallbackText)
            plain.swiftUI.foregroundColor = palette.fgPrimary
            plain.swiftUI.font = density.codeFont(size: fontSize, weight: .regular, italic: false)
            return plain
        }

        let fonts = SwiftUICodeFonts(density: density, fontSize: fontSize)
        var colorCache: [String: Color] = Dictionary(minimumCapacity: min(16, tokens.count))
        var combined = AttributedString()
        appendSwiftUITokens(tokens, to: &combined, fonts: fonts, palette: palette, colorCache: &colorCache)
        return combined
    }

    /// Renders multi-line syntax tokens into a single newline-joined SwiftUI `AttributedString`.
    public static func attributedString(
        lines: [OrbitSyntaxLine],
        palette: OrbitPalette,
        density: OrbitPlatformDensity = .platformDefault,
        fontSize: CGFloat? = nil
    ) -> AttributedString {
        guard !lines.isEmpty else { return AttributedString() }
        let fonts = SwiftUICodeFonts(density: density, fontSize: fontSize)
        var colorCache: [String: Color] = Dictionary(minimumCapacity: 16)
        var newline = AttributedString("\n")
        newline.swiftUI.foregroundColor = palette.fgPrimary
        newline.swiftUI.font = fonts.regular

        var output = AttributedString()
        for (idx, line) in lines.enumerated() {
            if idx > 0 {
                output.append(newline)
            }
            appendSwiftUITokens(line.tokens, to: &output, fonts: fonts, palette: palette, colorCache: &colorCache)
        }
        return output
    }

    /// Renders a highlighted code document into a SwiftUI `AttributedString`.
    public static func attributedString(
        code: OrbitHighlightedCodeBlock,
        palette: OrbitPalette,
        density: OrbitPlatformDensity = .platformDefault,
        fontSize: CGFloat? = nil
    ) -> AttributedString {
        attributedString(lines: code.lines, palette: palette, density: density, fontSize: fontSize)
    }

    #if canImport(AppKit) && !canImport(UIKit)
    private struct AppKitCodeFonts {
        let regular: NSFont
        let bold: NSFont
        let italic: NSFont
        let boldItalic: NSFont

        init(density: OrbitPlatformDensity, fontSize: CGFloat?) {
            self.regular = density.nsCodeFont(size: fontSize, weight: .regular, italic: false)
            self.bold = density.nsCodeFont(size: fontSize, weight: .semibold, italic: false)
            self.italic = density.nsCodeFont(size: fontSize, weight: .regular, italic: true)
            self.boldItalic = density.nsCodeFont(size: fontSize, weight: .semibold, italic: true)
        }

        func font(bold isBold: Bool, italic isItalic: Bool) -> NSFont {
            if isBold && isItalic { return boldItalic }
            if isBold { return bold }
            if isItalic { return italic }
            return regular
        }
    }

    private static func resolveNSColor(
        for token: OrbitSyntaxToken,
        palette: OrbitPalette,
        defaultColor: NSColor,
        cache: inout [String: NSColor]
    ) -> NSColor {
        guard let hex = resolveTokenHex(token, palette: palette) else {
            return defaultColor
        }
        if let cached = cache[hex] {
            return cached
        }
        let resolved: NSColor
        if let rgba = OrbitTimeLogic.parseHexColor(hex) {
            resolved = NSColor(
                srgbRed: CGFloat(rgba.red),
                green: CGFloat(rgba.green),
                blue: CGFloat(rgba.blue),
                alpha: CGFloat(rgba.alpha)
            )
        } else {
            resolved = defaultColor
        }
        cache[hex] = resolved
        return resolved
    }

    private static func appendAppKitTokens(
        _ tokens: [OrbitSyntaxToken],
        to result: NSMutableAttributedString,
        fonts: AppKitCodeFonts,
        palette: OrbitPalette,
        defaultColor: NSColor,
        paragraphStyle: NSParagraphStyle?,
        colorCache: inout [String: NSColor]
    ) {
        for token in tokens where !token.text.isEmpty {
            let color = resolveNSColor(
                for: token,
                palette: palette,
                defaultColor: defaultColor,
                cache: &colorCache
            )
            let font = fonts.font(bold: token.bold, italic: token.italic)
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color,
            ]
            if let paragraphStyle {
                attrs[.paragraphStyle] = paragraphStyle
            }
            result.append(NSAttributedString(string: token.text, attributes: attrs))
        }
    }

    /// Renders a single line of syntax tokens into an AppKit `NSAttributedString` for high-throughput
    /// CoreText / `NSTextView` / `OrbitStageDocumentView` surfaces.
    public static func nsAttributedLine(
        tokens: [OrbitSyntaxToken],
        fallbackText: String = "",
        palette: OrbitPalette,
        density: OrbitPlatformDensity = .platformDefault,
        fontSize: CGFloat? = nil,
        lineHeight: CGFloat? = nil
    ) -> NSAttributedString {
        let defaultColor = NSColor(palette.fgPrimary)
        let paragraphStyle = makeParagraphStyle(lineHeight: lineHeight)

        if tokens.isEmpty {
            let regularFont = density.nsCodeFont(size: fontSize, weight: .regular, italic: false)
            var attrs: [NSAttributedString.Key: Any] = [
                .font: regularFont,
                .foregroundColor: defaultColor,
            ]
            if let paragraphStyle {
                attrs[.paragraphStyle] = paragraphStyle
            }
            return NSAttributedString(string: fallbackText, attributes: attrs)
        }

        let fonts = AppKitCodeFonts(density: density, fontSize: fontSize)
        var colorCache: [String: NSColor] = Dictionary(minimumCapacity: min(16, tokens.count))
        let result = NSMutableAttributedString()
        appendAppKitTokens(
            tokens,
            to: result,
            fonts: fonts,
            palette: palette,
            defaultColor: defaultColor,
            paragraphStyle: paragraphStyle,
            colorCache: &colorCache
        )
        return result
    }

    /// Renders multi-line syntax tokens into a single newline-joined AppKit `NSAttributedString`.
    public static func nsAttributedString(
        lines: [OrbitSyntaxLine],
        palette: OrbitPalette,
        density: OrbitPlatformDensity = .platformDefault,
        fontSize: CGFloat? = nil,
        lineHeight: CGFloat? = nil
    ) -> NSAttributedString {
        guard !lines.isEmpty else { return NSAttributedString() }
        let fonts = AppKitCodeFonts(density: density, fontSize: fontSize)
        let defaultColor = NSColor(palette.fgPrimary)
        let paragraphStyle = makeParagraphStyle(lineHeight: lineHeight)
        var colorCache: [String: NSColor] = Dictionary(minimumCapacity: 16)
        var newlineAttrs: [NSAttributedString.Key: Any] = [
            .font: fonts.regular,
            .foregroundColor: defaultColor,
        ]
        if let paragraphStyle {
            newlineAttrs[.paragraphStyle] = paragraphStyle
        }
        let newline = NSAttributedString(string: "\n", attributes: newlineAttrs)

        let result = NSMutableAttributedString()
        for (idx, line) in lines.enumerated() {
            if idx > 0 {
                result.append(newline)
            }
            appendAppKitTokens(
                line.tokens,
                to: result,
                fonts: fonts,
                palette: palette,
                defaultColor: defaultColor,
                paragraphStyle: paragraphStyle,
                colorCache: &colorCache
            )
        }
        return result
    }

    /// Renders a highlighted code document into an AppKit `NSAttributedString`.
    public static func nsAttributedString(
        code: OrbitHighlightedCodeBlock,
        palette: OrbitPalette,
        density: OrbitPlatformDensity = .platformDefault,
        fontSize: CGFloat? = nil,
        lineHeight: CGFloat? = nil
    ) -> NSAttributedString {
        nsAttributedString(
            lines: code.lines,
            palette: palette,
            density: density,
            fontSize: fontSize,
            lineHeight: lineHeight
        )
    }

    private static func makeParagraphStyle(lineHeight: CGFloat?) -> NSParagraphStyle? {
        guard let lineHeight, lineHeight.isFinite, lineHeight > 0 else { return nil }
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        return style
    }
    #endif

    #if canImport(UIKit)
    private struct UIKitCodeFonts {
        let regular: UIFont
        let bold: UIFont
        let italic: UIFont
        let boldItalic: UIFont

        init(density: OrbitPlatformDensity, fontSize: CGFloat?) {
            self.regular = density.uiPlatformCodeFont(size: fontSize, weight: .regular, italic: false)
            self.bold = density.uiPlatformCodeFont(size: fontSize, weight: .semibold, italic: false)
            self.italic = density.uiPlatformCodeFont(size: fontSize, weight: .regular, italic: true)
            self.boldItalic = density.uiPlatformCodeFont(size: fontSize, weight: .semibold, italic: true)
        }

        func font(bold isBold: Bool, italic isItalic: Bool) -> UIFont {
            if isBold && isItalic { return boldItalic }
            if isBold { return bold }
            if isItalic { return italic }
            return regular
        }
    }

    private static func resolveUIColor(
        for token: OrbitSyntaxToken,
        palette: OrbitPalette,
        defaultColor: UIColor,
        cache: inout [String: UIColor]
    ) -> UIColor {
        guard let hex = resolveTokenHex(token, palette: palette) else {
            return defaultColor
        }
        if let cached = cache[hex] {
            return cached
        }
        let resolved: UIColor
        if let rgba = OrbitTimeLogic.parseHexColor(hex) {
            resolved = UIColor(
                red: CGFloat(rgba.red),
                green: CGFloat(rgba.green),
                blue: CGFloat(rgba.blue),
                alpha: CGFloat(rgba.alpha)
            )
        } else {
            resolved = defaultColor
        }
        cache[hex] = resolved
        return resolved
    }

    private static func appendUIKitTokens(
        _ tokens: [OrbitSyntaxToken],
        to result: NSMutableAttributedString,
        fonts: UIKitCodeFonts,
        palette: OrbitPalette,
        defaultColor: UIColor,
        paragraphStyle: NSParagraphStyle?,
        colorCache: inout [String: UIColor]
    ) {
        for token in tokens where !token.text.isEmpty {
            let color = resolveUIColor(
                for: token,
                palette: palette,
                defaultColor: defaultColor,
                cache: &colorCache
            )
            let font = fonts.font(bold: token.bold, italic: token.italic)
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color,
            ]
            if let paragraphStyle {
                attrs[.paragraphStyle] = paragraphStyle
            }
            result.append(NSAttributedString(string: token.text, attributes: attrs))
        }
    }

    /// Renders a single line of syntax tokens into a UIKit `NSAttributedString`.
    public static func nsAttributedLine(
        tokens: [OrbitSyntaxToken],
        fallbackText: String = "",
        palette: OrbitPalette,
        density: OrbitPlatformDensity = .platformDefault,
        fontSize: CGFloat? = nil,
        lineHeight: CGFloat? = nil
    ) -> NSAttributedString {
        let defaultColor = UIColor(palette.fgPrimary)
        let paragraphStyle = makeUIKitParagraphStyle(lineHeight: lineHeight)

        if tokens.isEmpty {
            let regularFont = density.uiPlatformCodeFont(size: fontSize, weight: .regular, italic: false)
            var attrs: [NSAttributedString.Key: Any] = [
                .font: regularFont,
                .foregroundColor: defaultColor,
            ]
            if let paragraphStyle {
                attrs[.paragraphStyle] = paragraphStyle
            }
            return NSAttributedString(string: fallbackText, attributes: attrs)
        }

        let fonts = UIKitCodeFonts(density: density, fontSize: fontSize)
        var colorCache: [String: UIColor] = Dictionary(minimumCapacity: min(16, tokens.count))
        let result = NSMutableAttributedString()
        appendUIKitTokens(
            tokens,
            to: result,
            fonts: fonts,
            palette: palette,
            defaultColor: defaultColor,
            paragraphStyle: paragraphStyle,
            colorCache: &colorCache
        )
        return result
    }

    /// Renders multi-line syntax tokens into a single newline-joined UIKit `NSAttributedString`.
    public static func nsAttributedString(
        lines: [OrbitSyntaxLine],
        palette: OrbitPalette,
        density: OrbitPlatformDensity = .platformDefault,
        fontSize: CGFloat? = nil,
        lineHeight: CGFloat? = nil
    ) -> NSAttributedString {
        guard !lines.isEmpty else { return NSAttributedString() }
        let fonts = UIKitCodeFonts(density: density, fontSize: fontSize)
        let defaultColor = UIColor(palette.fgPrimary)
        let paragraphStyle = makeUIKitParagraphStyle(lineHeight: lineHeight)
        var colorCache: [String: UIColor] = Dictionary(minimumCapacity: 16)
        var newlineAttrs: [NSAttributedString.Key: Any] = [
            .font: fonts.regular,
            .foregroundColor: defaultColor,
        ]
        if let paragraphStyle {
            newlineAttrs[.paragraphStyle] = paragraphStyle
        }
        let newline = NSAttributedString(string: "\n", attributes: newlineAttrs)

        let result = NSMutableAttributedString()
        for (idx, line) in lines.enumerated() {
            if idx > 0 {
                result.append(newline)
            }
            appendUIKitTokens(
                line.tokens,
                to: result,
                fonts: fonts,
                palette: palette,
                defaultColor: defaultColor,
                paragraphStyle: paragraphStyle,
                colorCache: &colorCache
            )
        }
        return result
    }

    /// Renders a highlighted code document into a UIKit `NSAttributedString`.
    public static func nsAttributedString(
        code: OrbitHighlightedCodeBlock,
        palette: OrbitPalette,
        density: OrbitPlatformDensity = .platformDefault,
        fontSize: CGFloat? = nil,
        lineHeight: CGFloat? = nil
    ) -> NSAttributedString {
        nsAttributedString(
            lines: code.lines,
            palette: palette,
            density: density,
            fontSize: fontSize,
            lineHeight: lineHeight
        )
    }

    private static func makeUIKitParagraphStyle(lineHeight: CGFloat?) -> NSParagraphStyle? {
        guard let lineHeight, lineHeight.isFinite, lineHeight > 0 else { return nil }
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        return style
    }
    #endif
}
