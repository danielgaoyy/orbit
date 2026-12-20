import Foundation
import OrbitAppleLogic

// MARK: - VT100 Editing, Wrapping, Tabbing, Erase & Batched Region Scrolling (`P3-MAC-INSP-01`)

extension OrbitTerminalVt100Core {
    mutating func applyHorizontalTab<B: OrbitTerminalTextBacking>(
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        let maxCol = max(0, viewportCols - 1)
        let nextTabStop = min(maxCol, ((cursorCol / 8) + 1) * 8)
        let delta = max(0, nextTabStop - cursorCol)

        // Keep the O(chunk) fast path alive when streaming `\t`-heavy output at the end of the primary buffer.
        if !isAlternateScreen
            && !hasCustomScrollRegion
            && isCursorAtLineEnd
            && cursorRow == lineIndex.trackedLineCount - 1
        {
            if delta > 0 {
                let spaces = String(repeating: " ", count: delta)
                let startVirtual = lineIndex.baseOffset + backing.utf16Length
                backing.append(spaces, style: OrbitTerminalRichStyle())
                lineIndex.didAppendSingleLine(utf16Length: delta)
                cursorCol = nextTabStop
                effect.recordDirtyVirtualRange(startVirtual..<(lineIndex.baseOffset + backing.utf16Length))
            }
            return
        }

        cursorCol = nextTabStop
        isCursorAtLineEnd = false
    }

    mutating func applyText<B: OrbitTerminalTextBacking>(
        _ chunk: String,
        style: OrbitTerminalRichStyle,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        guard !chunk.isEmpty else { return }

        // O(chunk) fast path when streaming sequentially at EOF with no custom scroll region and no line wrapping.
        if !isAlternateScreen
            && !hasCustomScrollRegion
            && isCursorAtLineEnd
            && cursorRow == lineIndex.trackedLineCount - 1,
           let finalCol = fastPathFinalColumnIfFitsViewport(chunk, startingCol: cursorCol)
        {
            let startVirtual = lineIndex.baseOffset + backing.utf16Length
            backing.append(chunk, style: style)
            lineIndex.didAppendText(chunk)
            cursorRow = lineIndex.trackedLineCount - 1
            cursorCol = finalCol
            let endVirtual = lineIndex.baseOffset + backing.utf16Length
            effect.recordDirtyVirtualRange(startVirtual..<endVirtual)
            return
        }

        let segments = chunk.split(separator: "\n", omittingEmptySubsequences: false)
        for (idx, sub) in segments.enumerated() {
            if !sub.isEmpty {
                writeWrappedLineSegment(String(sub), style: style, backing: &backing, effect: &effect)
            }
            if idx + 1 < segments.count {
                applyNewline(backing: &backing, effect: &effect)
            }
        }
    }

    /// Checks whether `chunk` fits within `viewportCols` on every line without needing wrap-splitting.
    /// Returns the resulting `cursorCol` if it fits, or `nil` if any line requires wrapping at `viewportCols`.
    private func fastPathFinalColumnIfFitsViewport(_ chunk: String, startingCol: Int) -> Int? {
        let cols = max(1, viewportCols)
        var col = startingCol
        if col >= cols { return nil }

        var isSimpleAscii = true
        for b in chunk.utf8 {
            if b == 0x0A {
                col = 0
            } else if b >= 0x20 && b < 0x7F {
                col += 1
                if col > cols { return nil }
            } else {
                isSimpleAscii = false
                break
            }
        }
        if isSimpleAscii {
            return col
        }

        col = startingCol
        for ch in chunk {
            if ch == "\n" {
                col = 0
            } else {
                let w = Self.cellWidth(of: ch)
                if col + w > cols { return nil }
                col += w
            }
        }
        return col
    }

    /// Splits a single-line segment cleanly at `viewportCols` boundaries using Unicode East Asian cell widths.
    private mutating func writeWrappedLineSegment<B: OrbitTerminalTextBacking>(
        _ segment: String,
        style: OrbitTerminalRichStyle,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        let cols = max(1, viewportCols)
        let totalWidth = Self.displayWidth(of: segment)
        if cursorCol < cols && cursorCol + totalWidth <= cols {
            writeSingleLineSegment(segment, segmentCellWidth: totalWidth, style: style, backing: &backing, effect: &effect)
            return
        }

        var remainingStart = segment.startIndex
        while remainingStart < segment.endIndex {
            if cursorCol >= cols {
                applyNewline(backing: &backing, effect: &effect)
            }
            var idx = remainingStart
            var pieceWidth = 0
            let budget = max(1, cols - cursorCol)

            while idx < segment.endIndex {
                let w = Self.cellWidth(of: segment[idx])
                if pieceWidth + w > budget {
                    if pieceWidth == 0 {
                        if cursorCol > 0 && w <= cols {
                            // Wide CJK/emoji char at last column wraps cleanly to the next line.
                            break
                        }
                        pieceWidth += w
                        idx = segment.index(after: idx)
                    }
                    break
                }
                pieceWidth += w
                idx = segment.index(after: idx)
            }

            if idx > remainingStart {
                let piece = String(segment[remainingStart..<idx])
                writeSingleLineSegment(piece, segmentCellWidth: pieceWidth, style: style, backing: &backing, effect: &effect)
                remainingStart = idx
            }

            if remainingStart < segment.endIndex {
                applyNewline(backing: &backing, effect: &effect)
            }
        }
    }

    mutating func ensureLineExists<B: OrbitTerminalTextBacking>(
        _ targetRow: Int,
        backing: inout B
    ) where B.Snapshot == Snapshot {
        while lineIndex.trackedLineCount <= targetRow {
            backing.append("\n", style: OrbitTerminalRichStyle())
            lineIndex.didAppendNewLine()
        }
    }

    mutating func applyIndexDown<B: OrbitTerminalTextBacking>(
        preserveColumn: Bool,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        let regionTop = viewportOriginRow + effectiveScrollTopOffset
        let regionBottom = viewportOriginRow + effectiveScrollBottomOffset

        if (isAlternateScreen || hasCustomScrollRegion) && cursorRow == regionBottom {
            scrollRegionUp(
                topRow: regionTop,
                bottomRow: regionBottom,
                lines: 1,
                backing: &backing,
                effect: &effect
            )
            if !preserveColumn {
                cursorCol = 0
            }
            isCursorAtLineEnd = false
            return
        }

        if cursorRow + 1 < lineIndex.trackedLineCount {
            cursorRow += 1
            if !preserveColumn {
                cursorCol = 0
            }
            isCursorAtLineEnd = false
            return
        }

        ensureLineExists(cursorRow, backing: &backing)
        backing.append("\n", style: OrbitTerminalRichStyle())
        lineIndex.didAppendNewLine()
        cursorRow = lineIndex.trackedLineCount - 1
        if !preserveColumn {
            cursorCol = 0
        }
        isCursorAtLineEnd = (cursorCol == 0)
    }

    mutating func applyNewline<B: OrbitTerminalTextBacking>(
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        applyIndexDown(preserveColumn: false, backing: &backing, effect: &effect)
    }

    mutating func scrollRegionUp<B: OrbitTerminalTextBacking>(
        topRow: Int,
        bottomRow: Int,
        lines: Int,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        guard bottomRow >= topRow, topRow >= 0, lines > 0 else { return }
        ensureLineExists(bottomRow, backing: &backing)
        let regionHeight = bottomRow - topRow + 1
        let steps = min(lines, regionHeight)
        guard let topRange = lineIndex.lineRange(at: topRow),
              let bottomRange = lineIndex.lineRange(at: bottomRow) else {
            return
        }

        if steps >= regionHeight {
            let replaceRange = NSRange(
                location: topRange.location,
                length: max(0, NSMaxRange(bottomRange) - topRange.location)
            )
            let blankRegion = String(repeating: "\n", count: max(0, regionHeight - 1))
            backing.replaceCharacters(in: replaceRange, with: blankRegion, style: OrbitTerminalRichStyle())
            lineIndex.didClearLines(in: topRow...bottomRow)
        } else if let lastRemovedRange = lineIndex.lineRange(at: topRow + steps - 1) {
            let deleteStart = topRange.location
            let deleteEnd = min(backing.utf16Length, NSMaxRange(lastRemovedRange) + 1)
            let deleteLen = max(0, deleteEnd - deleteStart)
            if deleteLen > 0 {
                backing.deleteCharacters(in: NSRange(location: deleteStart, length: deleteLen))
            }
            let insertLoc = min(backing.utf16Length, max(0, NSMaxRange(bottomRange) - deleteLen))
            backing.insert(String(repeating: "\n", count: steps), atUtf16Location: insertLoc, style: OrbitTerminalRichStyle())
            lineIndex.didScrollRegionUp(topRow: topRow, bottomRow: bottomRow, steps: steps)
        }

        isCursorAtLineEnd = false
        effect.didMutateExistingRange = true
    }

    mutating func scrollRegionDown<B: OrbitTerminalTextBacking>(
        topRow: Int,
        bottomRow: Int,
        lines: Int,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        guard bottomRow >= topRow, topRow >= 0, lines > 0 else { return }
        ensureLineExists(bottomRow, backing: &backing)
        let regionHeight = bottomRow - topRow + 1
        let steps = min(lines, regionHeight)
        guard let topRange = lineIndex.lineRange(at: topRow),
              let bottomRange = lineIndex.lineRange(at: bottomRow) else {
            return
        }

        if steps >= regionHeight {
            let replaceRange = NSRange(
                location: topRange.location,
                length: max(0, NSMaxRange(bottomRange) - topRange.location)
            )
            let blankRegion = String(repeating: "\n", count: max(0, regionHeight - 1))
            backing.replaceCharacters(in: replaceRange, with: blankRegion, style: OrbitTerminalRichStyle())
            lineIndex.didClearLines(in: topRow...bottomRow)
        } else if let firstRemovedRange = lineIndex.lineRange(at: bottomRow - steps + 1) {
            let deleteStart = max(0, firstRemovedRange.location - 1)
            let deleteEnd = min(backing.utf16Length, NSMaxRange(bottomRange))
            let deleteLen = max(0, deleteEnd - deleteStart)
            if deleteLen > 0 {
                backing.deleteCharacters(in: NSRange(location: deleteStart, length: deleteLen))
            }
            let insertLoc = min(backing.utf16Length, topRange.location)
            backing.insert(String(repeating: "\n", count: steps), atUtf16Location: insertLoc, style: OrbitTerminalRichStyle())
            lineIndex.didScrollRegionDown(topRow: topRow, bottomRow: bottomRow, steps: steps)
        }

        isCursorAtLineEnd = false
        effect.didMutateExistingRange = true
    }

    mutating func applyInsertLines<B: OrbitTerminalTextBacking>(
        count: Int,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        let regionTop = viewportOriginRow + effectiveScrollTopOffset
        let regionBottom = viewportOriginRow + effectiveScrollBottomOffset
        guard cursorRow >= regionTop, cursorRow <= regionBottom else { return }
        scrollRegionDown(
            topRow: cursorRow,
            bottomRow: regionBottom,
            lines: count,
            backing: &backing,
            effect: &effect
        )
    }

    mutating func applyDeleteLines<B: OrbitTerminalTextBacking>(
        count: Int,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        let regionTop = viewportOriginRow + effectiveScrollTopOffset
        let regionBottom = viewportOriginRow + effectiveScrollBottomOffset
        guard cursorRow >= regionTop, cursorRow <= regionBottom else { return }
        scrollRegionUp(
            topRow: cursorRow,
            bottomRow: regionBottom,
            lines: count,
            backing: &backing,
            effect: &effect
        )
    }

    private mutating func writeSingleLineSegment<B: OrbitTerminalTextBacking>(
        _ segment: String,
        segmentCellWidth: Int,
        style: OrbitTerminalRichStyle,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        ensureLineExists(cursorRow, backing: &backing)
        guard let lineRange = lineIndex.lineRange(at: cursorRow) else { return }

        if lineRange.length == 0 && cursorCol == 0 && cursorRow == lineIndex.trackedLineCount - 1 {
            let startVirtual = lineIndex.baseOffset + backing.utf16Length
            backing.append(segment, style: style)
            lineIndex.didAppendSingleLine(utf16Length: segment.utf16.count)
            cursorCol = segmentCellWidth
            isCursorAtLineEnd = true
            effect.recordDirtyVirtualRange(startVirtual..<(lineIndex.baseOffset + backing.utf16Length))
            return
        }

        let lineStr = backing.substring(in: lineRange)
        let plan = Self.overwritePlan(in: lineStr, startCellCol: cursorCol, writeCellWidth: segmentCellWidth)

        if plan.padSpaces > 0 {
            let spaces = String(repeating: " ", count: plan.padSpaces)
            let lineEndLoc = lineRange.location + lineRange.length
            backing.insert(spaces, atUtf16Location: lineEndLoc, style: OrbitTerminalRichStyle())
            lineIndex.didReplaceInSingleLine(row: cursorRow, oldUtf16Length: 0, newUtf16Length: plan.padSpaces)
        }

        let finalSegment: String
        if plan.leadingSplitSpace || plan.trailingSplitSpace {
            finalSegment = (plan.leadingSplitSpace ? " " : "") + segment + (plan.trailingSplitSpace ? " " : "")
        } else {
            finalSegment = segment
        }
        let finalUtf16 = finalSegment.utf16.count

        let targetLoc = lineRange.location + plan.localReplaceRange.location + plan.padSpaces
        let replaceRange = NSRange(location: targetLoc, length: plan.localReplaceRange.length)
        if replaceRange.length > 0 {
            backing.replaceCharacters(in: replaceRange, with: finalSegment, style: style)
            effect.didMutateExistingRange = true
        } else {
            backing.insert(finalSegment, atUtf16Location: targetLoc, style: style)
            if cursorRow < lineIndex.trackedLineCount - 1 {
                effect.didMutateExistingRange = true
            }
        }
        lineIndex.didReplaceInSingleLine(
            row: cursorRow,
            oldUtf16Length: replaceRange.length,
            newUtf16Length: finalUtf16
        )

        let virtualStart = lineIndex.baseOffset + targetLoc
        effect.recordDirtyVirtualRange(virtualStart..<(virtualStart + finalUtf16))

        cursorCol += segmentCellWidth
        isCursorAtLineEnd = (cursorRow == lineIndex.trackedLineCount - 1) && (cursorCol >= plan.newLineCellWidth)
    }

    mutating func applyEraseInLine<B: OrbitTerminalTextBacking>(
        mode: Int,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        guard let lineRange = lineIndex.lineRange(at: cursorRow), lineRange.length > 0 else { return }
        switch mode {
        case 0:
            let lineStr = backing.substring(in: lineRange)
            let localUtf16Start = Self.utf16Offset(ofCharColumn: cursorCol, in: lineStr)
            let deleteLen = max(0, lineRange.length - localUtf16Start)
            if deleteLen > 0 {
                backing.deleteCharacters(in: NSRange(location: lineRange.location + localUtf16Start, length: deleteLen))
                lineIndex.didReplaceInSingleLine(row: cursorRow, oldUtf16Length: deleteLen, newUtf16Length: 0)
                effect.didMutateExistingRange = true
            }
            if cursorRow == lineIndex.trackedLineCount - 1 {
                let lineWidth = Self.displayWidth(of: lineStr)
                let remainingCols = lineWidth >= cursorCol ? cursorCol : lineWidth
                isCursorAtLineEnd = (cursorCol == remainingCols)
            }

        case 1:
            let lineStr = backing.substring(in: lineRange)
            let lineWidth = Self.displayWidth(of: lineStr)
            let eraseCols = min(lineWidth, cursorCol + 1)
            guard eraseCols > 0 else { return }
            let localUtf16End = Self.utf16Offset(ofCharColumn: eraseCols, in: lineStr)
            let spaces = String(repeating: " ", count: eraseCols)
            backing.replaceCharacters(
                in: NSRange(location: lineRange.location, length: localUtf16End),
                with: spaces,
                style: OrbitTerminalRichStyle()
            )
            lineIndex.didReplaceInSingleLine(row: cursorRow, oldUtf16Length: localUtf16End, newUtf16Length: eraseCols)
            isCursorAtLineEnd = false
            effect.didMutateExistingRange = true

        case 2:
            backing.deleteCharacters(in: lineRange)
            lineIndex.didReplaceInSingleLine(row: cursorRow, oldUtf16Length: lineRange.length, newUtf16Length: 0)
            isCursorAtLineEnd = (cursorRow == lineIndex.trackedLineCount - 1 && cursorCol == 0)
            effect.didMutateExistingRange = true

        default:
            break
        }
    }

    mutating func applyEraseInDisplay<B: OrbitTerminalTextBacking>(
        mode: Int,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        switch mode {
        case 0:
            guard let lineRange = lineIndex.lineRange(at: cursorRow) else { return }
            let lineStr = backing.substring(in: lineRange)
            let localUtf16Start = Self.utf16Offset(ofCharColumn: cursorCol, in: lineStr)
            let deleteStart = lineRange.location + localUtf16Start
            let deleteLen = max(0, backing.utf16Length - deleteStart)
            if deleteLen > 0 {
                backing.deleteCharacters(in: NSRange(location: deleteStart, length: deleteLen))
                lineIndex.didTruncate(atRow: cursorRow, keepingUtf16LengthInRow: localUtf16Start)
                effect.didMutateExistingRange = true
            }
            isCursorAtLineEnd = (cursorCol <= Self.displayWidth(of: lineStr))

        case 1:
            let origin = viewportOriginRow
            let upper = min(cursorRow, lineIndex.trackedLineCount)
            if origin < upper {
                for r in origin..<upper {
                    if let range = lineIndex.lineRange(at: r), range.length > 0 {
                        backing.deleteCharacters(in: range)
                        lineIndex.didReplaceInSingleLine(row: r, oldUtf16Length: range.length, newUtf16Length: 0)
                        effect.didMutateExistingRange = true
                    }
                }
            }
            if cursorRow < lineIndex.trackedLineCount {
                applyEraseInLine(mode: 1, backing: &backing, effect: &effect)
            }

        case 2:
            let origin = viewportOriginRow
            if isAlternateScreen {
                if backing.utf16Length > 0 {
                    backing.clearAll()
                    effect.didMutateExistingRange = true
                }
                lineIndex.reset()
                isCursorAtLineEnd = (cursorRow == 0 && cursorCol == 0)
            } else if origin == 0 {
                if backing.utf16Length > 0 {
                    backing.clearAll()
                    effect.didMutateExistingRange = true
                }
                lineIndex.reset()
                effect.didResetPrimary = true
                trimmedLineOffset = 0
                isCursorAtLineEnd = (cursorRow == 0 && cursorCol == 0)
            } else if let originRange = lineIndex.lineRange(at: origin) {
                // Preserve scrollback (`0..<origin`) and replace the visible viewport with blank lines
                // so `lineIndex.trackedLineCount` never shrinks backwards into scrollback history.
                let viewportLineCount = max(viewportRows, lineIndex.trackedLineCount - origin)
                let replaceRange = NSRange(
                    location: originRange.location,
                    length: max(0, backing.utf16Length - originRange.location)
                )
                let blankViewport = String(repeating: "\n", count: max(0, viewportLineCount - 1))
                backing.replaceCharacters(in: replaceRange, with: blankViewport, style: OrbitTerminalRichStyle())
                lineIndex.didResetTailToBlankLines(fromRow: origin, lineCount: viewportLineCount)
                effect.didMutateExistingRange = true
                isCursorAtLineEnd = (cursorRow == lineIndex.trackedLineCount - 1 && cursorCol == 0)
            }

        case 3:
            if backing.utf16Length > 0 || lineIndex.trackedLineCount > 1 {
                effect.didMutateExistingRange = true
            }
            backing.clearAll()
            lineIndex.reset()
            cursorRow = 0
            cursorCol = 0
            isCursorAtLineEnd = true
            if !isAlternateScreen {
                trimmedLineOffset = 0
                effect.didResetPrimary = true
            }

        default:
            break
        }
    }

    mutating func applyDeleteCharacters<B: OrbitTerminalTextBacking>(
        count: Int,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        guard let lineRange = lineIndex.lineRange(at: cursorRow), lineRange.length > 0 else { return }
        let lineStr = backing.substring(in: lineRange)
        let lineWidth = Self.displayWidth(of: lineStr)
        guard cursorCol < lineWidth else { return }
        let startUtf16 = Self.utf16Offset(ofCharColumn: cursorCol, in: lineStr)
        let endCol = min(lineWidth, cursorCol + count)
        let endUtf16 = Self.utf16Offset(ofCharColumn: endCol, in: lineStr)
        let deleteLen = max(0, endUtf16 - startUtf16)
        guard deleteLen > 0 else { return }
        backing.deleteCharacters(in: NSRange(location: lineRange.location + startUtf16, length: deleteLen))
        lineIndex.didReplaceInSingleLine(row: cursorRow, oldUtf16Length: deleteLen, newUtf16Length: 0)
        isCursorAtLineEnd = false
        effect.didMutateExistingRange = true
    }

    mutating func applyInsertCharacters<B: OrbitTerminalTextBacking>(
        count: Int,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        ensureLineExists(cursorRow, backing: &backing)
        guard let lineRange = lineIndex.lineRange(at: cursorRow) else { return }
        let lineStr = backing.substring(in: lineRange)
        let lineWidth = Self.displayWidth(of: lineStr)
        let clampedCount = min(count, max(1, viewportCols))
        let startUtf16 = Self.utf16Offset(ofCharColumn: min(cursorCol, lineWidth), in: lineStr)
        let spaces = String(repeating: " ", count: clampedCount)
        backing.insert(spaces, atUtf16Location: lineRange.location + startUtf16, style: OrbitTerminalRichStyle())
        lineIndex.didReplaceInSingleLine(row: cursorRow, oldUtf16Length: 0, newUtf16Length: clampedCount)
        isCursorAtLineEnd = false
        effect.didMutateExistingRange = true
    }

    mutating func applyEraseCharacters<B: OrbitTerminalTextBacking>(
        count: Int,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        guard let lineRange = lineIndex.lineRange(at: cursorRow), lineRange.length > 0 else { return }
        let lineStr = backing.substring(in: lineRange)
        let lineWidth = Self.displayWidth(of: lineStr)
        guard cursorCol < lineWidth else { return }
        let eraseCount = min(count, lineWidth - cursorCol)
        let startUtf16 = Self.utf16Offset(ofCharColumn: cursorCol, in: lineStr)
        let endUtf16 = Self.utf16Offset(ofCharColumn: cursorCol + eraseCount, in: lineStr)
        let replaceLen = max(0, endUtf16 - startUtf16)
        guard replaceLen > 0 else { return }
        let spaces = String(repeating: " ", count: eraseCount)
        backing.replaceCharacters(
            in: NSRange(location: lineRange.location + startUtf16, length: replaceLen),
            with: spaces,
            style: OrbitTerminalRichStyle()
        )
        lineIndex.didReplaceInSingleLine(row: cursorRow, oldUtf16Length: replaceLen, newUtf16Length: eraseCount)
        isCursorAtLineEnd = false
        effect.didMutateExistingRange = true
    }

    private struct OverwritePlan {
        let padSpaces: Int
        let localReplaceRange: NSRange
        let newLineCellWidth: Int
        let leadingSplitSpace: Bool
        let trailingSplitSpace: Bool
    }

    private static func overwritePlan(in lineStr: String, startCellCol: Int, writeCellWidth: Int) -> OverwritePlan {
        var currentCol = 0
        var startIdx: String.Index? = nil
        var endIdx: String.Index? = nil
        var leadingSplit = false
        var trailingSplit = false
        let targetEndCol = startCellCol + writeCellWidth

        var idx = lineStr.startIndex
        while idx < lineStr.endIndex {
            let w = cellWidth(of: lineStr[idx])
            let nextCol = currentCol + w
            if startIdx == nil {
                if currentCol == startCellCol {
                    startIdx = idx
                } else if currentCol < startCellCol && nextCol > startCellCol {
                    startIdx = idx
                    leadingSplit = true
                }
            }
            if endIdx == nil {
                if currentCol == targetEndCol {
                    endIdx = idx
                } else if currentCol < targetEndCol && nextCol > targetEndCol {
                    endIdx = lineStr.index(after: idx)
                    trailingSplit = true
                }
            }
            currentCol = nextCol
            idx = lineStr.index(after: idx)
        }

        if startCellCol >= currentCol {
            return OverwritePlan(
                padSpaces: startCellCol - currentCol,
                localReplaceRange: NSRange(location: lineStr.utf16.count, length: 0),
                newLineCellWidth: startCellCol + writeCellWidth,
                leadingSplitSpace: false,
                trailingSplitSpace: false
            )
        }
        let resolvedStart = startIdx ?? lineStr.endIndex
        let resolvedEnd = endIdx ?? lineStr.endIndex
        let utf16Start = lineStr.utf16.distance(from: lineStr.startIndex, to: resolvedStart)
        let utf16End = lineStr.utf16.distance(from: lineStr.startIndex, to: resolvedEnd)
        return OverwritePlan(
            padSpaces: 0,
            localReplaceRange: NSRange(location: utf16Start, length: max(0, utf16End - utf16Start)),
            newLineCellWidth: max(currentCol, targetEndCol),
            leadingSplitSpace: leadingSplit,
            trailingSplitSpace: trailingSplit
        )
    }
}
