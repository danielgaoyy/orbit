import AppKit
import Foundation

// MARK: - RFC §5.2 Phase 2 Entry Benchmark (1,000-Turn Fixture: Custom Document View vs Single-NSTextView TextKit 2)

public struct OrbitStageBenchmarkMetrics: Equatable, Sendable {
    public let engineName: String
    public let turnCount: Int
    public let blockCount: Int
    public let initialLayoutMs: Double
    public let scrollFrameP50Ms: Double
    public let scrollFrameP95Ms: Double
    public let scrollFrameMaxMs: Double
    public let prependAnchorDriftPt: Double
    public let crossBlockCopyMs: Double
}

public struct OrbitStageBenchmarkComparison: Equatable, Sendable {
    public let customDocumentView: OrbitStageBenchmarkMetrics
    public let singleNSTextViewTextKit2: OrbitStageBenchmarkMetrics

    public var summaryLine: String {
        """
        [OrbitStageBenchmark 1000-Turn]
        - Custom OrbitStageDocumentView: layout=\(fmt(customDocumentView.initialLayoutMs))ms, \
        scroll p50/p95/max=\(fmt(customDocumentView.scrollFrameP50Ms))/\(fmt(customDocumentView.scrollFrameP95Ms))/\(fmt(customDocumentView.scrollFrameMaxMs))ms, \
        prependDrift=\(fmt(customDocumentView.prependAnchorDriftPt))pt, copy=\(fmt(customDocumentView.crossBlockCopyMs))ms
        - Single NSTextView (TextKit 2): layout=\(fmt(singleNSTextViewTextKit2.initialLayoutMs))ms, \
        scroll p50/p95/max=\(fmt(singleNSTextViewTextKit2.scrollFrameP50Ms))/\(fmt(singleNSTextViewTextKit2.scrollFrameP95Ms))/\(fmt(singleNSTextViewTextKit2.scrollFrameMaxMs))ms, \
        prependDrift=\(fmt(singleNSTextViewTextKit2.prependAnchorDriftPt))pt, copy=\(fmt(singleNSTextViewTextKit2.crossBlockCopyMs))ms
        """
    }

    private func fmt(_ value: Double) -> String {
        String(format: "%.2f", value)
    }
}

@MainActor
public enum OrbitStageBenchmarkEngine {
    /// Generates a deterministic 1,000-turn synthetic fixture matching real coding-agent transcripts
    /// (user prompt + execution pill + assistant prose + syntax-highlighted code block = 4,000 blocks).
    public static func makeSyntheticEntries(
        turnCount: Int = 1_000,
        startIndex: Int = 0,
        isDark: Bool = true
    ) -> [OrbitStageRenderEntry] {
        let style = OrbitStageRichTextBuilder.StyleContext(isDark: isDark, density: .macOSPointerDefault)
        var entries: [OrbitStageRenderEntry] = []
        entries.reserveCapacity(turnCount * 4)

        for i in startIndex..<(startIndex + turnCount) {
            let turnKey = "bench-turn-\(i)"
            let promptText = "Turn \(i): Refactor storage lock and verify zero-drift scroll anchoring across \(i % 7 + 3) files."
            entries.append(
                OrbitStageRenderEntry(
                    blockKey: "\(turnKey)::prompt",
                    turnKey: turnKey,
                    kind: .userPrompt,
                    attributedText: OrbitStageRichTextBuilder.attributedParagraph(
                        text: promptText,
                        font: .systemFont(ofSize: 14, weight: .medium),
                        color: style.primaryTextColor,
                        lineSpacing: 4
                    ),
                    plainText: promptText,
                    markdownText: promptText
                )
            )

            let workLabel = "3 tool calls · \(120 + (i % 90))ms"
            entries.append(
                OrbitStageRenderEntry(
                    blockKey: "\(turnKey)::work",
                    turnKey: turnKey,
                    kind: .executionSummary(countLabel: workLabel, hasFailure: false),
                    attributedText: OrbitStageRichTextBuilder.attributedParagraph(
                        text: workLabel,
                        font: .systemFont(ofSize: 12, weight: .medium),
                        color: style.mutedTextColor,
                        lineSpacing: 2
                    ),
                    plainText: workLabel,
                    markdownText: "_\(workLabel)_"
                )
            )

            let prose = "Updated lock lifetime and verified CoreText visible-rect drawing for turn \(i). All invariants preserve O(log N) lookup and non-blocking event coalescing."
            entries.append(
                OrbitStageRenderEntry(
                    blockKey: "\(turnKey)::reply::0",
                    turnKey: turnKey,
                    kind: .assistantProse,
                    attributedText: OrbitStageRichTextBuilder.attributedParagraph(
                        text: prose,
                        font: style.readingFont,
                        color: style.primaryTextColor,
                        lineSpacing: 5
                    ),
                    plainText: prose,
                    markdownText: prose
                )
            )

            let code = """
            func verifyAnchor(turn: Int = \(i)) -> Bool {
                let offset = max(0, turn * 16)
                return offset >= 0
            }
            """
            entries.append(
                OrbitStageRenderEntry(
                    blockKey: "\(turnKey)::reply::1",
                    turnKey: turnKey,
                    kind: .codeBlock(language: "swift", rawCode: code),
                    attributedText: OrbitStageRichTextBuilder.attributedParagraph(
                        text: code,
                        font: style.codeFont,
                        color: style.primaryTextColor,
                        lineSpacing: 3.5
                    ),
                    plainText: code,
                    markdownText: "```swift\n\(code)\n```"
                )
            )
        }
        return entries
    }

    /// Runs an apples-to-apples RFC §5.2 benchmark: both engines draw into identical 920×760
    /// offscreen bitmaps during the 120-frame scroll sweep, use viewport-bounded layout, and
    /// measure compensated prepend drift + cross-block copy latency.
    public static func runComparison(
        turnCount: Int = 1_000,
        scrollFrames: Int = 120
    ) -> OrbitStageBenchmarkComparison {
        let baseEntries = makeSyntheticEntries(turnCount: turnCount, startIndex: 100)
        let prependEntries = makeSyntheticEntries(turnCount: 50, startIndex: 50) + baseEntries

        let customMetrics = benchmarkCustomDocumentView(
            baseEntries: baseEntries,
            prependEntries: prependEntries,
            turnCount: turnCount,
            scrollFrames: scrollFrames
        )
        let textViewMetrics = benchmarkSingleNSTextView(
            baseEntries: baseEntries,
            prependEntries: prependEntries,
            turnCount: turnCount,
            scrollFrames: scrollFrames
        )
        return OrbitStageBenchmarkComparison(
            customDocumentView: customMetrics,
            singleNSTextViewTextKit2: textViewMetrics
        )
    }

    private static func makeOffscreenGraphicsContext(width: Int, height: Int) -> NSGraphicsContext? {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        return NSGraphicsContext(bitmapImageRep: rep)
    }

    private static func benchmarkCustomDocumentView(
        baseEntries: [OrbitStageRenderEntry],
        prependEntries: [OrbitStageRenderEntry],
        turnCount: Int,
        scrollFrames: Int
    ) -> OrbitStageBenchmarkMetrics {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 920, height: 760))
        let docView = OrbitStageDocumentView(frame: NSRect(x: 0, y: 0, width: 920, height: 760))
        scrollView.documentView = docView

        let t0 = CFAbsoluteTimeGetCurrent()
        docView.applyEntries(baseEntries, preserveTopAnchor: false)
        let layoutMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        let totalHeight = max(1, docView.frame.height - scrollView.contentView.bounds.height)
        var frameTimes: [Double] = []
        frameTimes.reserveCapacity(scrollFrames)
        let gfx = makeOffscreenGraphicsContext(width: 920, height: 760)

        for frameIdx in 0..<scrollFrames {
            let progress = Double(frameIdx) / Double(max(1, scrollFrames - 1))
            let y = CGFloat(progress) * totalHeight
            let ft0 = CFAbsoluteTimeGetCurrent()
            scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: y))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            if let gfx {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = gfx
                docView.draw(NSRect(x: 0, y: y, width: 920, height: 760))
                NSGraphicsContext.restoreGraphicsState()
            }
            frameTimes.append((CFAbsoluteTimeGetCurrent() - ft0) * 1000.0)
        }

        // Verify O(K) upward history prepend anchor drift!
        let midY = totalHeight * 0.45
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: midY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        let beforeAnchor = docView.captureTopVisibleAnchor(at: midY)
        docView.applyEntries(prependEntries, preserveTopAnchor: true)
        let afterY = scrollView.contentView.bounds.origin.y
        let drift: Double = {
            guard let beforeAnchor,
                  let slotAfter = docView.slots.first(where: { $0.blockKey == beforeAnchor.blockKey }) else {
                return 999.0
            }
            return abs(Double((afterY - slotAfter.frame.minY) - beforeAnchor.intraOffsetY))
        }()

        let copyStart = CFAbsoluteTimeGetCurrent()
        if docView.selectionController.blocks.count > 250 {
            let bStart = docView.selectionController.blocks[20]
            let bEnd = docView.selectionController.blocks[220]
            docView.selectionController.beginSelection(at: OrbitStageSelectionPoint(blockKey: bStart.blockKey, utf16Offset: 4))
            docView.selectionController.extendSelection(to: OrbitStageSelectionPoint(blockKey: bEnd.blockKey, utf16Offset: max(1, bEnd.utf16Length - 2)))
            _ = docView.selectionController.selectedPlainText()
            _ = docView.selectionController.selectedMarkdownText()
        }
        let copyMs = (CFAbsoluteTimeGetCurrent() - copyStart) * 1000.0

        let sorted = frameTimes.sorted()
        return OrbitStageBenchmarkMetrics(
            engineName: "OrbitStageDocumentView (CoreText Virtualized)",
            turnCount: turnCount,
            blockCount: baseEntries.count,
            initialLayoutMs: layoutMs,
            scrollFrameP50Ms: percentile(sorted, 0.50),
            scrollFrameP95Ms: percentile(sorted, 0.95),
            scrollFrameMaxMs: sorted.last ?? 0,
            prependAnchorDriftPt: drift,
            crossBlockCopyMs: copyMs
        )
    }

    private static func benchmarkSingleNSTextView(
        baseEntries: [OrbitStageRenderEntry],
        prependEntries: [OrbitStageRenderEntry],
        turnCount: Int,
        scrollFrames: Int
    ) -> OrbitStageBenchmarkMetrics {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 920, height: 760))
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 920, height: 760))
        textView.isEditable = false
        textView.isSelectable = true
        textView.isVerticallyResizable = true
        textView.textContainer?.widthTracksTextView = true
        scrollView.documentView = textView

        let combined = NSMutableAttributedString()
        let sep = NSAttributedString(string: "\n\n")
        for (idx, entry) in baseEntries.enumerated() {
            if idx > 0 { combined.append(sep) }
            combined.append(entry.attributedText)
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        textView.textStorage?.setAttributedString(combined)
        // Fair lazy TextKit 2 viewport layout (not eager full-document layout!).
        textView.textLayoutManager?.ensureLayout(for: NSRect(x: 0, y: 0, width: 920, height: 760))
        textView.layoutSubtreeIfNeeded()
        let layoutMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        let totalHeight = max(1, textView.frame.height - scrollView.contentView.bounds.height)
        var frameTimes: [Double] = []
        frameTimes.reserveCapacity(scrollFrames)
        let gfx = makeOffscreenGraphicsContext(width: 920, height: 760)

        for frameIdx in 0..<scrollFrames {
            let progress = Double(frameIdx) / Double(max(1, scrollFrames - 1))
            let y = CGFloat(progress) * totalHeight
            let visibleRect = NSRect(x: 0, y: y, width: 920, height: 760)
            let ft0 = CFAbsoluteTimeGetCurrent()
            scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: y))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            textView.textLayoutManager?.ensureLayout(for: visibleRect)
            if let gfx {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = gfx
                textView.draw(visibleRect)
                NSGraphicsContext.restoreGraphicsState()
            }
            frameTimes.append((CFAbsoluteTimeGetCurrent() - ft0) * 1000.0)
        }

        // Measure compensated prepend on TextKit 2 using an anchored layout fragment's viewport Y
        // (same anchored-block visual drift definition as `OrbitStageDocumentView`).
        let midY = totalHeight * 0.45
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: midY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        textView.textLayoutManager?.ensureLayout(for: NSRect(x: 0, y: midY, width: 920, height: 760))
        var anchorOffsetBefore: Int?
        var preAnchorViewportY: CGFloat = 0
        if let tlm = textView.textLayoutManager,
           let contentMgr = tlm.textContentManager,
           let anchorFrag = tlm.textLayoutFragment(for: NSPoint(x: 16, y: midY + 40)) {
            anchorOffsetBefore = contentMgr.offset(
                from: contentMgr.documentRange.location,
                to: anchorFrag.rangeInElement.location
            )
            preAnchorViewportY = anchorFrag.layoutFragmentFrame.minY - scrollView.contentView.bounds.origin.y
        }
        let prefixCount = prependEntries.count - baseEntries.count
        let prefixAttr = NSMutableAttributedString()
        for entry in prependEntries.prefix(prefixCount) {
            prefixAttr.append(entry.attributedText)
            prefixAttr.append(sep)
        }
        let prefixUtf16Len = prefixAttr.length
        let heightBefore = textView.frame.height
        textView.textStorage?.insert(prefixAttr, at: 0)
        textView.textLayoutManager?.ensureLayout(for: NSRect(x: 0, y: midY, width: 920, height: 760))
        textView.layoutSubtreeIfNeeded()
        let deltaH = textView.frame.height - heightBefore
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: max(0, midY + deltaH)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        textView.textLayoutManager?.ensureLayout(for: scrollView.contentView.bounds)
        let drift: Double = {
            guard let offsetBefore = anchorOffsetBefore,
                  let tlm = textView.textLayoutManager,
                  let contentMgr = tlm.textContentManager,
                  let shiftedLoc = contentMgr.location(
                    contentMgr.documentRange.location,
                    offsetBy: offsetBefore + prefixUtf16Len
                  ) else {
                return abs(Double((scrollView.contentView.bounds.origin.y - midY) - deltaH))
            }
            tlm.ensureLayout(for: NSTextRange(location: shiftedLoc))
            guard let postFrag = tlm.textLayoutFragment(for: shiftedLoc) else {
                return abs(Double((scrollView.contentView.bounds.origin.y - midY) - deltaH))
            }
            let postAnchorViewportY = postFrag.layoutFragmentFrame.minY - scrollView.contentView.bounds.origin.y
            return abs(Double(postAnchorViewportY - preAnchorViewportY))
        }()

        let copyStart = CFAbsoluteTimeGetCurrent()
        let totalLen = textView.string.utf16.count
        if totalLen > 4_000 {
            let range = NSRange(location: 200, length: min(3_800, totalLen - 200))
            textView.setSelectedRange(range)
            _ = (textView.string as NSString).substring(with: range)
        }
        let copyMs = (CFAbsoluteTimeGetCurrent() - copyStart) * 1000.0

        let sorted = frameTimes.sorted()
        return OrbitStageBenchmarkMetrics(
            engineName: "Single NSTextView (TextKit 2)",
            turnCount: turnCount,
            blockCount: baseEntries.count,
            initialLayoutMs: layoutMs,
            scrollFrameP50Ms: percentile(sorted, 0.50),
            scrollFrameP95Ms: percentile(sorted, 0.95),
            scrollFrameMaxMs: sorted.last ?? 0,
            prependAnchorDriftPt: drift,
            crossBlockCopyMs: copyMs
        )
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))
        return sorted[idx]
    }
}
