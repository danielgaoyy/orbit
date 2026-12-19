import CoreGraphics
import Foundation

// MARK: - Unified Zero-Allocation W3C SVG 1.1 Path Compiler

/// Shared zero-allocation W3C SVG 1.1 `<path d="...">` compiler (`M/m`, `L/l`, `H/h`, `V/v`,
/// `C/c`, `S/s`, `Q/q`, `T/t`, `A/a` including compact arc flags, `Z/z`) shared across
/// `OrbitLucideIconRenderer`, `OrbitProviderIconRenderer`, and `OrbitAvatarRasterizer`.
///
/// Scans `String.UTF8View` in-place and parses IEEE-754 decimal numbers arithmetically without
/// allocating `[UInt8]` buffers, `[String]` token arrays, or per-coordinate `String` slices.
public enum OrbitSvgPathCompiler {
    private static let pow10Table: [Double] = [
        1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7,
        1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
        1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
    ]

    /// Compiles an SVG 1.1 `d` path attribute into an immutable `CGPath`.
    public static func compile(_ d: String) -> CGPath {
        let out = CGMutablePath()
        append(d, to: out)
        return out.copy() ?? out
    }

    /// Appends an SVG 1.1 `d` path attribute directly into an existing `CGMutablePath`.
    public static func append(_ d: String, to path: CGMutablePath) {
        var scanner = UTF8Scanner(d.utf8)
        var cmd: UInt8 = 0
        var cx: CGFloat = 0
        var cy: CGFloat = 0
        var sx: CGFloat = 0
        var sy: CGFloat = 0
        var hasCurrentPoint = !path.isEmpty
        var lastCubic: CGPoint?
        var lastQuad: CGPoint?

        func ensureCurrentPoint() {
            if !hasCurrentPoint {
                path.move(to: CGPoint(x: cx, y: cy))
                hasCurrentPoint = true
            }
        }

        while !scanner.isAtEnd {
            if let nextCmd = scanner.nextCommand() {
                cmd = nextCmd
                if cmd != 0x43 && cmd != 0x63 && cmd != 0x53 && cmd != 0x73 {
                    lastCubic = nil
                }
                if cmd != 0x51 && cmd != 0x71 && cmd != 0x54 && cmd != 0x74 {
                    lastQuad = nil
                }
                if cmd == 0x5A || cmd == 0x7A { // Z / z
                    if hasCurrentPoint {
                        path.closeSubpath()
                    }
                    cx = sx
                    cy = sy
                    continue
                }
            }

            switch cmd {
            case 0x4D: // M
                guard let x = scanner.nextNumber(), let y = scanner.nextNumber() else { return }
                path.move(to: CGPoint(x: x, y: y))
                hasCurrentPoint = true
                cx = x; cy = y; sx = x; sy = y
                lastCubic = nil; lastQuad = nil
                cmd = 0x4C // implicit L for subsequent coordinate pairs
            case 0x6D: // m
                guard let dx = scanner.nextNumber(), let dy = scanner.nextNumber() else { return }
                cx += dx; cy += dy; sx = cx; sy = cy
                path.move(to: CGPoint(x: cx, y: cy))
                hasCurrentPoint = true
                lastCubic = nil; lastQuad = nil
                cmd = 0x6C // implicit l for subsequent coordinate pairs
            case 0x4C: // L
                guard let x = scanner.nextNumber(), let y = scanner.nextNumber() else { return }
                ensureCurrentPoint()
                path.addLine(to: CGPoint(x: x, y: y))
                cx = x; cy = y
                lastCubic = nil; lastQuad = nil
            case 0x6C: // l
                guard let dx = scanner.nextNumber(), let dy = scanner.nextNumber() else { return }
                ensureCurrentPoint()
                cx += dx; cy += dy
                path.addLine(to: CGPoint(x: cx, y: cy))
                lastCubic = nil; lastQuad = nil
            case 0x48: // H
                guard let x = scanner.nextNumber() else { return }
                ensureCurrentPoint()
                cx = x
                path.addLine(to: CGPoint(x: cx, y: cy))
                lastCubic = nil; lastQuad = nil
            case 0x68: // h
                guard let dx = scanner.nextNumber() else { return }
                ensureCurrentPoint()
                cx += dx
                path.addLine(to: CGPoint(x: cx, y: cy))
                lastCubic = nil; lastQuad = nil
            case 0x56: // V
                guard let y = scanner.nextNumber() else { return }
                ensureCurrentPoint()
                cy = y
                path.addLine(to: CGPoint(x: cx, y: cy))
                lastCubic = nil; lastQuad = nil
            case 0x76: // v
                guard let dy = scanner.nextNumber() else { return }
                ensureCurrentPoint()
                cy += dy
                path.addLine(to: CGPoint(x: cx, y: cy))
                lastCubic = nil; lastQuad = nil
            case 0x43: // C
                guard let x1 = scanner.nextNumber(), let y1 = scanner.nextNumber(),
                      let x2 = scanner.nextNumber(), let y2 = scanner.nextNumber(),
                      let x = scanner.nextNumber(), let y = scanner.nextNumber() else { return }
                ensureCurrentPoint()
                let c1 = CGPoint(x: x1, y: y1)
                let c2 = CGPoint(x: x2, y: y2)
                path.addCurve(to: CGPoint(x: x, y: y), control1: c1, control2: c2)
                cx = x; cy = y
                lastCubic = c2; lastQuad = nil
            case 0x63: // c
                guard let dx1 = scanner.nextNumber(), let dy1 = scanner.nextNumber(),
                      let dx2 = scanner.nextNumber(), let dy2 = scanner.nextNumber(),
                      let dx = scanner.nextNumber(), let dy = scanner.nextNumber() else { return }
                ensureCurrentPoint()
                let c1 = CGPoint(x: cx + dx1, y: cy + dy1)
                let c2 = CGPoint(x: cx + dx2, y: cy + dy2)
                cx += dx; cy += dy
                path.addCurve(to: CGPoint(x: cx, y: cy), control1: c1, control2: c2)
                lastCubic = c2; lastQuad = nil
            case 0x53: // S
                guard let x2 = scanner.nextNumber(), let y2 = scanner.nextNumber(),
                      let x = scanner.nextNumber(), let y = scanner.nextNumber() else { return }
                ensureCurrentPoint()
                let c1 = lastCubic.map { CGPoint(x: 2 * cx - $0.x, y: 2 * cy - $0.y) } ?? CGPoint(x: cx, y: cy)
                let c2 = CGPoint(x: x2, y: y2)
                path.addCurve(to: CGPoint(x: x, y: y), control1: c1, control2: c2)
                cx = x; cy = y
                lastCubic = c2; lastQuad = nil
            case 0x73: // s
                guard let dx2 = scanner.nextNumber(), let dy2 = scanner.nextNumber(),
                      let dx = scanner.nextNumber(), let dy = scanner.nextNumber() else { return }
                ensureCurrentPoint()
                let c1 = lastCubic.map { CGPoint(x: 2 * cx - $0.x, y: 2 * cy - $0.y) } ?? CGPoint(x: cx, y: cy)
                let c2 = CGPoint(x: cx + dx2, y: cy + dy2)
                cx += dx; cy += dy
                path.addCurve(to: CGPoint(x: cx, y: cy), control1: c1, control2: c2)
                lastCubic = c2; lastQuad = nil
            case 0x51: // Q
                guard let x1 = scanner.nextNumber(), let y1 = scanner.nextNumber(),
                      let x = scanner.nextNumber(), let y = scanner.nextNumber() else { return }
                ensureCurrentPoint()
                let ctrl = CGPoint(x: x1, y: y1)
                path.addQuadCurve(to: CGPoint(x: x, y: y), control: ctrl)
                cx = x; cy = y
                lastQuad = ctrl; lastCubic = nil
            case 0x71: // q
                guard let dx1 = scanner.nextNumber(), let dy1 = scanner.nextNumber(),
                      let dx = scanner.nextNumber(), let dy = scanner.nextNumber() else { return }
                ensureCurrentPoint()
                let ctrl = CGPoint(x: cx + dx1, y: cy + dy1)
                cx += dx; cy += dy
                path.addQuadCurve(to: CGPoint(x: cx, y: cy), control: ctrl)
                lastQuad = ctrl; lastCubic = nil
            case 0x54: // T
                guard let x = scanner.nextNumber(), let y = scanner.nextNumber() else { return }
                ensureCurrentPoint()
                let ctrl = lastQuad.map { CGPoint(x: 2 * cx - $0.x, y: 2 * cy - $0.y) } ?? CGPoint(x: cx, y: cy)
                path.addQuadCurve(to: CGPoint(x: x, y: y), control: ctrl)
                cx = x; cy = y
                lastQuad = ctrl; lastCubic = nil
            case 0x74: // t
                guard let dx = scanner.nextNumber(), let dy = scanner.nextNumber() else { return }
                ensureCurrentPoint()
                let ctrl = lastQuad.map { CGPoint(x: 2 * cx - $0.x, y: 2 * cy - $0.y) } ?? CGPoint(x: cx, y: cy)
                cx += dx; cy += dy
                path.addQuadCurve(to: CGPoint(x: cx, y: cy), control: ctrl)
                lastQuad = ctrl; lastCubic = nil
            case 0x41, 0x61: // A / a
                guard let rx = scanner.nextNumber(), let ry = scanner.nextNumber(),
                      let xRot = scanner.nextNumber(),
                      let largeArc = scanner.nextFlag(), let sweep = scanner.nextFlag(),
                      let px = scanner.nextNumber(), let py = scanner.nextNumber() else { return }
                ensureCurrentPoint()
                let endX = (cmd == 0x61) ? (cx + px) : px
                let endY = (cmd == 0x61) ? (cy + py) : py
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

    // MARK: - Zero-Allocation UTF8View Scanner

    private struct UTF8Scanner {
        let utf8: String.UTF8View
        var index: String.UTF8View.Index
        let end: String.UTF8View.Index

        init(_ utf8: String.UTF8View) {
            self.utf8 = utf8
            self.index = utf8.startIndex
            self.end = utf8.endIndex
        }

        var isAtEnd: Bool {
            skipSeparatorsCopy().index == end
        }

        private func skipSeparatorsCopy() -> UTF8Scanner {
            var copy = self
            copy.skipSeparators()
            return copy
        }

        mutating func skipSeparators() {
            while index != end {
                let b = utf8[index]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x2C {
                    utf8.formIndex(after: &index)
                } else {
                    break
                }
            }
        }

        mutating func nextCommand() -> UInt8? {
            skipSeparators()
            guard index != end else { return nil }
            let b = utf8[index]
            if (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) {
                utf8.formIndex(after: &index)
                return b
            }
            return nil
        }

        /// W3C SVG 1.1 §8.3.9 arc flag: single `'0'` or `'1'` byte, even when concatenated
        /// directly before another flag or coordinate without whitespace (e.g. `A3 3 0 1012 5`).
        mutating func nextFlag() -> Bool? {
            skipSeparators()
            guard index != end else { return nil }
            let b = utf8[index]
            if b == 0x30 {
                utf8.formIndex(after: &index)
                return false
            }
            if b == 0x31 {
                utf8.formIndex(after: &index)
                return true
            }
            return nil
        }

        mutating func nextNumber() -> CGFloat? {
            skipSeparators()
            guard index != end else { return nil }
            let start = index

            var isNegative = false
            let first = utf8[index]
            if first == 0x2D { // '-'
                isNegative = true
                utf8.formIndex(after: &index)
            } else if first == 0x2B { // '+'
                utf8.formIndex(after: &index)
            }

            var mantissa: UInt64 = 0
            var sigDigits = 0
            var exp10 = 0
            var hasDigits = false

            while index != end {
                let b = utf8[index]
                guard b >= 0x30 && b <= 0x39 else { break }
                hasDigits = true
                let digit = UInt64(b - 0x30)
                if sigDigits < 18 {
                    mantissa = mantissa * 10 + digit
                    if mantissa > 0 {
                        sigDigits += 1
                    }
                } else {
                    exp10 += 1
                }
                utf8.formIndex(after: &index)
            }

            if index != end && utf8[index] == 0x2E { // '.'
                utf8.formIndex(after: &index)
                while index != end {
                    let b = utf8[index]
                    guard b >= 0x30 && b <= 0x39 else { break }
                    hasDigits = true
                    let digit = UInt64(b - 0x30)
                    if sigDigits < 18 {
                        mantissa = mantissa * 10 + digit
                        if mantissa > 0 {
                            sigDigits += 1
                        }
                        exp10 -= 1
                    }
                    utf8.formIndex(after: &index)
                }
            }

            guard hasDigits else {
                index = start
                return nil
            }

            if index != end {
                let eb = utf8[index]
                if eb == 0x65 || eb == 0x45 { // 'e' / 'E'
                    let expSaved = index
                    utf8.formIndex(after: &index)
                    var expNeg = false
                    if index != end {
                        let sb = utf8[index]
                        if sb == 0x2D {
                            expNeg = true
                            utf8.formIndex(after: &index)
                        } else if sb == 0x2B {
                            utf8.formIndex(after: &index)
                        }
                    }
                    var sciExp = 0
                    var hasExpDigits = false
                    while index != end {
                        let b = utf8[index]
                        guard b >= 0x30 && b <= 0x39 else { break }
                        hasExpDigits = true
                        if sciExp < 10_000 {
                            sciExp = sciExp * 10 + Int(b - 0x30)
                        }
                        utf8.formIndex(after: &index)
                    }
                    if hasExpDigits {
                        exp10 += expNeg ? -sciExp : sciExp
                    } else {
                        index = expSaved
                    }
                }
            }

            guard mantissa != 0 else {
                return 0
            }

            let magnitude: Double
            if exp10 == 0 {
                magnitude = Double(mantissa)
            } else if exp10 > 0 && exp10 < OrbitSvgPathCompiler.pow10Table.count {
                magnitude = Double(mantissa) * OrbitSvgPathCompiler.pow10Table[exp10]
            } else if exp10 < 0 && -exp10 < OrbitSvgPathCompiler.pow10Table.count {
                magnitude = Double(mantissa) / OrbitSvgPathCompiler.pow10Table[-exp10]
            } else {
                magnitude = Double(mantissa) * pow(10.0, Double(exp10))
            }
            return CGFloat(isNegative ? -magnitude : magnitude)
        }
    }

    // MARK: - W3C SVG 1.1 Appendix F.6.5/F.6.6 Endpoint-to-Center Elliptical Arc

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
