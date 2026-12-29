import CoreGraphics
import Foundation
import OrbitAppleDesign
import OrbitAppleLogic
import OrbitEngineCFFI
import os
#if canImport(AppKit) && !canImport(UIKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Swift 6 Direct C-ABI Bridge for `orbit-ffi-c` (Scoped-Borrow Transit, Zero `@unchecked Sendable` Page Leaks)

public struct OrbitDirectSyntaxSpan: Equatable, Sendable {
    public let utf8Start: Int
    public let utf8End: Int
    public let utf16Start: Int
    public let utf16End: Int
    public let tokenKind: UInt16
    public let flags: UInt16

    public var isBold: Bool { (flags & 0x01) != 0 }
    public var isItalic: Bool { (flags & 0x02) != 0 }
}

public struct OrbitDirectMarkdownSpan: Equatable, Sendable {
    public let utf8Start: Int
    public let utf8End: Int
    public let utf16Start: Int
    public let utf16End: Int
    public let kind: UInt16
    public let levelOrFlags: UInt16
    public let auxUtf8Start: Int
    public let auxUtf8End: Int
}

public enum OrbitDirectSyntaxLanguage: UInt16, Sendable {
    case plainText = 0
    case rust = 1
    case swift = 2
    case typeScript = 3
    case javaScript = 4
    case python = 5
    case go = 6
    case c = 7
    case cpp = 8
    case kotlin = 9
    case json = 10
    case toml = 11
    case yaml = 12
    case bash = 13
    case sql = 14
    case html = 15
    case css = 16
    case markdown = 17
    case diff = 18

    public static func detect(identifier: String, filePath: String = "") -> OrbitDirectSyntaxLanguage {
        let raw = identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ext = (filePath as NSString).pathExtension.lowercased()
        switch raw.isEmpty ? ext : raw {
        case "rs", "rust": return .rust
        case "swift": return .swift
        case "ts", "tsx", "typescript", "ets": return .typeScript
        case "js", "jsx", "mjs", "cjs", "javascript": return .javaScript
        case "py", "python": return .python
        case "go", "golang": return .go
        case "c", "h": return .c
        case "cc", "cpp", "cxx", "hpp", "c++", "mm": return .cpp
        case "kt", "kts", "kotlin", "java": return .kotlin
        case "json", "json5", "jsonl": return .json
        case "toml": return .toml
        case "yml", "yaml": return .yaml
        case "sh", "bash", "zsh", "shell": return .bash
        case "sql": return .sql
        case "html", "xml", "svg", "plist": return .html
        case "css", "scss": return .css
        case "md", "markdown": return .markdown
        case "diff", "patch": return .diff
        default: return .plainText
        }
    }
}

// MARK: - Direct C-ABI `OVDL` v1 Vector Compilers (`OrbitAppleCore` Links `OrbitEngineCFFI`)

public extension OrbitVectorDisplayListRenderer {
    /// Compiles raw SVG UTF-8 into a decoded `OrbitDecodedVectorDisplayList` over Direct C-ABI
    /// (`orbit_syntax_compile_svg_ovdl`), freeing the Rust buffer immediately before returning.
    static func compileSVG(_ svg: String, isDark: Bool) -> OrbitDecodedVectorDisplayList? {
        guard !svg.isEmpty else { return nil }
        return svg.utf8CString.withUnsafeBufferPointer { cBuf -> OrbitDecodedVectorDisplayList? in
            let byteCount = max(0, cBuf.count - 1)
            guard byteCount > 0, let basePtr = cBuf.baseAddress else { return nil }
            var outLen: UInt32 = 0
            let rawPtr = basePtr.withMemoryRebound(to: UInt8.self, capacity: byteCount) { u8Ptr in
                orbit_syntax_compile_svg_ovdl(
                    u8Ptr,
                    UInt32(byteCount),
                    isDark ? 1 : 0,
                    &outLen
                )
            }
            guard let ptr = rawPtr else { return nil }
            defer { orbit_syntax_free_ovdl(ptr, outLen) }
            guard outLen >= 32 else { return nil }
            let rawSlice = UnsafeRawBufferPointer(start: UnsafeRawPointer(ptr), count: Int(outLen))
            return try? OrbitCBinaryDecoder.decodeVectorDisplayList(from: rawSlice)
        }
    }

    /// Compiles a 2D TeX / LaTeX Math expression into a decoded `OrbitDecodedVectorDisplayList`
    /// over Direct C-ABI (`orbit_syntax_compile_math_ovdl`), freeing the Rust buffer immediately.
    static func compileMath(
        latex: String,
        isDisplay: Bool,
        baseFontSize: CGFloat,
        rgba: UInt32
    ) -> OrbitDecodedVectorDisplayList? {
        guard !latex.isEmpty else { return nil }
        return latex.utf8CString.withUnsafeBufferPointer { cBuf -> OrbitDecodedVectorDisplayList? in
            let byteCount = max(0, cBuf.count - 1)
            guard byteCount > 0, let basePtr = cBuf.baseAddress else { return nil }
            var outLen: UInt32 = 0
            let rawPtr = basePtr.withMemoryRebound(to: UInt8.self, capacity: byteCount) { u8Ptr in
                orbit_syntax_compile_math_ovdl(
                    u8Ptr,
                    UInt32(byteCount),
                    isDisplay ? 1 : 0,
                    Float(max(8.0, baseFontSize)),
                    rgba,
                    &outLen
                )
            }
            guard let ptr = rawPtr else { return nil }
            defer { orbit_syntax_free_ovdl(ptr, outLen) }
            guard outLen >= 32 else { return nil }
            let rawSlice = UnsafeRawBufferPointer(start: UnsafeRawPointer(ptr), count: Int(outLen))
            return try? OrbitCBinaryDecoder.decodeVectorDisplayList(from: rawSlice)
        }
    }

    /// Thread-safe, `Sendable` off-main-thread SVG -> `CGImage` rasterizer safe to await from `Task.detached`.
    static func renderSVGToBitmap(
        _ svg: String,
        isDark: Bool,
        maxLogicalSize: CGSize = CGSize(width: 1600, height: 1200),
        scale: CGFloat = 2.0
    ) -> RenderedVectorBitmap? {
        guard let dl = compileSVG(svg, isDark: isDark) else { return nil }
        return renderToBitmap(dl, maxLogicalSize: maxLogicalSize, scale: scale)
    }

    /// Thread-safe, `Sendable` off-main-thread LaTeX Math -> `CGImage` rasterizer safe to await from `Task.detached`.
    static func renderMathToBitmap(
        latex: String,
        isDisplay: Bool,
        fontSize: CGFloat,
        isDark: Bool,
        scale: CGFloat = 2.0
    ) -> RenderedVectorBitmap? {
        let rgba: UInt32 = isDark ? 0xF3F4_F8FF : 0x1416_1DFF
        guard let dl = compileMath(latex: latex, isDisplay: isDisplay, baseFontSize: fontSize, rgba: rgba) else {
            return nil
        }
        return renderToBitmap(dl, maxLogicalSize: CGSize(width: 1600, height: 1200), scale: scale)
    }

    #if canImport(AppKit) && !canImport(UIKit)
    @MainActor
    static func renderSVGToNSImage(
        _ svg: String,
        isDark: Bool,
        maxLogicalSize: CGSize = CGSize(width: 1600, height: 1200),
        scale: CGFloat = 2.0
    ) -> (image: NSImage, logicalSize: CGSize)? {
        guard let bmp = renderSVGToBitmap(svg, isDark: isDark, maxLogicalSize: maxLogicalSize, scale: scale) else {
            return nil
        }
        let img = NSImage(cgImage: bmp.cgImage, size: NSSize(width: bmp.logicalSize.width, height: bmp.logicalSize.height))
        return (img, bmp.logicalSize)
    }

    @MainActor
    static func renderMathToNSImage(
        latex: String,
        isDisplay: Bool,
        fontSize: CGFloat,
        isDark: Bool,
        scale: CGFloat = 2.0
    ) -> (image: NSImage, logicalSize: CGSize, baselinePt: CGFloat)? {
        guard let bmp = renderMathToBitmap(latex: latex, isDisplay: isDisplay, fontSize: fontSize, isDark: isDark, scale: scale) else {
            return nil
        }
        let img = NSImage(cgImage: bmp.cgImage, size: NSSize(width: bmp.logicalSize.width, height: bmp.logicalSize.height))
        return (img, bmp.logicalSize, bmp.baselinePt)
    }
    #elseif canImport(UIKit)
    static func renderSVGToUIImage(
        _ svg: String,
        isDark: Bool,
        maxLogicalSize: CGSize = CGSize(width: 1400, height: 1200),
        scale: CGFloat = 3.0
    ) -> UIImage? {
        guard let bmp = renderSVGToBitmap(svg, isDark: isDark, maxLogicalSize: maxLogicalSize, scale: scale) else {
            return nil
        }
        return UIImage(cgImage: bmp.cgImage, scale: bmp.backingScale, orientation: .up)
    }

    static func renderMathToUIImage(
        latex: String,
        isDisplay: Bool,
        fontSize: CGFloat,
        isDark: Bool,
        scale: CGFloat = 3.0
    ) -> (image: UIImage, logicalSize: CGSize)? {
        guard let bmp = renderMathToBitmap(latex: latex, isDisplay: isDisplay, fontSize: fontSize, isDark: isDark, scale: scale) else {
            return nil
        }
        let img = UIImage(cgImage: bmp.cgImage, scale: bmp.backingScale, orientation: .up)
        return (img, bmp.logicalSize)
    }
    #endif
}

public enum OrbitEngineDirectBridge {
    /// Returns `(major, minor)` of the linked `orbit-ffi-c` binary ABI (`(3, 0)`).
    public static var abiVersion: (major: UInt16, minor: UInt16) {
        let packed = orbit_abi_version()
        return (UInt16((packed >> 16) & 0xFFFF), UInt16(packed & 0xFFFF))
    }

    /// Zero-JSON Direct C-ABI incremental syntax highlighter returning dual UTF-8 & UTF-16 token spans
    /// plus the updated end-of-line lexer state for multi-line comments/raw strings.
    public static func highlightLine(
        _ line: String,
        language: OrbitDirectSyntaxLanguage,
        initialState: UInt32 = 0
    ) -> (tokens: [OrbitDirectSyntaxSpan], endState: UInt32) {
        guard !line.isEmpty, language != .plainText else {
            return ([], initialState)
        }
        return line.utf8CString.withUnsafeBufferPointer { cBuf in
            let byteCount = max(0, cBuf.count - 1)
            guard byteCount > 0, let basePtr = cBuf.baseAddress else {
                return ([], initialState)
            }
            let initialCap = min(4096, max(32, byteCount / 2 + 8))
            var rawTokens = [OrbitSyntaxTokenC](
                repeating: OrbitSyntaxTokenC(
                    utf8_start: 0,
                    utf8_end: 0,
                    utf16_start: 0,
                    utf16_end: 0,
                    token_kind: 0,
                    flags: 0
                ),
                count: initialCap
            )
            var endState = initialState
            let totalCount: UInt32 = basePtr.withMemoryRebound(to: UInt8.self, capacity: byteCount) { u8Ptr in
                rawTokens.withUnsafeMutableBufferPointer { outBuf in
                    orbit_syntax_highlight_utf8(
                        language.rawValue,
                        u8Ptr,
                        UInt32(byteCount),
                        initialState,
                        outBuf.baseAddress,
                        UInt32(outBuf.count),
                        &endState
                    )
                }
            }
            if Int(totalCount) > rawTokens.count && totalCount <= 65_536 {
                rawTokens = [OrbitSyntaxTokenC](
                    repeating: OrbitSyntaxTokenC(
                        utf8_start: 0,
                        utf8_end: 0,
                        utf16_start: 0,
                        utf16_end: 0,
                        token_kind: 0,
                        flags: 0
                    ),
                    count: Int(totalCount)
                )
                endState = initialState
                _ = basePtr.withMemoryRebound(to: UInt8.self, capacity: byteCount) { u8Ptr in
                    rawTokens.withUnsafeMutableBufferPointer { outBuf in
                        orbit_syntax_highlight_utf8(
                            language.rawValue,
                            u8Ptr,
                            UInt32(byteCount),
                            initialState,
                            outBuf.baseAddress,
                            UInt32(outBuf.count),
                            &endState
                        )
                    }
                }
            }
            let validCount = min(Int(totalCount), rawTokens.count)
            var spans: [OrbitDirectSyntaxSpan] = []
            spans.reserveCapacity(validCount)
            for idx in 0..<validCount {
                let t = rawTokens[idx]
                guard t.utf16_end > t.utf16_start else { continue }
                spans.append(
                    OrbitDirectSyntaxSpan(
                        utf8Start: Int(t.utf8_start),
                        utf8End: Int(t.utf8_end),
                        utf16Start: Int(t.utf16_start),
                        utf16End: Int(t.utf16_end),
                        tokenKind: t.token_kind,
                        flags: t.flags
                    )
                )
            }
            return (spans, endState)
        }
    }

    /// Zero-JSON Direct C-ABI streaming self-healing Markdown span scanner returning UTF-8 & UTF-16 offsets
    /// (with retry-on-overflow up to 65,536 spans so dense Markdown tables/lists are never truncated).
    public static func scanMarkdownSpans(
        _ markdown: String,
        isStreaming: Bool
    ) -> [OrbitDirectMarkdownSpan] {
        guard !markdown.isEmpty else { return [] }
        return markdown.utf8CString.withUnsafeBufferPointer { cBuf in
            let byteCount = max(0, cBuf.count - 1)
            guard byteCount > 0, let basePtr = cBuf.baseAddress else { return [] }
            let emptySpan = OrbitMarkdownSpanC(
                utf8_start: 0,
                utf8_end: 0,
                utf16_start: 0,
                utf16_end: 0,
                kind: 0,
                level_or_flags: 0,
                aux_utf8_start: 0,
                aux_utf8_end: 0
            )
            var rawSpans = [OrbitMarkdownSpanC](
                repeating: emptySpan,
                count: min(2048, max(32, byteCount / 8 + 8))
            )
            var total: UInt32 = basePtr.withMemoryRebound(to: UInt8.self, capacity: byteCount) { u8Ptr in
                rawSpans.withUnsafeMutableBufferPointer { outBuf in
                    orbit_syntax_scan_markdown_utf8(
                        u8Ptr,
                        UInt32(byteCount),
                        isStreaming ? 1 : 0,
                        outBuf.baseAddress,
                        UInt32(outBuf.count)
                    )
                }
            }
            if Int(total) > rawSpans.count && total <= 65_536 {
                rawSpans = [OrbitMarkdownSpanC](repeating: emptySpan, count: Int(total))
                total = basePtr.withMemoryRebound(to: UInt8.self, capacity: byteCount) { u8Ptr in
                    rawSpans.withUnsafeMutableBufferPointer { outBuf in
                        orbit_syntax_scan_markdown_utf8(
                            u8Ptr,
                            UInt32(byteCount),
                            isStreaming ? 1 : 0,
                            outBuf.baseAddress,
                            UInt32(outBuf.count)
                        )
                    }
                }
            }
            let validCount = min(Int(total), rawSpans.count)
            var out: [OrbitDirectMarkdownSpan] = []
            out.reserveCapacity(validCount)
            for idx in 0..<validCount {
                let s = rawSpans[idx]
                out.append(
                    OrbitDirectMarkdownSpan(
                        utf8Start: Int(s.utf8_start),
                        utf8End: Int(s.utf8_end),
                        utf16Start: Int(s.utf16_start),
                        utf16End: Int(s.utf16_end),
                        kind: s.kind,
                        levelOrFlags: s.level_or_flags,
                        auxUtf8Start: Int(s.aux_utf8_start),
                        auxUtf8End: Int(s.aux_utf8_end)
                    )
                )
            }
            return out
        }
    }
}

/// Scoped-Borrow Direct C-ABI `OrbitChannelHandle` consumer enforcing RFC §3.2:
/// raw `OrbitBatchPage` pointers are decoded synchronously inside `drainPages` and NEVER escape
/// the C callback scope.
@MainActor
public final class OrbitDirectBinaryChannel {
    /// Immutable C handle owned for the lifetime of `self`; `orbit_channel_destroy` is thread-safe
    /// and acquires the `Eventcount` write lock before freeing, so `nonisolated deinit` is race-free.
    nonisolated(unsafe) private let rawHandle: OpaquePointer?

    public init() {
        self.rawHandle = orbit_channel_create(nil, nil)
    }

    deinit {
        if let h = rawHandle {
            orbit_channel_destroy(h)
        }
    }

    @discardableResult
    public func pushRawRecord(
        hostId: String,
        agentId: String,
        streamKind: OrbitCStreamKind = .mainTimeline,
        seq: UInt64,
        timestampMs: Int64,
        epoch: UInt32 = 1,
        turnId: String? = nil,
        recordKind: OrbitCRecordKind,
        auxCodec: OrbitCAuxCodec = .empty,
        flags: UInt32 = 0,
        metricA: UInt32 = 0,
        primaryUtf8: String = "",
        auxBytes: Data = Data()
    ) -> Bool {
        guard let handle = rawHandle else { return false }
        let hostBytes = Array(hostId.utf8)
        let agentBytes = Array(agentId.utf8)
        let turnBytes = Array((turnId ?? "").utf8)
        let primBytes = Array(primaryUtf8.utf8)
        let auxArr = Array(auxBytes)
        let rc = hostBytes.withUnsafeBufferPointer { hBuf in
            agentBytes.withUnsafeBufferPointer { aBuf in
                turnBytes.withUnsafeBufferPointer { tBuf in
                    primBytes.withUnsafeBufferPointer { pBuf in
                        auxArr.withUnsafeBufferPointer { xBuf in
                            orbit_channel_push_raw_record(
                                handle,
                                hBuf.baseAddress,
                                UInt32(hBuf.count),
                                aBuf.baseAddress,
                                UInt32(aBuf.count),
                                streamKind.rawValue,
                                seq,
                                timestampMs,
                                epoch,
                                tBuf.baseAddress,
                                UInt32(tBuf.count),
                                recordKind.rawValue,
                                auxCodec.rawValue,
                                flags,
                                metricA,
                                pBuf.baseAddress,
                                UInt32(pBuf.count),
                                xBuf.baseAddress,
                                UInt32(xBuf.count)
                            )
                        }
                    }
                }
            }
        }
        return rc != 0
    }

    public func drainPages(
        maxPages: UInt32 = 16
    ) -> [(header: OrbitCBinaryPageHeader, records: [OrbitCBinaryRecord])] {
        guard let handle = rawHandle, maxPages > 0 else { return [] }
        final class DrainBox {
            var pages: [(header: OrbitCBinaryPageHeader, records: [OrbitCBinaryRecord])] = []
        }
        let box = DrainBox()
        let ctxPtr = Unmanaged.passUnretained(box).toOpaque()
        _ = orbit_channel_drain_pages(
            handle,
            maxPages,
            { pagePtr, pageLen, rawCtx in
                guard let pagePtr, let rawCtx, pageLen >= 32 else { return }
                let drainBox = Unmanaged<DrainBox>.fromOpaque(rawCtx).takeUnretainedValue()
                let borrowed = UnsafeRawBufferPointer(start: UnsafeRawPointer(pagePtr), count: Int(pageLen))
                if let decoded = try? OrbitCBinaryDecoder.decodePage(from: borrowed) {
                    drainBox.pages.append(decoded)
                }
            },
            ctxPtr
        )
        return box.pages
    }

    public func resolveHostId(slot: UInt16, generation: UInt16) -> String? {
        guard let handle = rawHandle else { return nil }
        var buf = [UInt8](repeating: 0, count: 256)
        let len = buf.withUnsafeMutableBufferPointer { ptr in
            orbit_channel_resolve_host(handle, slot, generation, ptr.baseAddress, UInt32(ptr.count))
        }
        guard len > 0, Int(len) <= buf.count else { return nil }
        return String(bytes: buf[0..<Int(len)], encoding: .utf8)
    }

    public func resolveAgentId(agentHandle: UInt32) -> String? {
        guard let handle = rawHandle else { return nil }
        var buf = [UInt8](repeating: 0, count: 256)
        let len = buf.withUnsafeMutableBufferPointer { ptr in
            orbit_channel_resolve_agent(handle, agentHandle, ptr.baseAddress, UInt32(ptr.count))
        }
        guard len > 0, Int(len) <= buf.count else { return nil }
        return String(bytes: buf[0..<Int(len)], encoding: .utf8)
    }

    public func resolveTurnId(turnSlot: UInt32) -> String? {
        guard let handle = rawHandle, turnSlot > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: 256)
        let len = buf.withUnsafeMutableBufferPointer { ptr in
            orbit_channel_resolve_turn(handle, turnSlot, ptr.baseAddress, UInt32(ptr.count))
        }
        guard len > 0, Int(len) <= buf.count else { return nil }
        return String(bytes: buf[0..<Int(len)], encoding: .utf8)
    }
}
