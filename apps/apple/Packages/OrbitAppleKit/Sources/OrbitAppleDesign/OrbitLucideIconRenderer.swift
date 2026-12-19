import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Curated Lucide Conversation Stage Glyphs (1:1 with Tauri Desktop)

/// Geometric `24×24` Lucide stroke glyphs aligned 1:1 with Orbit Desktop's conversation Stage
/// (`stage-tool-renderers.tsx`, `stage-step-group.tsx`, `stage-prompt-controls.tsx`,
/// `stage-approval-dock.tsx`, `plan-review-card.tsx`).
///
/// System chrome (toolbar, sidebar, window buttons, settings nav) continues to use native SF Symbols;
/// conversation workflow glyphs use this shared template renderer for razor-sharp `1.75px` precision
/// at 11.5–14pt across macOS and iOS.
public enum OrbitLucideGlyph: String, CaseIterable, Equatable, Hashable, Sendable {
    // Thinking & Step Trace Core
    case brain
    case terminal
    case fileText
    case filePlus2
    case filePenLine
    case search
    case fileSearch
    case globe
    case gitBranch
    case timer
    case messageSquareText
    case messageCircleQuestion
    case wrench
    case blocks
    case scrollText
    case triangleAlert

    // Status, Approvals & Turn Actions
    case shield
    case shieldCheck
    case shieldAlert
    case circleCheck
    case circleX
    case rotateCw
    case undo2
    case copy
    case check
    case arrowUpRight
    case send
    case play
    case maximize2
    case minimize2

    // Prompt Attachment Badges
    case fileImage
    case film
    case music
    case folder
    case fileDiff
    case gitCompareArrows
    case gitPullRequest
    case command
    case sparkles
    case squareTerminal
    case quote
    case crosshair
    case paperclip
}

// MARK: - SVG Primitive Spec & W3C Arc-Capable CoreGraphics Path Compiler

enum OrbitLucidePrimitive: Sendable {
    case path(String)
    case circle(cx: CGFloat, cy: CGFloat, r: CGFloat)
    case line(x1: CGFloat, y1: CGFloat, x2: CGFloat, y2: CGFloat)
    case rect(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat, rx: CGFloat, ry: CGFloat)
}

/// Complete W3C SVG 1.1 path compiler (`M/L/H/V/C/S/Q/T/A/Z` + relative + compact arc flags)
/// converting official Lucide `24×24` SVG primitives into cached immutable `CGPath`s.
enum OrbitLucideSvgCompiler {
    static func compile(_ primitives: [OrbitLucidePrimitive]) -> CGPath {
        let out = CGMutablePath()
        for primitive in primitives {
            switch primitive {
            case let .path(d):
                appendSvgPath(d, to: out)
            case let .circle(cx, cy, r):
                out.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
            case let .line(x1, y1, x2, y2):
                out.move(to: CGPoint(x: x1, y: y1))
                out.addLine(to: CGPoint(x: x2, y: y2))
            case let .rect(x, y, width, height, rx, ry):
                let r = CGRect(x: x, y: y, width: width, height: height)
                let crx = min(max(rx, 0), width * 0.5)
                let cry = min(max(ry > 0 ? ry : rx, 0), height * 0.5)
                if crx > 0 || cry > 0 {
                    out.addRoundedRect(in: r, cornerWidth: crx, cornerHeight: cry)
                } else {
                    out.addRect(r)
                }
            }
        }
        return out.copy() ?? out
    }

    private struct Scanner {
        let bytes: [UInt8]
        var index: Int = 0

        init(_ s: String) {
            self.bytes = Array(s.utf8)
        }

        var isAtEnd: Bool { index >= bytes.count }

        mutating func skipSeparators() {
            while index < bytes.count {
                let b = bytes[index]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x2C {
                    index += 1
                } else {
                    break
                }
            }
        }

        mutating func nextCommand() -> UInt8? {
            skipSeparators()
            guard index < bytes.count else { return nil }
            let b = bytes[index]
            if (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) {
                index += 1
                return b
            }
            return nil
        }

        /// W3C SVG 1.1 §8.3.9 arc flag: single `'0'` or `'1'` character, even when immediately
        /// followed by another flag or coordinate without whitespace (e.g. `A3 3 0 1012 5`).
        mutating func nextFlag() -> Bool? {
            skipSeparators()
            guard index < bytes.count else { return nil }
            let b = bytes[index]
            if b == 0x30 {
                index += 1
                return false
            }
            if b == 0x31 {
                index += 1
                return true
            }
            return nil
        }

        mutating func nextNumber() -> CGFloat? {
            skipSeparators()
            guard index < bytes.count else { return nil }
            let start = index
            if bytes[index] == 0x2B || bytes[index] == 0x2D {
                index += 1
            }
            var hasDigits = false
            while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 {
                hasDigits = true
                index += 1
            }
            if index < bytes.count, bytes[index] == 0x2E {
                index += 1
                while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 {
                    hasDigits = true
                    index += 1
                }
            }
            guard hasDigits else {
                index = start
                return nil
            }
            if index < bytes.count, bytes[index] == 0x65 || bytes[index] == 0x45 {
                let expStart = index
                index += 1
                if index < bytes.count, bytes[index] == 0x2B || bytes[index] == 0x2D {
                    index += 1
                }
                var hasExpDigits = false
                while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 {
                    hasExpDigits = true
                    index += 1
                }
                if !hasExpDigits {
                    index = expStart
                }
            }
            let slice = String(decoding: bytes[start..<index], as: UTF8.self)
            guard let val = Double(slice) else {
                index = start
                return nil
            }
            return CGFloat(val)
        }
    }

    private static func appendSvgPath(_ d: String, to path: CGMutablePath) {
        var sc = Scanner(d)
        var cmd: UInt8 = 0x4D // 'M'
        var cx: CGFloat = 0
        var cy: CGFloat = 0
        var sx: CGFloat = 0
        var sy: CGFloat = 0
        var lastCubic: CGPoint?
        var lastQuad: CGPoint?

        while !sc.isAtEnd {
            if let nextCmd = sc.nextCommand() {
                cmd = nextCmd
                if cmd != 0x43 && cmd != 0x63 && cmd != 0x53 && cmd != 0x73 {
                    lastCubic = nil
                }
                if cmd != 0x51 && cmd != 0x71 && cmd != 0x54 && cmd != 0x74 {
                    lastQuad = nil
                }
                if cmd == 0x5A || cmd == 0x7A { // Z / z
                    path.closeSubpath()
                    cx = sx
                    cy = sy
                    continue
                }
            }

            switch cmd {
            case 0x4D: // M
                guard let x = sc.nextNumber(), let y = sc.nextNumber() else { return }
                path.move(to: CGPoint(x: x, y: y))
                cx = x; cy = y; sx = x; sy = y
                lastCubic = nil; lastQuad = nil
                cmd = 0x4C // subsequent pairs are implicit L
            case 0x6D: // m
                guard let dx = sc.nextNumber(), let dy = sc.nextNumber() else { return }
                cx += dx; cy += dy; sx = cx; sy = cy
                path.move(to: CGPoint(x: cx, y: cy))
                lastCubic = nil; lastQuad = nil
                cmd = 0x6C // subsequent pairs are implicit l
            case 0x4C: // L
                guard let x = sc.nextNumber(), let y = sc.nextNumber() else { return }
                path.addLine(to: CGPoint(x: x, y: y))
                cx = x; cy = y
                lastCubic = nil; lastQuad = nil
            case 0x6C: // l
                guard let dx = sc.nextNumber(), let dy = sc.nextNumber() else { return }
                cx += dx; cy += dy
                path.addLine(to: CGPoint(x: cx, y: cy))
                lastCubic = nil; lastQuad = nil
            case 0x48: // H
                guard let x = sc.nextNumber() else { return }
                cx = x
                path.addLine(to: CGPoint(x: cx, y: cy))
                lastCubic = nil; lastQuad = nil
            case 0x68: // h
                guard let dx = sc.nextNumber() else { return }
                cx += dx
                path.addLine(to: CGPoint(x: cx, y: cy))
                lastCubic = nil; lastQuad = nil
            case 0x56: // V
                guard let y = sc.nextNumber() else { return }
                cy = y
                path.addLine(to: CGPoint(x: cx, y: cy))
                lastCubic = nil; lastQuad = nil
            case 0x76: // v
                guard let dy = sc.nextNumber() else { return }
                cy += dy
                path.addLine(to: CGPoint(x: cx, y: cy))
                lastCubic = nil; lastQuad = nil
            case 0x43: // C
                guard let x1 = sc.nextNumber(), let y1 = sc.nextNumber(),
                      let x2 = sc.nextNumber(), let y2 = sc.nextNumber(),
                      let x = sc.nextNumber(), let y = sc.nextNumber() else { return }
                let c1 = CGPoint(x: x1, y: y1)
                let c2 = CGPoint(x: x2, y: y2)
                path.addCurve(to: CGPoint(x: x, y: y), control1: c1, control2: c2)
                cx = x; cy = y
                lastCubic = c2; lastQuad = nil
            case 0x63: // c
                guard let dx1 = sc.nextNumber(), let dy1 = sc.nextNumber(),
                      let dx2 = sc.nextNumber(), let dy2 = sc.nextNumber(),
                      let dx = sc.nextNumber(), let dy = sc.nextNumber() else { return }
                let c1 = CGPoint(x: cx + dx1, y: cy + dy1)
                let c2 = CGPoint(x: cx + dx2, y: cy + dy2)
                cx += dx; cy += dy
                path.addCurve(to: CGPoint(x: cx, y: cy), control1: c1, control2: c2)
                lastCubic = c2; lastQuad = nil
            case 0x53: // S
                guard let x2 = sc.nextNumber(), let y2 = sc.nextNumber(),
                      let x = sc.nextNumber(), let y = sc.nextNumber() else { return }
                let c1 = lastCubic.map { CGPoint(x: 2 * cx - $0.x, y: 2 * cy - $0.y) } ?? CGPoint(x: cx, y: cy)
                let c2 = CGPoint(x: x2, y: y2)
                path.addCurve(to: CGPoint(x: x, y: y), control1: c1, control2: c2)
                cx = x; cy = y
                lastCubic = c2; lastQuad = nil
            case 0x73: // s
                guard let dx2 = sc.nextNumber(), let dy2 = sc.nextNumber(),
                      let dx = sc.nextNumber(), let dy = sc.nextNumber() else { return }
                let c1 = lastCubic.map { CGPoint(x: 2 * cx - $0.x, y: 2 * cy - $0.y) } ?? CGPoint(x: cx, y: cy)
                let c2 = CGPoint(x: cx + dx2, y: cy + dy2)
                cx += dx; cy += dy
                path.addCurve(to: CGPoint(x: cx, y: cy), control1: c1, control2: c2)
                lastCubic = c2; lastQuad = nil
            case 0x51: // Q
                guard let x1 = sc.nextNumber(), let y1 = sc.nextNumber(),
                      let x = sc.nextNumber(), let y = sc.nextNumber() else { return }
                let ctrl = CGPoint(x: x1, y: y1)
                path.addQuadCurve(to: CGPoint(x: x, y: y), control: ctrl)
                cx = x; cy = y
                lastQuad = ctrl; lastCubic = nil
            case 0x71: // q
                guard let dx1 = sc.nextNumber(), let dy1 = sc.nextNumber(),
                      let dx = sc.nextNumber(), let dy = sc.nextNumber() else { return }
                let ctrl = CGPoint(x: cx + dx1, y: cy + dy1)
                cx += dx; cy += dy
                path.addQuadCurve(to: CGPoint(x: cx, y: cy), control: ctrl)
                lastQuad = ctrl; lastCubic = nil
            case 0x54: // T
                guard let x = sc.nextNumber(), let y = sc.nextNumber() else { return }
                let ctrl = lastQuad.map { CGPoint(x: 2 * cx - $0.x, y: 2 * cy - $0.y) } ?? CGPoint(x: cx, y: cy)
                path.addQuadCurve(to: CGPoint(x: x, y: y), control: ctrl)
                cx = x; cy = y
                lastQuad = ctrl; lastCubic = nil
            case 0x74: // t
                guard let dx = sc.nextNumber(), let dy = sc.nextNumber() else { return }
                let ctrl = lastQuad.map { CGPoint(x: 2 * cx - $0.x, y: 2 * cy - $0.y) } ?? CGPoint(x: cx, y: cy)
                cx += dx; cy += dy
                path.addQuadCurve(to: CGPoint(x: cx, y: cy), control: ctrl)
                lastQuad = ctrl; lastCubic = nil
            case 0x41, 0x61: // A / a
                guard let rx = sc.nextNumber(), let ry = sc.nextNumber(),
                      let xRot = sc.nextNumber(),
                      let largeArc = sc.nextFlag(), let sweep = sc.nextFlag(),
                      let px = sc.nextNumber(), let py = sc.nextNumber() else { return }
                let endX = cmd == 0x61 ? cx + px : px
                let endY = cmd == 0x61 ? cy + py : py
                appendEllipticalArc(
                    to: path,
                    from: CGPoint(x: cx, y: cy),
                    to: CGPoint(x: endX, y: endY),
                    rx: rx,
                    ry: ry,
                    xAxisRotationDegrees: xRot,
                    largeArc: largeArc,
                    sweep: sweep
                )
                cx = endX; cy = endY
                lastCubic = nil; lastQuad = nil
            default:
                return
            }
        }
    }

    /// W3C SVG 1.1 Appendix F.6.5/F.6.6 endpoint-to-center elliptical arc conversion into cubic Béziers.
    private static func appendEllipticalArc(
        to path: CGMutablePath,
        from p1: CGPoint,
        to p2: CGPoint,
        rx rawRx: CGFloat,
        ry rawRy: CGFloat,
        xAxisRotationDegrees: CGFloat,
        largeArc: Bool,
        sweep: Bool
    ) {
        if abs(p1.x - p2.x) < 1e-6 && abs(p1.y - p2.y) < 1e-6 {
            return
        }
        var rx = abs(Double(rawRx))
        var ry = abs(Double(rawRy))
        if rx < 1e-6 || ry < 1e-6 {
            path.addLine(to: p2)
            return
        }

        let phi = Double(xAxisRotationDegrees) * .pi / 180.0
        let cosPhi = cos(phi)
        let sinPhi = sin(phi)

        let dx2 = Double(p1.x - p2.x) * 0.5
        let dy2 = Double(p1.y - p2.y) * 0.5
        let x1p = cosPhi * dx2 + sinPhi * dy2
        let y1p = -sinPhi * dx2 + cosPhi * dy2

        // F.6.6.3 Ensure radii are large enough.
        let lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
        if lambda > 1.0 {
            let root = sqrt(lambda)
            rx *= root
            ry *= root
        }

        let rx2 = rx * rx
        let ry2 = ry * ry
        let x1p2 = x1p * x1p
        let y1p2 = y1p * y1p
        let num = max(0.0, rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2)
        let den = rx2 * y1p2 + ry2 * x1p2
        let coef = (largeArc == sweep ? -1.0 : 1.0) * (den > 1e-12 ? sqrt(num / den) : 0.0)
        let cxp = coef * (rx * y1p / ry)
        let cyp = coef * -(ry * x1p / rx)

        let cx = cosPhi * cxp - sinPhi * cyp + Double(p1.x + p2.x) * 0.5
        let cy = sinPhi * cxp + cosPhi * cyp + Double(p1.y + p2.y) * 0.5

        func vectorAngle(ux: Double, uy: Double, vx: Double, vy: Double) -> Double {
            let dot = ux * vx + uy * vy
            let mag = sqrt((ux * ux + uy * uy) * (vx * vx + vy * vy))
            guard mag > 1e-12 else { return 0 }
            let clamped = min(1.0, max(-1.0, dot / mag))
            let sign = (ux * vy - uy * vx) < 0 ? -1.0 : 1.0
            return sign * acos(clamped)
        }

        let ux = (x1p - cxp) / rx
        let uy = (y1p - cyp) / ry
        let vx = (-x1p - cxp) / rx
        let vy = (-y1p - cyp) / ry

        let theta1 = vectorAngle(ux: 1, uy: 0, vx: ux, vy: uy)
        var deltaTheta = vectorAngle(ux: ux, uy: uy, vx: vx, vy: vy)
        if !sweep && deltaTheta > 0 {
            deltaTheta -= 2.0 * .pi
        } else if sweep && deltaTheta < 0 {
            deltaTheta += 2.0 * .pi
        }

        let segmentCount = max(1, Int(ceil(abs(deltaTheta) / (.pi * 0.5))))
        let step = deltaTheta / Double(segmentCount)
        let alpha = (4.0 / 3.0) * tan(step * 0.25)

        func mapPoint(_ ex: Double, _ ey: Double) -> CGPoint {
            let x = cosPhi * (rx * ex) - sinPhi * (ry * ey) + cx
            let y = sinPhi * (rx * ex) + cosPhi * (ry * ey) + cy
            return CGPoint(x: x, y: y)
        }

        var angle = theta1
        for _ in 0..<segmentCount {
            let nextAngle = angle + step
            let cos1 = cos(angle), sin1 = sin(angle)
            let cos2 = cos(nextAngle), sin2 = sin(nextAngle)

            let c1 = mapPoint(cos1 - alpha * sin1, sin1 + alpha * cos1)
            let c2 = mapPoint(cos2 + alpha * sin2, sin2 - alpha * cos2)
            let end = mapPoint(cos2, sin2)
            path.addCurve(to: end, control1: c1, control2: c2)
            angle = nextAngle
        }
    }
}

// MARK: - Pure CoreGraphics Lucide Template Renderer & Cache

/// Shared Retina template `CGImage` renderer & `NSCache` for Orbit's Lucide conversation glyphs.
/// Renders opaque black strokes onto transparent bitmaps so SwiftUI `.renderingMode(.template)`
/// automatically tints to any light/dark/hover/semantic `.foregroundStyle` with zero cache churn.
public final class OrbitLucideIconRenderer: @unchecked Sendable {
    public static let shared = OrbitLucideIconRenderer()

    private let pathLock = NSLock()
    private var compiledPaths: [OrbitLucideGlyph: CGPath] = [:]
    private let imageCache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    private init() {}

    public func cgPath(for glyph: OrbitLucideGlyph) -> CGPath {
        pathLock.lock()
        defer { pathLock.unlock() }
        if let cached = compiledPaths[glyph] {
            return cached
        }
        let path = OrbitLucideSvgCompiler.compile(Self.primitives(for: glyph))
        compiledPaths[glyph] = path
        return path
    }

    public func cgImage(
        for glyph: OrbitLucideGlyph,
        size: CGFloat = 13,
        displayScale: CGFloat = 2.0,
        strokeWidth: CGFloat = 1.75
    ) -> CGImage? {
        let safeSize = max(size, 1.0)
        let safeScale = max(displayScale, 1.0)
        let safeStroke = max(strokeWidth, 0.5)
        let pixelSize = max(1, Int((safeSize * safeScale).rounded()))
        let strokeBucket = Int((safeStroke * 100.0).rounded())
        let key = "\(glyph.rawValue):\(pixelSize):\(strokeBucket)" as NSString

        if let cached = imageCache.object(forKey: key) {
            return cached
        }

        let colorSpace = OrbitCGColor.sRGBSpace
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let cg = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: pixelSize * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        // Flip to top-down 24×24 Lucide viewBox coordinates.
        cg.translateBy(x: 0, y: CGFloat(pixelSize))
        cg.scaleBy(x: 1, y: -1)
        let scale = CGFloat(pixelSize) / 24.0
        cg.scaleBy(x: scale, y: scale)

        cg.setAllowsAntialiasing(true)
        cg.setShouldAntialias(true)
        cg.setStrokeColor(OrbitCGColor.fromHex("#000000"))
        cg.setLineWidth(safeStroke)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)
        cg.addPath(cgPath(for: glyph))
        cg.strokePath()

        guard let rendered = cg.makeImage() else { return nil }
        imageCache.setObject(rendered, forKey: key, cost: pixelSize * pixelSize * 4)
        return rendered
    }

    // Official Lucide v1.75.0 `24×24` stroke geometry verbatim from `apps/desktop/node_modules/lucide-react`.
    private static func primitives(for glyph: OrbitLucideGlyph) -> [OrbitLucidePrimitive] {
        switch glyph {
        case .brain:
            return [
                .path("M12 18V5"),
                .path("M15 13a4.17 4.17 0 01-3-4 4.17 4.17 0 01-3 4"),
                .path("M17.707 6.294A3 3 0 1012 5a3 3 0 10-5.707 1.294"),
                .path("M17.996 5.125a4 4 0 012.526 5.77"),
                .path("M18 18a4 4 0 002-7.465"),
                .path("M19.967 17.482a4 4 0 11-7.967.517 4 4 0 11-7.967-.517"),
                .path("M6 18a4 4 0 01-2-7.465"),
                .path("M6.004 5.125a4 4 0 00-2.526 5.77"),
            ]
        case .terminal:
            return [
                .path("M12 19h8"),
                .path("m4 17 6-6-6-6"),
            ]
        case .fileText:
            return [
                .path("M6 22a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h8a2.4 2.4 0 0 1 1.704.706l3.588 3.588A2.4 2.4 0 0 1 20 8v12a2 2 0 0 1-2 2z"),
                .path("M14 2v5a1 1 0 0 0 1 1h5"),
                .path("M10 9H8"),
                .path("M16 13H8"),
                .path("M16 17H8"),
            ]
        case .filePlus2:
            return [
                .path("M11.35 22H6a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h8a2.4 2.4 0 0 1 1.706.706l3.588 3.588A2.4 2.4 0 0 1 20 8v5.35"),
                .path("M14 2v5a1 1 0 0 0 1 1h5"),
                .path("M14 19h6"),
                .path("M17 16v6"),
            ]
        case .filePenLine:
            return [
                .path("M14.364 13.634a2 2 0 0 0-.506.854l-.837 2.87a.5.5 0 0 0 .62.62l2.87-.837a2 2 0 0 0 .854-.506l4.013-4.009a1 1 0 0 0-3.004-3.004z"),
                .path("M14.487 7.858A1 1 0 0 1 14 7V2"),
                .path("M20 19.645V20a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h8a2.4 2.4 0 0 1 1.704.706l2.516 2.516"),
                .path("M8 18h1"),
            ]
        case .search:
            return [
                .path("m21 21-4.34-4.34"),
                .circle(cx: 11, cy: 11, r: 8),
            ]
        case .fileSearch:
            return [
                .path("M6 22a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h8a2.4 2.4 0 0 1 1.704.706l3.588 3.588A2.4 2.4 0 0 1 20 8v12a2 2 0 0 1-2 2z"),
                .path("M14 2v5a1 1 0 0 0 1 1h5"),
                .circle(cx: 11.5, cy: 14.5, r: 2.5),
                .path("M13.3 16.3 15 18"),
            ]
        case .globe:
            return [
                .circle(cx: 12, cy: 12, r: 10),
                .path("M12 2a14.5 14.5 0 0 0 0 20 14.5 14.5 0 0 0 0-20"),
                .path("M2 12h20"),
            ]
        case .gitBranch:
            return [
                .path("M15 6a9 9 0 0 0-9 9V3"),
                .circle(cx: 18, cy: 6, r: 3),
                .circle(cx: 6, cy: 18, r: 3),
            ]
        case .timer:
            return [
                .line(x1: 10, y1: 2, x2: 14, y2: 2),
                .line(x1: 12, y1: 14, x2: 15, y2: 11),
                .circle(cx: 12, cy: 14, r: 8),
            ]
        case .messageSquareText:
            return [
                .path("M22 17a2 2 0 0 1-2 2H6.828a2 2 0 0 0-1.414.586l-2.202 2.202A.71.71 0 0 1 2 21.286V5a2 2 0 0 1 2-2h16a2 2 0 0 1 2 2z"),
                .path("M7 11h10"),
                .path("M7 15h6"),
                .path("M7 7h8"),
            ]
        case .messageCircleQuestion:
            return [
                .path("M2.992 16.342a2 2 0 0 1 .094 1.167l-1.065 3.29a1 1 0 0 0 1.236 1.168l3.413-.998a2 2 0 0 1 1.099.092 10 10 0 1 0-4.777-4.719"),
                .path("M9 9.5a3 2.5 0 016 0c0 2-2 2-3 3.5"),
                .path("M12 17h.01"),
            ]
        case .wrench:
            return [
                .path("M14.7 6.3a1 1 0 0 0 0 1.4l1.6 1.6a1 1 0 0 0 1.4 0l3.106-3.105c.32-.322.863-.22.983.218a6 6 0 0 1-8.259 7.057l-7.91 7.91a1 1 0 0 1-2.999-3l7.91-7.91a6 6 0 0 1 7.057-8.259c.438.12.54.662.219.984z"),
            ]
        case .blocks:
            return [
                .path("M10 22V7a1 1 0 0 0-1-1H4a2 2 0 0 0-2 2v12a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-5a1 1 0 0 0-1-1H2"),
                .rect(x: 14, y: 2, width: 8, height: 8, rx: 1, ry: 1),
            ]
        case .scrollText:
            return [
                .path("M15 12h-5"),
                .path("M15 8h-5"),
                .path("M19 17V5a2 2 0 0 0-2-2H4"),
                .path("M8 21h12a2 2 0 0 0 2-2v-1a1 1 0 0 0-1-1H11a1 1 0 0 0-1 1v1a2 2 0 1 1-4 0V5a2 2 0 1 0-4 0v2a1 1 0 0 0 1 1h3"),
            ]
        case .triangleAlert:
            return [
                .path("m21.73 18-8-14a2 2 0 0 0-3.48 0l-8 14A2 2 0 0 0 4 21h16a2 2 0 0 0 1.73-3"),
                .path("M12 9v4"),
                .path("M12 17h.01"),
            ]
        case .shield:
            return [
                .path("M20 13c0 5-3.5 7.5-7.66 8.95a1 1 0 0 1-.67-.01C7.5 20.5 4 18 4 13V6a1 1 0 0 1 1-1c2 0 4.5-1.2 6.24-2.72a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1z"),
            ]
        case .shieldCheck:
            return [
                .path("M20 13c0 5-3.5 7.5-7.66 8.95a1 1 0 0 1-.67-.01C7.5 20.5 4 18 4 13V6a1 1 0 0 1 1-1c2 0 4.5-1.2 6.24-2.72a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1z"),
                .path("m9 12 2 2 4-4"),
            ]
        case .shieldAlert:
            return [
                .path("M20 13c0 5-3.5 7.5-7.66 8.95a1 1 0 0 1-.67-.01C7.5 20.5 4 18 4 13V6a1 1 0 0 1 1-1c2 0 4.5-1.2 6.24-2.72a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1z"),
                .path("M12 8v4"),
                .path("M12 16h.01"),
            ]
        case .circleCheck:
            return [
                .circle(cx: 12, cy: 12, r: 10),
                .path("m16 9-5.5 5.5L8 12"),
            ]
        case .circleX:
            return [
                .circle(cx: 12, cy: 12, r: 10),
                .path("m15 9-6 6"),
                .path("m9 9 6 6"),
            ]
        case .rotateCw:
            return [
                .path("M21 12a9 9 0 1 1-9-9c2.52 0 4.93 1 6.74 2.74L21 8"),
                .path("M21 3v5h-5"),
            ]
        case .undo2:
            return [
                .path("M9 14 4 9l5-5"),
                .path("M4 9h10.5a5.5 5.5 0 0 1 5.5 5.5a5.5 5.5 0 0 1-5.5 5.5H11"),
            ]
        case .copy:
            return [
                .rect(x: 8, y: 8, width: 14, height: 14, rx: 2, ry: 2),
                .path("M4 16c-1.1 0-2-.9-2-2V4c0-1.1.9-2 2-2h10c1.1 0 2 .9 2 2"),
            ]
        case .check:
            return [
                .path("M20 6 9 17l-5-5"),
            ]
        case .arrowUpRight:
            return [
                .path("M7 7h10v10"),
                .path("M7 17 17 7"),
            ]
        case .send:
            return [
                .path("M14.536 21.686a.5.5 0 0 0 .937-.024l6.5-19a.496.496 0 0 0-.635-.635l-19 6.5a.5.5 0 0 0-.024.937l7.93 3.18a2 2 0 0 1 1.112 1.11z"),
                .path("m21.854 2.147-10.94 10.939"),
            ]
        case .play:
            return [
                .path("M5 5a2 2 0 0 1 3.008-1.728l11.997 6.998a2 2 0 0 1 .003 3.458l-12 7A2 2 0 0 1 5 19z"),
            ]
        case .maximize2:
            return [
                .path("M15 3h6v6"),
                .path("m21 3-7 7"),
                .path("m3 21 7-7"),
                .path("M9 21H3v-6"),
            ]
        case .minimize2:
            return [
                .path("m14 10 7-7"),
                .path("M20 10h-6V4"),
                .path("m3 21 7-7"),
                .path("M4 14h6v6"),
            ]
        case .fileImage:
            return [
                .path("M6 22a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h8a2.4 2.4 0 0 1 1.704.706l3.588 3.588A2.4 2.4 0 0 1 20 8v12a2 2 0 0 1-2 2z"),
                .path("M14 2v5a1 1 0 0 0 1 1h5"),
                .circle(cx: 10, cy: 12, r: 2),
                .path("m20 17-1.296-1.296a2.41 2.41 0 0 0-3.408 0L9 22"),
            ]
        case .film:
            return [
                .rect(x: 3, y: 3, width: 18, height: 18, rx: 2, ry: 2),
                .path("M7 3v18"),
                .path("M3 7.5h4"),
                .path("M3 12h18"),
                .path("M3 16.5h4"),
                .path("M17 3v18"),
                .path("M17 7.5h4"),
                .path("M17 16.5h4"),
            ]
        case .music:
            return [
                .path("M21 16V3a1 1 0 0 0-1.28-.96l-10 2.917a1 1 0 0 0-.72.96V19"),
                .circle(cx: 18, cy: 16, r: 3),
                .circle(cx: 6, cy: 19, r: 3),
            ]
        case .folder:
            return [
                .path("M20 20a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-7.9a2 2 0 0 1-1.69-.9L9.6 3.9A2 2 0 0 0 7.93 3H4a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2Z"),
            ]
        case .fileDiff:
            return [
                .path("M6 22a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h8a2.4 2.4 0 0 1 1.704.706l3.588 3.588A2.4 2.4 0 0 1 20 8v12a2 2 0 0 1-2 2z"),
                .path("M9 10h6"),
                .path("M12 13V7"),
                .path("M9 17h6"),
            ]
        case .gitCompareArrows:
            return [
                .circle(cx: 5, cy: 6, r: 3),
                .path("M12 6h5a2 2 0 0 1 2 2v7"),
                .path("m15 9-3-3 3-3"),
                .circle(cx: 19, cy: 18, r: 3),
                .path("M12 18H7a2 2 0 0 1-2-2V9"),
                .path("m9 15 3 3-3 3"),
            ]
        case .gitPullRequest:
            return [
                .circle(cx: 18, cy: 18, r: 3),
                .circle(cx: 6, cy: 6, r: 3),
                .path("M13 6h3a2 2 0 0 1 2 2v7"),
                .line(x1: 6, y1: 9, x2: 6, y2: 21),
            ]
        case .command:
            return [
                .path("M15 6v12a3 3 0 1 0 3-3H6a3 3 0 1 0 3 3V6a3 3 0 1 0-3 3h12a3 3 0 1 0-3-3"),
            ]
        case .sparkles:
            return [
                .path("M11.017 2.814a1 1 0 0 1 1.966 0l1.051 5.558a2 2 0 0 0 1.594 1.594l5.558 1.051a1 1 0 0 1 0 1.966l-5.558 1.051a2 2 0 0 0-1.594 1.594l-1.051 5.558a1 1 0 0 1-1.966 0l-1.051-5.558a2 2 0 0 0-1.594-1.594l-5.558-1.051a1 1 0 0 1 0-1.966l5.558-1.051a2 2 0 0 0 1.594-1.594z"),
                .path("M20 2v4"),
                .path("M22 4h-4"),
                .circle(cx: 4, cy: 20, r: 2),
            ]
        case .squareTerminal:
            return [
                .path("m7 11 2-2-2-2"),
                .path("M11 13h4"),
                .rect(x: 3, y: 3, width: 18, height: 18, rx: 2, ry: 2),
            ]
        case .quote:
            return [
                .path("M16 3a2 2 0 0 0-2 2v6a2 2 0 0 0 2 2 1 1 0 0 1 1 1v1a2 2 0 0 1-2 2 1 1 0 0 0-1 1v2a1 1 0 0 0 1 1 6 6 0 0 0 6-6V5a2 2 0 0 0-2-2z"),
                .path("M5 3a2 2 0 0 0-2 2v6a2 2 0 0 0 2 2 1 1 0 0 1 1 1v1a2 2 0 0 1-2 2 1 1 0 0 0-1 1v2a1 1 0 0 0 1 1 6 6 0 0 0 6-6V5a2 2 0 0 0-2-2z"),
            ]
        case .crosshair:
            return [
                .circle(cx: 12, cy: 12, r: 10),
                .line(x1: 22, y1: 12, x2: 18, y2: 12),
                .line(x1: 6, y1: 12, x2: 2, y2: 12),
                .line(x1: 12, y1: 6, x2: 12, y2: 2),
                .line(x1: 12, y1: 22, x2: 12, y2: 18),
            ]
        case .paperclip:
            return [
                .path("m16 6-8.414 8.586a2 2 0 0 0 2.829 2.829l8.414-8.586a4 4 0 1 0-5.657-5.657l-8.379 8.551a6 6 0 1 0 8.485 8.485l8.379-8.551"),
            ]
        }
    }
}

/// SwiftUI view rendering a cached Retina Lucide template icon that inherits `.foregroundStyle`.
public struct OrbitLucideIcon: View, Equatable {
    public let glyph: OrbitLucideGlyph
    public var size: CGFloat
    public var strokeWidth: CGFloat

    @Environment(\.displayScale) private var displayScale

    public init(
        _ glyph: OrbitLucideGlyph,
        size: CGFloat = 13,
        strokeWidth: CGFloat = 1.75
    ) {
        self.glyph = glyph
        self.size = size
        self.strokeWidth = strokeWidth
    }

    public static func == (lhs: OrbitLucideIcon, rhs: OrbitLucideIcon) -> Bool {
        lhs.glyph == rhs.glyph && lhs.size == rhs.size && lhs.strokeWidth == rhs.strokeWidth
    }

    public var body: some View {
        let safeScale = max(displayScale, 1.0)
        if let cg = OrbitLucideIconRenderer.shared.cgImage(
            for: glyph,
            size: size,
            displayScale: safeScale,
            strokeWidth: strokeWidth
        ) {
            Image(decorative: cg, scale: safeScale)
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
        } else {
            Color.clear.frame(width: size, height: size)
        }
    }
}
