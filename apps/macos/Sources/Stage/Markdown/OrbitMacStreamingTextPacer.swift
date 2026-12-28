import AppKit
import OrbitAppleDesign
import QuartzCore
import SwiftUI

// MARK: - Pure Streaming Token Pacing & Grapheme-Safe Block Slicing Logic

enum OrbitStreamingPacerLogic {
    /// Dynamic pacing horizon (~115ms) matching silky ProMotion 120Hz cadence without falling
    /// behind high-throughput streams or stalling on short trailing bursts.
    static let defaultHorizonSeconds: Double = 0.115

    static func countSpansChars(_ spans: [FfiInlineSpan]) -> Int {
        var total = 0
        for span in spans {
            total += span.text.count
        }
        return total
    }

    static func countChars(in block: FfiRichBlock) -> Int {
        switch block {
        case let .heading(_, spans),
             let .paragraph(spans),
             let .listItem(_, _, _, _, spans),
             let .blockQuote(spans):
            return countSpansChars(spans)
        case let .codeBlock(_, rawCode, _, _, _):
            return rawCode.count
        case let .table(_, headers, rows):
            var total = 0
            for cell in headers {
                total += countSpansChars(cell.spans)
            }
            for row in rows {
                for cell in row.cells {
                    total += countSpansChars(cell.spans)
                }
            }
            return total
        case .mathBlock, .media, .horizontalRule:
            return 1
        }
    }

    static func sliceSpans(_ spans: [FfiInlineSpan], charBudget: Int) -> [FfiInlineSpan] {
        guard charBudget > 0 else { return [] }
        var out: [FfiInlineSpan] = []
        out.reserveCapacity(spans.count)
        var remaining = charBudget
        for span in spans {
            guard remaining > 0 else { break }
            // Keep rendered inline math spans atomic so formulas never slice mid-expression.
            if span.mathMl?.isEmpty == false {
                out.append(span)
                remaining = max(0, remaining - max(1, span.text.count))
                continue
            }
            let len = span.text.count
            if len <= remaining {
                out.append(span)
                remaining -= len
            } else {
                let slicedText = String(span.text.prefix(remaining))
                if !slicedText.isEmpty {
                    out.append(
                        FfiInlineSpan(
                            text: slicedText,
                            bold: span.bold,
                            italic: span.italic,
                            strikethrough: span.strikethrough,
                            inlineCode: span.inlineCode,
                            linkUrl: span.linkUrl,
                            mathMl: span.mathMl,
                            mathUnicode: span.mathUnicode,
                            mathComplex: span.mathComplex
                        )
                    )
                }
                remaining = 0
            }
        }
        return out
    }

    private static func sliceHighlightedLines(
        _ lines: [FfiHighlightedLine],
        charBudget: Int
    ) -> [FfiHighlightedLine] {
        guard charBudget > 0, !lines.isEmpty else { return [] }
        var out: [FfiHighlightedLine] = []
        out.reserveCapacity(lines.count)
        var remaining = charBudget
        for (lineIdx, line) in lines.enumerated() {
            guard remaining > 0 else { break }
            if lineIdx > 0 {
                // Account for the `\n` separator between lines.
                remaining -= 1
                guard remaining > 0 else { break }
            }
            var slicedTokens: [FfiHighlightedToken] = []
            slicedTokens.reserveCapacity(line.tokens.count)
            for token in line.tokens {
                guard remaining > 0 else { break }
                let tokenLen = token.text.count
                if tokenLen <= remaining {
                    slicedTokens.append(token)
                    remaining -= tokenLen
                } else {
                    let prefix = String(token.text.prefix(remaining))
                    if !prefix.isEmpty {
                        slicedTokens.append(
                            FfiHighlightedToken(
                                text: prefix,
                                fgHex: token.fgHex,
                                bold: token.bold,
                                italic: token.italic,
                                lightFgHex: token.lightFgHex,
                                fgRgb: token.fgRgb,
                                lightFgRgb: token.lightFgRgb
                            )
                        )
                    }
                    remaining = 0
                }
            }
            out.append(FfiHighlightedLine(lineNumber: line.lineNumber, tokens: slicedTokens))
        }
        return out
    }

    static func sliceBlock(_ block: FfiRichBlock, charBudget: Int) -> FfiRichBlock {
        let total = countChars(in: block)
        if charBudget >= total {
            return block
        }
        let budget = max(1, charBudget)
        switch block {
        case let .heading(level, spans):
            return .heading(level: level, spans: sliceSpans(spans, charBudget: budget))
        case let .paragraph(spans):
            return .paragraph(spans: sliceSpans(spans, charBudget: budget))
        case let .listItem(ordered, index, checked, depth, spans):
            return .listItem(
                ordered: ordered,
                index: index,
                checked: checked,
                depth: depth,
                spans: sliceSpans(spans, charBudget: budget)
            )
        case let .blockQuote(spans):
            return .blockQuote(spans: sliceSpans(spans, charBudget: budget))
        case let .codeBlock(language, rawCode, lines, diagramKind, contentHash):
            let slicedCode = String(rawCode.prefix(budget))
            let slicedLines = sliceHighlightedLines(lines, charBudget: budget)
            let slicedHash = contentHash.isEmpty ? "" : "\(contentHash)@\(budget)"
            return .codeBlock(
                language: language,
                rawCode: slicedCode,
                lines: slicedLines,
                diagramKind: diagramKind,
                contentHash: slicedHash
            )
        case let .table(alignments, headers, rows):
            var rem = budget
            let nextHeaders: [FfiTableCell] = headers.map { cell in
                guard rem > 0 else { return FfiTableCell(spans: []) }
                let len = countSpansChars(cell.spans)
                if len <= rem {
                    rem -= len
                    return cell
                }
                let sliced = sliceSpans(cell.spans, charBudget: rem)
                rem = 0
                return FfiTableCell(spans: sliced)
            }
            var nextRows: [FfiTableRow] = []
            nextRows.reserveCapacity(rows.count)
            for row in rows {
                guard rem > 0 else { break }
                let nextCells: [FfiTableCell] = row.cells.map { cell in
                    guard rem > 0 else { return FfiTableCell(spans: []) }
                    let len = countSpansChars(cell.spans)
                    if len <= rem {
                        rem -= len
                        return cell
                    }
                    let sliced = sliceSpans(cell.spans, charBudget: rem)
                    rem = 0
                    return FfiTableCell(spans: sliced)
                }
                nextRows.append(FfiTableRow(cells: nextCells))
            }
            return .table(alignments: alignments, headers: nextHeaders, rows: nextRows)
        case .mathBlock, .media, .horizontalRule:
            return block
        }
    }

    static func advanceRevealedChars(
        current: Double,
        target: Int,
        dtSeconds: Double,
        horizonSeconds: Double = defaultHorizonSeconds
    ) -> Double {
        guard target > 0 else { return 0 }
        let targetDouble = Double(target)
        if current >= targetDouble {
            return targetDouble
        }
        let backlog = targetDouble - current
        if backlog <= 1.25 {
            return targetDouble
        }
        let clampedDt = min(max(dtSeconds, 0.001), 0.12)
        let horizon = max(0.03, horizonSeconds)
        let proportional = backlog * min(1.0, clampedDt / horizon)
        let minProgress = min(backlog, max(1.0, backlog * 0.20))
        return min(targetDouble, current + max(proportional, minProgress))
    }

    /// Returns the character count covering the first `maxLines` lines of `rawCode`, or `nil`
    /// if `rawCode` has `<= maxLines` lines. Used to stop 120Hz invisible pacing once a collapsed
    /// code block has already revealed its visible 12-line preview.
    static func charOffsetAfterVisibleLines(_ maxLines: Int, in rawCode: String) -> Int? {
        guard maxLines > 0, !rawCode.isEmpty else { return nil }
        var newlines = 0
        var charOffset = 0
        for ch in rawCode {
            charOffset += 1
            if ch == "\n" {
                newlines += 1
                if newlines >= maxLines {
                    return charOffset
                }
            }
        }
        return nil
    }
}

// MARK: - Single Shared 120Hz ProMotion DisplayLink Ticker (Zero Idle CPU)

@MainActor
final class OrbitStreamingDisplayTicker: NSObject {
    static let shared = OrbitStreamingDisplayTicker()

    private var subscribers: [UUID: (Double) -> Void] = [:]
    private var displayLink: CADisplayLink?
    private var fallbackTimer: Timer?
    private var lastTickTime: CFTimeInterval?

    private override init() {
        super.init()
        OrbitMacAppVisibilityState.shared.addListener(self) { [weak self] isVisible in
            self?.handleVisibilityChange(isVisible)
        }
    }

    func subscribe(_ handler: @escaping (Double) -> Void) -> UUID {
        let id = UUID()
        subscribers[id] = handler
        startIfNeeded()
        return id
    }

    func unsubscribe(_ id: UUID) {
        subscribers.removeValue(forKey: id)
        if subscribers.isEmpty {
            stop()
        }
    }

    private func handleVisibilityChange(_ isVisible: Bool) {
        if isVisible {
            startIfNeeded()
        } else {
            stop()
        }
    }

    private func startIfNeeded() {
        guard !subscribers.isEmpty, OrbitMacAppVisibilityState.shared.isVisible else { return }
        guard displayLink == nil, fallbackTimer == nil else { return }
        lastTickTime = CACurrentMediaTime()

        if let screen = NSApp?.keyWindow?.screen ?? NSScreen.main {
            let link = screen.displayLink(target: self, selector: #selector(handleDisplayLinkTick(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else {
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.fireTick()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            fallbackTimer = timer
        }
    }

    private func stop() {
        displayLink?.invalidate()
        displayLink = nil
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        lastTickTime = nil
    }

    @objc private func handleDisplayLinkTick(_ link: CADisplayLink) {
        fireTick()
    }

    private func fireTick() {
        guard !subscribers.isEmpty, OrbitMacAppVisibilityState.shared.isVisible else {
            stop()
            return
        }
        let now = CACurrentMediaTime()
        let dt = lastTickTime.map { max(0.001, now - $0) } ?? (1.0 / 60.0)
        lastTickTime = now
        let activeHandlers = Array(subscribers.values)
        for handler in activeHandlers {
            handler(dt)
        }
    }
}

// MARK: - Tail-Only Paced Block Wrapper (Stable Identity Across `isStreamingTail: true -> false`)

struct OrbitMacPacedStreamingBlockRow: View {
    let block: FfiRichBlock
    let blockIndex: Int
    let topGap: CGFloat
    let baseFontSize: CGFloat
    let codeFontSize: CGFloat
    let bodyLineSpacing: CGFloat
    let compact: Bool
    let isBubble: Bool
    var isMutedTrace: Bool = false
    let highlightQuery: String
    let isStreamingTail: Bool
    var preferLightweightTables: Bool = false
    let palette: OrbitPalette
    let subagentMatcher: OrbitSubagentNameMatcher?
    let subagentKeyTag: Int
    let router: OrbitMacStageActionRouter

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Integer character budget driving SwiftUI view invalidation (mutated ONLY when the integer
    /// character boundary advances so fractional sub-character ticks trigger 0 redundant body passes).
    @State private var revealedCharBudget: Int
    @State private var pacerAccumulator: PacerAccumulatorBox

    private final class PacerAccumulatorBox {
        var exactRevealed: Double
        var targetChars: Int
        var trackedBlockIndex: Int
        var tickerToken: UUID?

        init(initialCount: Int, blockIndex: Int) {
            self.exactRevealed = Double(initialCount)
            self.targetChars = initialCount
            self.trackedBlockIndex = blockIndex
        }
    }

    init(
        block: FfiRichBlock,
        blockIndex: Int,
        topGap: CGFloat,
        baseFontSize: CGFloat,
        codeFontSize: CGFloat,
        bodyLineSpacing: CGFloat,
        compact: Bool,
        isBubble: Bool,
        isMutedTrace: Bool = false,
        highlightQuery: String,
        isStreamingTail: Bool,
        preferLightweightTables: Bool = false,
        palette: OrbitPalette,
        subagentMatcher: OrbitSubagentNameMatcher?,
        subagentKeyTag: Int,
        router: OrbitMacStageActionRouter
    ) {
        self.block = block
        self.blockIndex = blockIndex
        self.topGap = topGap
        self.baseFontSize = baseFontSize
        self.codeFontSize = codeFontSize
        self.bodyLineSpacing = bodyLineSpacing
        self.compact = compact
        self.isBubble = isBubble
        self.isMutedTrace = isMutedTrace
        self.highlightQuery = highlightQuery
        self.isStreamingTail = isStreamingTail
        self.preferLightweightTables = preferLightweightTables
        self.palette = palette
        self.subagentMatcher = subagentMatcher
        self.subagentKeyTag = subagentKeyTag
        self.router = router

        let initialCount = OrbitStreamingPacerLogic.countChars(in: block)
        // Switching into an already-streaming conversation shows existing text immediately;
        // only fresh incremental deltas arriving after mount are paced.
        _revealedCharBudget = State(initialValue: initialCount)
        _pacerAccumulator = State(initialValue: PacerAccumulatorBox(initialCount: initialCount, blockIndex: blockIndex))
    }

    private var shouldPace: Bool {
        isStreamingTail && !reduceMotion && OrbitMacAppVisibilityState.shared.isVisible
    }

    /// True when `block` is a regular (non-diagram) code block currently collapsed behind the
    /// 12-line fold and its first 12 visible lines have already finished pacing onto screen.
    private func isCollapsedCodeBlockPastFold(liveTotal: Int) -> Bool {
        guard highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              case let .codeBlock(language, rawCode, _, diagramKind, contentHash) = block else {
            return false
        }
        let effectiveLang = (diagramKind?.isEmpty == false ? diagramKind : nil) ?? language
        if OrbitMacDiagramLanguage.resolve(rustDiagramKind: diagramKind, language: language, source: rawCode) != nil {
            return false
        }
        let storageKey = OrbitMacStageCodeBlockView.stableExpansionKey(
            contentHash: contentHash,
            language: effectiveLang,
            rawCode: rawCode
        )
        if OrbitStageCodeBlockExpansionStore.shared.peek(for: storageKey) == true {
            return false
        }
        guard let foldCharEnd = OrbitStreamingPacerLogic.charOffsetAfterVisibleLines(
            OrbitMacStageCodeBlockView.collapsedVisibleLines,
            in: rawCode
        ) else {
            return false
        }
        return liveTotal > foldCharEnd && revealedCharBudget >= foldCharEnd
    }

    var body: some View {
        let liveTotal = OrbitStreamingPacerLogic.countChars(in: block)
        let bypassHiddenTailPacing = shouldPace && isCollapsedCodeBlockPastFold(liveTotal: liveTotal)
        let displayedBlock: FfiRichBlock = {
            guard shouldPace && !bypassHiddenTailPacing else { return block }
            let budget = revealedCharBudget
            if budget >= liveTotal {
                return block
            }
            return OrbitStreamingPacerLogic.sliceBlock(block, charBudget: max(1, budget))
        }()

        OrbitMacMarkdownBlockRow(
            block: displayedBlock,
            topGap: topGap,
            baseFontSize: baseFontSize,
            codeFontSize: codeFontSize,
            bodyLineSpacing: bodyLineSpacing,
            compact: compact,
            isBubble: isBubble,
            isMutedTrace: isMutedTrace,
            highlightQuery: highlightQuery,
            isStreamingTail: isStreamingTail,
            preferLightweightTables: preferLightweightTables,
            palette: palette,
            subagentMatcher: subagentMatcher,
            subagentKeyTag: subagentKeyTag,
            router: router
        )
        .equatable()
        .onChange(of: liveTotal) { _, nextTotal in
            handleTargetChanged(nextTotal: nextTotal, nextBlockIndex: blockIndex)
        }
        .onChange(of: blockIndex) { _, nextIndex in
            handleTargetChanged(nextTotal: liveTotal, nextBlockIndex: nextIndex)
        }
        .onChange(of: isStreamingTail) { _, streaming in
            if !streaming {
                snapAndStop(target: liveTotal)
            } else {
                handleTargetChanged(nextTotal: liveTotal, nextBlockIndex: blockIndex)
            }
        }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced {
                snapAndStop(target: liveTotal)
            }
        }
        .onDisappear {
            stopTicker()
        }
    }

    private func handleTargetChanged(nextTotal: Int, nextBlockIndex: Int) {
        let advancedToNewBlock = nextBlockIndex != pacerAccumulator.trackedBlockIndex
        pacerAccumulator.trackedBlockIndex = nextBlockIndex
        pacerAccumulator.targetChars = nextTotal

        guard shouldPace else {
            snapAndStop(target: nextTotal)
            return
        }

        if advancedToNewBlock {
            // A freshly created streaming tail block glides in smoothly from char 0.
            pacerAccumulator.exactRevealed = 0
            if revealedCharBudget != 0 {
                revealedCharBudget = 0
            }
        } else if Double(nextTotal) <= pacerAccumulator.exactRevealed {
            // Content shrunk (e.g. holdback/edit) — snap cleanly without stale overhang.
            snapAndStop(target: nextTotal)
            return
        } else if isCollapsedCodeBlockPastFold(liveTotal: nextTotal) {
            // Visible 12-line preview is already completely revealed on screen while lines 13..N
            // are collapsed behind the fold — advance cleanly at 30Hz delta cadence without running
            // 120Hz `CADisplayLink` slicing over invisible lines.
            snapAndStop(target: nextTotal)
            return
        }

        if pacerAccumulator.exactRevealed < Double(nextTotal) {
            ensureTickerRunning()
        } else {
            stopTicker()
        }
    }

    private func ensureTickerRunning() {
        guard pacerAccumulator.tickerToken == nil else { return }
        let box = pacerAccumulator
        box.tickerToken = OrbitStreamingDisplayTicker.shared.subscribe { dt in
            let next = OrbitStreamingPacerLogic.advanceRevealedChars(
                current: box.exactRevealed,
                target: box.targetChars,
                dtSeconds: dt
            )
            box.exactRevealed = next
            let nextBudget = Int(next.rounded(.down))
            if nextBudget != revealedCharBudget {
                revealedCharBudget = nextBudget
            }
            if next >= Double(box.targetChars) {
                stopTicker()
            }
        }
    }

    private func snapAndStop(target: Int) {
        pacerAccumulator.targetChars = target
        pacerAccumulator.exactRevealed = Double(target)
        if revealedCharBudget != target {
            revealedCharBudget = target
        }
        stopTicker()
    }

    private func stopTicker() {
        if let token = pacerAccumulator.tickerToken {
            OrbitStreamingDisplayTicker.shared.unsubscribe(token)
            pacerAccumulator.tickerToken = nil
        }
    }
}
