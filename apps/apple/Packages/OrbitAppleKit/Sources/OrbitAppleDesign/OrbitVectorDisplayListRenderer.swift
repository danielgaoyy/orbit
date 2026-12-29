import CoreGraphics
import CoreText
import Foundation
import OrbitAppleLogic

// MARK: - Zero-WebView Native CoreGraphics + CoreText Renderer for `OVDL` v1 (RFC §2.2, §4.1, §4.3)

/// Pure CoreGraphics + CoreText vector renderer for `OrbitDecodedVectorDisplayList` (`OVDL` v1),
/// replacing 80–150 MB offscreen `WKWebView` processes for Mermaid, Graphviz DOT, inline SVG, and
/// 2D TeX/LaTeX Math across both macOS and iOS.
///
/// Layering invariant: `OrbitAppleDesign` stays 100% pure Swift + CoreGraphics/CoreText (zero
/// `OrbitEngineCFFI` link dependency) so `swift test --package-path apps/apple/Packages/OrbitAppleKit`
/// compiles and runs `OrbitAppleDesignTests` on fresh clones without requiring a pre-built Rust
/// `OrbitCoreFFI.xcframework`. Direct C-ABI `compileSVG` / `compileMath` extensions live in `OrbitAppleCore`.
public enum OrbitVectorDisplayListRenderer {
    private static let alignMask: UInt16 = 0x0003
    private static let alignCenter: UInt16 = 1
    private static let alignEnd: UInt16 = 2
    private static let flagBold: UInt16 = 1 << 4
    private static let flagItalic: UInt16 = 1 << 5
    private static let flagMonospace: UInt16 = 1 << 6
    private static let flagMathSerif: UInt16 = 1 << 7
    private static let flagDashed: UInt16 = 1 << 8

    public struct RenderedVectorBitmap: Sendable {
        public let cgImage: CGImage
        public let logicalSize: CGSize
        public let baselinePt: CGFloat
        public let backingScale: CGFloat

        public init(cgImage: CGImage, logicalSize: CGSize, baselinePt: CGFloat, backingScale: CGFloat) {
            self.cgImage = cgImage
            self.logicalSize = logicalSize
            self.baselinePt = baselinePt
            self.backingScale = backingScale
        }
    }

    /// Renders a decoded `OVDL` display list into a high-DPI `CGImage` scaled to fit within
    /// `maxLogicalSize` (preserving aspect ratio and capping backing store at `3200x3200` px).
    public static func renderToBitmap(
        _ displayList: OrbitDecodedVectorDisplayList,
        maxLogicalSize: CGSize = CGSize(width: 1600, height: 1200),
        scale: CGFloat = 2.0
    ) -> RenderedVectorBitmap? {
        let naturalW = CGFloat(displayList.widthPt)
        let naturalH = CGFloat(displayList.heightPt)
        guard naturalW.isFinite, naturalH.isFinite, naturalW >= 2.0, naturalH >= 2.0 else {
            return nil
        }

        let clampedMaxW = max(32.0, min(3200.0, maxLogicalSize.width))
        let clampedMaxH = max(24.0, min(3200.0, maxLogicalSize.height))
        let fitScale = min(1.0, min(clampedMaxW / naturalW, clampedMaxH / naturalH))
        let logicalW = max(4.0, ceil(naturalW * fitScale))
        let logicalH = max(4.0, ceil(naturalH * fitScale))
        let safeScale = min(4.0, max(1.0, scale.isFinite ? scale : 2.0))

        // Cap backing raster dimensions at 3200px per axis to bound memory cost cleanly.
        let maxAxisFactor = min(1.0, 3200.0 / max(logicalW * safeScale, logicalH * safeScale))
        let effectiveScale = max(1.0, safeScale * maxAxisFactor)
        let pixelW = max(1, Int((logicalW * effectiveScale).rounded(.up)))
        let pixelH = max(1, Int((logicalH * effectiveScale).rounded(.up)))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)

        // Flip CGBitmapContext to top-left `(0, 0)` matching SVG & Math OVDL coordinates.
        let sx = CGFloat(pixelW) / naturalW
        let sy = CGFloat(pixelH) / naturalH
        ctx.translateBy(x: 0, y: CGFloat(pixelH))
        ctx.scaleBy(x: sx, y: -sy)

        draw(displayList, in: ctx)

        guard let cgImage = ctx.makeImage() else {
            return nil
        }
        return RenderedVectorBitmap(
            cgImage: cgImage,
            logicalSize: CGSize(width: logicalW, height: logicalH),
            baselinePt: CGFloat(displayList.baselinePt) * fitScale,
            backingScale: effectiveScale
        )
    }

    /// Draws `displayList` directly into a top-down (`+Y` downward) `CGContext`.
    public static func draw(_ displayList: OrbitDecodedVectorDisplayList, in ctx: CGContext) {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        var clipDepth = 0

        for cmd in displayList.commands {
            switch cmd.op {
            case .fillRect:
                let rect = CGRect(x: CGFloat(cmd.x), y: CGFloat(cmd.y), width: CGFloat(cmd.w), height: CGFloat(cmd.h))
                guard rect.width > 0, rect.height > 0 else { continue }
                ctx.setFillColor(cgColor(rgba: cmd.rgba, space: colorSpace))
                let radius = min(CGFloat(max(0, cmd.paramA)), min(rect.width, rect.height) * 0.5)
                if radius > 0.25 {
                    let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
                    ctx.addPath(path)
                    ctx.fillPath()
                } else {
                    ctx.fill(rect)
                }

            case .strokeRect:
                let rect = CGRect(x: CGFloat(cmd.x), y: CGFloat(cmd.y), width: CGFloat(cmd.w), height: CGFloat(cmd.h))
                guard rect.width > 0, rect.height > 0 else { continue }
                let lineWidth = max(0.5, CGFloat(cmd.paramA))
                ctx.saveGState()
                ctx.setStrokeColor(cgColor(rgba: cmd.rgba, space: colorSpace))
                ctx.setLineWidth(lineWidth)
                applyDashIfNeeded(flags: cmd.flags, lineWidth: lineWidth, in: ctx)
                let radius = CGFloat(cmd.auxOffset) * 0.01
                if radius > 0.25 {
                    let clampedR = min(radius, min(rect.width, rect.height) * 0.5)
                    let path = CGPath(roundedRect: rect, cornerWidth: clampedR, cornerHeight: clampedR, transform: nil)
                    ctx.addPath(path)
                    ctx.strokePath()
                } else {
                    ctx.stroke(rect)
                }
                ctx.restoreGState()

            case .drawLine:
                let lineWidth = max(0.5, CGFloat(cmd.paramA))
                ctx.saveGState()
                ctx.setStrokeColor(cgColor(rgba: cmd.rgba, space: colorSpace))
                ctx.setLineWidth(lineWidth)
                ctx.setLineCap(.round)
                applyDashIfNeeded(flags: cmd.flags, lineWidth: lineWidth, in: ctx)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: CGFloat(cmd.x), y: CGFloat(cmd.y)))
                ctx.addLine(to: CGPoint(x: CGFloat(cmd.w), y: CGFloat(cmd.h)))
                ctx.strokePath()
                ctx.restoreGState()

            case .fillPath:
                guard let path = buildPath(cmd: cmd, segments: displayList.segments) else { continue }
                ctx.setFillColor(cgColor(rgba: cmd.rgba, space: colorSpace))
                ctx.addPath(path)
                ctx.fillPath()

            case .strokePath:
                guard let path = buildPath(cmd: cmd, segments: displayList.segments) else { continue }
                let lineWidth = max(0.5, CGFloat(cmd.paramA))
                ctx.saveGState()
                ctx.setStrokeColor(cgColor(rgba: cmd.rgba, space: colorSpace))
                ctx.setLineWidth(lineWidth)
                ctx.setLineJoin(.round)
                ctx.setLineCap(.round)
                applyDashIfNeeded(flags: cmd.flags, lineWidth: lineWidth, in: ctx)
                ctx.addPath(path)
                ctx.strokePath()
                ctx.restoreGState()

            case .drawTextRun:
                guard let text = displayList.text(for: cmd), !text.isEmpty else { continue }
                drawTextRun(text: text, cmd: cmd, colorSpace: colorSpace, in: ctx)

            case .pushClipRect:
                let rect = CGRect(x: CGFloat(cmd.x), y: CGFloat(cmd.y), width: CGFloat(cmd.w), height: CGFloat(cmd.h))
                ctx.saveGState()
                clipDepth += 1
                if rect.width > 0 && rect.height > 0 {
                    ctx.clip(to: rect)
                }

            case .popClip:
                if clipDepth > 0 {
                    ctx.restoreGState()
                    clipDepth -= 1
                }
            }
        }

        while clipDepth > 0 {
            ctx.restoreGState()
            clipDepth -= 1
        }
    }

    // MARK: - Internal CoreGraphics & CoreText Helpers

    private static func buildPath(
        cmd: OrbitDecodedVectorCmd,
        segments: [OrbitDecodedPathSeg]
    ) -> CGPath? {
        let start = Int(cmd.auxOffset)
        let count = Int(cmd.auxCount)
        guard count > 0, start >= 0, start <= segments.count - count else { return nil }
        let path = CGMutablePath()
        for idx in start..<(start + count) {
            let seg = segments[idx]
            switch seg.op {
            case .moveTo:
                path.move(to: CGPoint(x: CGFloat(seg.p0), y: CGFloat(seg.p1)))
            case .lineTo:
                path.addLine(to: CGPoint(x: CGFloat(seg.p0), y: CGFloat(seg.p1)))
            case .quadTo:
                path.addQuadCurve(
                    to: CGPoint(x: CGFloat(seg.p2), y: CGFloat(seg.p3)),
                    control: CGPoint(x: CGFloat(seg.p0), y: CGFloat(seg.p1))
                )
            case .cubicTo:
                path.addCurve(
                    to: CGPoint(x: CGFloat(seg.p4), y: CGFloat(seg.p5)),
                    control1: CGPoint(x: CGFloat(seg.p0), y: CGFloat(seg.p1)),
                    control2: CGPoint(x: CGFloat(seg.p2), y: CGFloat(seg.p3))
                )
            case .close:
                path.closeSubpath()
            }
        }
        return path
    }

    private static func drawTextRun(
        text: String,
        cmd: OrbitDecodedVectorCmd,
        colorSpace: CGColorSpace,
        in ctx: CGContext
    ) {
        let fontSize = max(6.0, CGFloat(cmd.paramA))
        let ctFont = resolveCTFont(size: fontSize, flags: cmd.flags)
        let fgColor = cgColor(rgba: cmd.rgba, space: colorSpace)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: ctFont,
            kCTForegroundColorAttributeName: fgColor,
        ]
        guard let attrStr = CFAttributedStringCreate(
            kCFAllocatorDefault,
            text as CFString,
            attrs as CFDictionary
        ) else {
            return
        }
        let line = CTLineCreateWithAttributedString(attrStr)
        let typoWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))

        var drawX = CGFloat(cmd.x)
        switch cmd.flags & alignMask {
        case alignCenter:
            drawX -= typoWidth * 0.5
        case alignEnd:
            drawX -= typoWidth
        default:
            break
        }
        let baselineY = CGFloat(cmd.y)

        // Unflip locally around `(drawX, baselineY)` so CoreText draws upright glyphs on top-down canvas.
        ctx.saveGState()
        ctx.translateBy(x: drawX, y: baselineY)
        ctx.scaleBy(x: 1.0, y: -1.0)
        ctx.textMatrix = .identity
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private static func resolveCTFont(size: CGFloat, flags: UInt16) -> CTFont {
        let isBold = (flags & flagBold) != 0
        let isItalic = (flags & flagItalic) != 0
        let isMono = (flags & flagMonospace) != 0
        let isMathSerif = (flags & flagMathSerif) != 0

        var baseFont: CTFont
        if isMathSerif {
            let stixName: CFString = isItalic
                ? ("STIXTwoText-Italic" as CFString)
                : (isBold ? ("STIXTwoText-SemiBold" as CFString) : ("STIXTwoMath-Regular" as CFString))
            let candidate = CTFontCreateWithName(stixName, size, nil)
            let actualFamily = (CTFontCopyFamilyName(candidate) as String).lowercased()
            if actualFamily.contains("stix") {
                return candidate
            }
            baseFont = CTFontCreateWithName("TimesNewRomanPSMT" as CFString, size, nil)
        } else if isMono {
            baseFont = CTFontCreateUIFontForLanguage(.userFixedPitch, size, nil)
                ?? CTFontCreateWithName("Menlo-Regular" as CFString, size, nil)
        } else {
            baseFont = CTFontCreateUIFontForLanguage(.system, size, nil)
                ?? CTFontCreateWithName(".AppleSystemUIFont" as CFString, size, nil)
        }

        var traits: CTFontSymbolicTraits = []
        if isBold { traits.insert(.traitBold) }
        if isItalic { traits.insert(.traitItalic) }
        if !traits.isEmpty,
           let styled = CTFontCreateCopyWithSymbolicTraits(baseFont, size, nil, traits, traits) {
            baseFont = styled
        }
        return baseFont
    }

    @inline(__always)
    private static func applyDashIfNeeded(flags: UInt16, lineWidth: CGFloat, in ctx: CGContext) {
        if (flags & flagDashed) != 0 {
            let dash = max(3.0, lineWidth * 3.0)
            let gap = max(2.5, lineWidth * 2.2)
            ctx.setLineDash(phase: 0, lengths: [dash, gap])
        }
    }

    @inline(__always)
    private static func cgColor(rgba: UInt32, space: CGColorSpace) -> CGColor {
        let r = CGFloat((rgba >> 24) & 0xFF) / 255.0
        let g = CGFloat((rgba >> 16) & 0xFF) / 255.0
        let b = CGFloat((rgba >> 8) & 0xFF) / 255.0
        let a = CGFloat(rgba & 0xFF) / 255.0
        var comps: [CGFloat] = [r, g, b, a]
        return CGColor(colorSpace: space, components: &comps)
            ?? CGColor(gray: r, alpha: a)
    }
}
