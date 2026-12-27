import CoreText
import SwiftUI
import UIKit

// MARK: - Virtualized Full-File Code UITableView (Zero "Load Full", Monospaced Gutter, On-Demand Syntect)

struct OrbitCodeTableView: UIViewRepresentable {
    let model: OrbitVirtualCodeModel
    let modelVersion: UInt64
    let path: String
    let language: String
    let targetStartLine: Int?
    let targetEndLine: Int?
    let isLoadingNextChunk: Bool
    let canLoadNextChunk: Bool
    let hasTerminalPreview: Bool
    let palette: OrbitPalette
    let dynamicTypeSize: DynamicTypeSize
    let onRequestHighlightPage: (Int, String, UInt64) -> Void
    let onRequestNextChunk: () -> Void
    let highlightGeneration: UInt64

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> OrbitHorizontalCodeScrollView {
        let container = OrbitHorizontalCodeScrollView(frame: .zero)
        let table = container.tableView
        let metrics = Coordinator.makeFontMetrics(for: dynamicTypeSize)
        table.estimatedRowHeight = CGFloat(Coordinator.chunkSize) * metrics.lineHeight
        table.rowHeight = UITableView.automaticDimension
        table.register(CodeChunkCell.self, forCellReuseIdentifier: CodeChunkCell.reuseId)
        table.register(ChunkLoadingSpinnerCell.self, forCellReuseIdentifier: ChunkLoadingSpinnerCell.reuseId)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        container.onHorizontalOffsetChanged = { [weak coordinator = context.coordinator, weak table] offsetX in
            coordinator?.currentHorizontalOffset = offsetX
            guard let table else { return }
            for cell in table.visibleCells {
                if let codeCell = cell as? CodeChunkCell {
                    codeCell.setHorizontalOffset(offsetX)
                }
            }
        }

        context.coordinator.attachedContainer = container
        context.coordinator.syncIfNeeded(container: container, parent: self)
        return container
    }

    func updateUIView(_ uiView: OrbitHorizontalCodeScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.syncIfNeeded(container: uiView, parent: self)
    }

    static func dismantleUIView(_ uiView: OrbitHorizontalCodeScrollView, coordinator: Coordinator) {
        uiView.onHorizontalOffsetChanged = nil
        uiView.tableView.dataSource = nil
        uiView.tableView.delegate = nil
        coordinator.tearDown()
    }

    final class Coordinator: NSObject, UITableViewDataSource, UITableViewDelegate {
        static let chunkSize = 50
        static let leadingPadding: CGFloat = 10.0
        static let gutterToCodeGap: CGFloat = 12.0
        static let trailingPadding: CGFloat = 32.0
        static let maxReachableContentWidth: CGFloat = 36_000.0

        struct CodeFontMetrics: Equatable {
            let codePointSize: CGFloat
            let gutterPointSize: CGFloat
            let codeGlyphAdvance: CGFloat
            let gutterDigitAdvance: CGFloat
            let lineHeight: CGFloat
            let baselineOffset: CGFloat
            let codeRegularFont: UIFont
            let codeBoldFont: UIFont
            let codeItalicFont: UIFont
            let codeBoldItalicFont: UIFont
            let gutterFont: UIFont

            static func == (lhs: CodeFontMetrics, rhs: CodeFontMetrics) -> Bool {
                lhs.codePointSize == rhs.codePointSize && lhs.gutterPointSize == rhs.gutterPointSize
            }
        }

        var parent: OrbitCodeTableView
        weak var attachedContainer: OrbitHorizontalCodeScrollView?
        var currentHorizontalOffset: CGFloat = 0

        private var lastPath: String = ""
        private var lastStructureRevision: UInt64 = 0
        private var lastRenderedLineCount: Int = 0
        private var lastRenderedChunkCount: Int = 0
        private var lastPalette: OrbitPalette? = nil
        private var lastFontMetrics: CodeFontMetrics
        private var lastTargetStart: Int? = nil
        private var lastTargetEnd: Int? = nil
        private var lastLoadingSpinnerVisible: Bool = false
        private var lastGutterDigits: Int = 4
        private var measuredMaxCodeWidth: CGFloat = 0
        private var pendingWidthSyncScheduled = false
        private var highlightDebounceWorkItem: DispatchWorkItem? = nil
        private var inkColorCache: [String: UIColor] = [:]
        private var inkRgbColorCache: [UInt32: UIColor] = [:]

        private let unwrappedChunkCache = NSCache<NSNumber, UnwrappedChunkData>()

        init(parent: OrbitCodeTableView) {
            self.parent = parent
            self.lastFontMetrics = Self.makeFontMetrics(for: parent.dynamicTypeSize)
            super.init()
            unwrappedChunkCache.countLimit = 96
        }

        deinit {
            highlightDebounceWorkItem?.cancel()
        }

        func tearDown() {
            highlightDebounceWorkItem?.cancel()
            highlightDebounceWorkItem = nil
            unwrappedChunkCache.removeAllObjects()
            inkColorCache.removeAll()
            inkRgbColorCache.removeAll()
        }

        static func makeFontMetrics(for dynamicTypeSize: DynamicTypeSize) -> CodeFontMetrics {
            let category: UIContentSizeCategory = {
                switch dynamicTypeSize {
                case .xSmall: return .extraSmall
                case .small: return .small
                case .medium: return .medium
                case .large: return .large
                case .xLarge: return .extraLarge
                case .xxLarge: return .extraExtraLarge
                case .xxxLarge: return .extraExtraExtraLarge
                case .accessibility1: return .accessibilityMedium
                case .accessibility2: return .accessibilityLarge
                case .accessibility3: return .accessibilityExtraLarge
                case .accessibility4: return .accessibilityExtraExtraLarge
                case .accessibility5: return .accessibilityExtraExtraExtraLarge
                @unknown default: return .large
                }
            }()
            let traits = UITraitCollection(preferredContentSizeCategory: category)
            let uiMetrics = UIFontMetrics(forTextStyle: .footnote)
            let rawCode = uiMetrics.scaledValue(for: 12.0, compatibleWith: traits)
            let codePointSize = max(10.0, min(19.0, (rawCode * 2.0).rounded() / 2.0))
            let gutterPointSize = max(10.0, min(18.0, codePointSize))

            let codeRegular = UIFont.monospacedSystemFont(ofSize: codePointSize, weight: .regular)
            let codeBold = UIFont.monospacedSystemFont(ofSize: codePointSize, weight: .semibold)
            let codeItalic: UIFont = {
                if let desc = codeRegular.fontDescriptor.withSymbolicTraits(.traitItalic) {
                    return UIFont(descriptor: desc, size: codePointSize)
                }
                return codeRegular
            }()
            let codeBoldItalic: UIFont = {
                if let desc = codeBold.fontDescriptor.withSymbolicTraits([.traitItalic, .traitBold]) {
                    return UIFont(descriptor: desc, size: codePointSize)
                }
                return codeBold
            }()
            let gutterFont = UIFont.monospacedSystemFont(ofSize: gutterPointSize, weight: .regular)

            let codeAdvance = max(6.0, ("M" as NSString).size(withAttributes: [.font: codeRegular]).width)
            let gutterAdvance = max(6.0, ("8" as NSString).size(withAttributes: [.font: gutterFont]).width)
            let glyphSpan = codeRegular.ascender - codeRegular.descender
            let lineHeight = max(18.0, ceil(glyphSpan + codeRegular.leading) + 4.0)
            let baselineOffset = floor((lineHeight - glyphSpan) * 0.5 + codeRegular.ascender)

            return CodeFontMetrics(
                codePointSize: codePointSize,
                gutterPointSize: gutterPointSize,
                codeGlyphAdvance: codeAdvance,
                gutterDigitAdvance: gutterAdvance,
                lineHeight: lineHeight,
                baselineOffset: baselineOffset,
                codeRegularFont: codeRegular,
                codeBoldFont: codeBold,
                codeItalicFont: codeItalic,
                codeBoldItalicFont: codeBoldItalic,
                gutterFont: gutterFont
            )
        }

        private var totalCodeRows: Int {
            parent.model.lineCount
        }

        private var totalChunks: Int {
            let count = totalCodeRows
            return count == 0 ? 0 : (count + Self.chunkSize - 1) / Self.chunkSize
        }

        private var gutterDigits: Int {
            max(4, String(max(1, totalCodeRows)).count)
        }

        private var gutterColumnWidth: CGFloat {
            ceil(CGFloat(gutterDigits) * lastFontMetrics.gutterDigitAdvance)
        }

        private var computedContentWidth: CGFloat {
            let estimatedCodeWidth = CGFloat(parent.model.maxLineVisualCells) * lastFontMetrics.codeGlyphAdvance
            let codeWidth = max(estimatedCodeWidth, measuredMaxCodeWidth)
            let total = Self.leadingPadding + gutterColumnWidth + Self.gutterToCodeGap + codeWidth + Self.trailingPadding
            return min(Self.maxReachableContentWidth, total)
        }

        private func scheduleWidthSyncIfNeeded() {
            guard !pendingWidthSyncScheduled else { return }
            pendingWidthSyncScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingWidthSyncScheduled = false
                self.attachedContainer?.updateDesiredContentWidth(self.computedContentWidth)
            }
        }

        func syncIfNeeded(container: OrbitHorizontalCodeScrollView, parent: OrbitCodeTableView) {
            let tableView = container.tableView
            let nextMetrics = Self.makeFontMetrics(for: parent.dynamicTypeSize)
            let metricsChanged = nextMetrics != lastFontMetrics
            let paletteChanged = lastPalette != parent.palette
            let pathChanged = lastPath != parent.path
            let revisionChanged = lastStructureRevision != parent.model.structureRevision
            let currentGutterDigits = gutterDigits
            let structureChanged = pathChanged
                || revisionChanged
                || paletteChanged
                || metricsChanged
                || lastGutterDigits != currentGutterDigits

            if metricsChanged {
                lastFontMetrics = nextMetrics
                tableView.estimatedRowHeight = CGFloat(Self.chunkSize) * nextMetrics.lineHeight
            }
            if pathChanged || revisionChanged || metricsChanged {
                measuredMaxCodeWidth = 0
            }
            if paletteChanged {
                inkColorCache.removeAll(keepingCapacity: true)
                inkRgbColorCache.removeAll(keepingCapacity: true)
            }

            container.updateDesiredContentWidth(computedContentWidth)

            let targetChanged = lastTargetStart != parent.targetStartLine
                || lastTargetEnd != parent.targetEndLine

            let currentLineCount = totalCodeRows
            let currentChunkCount = totalChunks
            let spinnerVisible = parent.isLoadingNextChunk

            if structureChanged {
                unwrappedChunkCache.removeAllObjects()
                _ = parent.model.consumeDirtyChunks()
                lastPath = parent.path
                lastStructureRevision = parent.model.structureRevision
                lastPalette = parent.palette
                lastGutterDigits = currentGutterDigits
                lastRenderedLineCount = currentLineCount
                lastRenderedChunkCount = currentChunkCount
                lastLoadingSpinnerVisible = spinnerVisible
                if pathChanged || revisionChanged {
                    lastTargetStart = nil
                    lastTargetEnd = nil
                    currentHorizontalOffset = 0
                    if abs(container.contentOffset.x) > 0.5 {
                        container.setContentOffset(CGPoint(x: 0, y: container.contentOffset.y), animated: false)
                    }
                }
                tableView.reloadData()

                if currentLineCount > 0 {
                    scheduleHighlightForRange(
                        firstLineIdx: 0,
                        lastLineIdx: min(currentLineCount - 1, OrbitVirtualCodeModel.highlightPageLines - 1),
                        immediate: true
                    )
                }
            } else {
                let dirtyChunks = parent.model.consumeDirtyChunks()
                for cIdx in dirtyChunks {
                    unwrappedChunkCache.removeObject(forKey: NSNumber(value: cIdx))
                }

                if currentChunkCount != lastRenderedChunkCount
                    || currentLineCount != lastRenderedLineCount
                    || spinnerVisible != lastLoadingSpinnerVisible {
                    if lastRenderedChunkCount > 0 {
                        unwrappedChunkCache.removeObject(forKey: NSNumber(value: lastRenderedChunkCount - 1))
                    }
                    let savedOffset = tableView.contentOffset
                    UIView.performWithoutAnimation {
                        tableView.reloadData()
                        tableView.layoutIfNeeded()
                        tableView.setContentOffset(savedOffset, animated: false)
                    }
                    lastRenderedLineCount = currentLineCount
                    lastRenderedChunkCount = currentChunkCount
                    lastLoadingSpinnerVisible = spinnerVisible
                } else if targetChanged {
                    unwrappedChunkCache.removeAllObjects()
                    reconfigureVisibleCells(in: tableView)
                } else if !dirtyChunks.isEmpty {
                    reconfigureVisibleCells(in: tableView, onlyChunks: dirtyChunks)
                }
            }

            if let target = parent.targetStartLine, target >= 1 {
                if totalChunks > 0 && totalCodeRows > 0
                    && (target <= totalCodeRows || parent.hasTerminalPreview)
                    && (target != lastTargetStart || parent.targetEndLine != lastTargetEnd) {
                    let lineIndex = min(max(0, target - 1), max(0, totalCodeRows - 1))
                    let chunkIdx = lineIndex / Self.chunkSize
                    if chunkIdx >= 0 && chunkIdx < totalChunks {
                        scheduleHighlightForRange(
                            firstLineIdx: max(0, lineIndex - 40),
                            lastLineIdx: min(max(0, totalCodeRows - 1), lineIndex + 80),
                            immediate: true
                        )
                        let expectedPath = parent.path
                        let expectedStructureRev = parent.model.structureRevision
                        let expectedEnd = parent.targetEndLine
                        let targetLineY = CGFloat(lineIndex) * lastFontMetrics.lineHeight
                        lastTargetStart = target
                        lastTargetEnd = parent.targetEndLine
                        DispatchQueue.main.async { [weak self, weak tableView] in
                            guard let self,
                                  let tableView,
                                  self.lastPath == expectedPath,
                                  self.lastStructureRevision == expectedStructureRev,
                                  self.lastTargetStart == target, self.lastTargetEnd == expectedEnd,
                                  tableView.numberOfSections > 0,
                                  chunkIdx >= 0,
                                  chunkIdx < tableView.numberOfRows(inSection: 0) else { return }
                            tableView.scrollToRow(at: IndexPath(row: chunkIdx, section: 0), at: .middle, animated: false)
                            tableView.layoutIfNeeded()
                            let viewportHeight = tableView.bounds.height
                            let maxOffsetY = max(0, tableView.contentSize.height - viewportHeight)
                            if viewportHeight > 0 && tableView.contentSize.height > 0 {
                                let desiredY = min(max(0, targetLineY - viewportHeight * 0.35), maxOffsetY)
                                tableView.setContentOffset(
                                    CGPoint(x: tableView.contentOffset.x, y: desiredY),
                                    animated: false
                                )
                            }
                        }
                    }
                }
            } else {
                lastTargetStart = nil
                lastTargetEnd = nil
            }
        }

        private func reconfigureVisibleCells(in tableView: UITableView, onlyChunks: Set<Int>? = nil) {
            for indexPath in tableView.indexPathsForVisibleRows ?? [] {
                guard indexPath.row < totalChunks else { continue }
                if let onlyChunks, !onlyChunks.contains(indexPath.row) {
                    continue
                }
                if let cell = tableView.cellForRow(at: indexPath) as? CodeChunkCell {
                    let data = unwrappedChunk(chunkIndex: indexPath.row)
                    cell.configure(data: data, horizontalOffset: currentHorizontalOffset)
                }
            }
        }

        // MARK: - UITableViewDataSource / Delegate

        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
            totalChunks + (parent.isLoadingNextChunk ? 1 : 0)
        }

        func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
            if indexPath.row >= totalChunks {
                return 36
            }
            let startIdx = indexPath.row * Self.chunkSize
            let endIdx = min(totalCodeRows, startIdx + Self.chunkSize)
            let linesInChunk = max(1, endIdx - startIdx)
            return CGFloat(linesInChunk) * lastFontMetrics.lineHeight
        }

        func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
            if indexPath.row >= totalChunks {
                guard let spinnerCell = tableView.dequeueReusableCell(
                    withIdentifier: ChunkLoadingSpinnerCell.reuseId,
                    for: indexPath
                ) as? ChunkLoadingSpinnerCell else {
                    return UITableViewCell()
                }
                spinnerCell.configure(tintColor: UIColor(parent.palette.fgMuted))
                return spinnerCell
            }
            guard let cell = tableView.dequeueReusableCell(
                withIdentifier: CodeChunkCell.reuseId,
                for: indexPath
            ) as? CodeChunkCell else {
                return UITableViewCell()
            }
            let data = unwrappedChunk(chunkIndex: indexPath.row)
            cell.configure(data: data, horizontalOffset: currentHorizontalOffset)
            return cell
        }

        func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
            guard indexPath.row < totalChunks else { return }
            let startLineIdx = indexPath.row * Self.chunkSize
            let endLineIdx = min(max(0, totalCodeRows - 1), startLineIdx + Self.chunkSize - 1)
            scheduleHighlightForRange(
                firstLineIdx: max(0, startLineIdx - 40),
                lastLineIdx: min(max(0, totalCodeRows - 1), endLineIdx + 80),
                immediate: false
            )
            if parent.canLoadNextChunk && endLineIdx >= max(0, totalCodeRows - 80) {
                parent.onRequestNextChunk()
            }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard let tableView = scrollView as? UITableView,
                  let visible = tableView.indexPathsForVisibleRows,
                  let firstRow = visible.first?.row,
                  let lastRow = visible.last?.row,
                  totalCodeRows > 0 else {
                return
            }
            let firstLineIdx = min(totalCodeRows - 1, firstRow * Self.chunkSize)
            let lastLineIdx = min(totalCodeRows - 1, (lastRow + 1) * Self.chunkSize - 1)
            scheduleHighlightForRange(
                firstLineIdx: max(0, firstLineIdx - 40),
                lastLineIdx: min(max(0, totalCodeRows - 1), lastLineIdx + 80),
                immediate: false
            )
            if parent.canLoadNextChunk && lastLineIdx >= max(0, totalCodeRows - 80) {
                parent.onRequestNextChunk()
            }
        }

        private func scheduleHighlightForRange(firstLineIdx: Int, lastLineIdx: Int, immediate: Bool) {
            let lowerLang = parent.language.lowercased()
            guard lowerLang != "text", lowerLang != "plaintext", totalCodeRows > 0 else { return }

            let uncovered = parent.model.uncoveredPages(firstLineIdx: firstLineIdx, lastLineIdx: lastLineIdx)
            guard !uncovered.isEmpty else { return }

            highlightDebounceWorkItem?.cancel()
            let generation = parent.highlightGeneration
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.parent.highlightGeneration == generation else { return }
                let stillUncovered = self.parent.model.uncoveredPages(
                    firstLineIdx: firstLineIdx,
                    lastLineIdx: lastLineIdx
                )
                for pageIdx in stillUncovered.prefix(2) {
                    let slice = self.parent.model.buildPageCodeSlice(pageIdx: pageIdx)
                    if slice.isEmpty {
                        self.parent.model.markPageHighlighted(pageIdx)
                        continue
                    }
                    self.parent.model.markPageInFlight(pageIdx)
                    self.parent.onRequestHighlightPage(pageIdx, slice, generation)
                }
            }
            highlightDebounceWorkItem = work
            if immediate {
                DispatchQueue.main.async(execute: work)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: work)
            }
        }

        // MARK: - Chunk Rendering (Fixed-Width Monospaced Gutter + Cached CTLine + WCAG Contrast)

        private func unwrappedChunk(chunkIndex: Int) -> UnwrappedChunkData {
            let key = NSNumber(value: chunkIndex)
            if let hit = unwrappedChunkCache.object(forKey: key) {
                return hit
            }

            let startIdx = chunkIndex * Self.chunkSize
            let endIdx = min(totalCodeRows, startIdx + Self.chunkSize)
            let metrics = lastFontMetrics
            let primaryInk = UIColor(parent.palette.fgPrimary)
            let secondaryInk = UIColor(parent.palette.fgSecondary)
            let mutedInk = UIColor(parent.palette.fgMuted)
            let primaryAccentInk = UIColor(parent.palette.primary)
            let hairlineColor = UIColor(parent.palette.hairline)
            let targetBgColor = UIColor(parent.palette.primary.opacity(0.14))
            let isDark = parent.palette.isDark
            let gutterColW = gutterColumnWidth

            var lines: [UnwrappedCodeLine] = []
            lines.reserveCapacity(max(0, endIdx - startIdx))
            var firstLineNo = 0
            var lastLineNo = 0
            var chunkMaxCodeW: CGFloat = 0

            for row in startIdx..<endIdx {
                let lineNo = row + 1
                if row == startIdx { firstLineNo = lineNo }
                lastLineNo = lineNo

                let isTarget: Bool = {
                    guard let start = parent.targetStartLine, start >= 1 else { return false }
                    let end = max(start, parent.targetEndLine ?? start)
                    return lineNo >= start && lineNo <= end
                }()
                let rowBgColor: UIColor? = isTarget ? targetBgColor : nil

                let gutterAttr = NSAttributedString(
                    string: String(lineNo),
                    attributes: [
                        .font: metrics.gutterFont,
                        .foregroundColor: isTarget ? primaryAccentInk : mutedInk
                    ]
                )
                let gutterCTLine = CTLineCreateWithAttributedString(gutterAttr)
                let gutterTextW = CGFloat(CTLineGetTypographicBounds(gutterCTLine, nil, nil, nil))

                let codeAttr = NSMutableAttributedString()
                if let tokens = parent.model.highlightedByIndex[row], !tokens.isEmpty {
                    var remainingChars = OrbitVirtualCodeModel.maxDisplayLineChars
                    var truncated = false
                    for tok in tokens {
                        guard remainingChars > 0 else {
                            truncated = true
                            break
                        }
                        let preferredRgb: UInt32 = (!isDark && tok.lightFgRgb != 0) ? tok.lightFgRgb : tok.fgRgb
                        let color: UIColor
                        if preferredRgb != 0 {
                            color = cachedReadableInkColor(
                                packedRgb: preferredRgb,
                                isDark: isDark,
                                primaryFallback: primaryInk,
                                secondaryFallback: secondaryInk
                            )
                        } else {
                            let preferredHex: String
                            if !isDark, let lightHex = tok.lightFgHex, !lightHex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                preferredHex = lightHex
                            } else {
                                preferredHex = tok.fgHex
                            }
                            color = cachedReadableInkColor(
                                hex: preferredHex,
                                isDark: isDark,
                                primaryFallback: primaryInk,
                                secondaryFallback: secondaryInk
                            )
                        }
                        let font: UIFont
                        if tok.bold && tok.italic {
                            font = metrics.codeBoldItalicFont
                        } else if tok.bold {
                            font = metrics.codeBoldFont
                        } else if tok.italic {
                            font = metrics.codeItalicFont
                        } else {
                            font = metrics.codeRegularFont
                        }
                        let tokCount = tok.text.count
                        if tokCount <= remainingChars {
                            codeAttr.append(NSAttributedString(string: tok.text, attributes: [
                                .font: font,
                                .foregroundColor: color
                            ]))
                            remainingChars -= tokCount
                        } else {
                            let clipped = String(tok.text.prefix(remainingChars))
                            codeAttr.append(NSAttributedString(string: clipped, attributes: [
                                .font: font,
                                .foregroundColor: color
                            ]))
                            remainingChars = 0
                            truncated = true
                            break
                        }
                    }
                    if truncated {
                        codeAttr.append(NSAttributedString(string: "…", attributes: [
                            .font: metrics.codeRegularFont,
                            .foregroundColor: mutedInk
                        ]))
                    }
                    if codeAttr.length == 0 {
                        codeAttr.append(NSAttributedString(string: " ", attributes: [
                            .font: metrics.codeRegularFont,
                            .foregroundColor: primaryInk
                        ]))
                    }
                } else {
                    let raw = parent.model.rawLines[row]
                    let display = (raw.utf8.count > OrbitVirtualCodeModel.maxDisplayLineChars
                        && raw.count > OrbitVirtualCodeModel.maxDisplayLineChars)
                        ? String(raw.prefix(OrbitVirtualCodeModel.maxDisplayLineChars)) + "…"
                        : raw
                    codeAttr.append(NSAttributedString(string: display.isEmpty ? " " : display, attributes: [
                        .font: metrics.codeRegularFont,
                        .foregroundColor: primaryInk
                    ]))
                }

                let codeCTLine = CTLineCreateWithAttributedString(codeAttr)
                let codeTextW = CGFloat(CTLineGetTypographicBounds(codeCTLine, nil, nil, nil))
                if codeTextW > chunkMaxCodeW {
                    chunkMaxCodeW = codeTextW
                }

                lines.append(
                    UnwrappedCodeLine(
                        gutterLine: gutterCTLine,
                        gutterTextWidth: gutterTextW,
                        codeLine: codeCTLine,
                        backgroundColor: rowBgColor
                    )
                )
            }

            if chunkMaxCodeW > measuredMaxCodeWidth + 2 {
                measuredMaxCodeWidth = chunkMaxCodeW
                scheduleWidthSyncIfNeeded()
            }

            let data = UnwrappedChunkData(
                lines: lines,
                lineHeight: metrics.lineHeight,
                baselineOffset: metrics.baselineOffset,
                leadingPadding: Self.leadingPadding,
                gutterColumnWidth: gutterColW,
                gutterToCodeGap: Self.gutterToCodeGap,
                gutterHairlineColor: hairlineColor,
                accessibilityLabel: OrbitL10n.fmt("Lines %d to %d", firstLineNo, lastLineNo)
            )
            unwrappedChunkCache.setObject(data, forKey: key)
            return data
        }

        private func cachedReadableInkColor(
            packedRgb: UInt32,
            isDark: Bool,
            primaryFallback: UIColor,
            secondaryFallback: UIColor
        ) -> UIColor {
            if let hit = inkRgbColorCache[packedRgb] {
                return hit
            }
            let resolved = Self.readableInkColorFromRgb(
                UInt64(packedRgb & 0x00FF_FFFF),
                isDark: isDark,
                primaryFallback: primaryInkOrFallback(primaryFallback),
                secondaryFallback: secondaryFallback
            )
            if inkRgbColorCache.count >= 256 {
                inkRgbColorCache.removeAll(keepingCapacity: true)
            }
            inkRgbColorCache[packedRgb] = resolved
            return resolved
        }

        @inline(__always)
        private func primaryInkOrFallback(_ color: UIColor) -> UIColor {
            color
        }

        private func cachedReadableInkColor(
            hex: String,
            isDark: Bool,
            primaryFallback: UIColor,
            secondaryFallback: UIColor
        ) -> UIColor {
            if let hit = inkColorCache[hex] {
                return hit
            }
            let resolved = Self.readableInkColor(
                hex: hex,
                isDark: isDark,
                primaryFallback: primaryFallback,
                secondaryFallback: secondaryFallback
            )
            if inkColorCache.count >= 256 {
                inkColorCache.removeAll(keepingCapacity: true)
            }
            inkColorCache[hex] = resolved
            return resolved
        }

        private static func linearizeSRGB(_ channel: CGFloat) -> CGFloat {
            if channel <= 0.04045 {
                return channel / 12.92
            }
            let base = Double((channel + 0.055) / 1.055)
            return CGFloat(pow(base, 2.4))
        }

        private static func relativeLuminance(r: CGFloat, g: CGFloat, b: CGFloat) -> CGFloat {
            0.2126 * linearizeSRGB(r) + 0.7152 * linearizeSRGB(g) + 0.0722 * linearizeSRGB(b)
        }

        /// Enforces WCAG AA >=4.5:1 syntax contrast on both `#F5F6F8` light and `#121318`/`#0A0B0F` dark canvases (I21-08).
        private static func readableInkColor(
            hex: String,
            isDark: Bool,
            primaryFallback: UIColor,
            secondaryFallback: UIColor
        ) -> UIColor {
            let clean = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            guard clean.count == 6, let rgb = UInt64(clean, radix: 16) else {
                return primaryFallback
            }
            return readableInkColorFromRgb(
                rgb,
                isDark: isDark,
                primaryFallback: primaryFallback,
                secondaryFallback: secondaryFallback
            )
        }

        private static func readableInkColorFromRgb(
            _ rgb: UInt64,
            isDark: Bool,
            primaryFallback: UIColor,
            secondaryFallback: UIColor
        ) -> UIColor {
            let r = CGFloat((rgb >> 16) & 0xFF) / 255.0
            let g = CGFloat((rgb >> 8) & 0xFF) / 255.0
            let b = CGFloat(rgb & 0xFF) / 255.0
            let lum = relativeLuminance(r: r, g: g, b: b)

            if isDark {
                let minDarkLum: CGFloat = 0.24
                if lum >= minDarkLum {
                    return UIColor(red: r, green: g, blue: b, alpha: 1.0)
                }
                if lum < 0.015 {
                    return secondaryFallback
                }
                var lo: CGFloat = 0.0
                var hi: CGFloat = 1.0
                for _ in 0..<12 {
                    let mid = (lo + hi) * 0.5
                    let nr = r + (1.0 - r) * mid
                    let ng = g + (1.0 - g) * mid
                    let nb = b + (1.0 - b) * mid
                    if relativeLuminance(r: nr, g: ng, b: nb) < minDarkLum {
                        lo = mid
                    } else {
                        hi = mid
                    }
                }
                return UIColor(
                    red: r + (1.0 - r) * hi,
                    green: g + (1.0 - g) * hi,
                    blue: b + (1.0 - b) * hi,
                    alpha: 1.0
                )
            } else {
                let maxLightLum: CGFloat = 0.165
                if lum > 0.72 {
                    return primaryFallback
                }
                if lum <= maxLightLum {
                    return UIColor(red: r, green: g, blue: b, alpha: 1.0)
                }
                var lo: CGFloat = 0.0
                var hi: CGFloat = 1.0
                for _ in 0..<12 {
                    let mid = (lo + hi) * 0.5
                    if relativeLuminance(r: r * mid, g: g * mid, b: b * mid) > maxLightLum {
                        hi = mid
                    } else {
                        lo = mid
                    }
                }
                return UIColor(red: r * lo, green: g * lo, blue: b * lo, alpha: 1.0)
            }
        }
    }

    private final class UnwrappedCodeLine {
        let gutterLine: CTLine
        let gutterTextWidth: CGFloat
        let codeLine: CTLine
        let backgroundColor: UIColor?

        init(
            gutterLine: CTLine,
            gutterTextWidth: CGFloat,
            codeLine: CTLine,
            backgroundColor: UIColor?
        ) {
            self.gutterLine = gutterLine
            self.gutterTextWidth = gutterTextWidth
            self.codeLine = codeLine
            self.backgroundColor = backgroundColor
        }
    }

    private final class UnwrappedChunkData {
        let lines: [UnwrappedCodeLine]
        let lineHeight: CGFloat
        let baselineOffset: CGFloat
        let leadingPadding: CGFloat
        let gutterColumnWidth: CGFloat
        let gutterToCodeGap: CGFloat
        let gutterHairlineColor: UIColor
        let accessibilityLabel: String

        init(
            lines: [UnwrappedCodeLine],
            lineHeight: CGFloat,
            baselineOffset: CGFloat,
            leadingPadding: CGFloat,
            gutterColumnWidth: CGFloat,
            gutterToCodeGap: CGFloat,
            gutterHairlineColor: UIColor,
            accessibilityLabel: String
        ) {
            self.lines = lines
            self.lineHeight = lineHeight
            self.baselineOffset = baselineOffset
            self.leadingPadding = leadingPadding
            self.gutterColumnWidth = gutterColumnWidth
            self.gutterToCodeGap = gutterToCodeGap
            self.gutterHairlineColor = gutterHairlineColor
            self.accessibilityLabel = accessibilityLabel
        }
    }

    private final class UnwrappedChunkView: UIView {
        private var data: UnwrappedChunkData? = nil
        private var horizontalOffset: CGFloat = 0

        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            backgroundColor = .clear
            contentMode = .redraw
            isAccessibilityElement = true
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func configure(data: UnwrappedChunkData, horizontalOffset: CGFloat) {
            self.data = data
            self.horizontalOffset = horizontalOffset
            self.accessibilityLabel = data.accessibilityLabel
            setNeedsDisplay()
        }

        func setHorizontalOffset(_ offset: CGFloat) {
            guard abs(horizontalOffset - offset) >= 0.25 else { return }
            horizontalOffset = offset
            setNeedsDisplay()
        }

        override func draw(_ rect: CGRect) {
            guard let data, !data.lines.isEmpty, let ctx = UIGraphicsGetCurrentContext() else { return }
            let lineHeight = data.lineHeight
            let minRow = max(0, Int(floor(rect.minY / lineHeight)))
            let maxRow = min(data.lines.count - 1, Int(ceil(rect.maxY / lineHeight)))
            guard minRow <= maxRow else { return }

            let gutterRightX = data.leadingPadding + data.gutterColumnWidth - horizontalOffset
            let separatorX = gutterRightX + data.gutterToCodeGap * 0.5
            let codeOriginX = gutterRightX + data.gutterToCodeGap
            let drawGutter = gutterRightX > rect.minX - 4

            for idx in minRow...maxRow {
                let item = data.lines[idx]
                let rowY = CGFloat(idx) * lineHeight
                if let bg = item.backgroundColor {
                    bg.setFill()
                    UIRectFill(CGRect(x: 0, y: rowY, width: bounds.width, height: lineHeight))
                }
                let baselineY = rowY + data.baselineOffset

                if drawGutter {
                    ctx.saveGState()
                    ctx.translateBy(x: gutterRightX - item.gutterTextWidth, y: baselineY)
                    ctx.scaleBy(x: 1, y: -1)
                    ctx.textPosition = .zero
                    CTLineDraw(item.gutterLine, ctx)
                    ctx.restoreGState()
                }

                ctx.saveGState()
                ctx.translateBy(x: codeOriginX, y: baselineY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.textPosition = .zero
                CTLineDraw(item.codeLine, ctx)
                ctx.restoreGState()
            }

            if separatorX >= rect.minX - 1 && separatorX <= rect.maxX + 1 {
                let pixel = 1.0 / max(contentScaleFactor, 1.0)
                data.gutterHairlineColor.setFill()
                UIRectFill(CGRect(x: separatorX, y: rect.minY, width: pixel, height: rect.height))
            }
        }
    }

    private final class CodeChunkCell: UITableViewCell {
        static let reuseId = "OrbitCodeChunkCell"
        private let unwrappedView = UnwrappedChunkView()

        override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
            super.init(style: style, reuseIdentifier: reuseIdentifier)
            selectionStyle = .none
            backgroundColor = .clear
            contentView.backgroundColor = .clear

            unwrappedView.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(unwrappedView)

            NSLayoutConstraint.activate([
                unwrappedView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                unwrappedView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
                unwrappedView.topAnchor.constraint(equalTo: contentView.topAnchor),
                unwrappedView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
            ])
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func configure(data: UnwrappedChunkData, horizontalOffset: CGFloat) {
            unwrappedView.configure(data: data, horizontalOffset: horizontalOffset)
        }

        func setHorizontalOffset(_ offset: CGFloat) {
            unwrappedView.setHorizontalOffset(offset)
        }
    }

    private final class ChunkLoadingSpinnerCell: UITableViewCell {
        static let reuseId = "OrbitChunkLoadingSpinnerCell"
        private let spinner = UIActivityIndicatorView(style: .medium)

        override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
            super.init(style: style, reuseIdentifier: reuseIdentifier)
            selectionStyle = .none
            backgroundColor = .clear
            contentView.backgroundColor = .clear

            spinner.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(spinner)
            NSLayoutConstraint.activate([
                spinner.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
                spinner.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)
            ])
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func configure(tintColor: UIColor) {
            spinner.color = tintColor
            spinner.startAnimating()
        }
    }
}
