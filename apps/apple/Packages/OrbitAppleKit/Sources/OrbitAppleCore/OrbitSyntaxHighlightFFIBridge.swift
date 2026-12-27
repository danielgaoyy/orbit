import CoreGraphics
import Foundation
import OrbitAppleDesign
import OrbitCoreFFI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - FFI Syntax Highlight Bridge (Keeps OrbitAppleDesign Free of Rust FFI Dependencies)

public extension OrbitSyntaxToken {
    init(ffi token: FfiHighlightedToken) {
        self.init(
            text: token.text,
            fgHex: token.fgHex,
            bold: token.bold,
            italic: token.italic,
            lightFgHex: token.lightFgHex,
            fgRgb: token.fgRgb,
            lightFgRgb: token.lightFgRgb
        )
    }
}

public extension OrbitSyntaxLine {
    init(ffi line: FfiHighlightedLine) {
        self.init(
            lineNumber: line.lineNumber,
            tokens: line.tokens.map(OrbitSyntaxToken.init(ffi:))
        )
    }
}

public extension OrbitHighlightedCodeBlock {
    init(ffi code: FfiHighlightedCode) {
        self.init(
            language: code.language,
            lines: code.lines.map(OrbitSyntaxLine.init(ffi:)),
            totalLines: code.totalLines,
            totalLinesExact: code.totalLinesExact,
            truncated: code.truncated
        )
    }
}

public extension OrbitSyntaxHighlightRenderer {
    static func attributedLine(
        tokens: [FfiHighlightedToken],
        fallbackText: String = "",
        palette: OrbitPalette,
        density: OrbitPlatformDensity = .platformDefault,
        fontSize: CGFloat? = nil
    ) -> AttributedString {
        attributedLine(
            tokens: tokens.map(OrbitSyntaxToken.init(ffi:)),
            fallbackText: fallbackText,
            palette: palette,
            density: density,
            fontSize: fontSize
        )
    }

    static func attributedString(
        code: FfiHighlightedCode,
        palette: OrbitPalette,
        density: OrbitPlatformDensity = .platformDefault,
        fontSize: CGFloat? = nil
    ) -> AttributedString {
        attributedString(
            code: OrbitHighlightedCodeBlock(ffi: code),
            palette: palette,
            density: density,
            fontSize: fontSize
        )
    }

    #if canImport(AppKit) || canImport(UIKit)
    static func nsAttributedLine(
        tokens: [FfiHighlightedToken],
        fallbackText: String = "",
        palette: OrbitPalette,
        density: OrbitPlatformDensity = .platformDefault,
        fontSize: CGFloat? = nil,
        lineHeight: CGFloat? = nil
    ) -> NSAttributedString {
        nsAttributedLine(
            tokens: tokens.map(OrbitSyntaxToken.init(ffi:)),
            fallbackText: fallbackText,
            palette: palette,
            density: density,
            fontSize: fontSize,
            lineHeight: lineHeight
        )
    }

    static func nsAttributedString(
        code: FfiHighlightedCode,
        palette: OrbitPalette,
        density: OrbitPlatformDensity = .platformDefault,
        fontSize: CGFloat? = nil,
        lineHeight: CGFloat? = nil
    ) -> NSAttributedString {
        nsAttributedString(
            code: OrbitHighlightedCodeBlock(ffi: code),
            palette: palette,
            density: density,
            fontSize: fontSize,
            lineHeight: lineHeight
        )
    }
    #endif
}
