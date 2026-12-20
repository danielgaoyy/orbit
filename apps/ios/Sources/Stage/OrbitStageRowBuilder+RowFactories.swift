import Foundation

// MARK: - Block-Level Flattening, Stable Keying & FNV-1a Content Digests

extension OrbitStageRowBuilder {
    static func appendAssistantMessageRows(
        item: FfiTimelineItem,
        turn: FfiStageTurn,
        nextSpacing: (StageDisplayRowSpacing) -> StageDisplayRowSpacing,
        append: (String, FfiStageTurn, StageDisplayRowSpacing, StageDisplayRowKind) -> Void
    ) {
        guard case let .assistantMessage(_, _, text, isMsgStreaming, blocks, _) = item else { return }
        let itemKey = stableItemKey(item)

        if blocks.isEmpty {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let version = "raw:\(trimmed.utf8.count):\(trimmed.hashValue)"
            append(
                "md::\(itemKey)::raw",
                turn,
                nextSpacing(.sectionGap),
                .markdownBlock(
                    blocks: [],
                    fallbackText: text,
                    isStreaming: isMsgStreaming,
                    blockVersion: version
                )
            )
            return
        }

        // Split heavy blocks (code, diagram, table, math, quote, checklist, hr) into their own
        // virtualized rows while batching adjacent prose blocks (up to 4) for smooth selection.
        var proseChunk: [FfiRichBlock] = []
        var chunkIndex = 0

        func flushProseChunk() {
            guard !proseChunk.isEmpty else { return }
            let version = blockChunkVersion(proseChunk)
            let spacing: StageDisplayRowSpacing = chunkIndex == 0 ? .sectionGap : .blockGap
            append(
                "md::\(itemKey)::p\(chunkIndex)",
                turn,
                nextSpacing(spacing),
                .markdownBlock(
                    blocks: proseChunk,
                    fallbackText: "",
                    isStreaming: isMsgStreaming,
                    blockVersion: version
                )
            )
            chunkIndex += 1
            proseChunk.removeAll(keepingCapacity: true)
        }

        for (bIdx, block) in blocks.enumerated() {
            switch block {
            case .heading, .paragraph:
                proseChunk.append(block)
                if proseChunk.count >= 4 {
                    flushProseChunk()
                }
            case let .listItem(_, _, checked, _, _):
                if checked != nil {
                    flushProseChunk()
                    let version = blockChunkVersion([block])
                    let spacing: StageDisplayRowSpacing = chunkIndex == 0 ? .sectionGap : .blockGap
                    append(
                        "md::\(itemKey)::chk-\(bIdx)",
                        turn,
                        nextSpacing(spacing),
                        .markdownBlock(blocks: [block], fallbackText: "", isStreaming: isMsgStreaming, blockVersion: version)
                    )
                    chunkIndex += 1
                } else {
                    proseChunk.append(block)
                    if proseChunk.count >= 4 {
                        flushProseChunk()
                    }
                }
            case let .codeBlock(language, rawCode, lines, rustDiagramKind, contentHash):
                flushProseChunk()
                let spacing: StageDisplayRowSpacing = chunkIndex == 0 ? .sectionGap : .blockGap
                let resolvedDiagramKind: FfiDiagramKind? = {
                    switch rustDiagramKind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                    case "mermaid": return .mermaid
                    case "svg": return .svg
                    case "graphviz", "dot": return .graphviz
                    default:
                        return contentHash.isEmpty ? OrbitDiagramClassifier.detect(language: language, source: rawCode) : nil
                    }
                }()
                if let diagramKind = resolvedDiagramKind {
                    append(
                        "diag::\(itemKey)::b\(bIdx)",
                        turn,
                        nextSpacing(spacing),
                        .diagram(
                            kind: diagramKind,
                            language: language,
                            rawCode: rawCode,
                            lines: lines,
                            isStreaming: isMsgStreaming,
                            contentHash: contentHash
                        )
                    )
                } else {
                    let version = blockChunkVersion([block])
                    append(
                        "md::\(itemKey)::code-\(bIdx)",
                        turn,
                        nextSpacing(spacing),
                        .markdownBlock(blocks: [block], fallbackText: "", isStreaming: isMsgStreaming, blockVersion: version)
                    )
                }
                chunkIndex += 1
            case .table, .mathBlock, .media, .blockQuote, .horizontalRule:
                flushProseChunk()
                let version = blockChunkVersion([block])
                let spacing: StageDisplayRowSpacing = chunkIndex == 0 ? .sectionGap : .blockGap
                append(
                    "md::\(itemKey)::blk-\(bIdx)",
                    turn,
                    nextSpacing(spacing),
                    .markdownBlock(blocks: [block], fallbackText: "", isStreaming: isMsgStreaming, blockVersion: version)
                )
                chunkIndex += 1
            }
        }
        flushProseChunk()
    }

    // MARK: - Stable Key Helpers (Never Volatile `turn.key`)

    static func stableItemKey(_ item: FfiTimelineItem) -> String {
        switch item {
        case let .userPrompt(seq, id, _, _, _, _, _, _, _):
            return id.isEmpty ? "up-s\(seq)" : "up-\(id)"
        case let .assistantThinking(seq, id, _, _, _):
            return id.isEmpty ? "th-s\(seq)" : "th-\(id)"
        case let .assistantMessage(seq, id, _, _, _, _):
            return id.isEmpty ? "am-s\(seq)" : "am-\(id)"
        case let .toolCall(seq, callId, _, _, _, _, _, _, _):
            return callId.isEmpty ? "tc-s\(seq)" : "tc-\(callId)"
        case let .permissionRequest(seq, id, _, _, _, _, _, _, _, _, _):
            return id.isEmpty ? "pr-s\(seq)" : "pr-\(id)"
        case let .questionRequest(seq, id, _, _, _):
            return id.isEmpty ? "qr-s\(seq)" : "qr-\(id)"
        case let .notice(seq, _, msg, _, _):
            return "nt-s\(seq)-\(msg.utf8.count)"
        case let .agentMessage(seq, id, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
            return id.isEmpty ? "ag-s\(seq)" : "ag-\(id)"
        }
    }

    static func stableTurnAnchorKey(for turn: FfiStageTurn) -> String {
        if let prompt = turn.userPrompt {
            return stableItemKey(prompt)
        }
        if let reply = turn.terminalReply ?? turn.lastAssistantReply {
            return stableItemKey(reply)
        }
        if let agentMsg = turn.agentMessage {
            return stableItemKey(agentMsg)
        }
        if let firstStep = turn.foldedSteps.first {
            return stableItemKey(firstStep)
        }
        return "seq-\(turn.anchorSeq)"
    }

    /// Anchors settled tail rows (`changes::`, `footer::`) to the tail-most immutable item so
    /// prepending a previously unloaded `userPrompt` onto the head of a turn preserves row IDs.
    static func stableTurnTailAnchorKey(for turn: FfiStageTurn) -> String {
        if let reply = turn.terminalReply ?? turn.lastAssistantReply {
            return stableItemKey(reply)
        }
        if let lastStep = turn.foldedSteps.last {
            return stableItemKey(lastStep)
        }
        for segment in (turn.displaySegments ?? turn.liveSegments).reversed() {
            switch segment {
            case let .assistantMessage(_, item),
                 let .agentMessage(_, item),
                 let .notice(_, item):
                return stableItemKey(item)
            case let .stepGroup(_, _, items, _, _, _, _, _, _, _, _, _):
                if let lastItem = items.last {
                    return stableItemKey(lastItem)
                }
            case .compaction, .wakeup:
                continue
            }
        }
        if let lastNotice = turn.notices.last {
            return stableItemKey(lastNotice)
        }
        return stableTurnAnchorKey(for: turn)
    }

    static func stableSegmentKey(_ segKey: String, fallbackAnchor: String, index: Int, tag: String) -> String {
        let trimmed = segKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.contains("turn-init-") {
            return "\(fallbackAnchor)-\(tag)\(index)"
        }
        return trimmed
    }

    static func effectiveDisplaySegments(
        for turn: FfiStageTurn,
        isPersonalAgentSession: Bool = false
    ) -> [FfiTurnLiveSegment] {
        if isPersonalAgentSession {
            return turn.liveSegments
        }
        return turn.displaySegments ?? turn.liveSegments
    }

    static func turnHasSteps(_ turn: FfiStageTurn, isPersonalAgentSession: Bool = false) -> Bool {
        if !turn.foldedSteps.isEmpty { return true }
        return effectiveDisplaySegments(for: turn, isPersonalAgentSession: isPersonalAgentSession).contains { segment in
            if case .stepGroup = segment { return true }
            return false
        }
    }

    static func computeTrailingActivityLabel(
        turn: FfiStageTurn,
        rawSegments: [FfiTurnLiveSegment],
        isTurnActive: Bool,
        agentStatusLabel: String?,
        hasLiveBackgroundTasks: Bool
    ) -> String? {
        OrbitStageLocalization.trailingActivityLabel(
            rawSegments: rawSegments,
            isTurnActive: isTurnActive,
            agentStatusLabel: agentStatusLabel,
            hasLiveBackgroundTasks: hasLiveBackgroundTasks
        )
    }

    static func resolveFooterReplyText(turn: FfiStageTurn) -> String? {
        if let precomputed = turn.footerReplyText?.trimmingCharacters(in: .whitespacesAndNewlines), !precomputed.isEmpty {
            return precomputed
        }
        guard let replyItem = turn.terminalReply ?? turn.lastAssistantReply,
              case let .assistantMessage(_, _, text, _, blocks, _) = replyItem else {
            return nil
        }
        let resolved = extractPlainReplyText(text: text, blocks: blocks)
        return resolved.isEmpty ? nil : resolved
    }

    private static func extractPlainReplyText(text: String, blocks: [FfiRichBlock]) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        var parts: [String] = []
        for block in blocks {
            switch block {
            case let .heading(_, spans),
                 let .paragraph(spans),
                 let .listItem(_, _, _, _, spans),
                 let .blockQuote(spans):
                let joined = spans.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                if !joined.isEmpty { parts.append(joined) }
            case let .codeBlock(_, rawCode, _, _, _):
                let clean = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { parts.append(clean) }
            case let .mathBlock(tex, _, _, _):
                let clean = tex.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { parts.append("$$\n\(clean)\n$$") }
            case let .media(url, alt, _, _):
                let label = alt.trimmingCharacters(in: .whitespacesAndNewlines)
                parts.append(label.isEmpty ? url : "\(label) (\(url))")
            case let .table(_, headers, rows):
                let headerLine = headers.map { $0.spans.map(\.text).joined() }.joined(separator: " | ")
                if !headerLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    parts.append(headerLine)
                }
                for r in rows {
                    let rowLine = r.cells.map { $0.spans.map(\.text).joined() }.joined(separator: " | ")
                    if !rowLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        parts.append(rowLine)
                    }
                }
            case .horizontalRule:
                break
            }
        }
        return parts.joined(separator: "\n\n")
    }

    // MARK: - FNV-1a 64-bit Digests for O(1) Equatable Diffing

    private static let fnv64OffsetBasis: UInt64 = 0xcbf29ce484222325
    private static let fnv64Prime: UInt64 = 0x00000100000001b3

    @inline(__always)
    private static func fnvMixByte(_ hash: inout UInt64, _ byte: UInt8) {
        hash ^= UInt64(byte)
        hash &*= fnv64Prime
    }

    @inline(__always)
    private static func fnvMixUInt64(_ hash: inout UInt64, _ value: UInt64) {
        var v = value
        for _ in 0..<8 {
            fnvMixByte(&hash, UInt8(truncatingIfNeeded: v))
            v >>= 8
        }
    }

    private static func fnvMixString(_ hash: inout UInt64, _ text: String) {
        fnvMixUInt64(&hash, UInt64(text.utf8.count))
        for b in text.utf8 {
            fnvMixByte(&hash, b)
        }
    }

    private static func fnvMixOptionalString(_ hash: inout UInt64, _ text: String?) {
        if let text {
            fnvMixByte(&hash, 1)
            fnvMixString(&hash, text)
        } else {
            fnvMixByte(&hash, 0)
        }
    }

    private static func fnvMixToolCallDetail(_ hash: inout UInt64, _ detail: FfiToolCallDetail) {
        switch detail {
        case let .shell(command, cwd, exitCode, outputPreview):
            fnvMixByte(&hash, 1)
            fnvMixString(&hash, command)
            fnvMixOptionalString(&hash, cwd)
            if let exitCode {
                fnvMixByte(&hash, 1)
                fnvMixUInt64(&hash, UInt64(bitPattern: Int64(exitCode)))
            } else {
                fnvMixByte(&hash, 0)
            }
            fnvMixOptionalString(&hash, outputPreview)
        case let .fileRead(path, startLine, endLine):
            fnvMixByte(&hash, 2)
            fnvMixString(&hash, path)
            fnvMixUInt64(&hash, UInt64(startLine ?? 0))
            fnvMixUInt64(&hash, UInt64(endLine ?? 0))
        case let .fileEdit(path, unifiedDiff):
            fnvMixByte(&hash, 3)
            fnvMixString(&hash, path)
            fnvMixOptionalString(&hash, unifiedDiff)
        case let .search(query, scope):
            fnvMixByte(&hash, 4)
            fnvMixString(&hash, query)
            fnvMixOptionalString(&hash, scope)
        case let .subagent(childAgentId, role, promptPreview):
            fnvMixByte(&hash, 5)
            fnvMixOptionalString(&hash, childAgentId)
            fnvMixString(&hash, role)
            fnvMixString(&hash, promptPreview)
        case let .generic(toolName, argumentsJson):
            fnvMixByte(&hash, 6)
            fnvMixString(&hash, toolName)
            fnvMixString(&hash, argumentsJson)
        }
    }

    private static func fnvMixRetryNotice(_ hash: inout UInt64, _ retry: FfiRetryNotice?) {
        guard let retry else {
            fnvMixByte(&hash, 0)
            return
        }
        fnvMixByte(&hash, 1)
        fnvMixUInt64(&hash, UInt64(retry.attempt))
        fnvMixUInt64(&hash, UInt64(retry.maxAttempts ?? 0))
        fnvMixUInt64(&hash, UInt64(retry.mergedCount))
        fnvMixByte(&hash, retry.recovered ? 1 : 0)
        fnvMixString(&hash, retry.summary)
        fnvMixString(&hash, retry.detail)
    }

    private static func fnvMixSpans(_ hash: inout UInt64, _ spans: [FfiInlineSpan], totalBytes: inout Int) {
        fnvMixUInt64(&hash, UInt64(spans.count))
        for span in spans {
            totalBytes &+= span.text.utf8.count
            var flags: UInt8 = 0
            if span.bold { flags |= 1 << 0 }
            if span.italic { flags |= 1 << 1 }
            if span.strikethrough { flags |= 1 << 2 }
            if span.inlineCode { flags |= 1 << 3 }
            if span.mathComplex { flags |= 1 << 4 }
            fnvMixByte(&hash, flags)
            fnvMixString(&hash, span.text)
            fnvMixOptionalString(&hash, span.linkUrl)
            fnvMixOptionalString(&hash, span.mathMl)
        }
    }

    /// Computes a full content digest across every item in a step group, including
    /// `FfiToolCallDetail`, `FfiRetryNotice`, and `resolvedAnswers`, so mutating an
    /// earlier tool call's output/diff or resolving a notice/question invalidates `.equatable()`.
    static func stepGroupItemsDigest(_ items: [FfiTimelineItem]) -> UInt64 {
        guard !items.isEmpty else { return 1 }
        var h = fnv64OffsetBasis
        fnvMixUInt64(&h, UInt64(items.count))
        for item in items {
            switch item {
            case let .assistantThinking(seq, id, text, headline, ts):
                fnvMixByte(&h, 1)
                fnvMixUInt64(&h, seq)
                fnvMixString(&h, id)
                fnvMixString(&h, headline)
                fnvMixUInt64(&h, UInt64(bitPattern: ts ?? -1))
                fnvMixString(&h, text)
            case let .toolCall(seq, callId, status, summaryTitle, previewBody, detail, stepDescriptor, diffs, ts):
                fnvMixByte(&h, 2)
                fnvMixUInt64(&h, seq)
                fnvMixString(&h, callId)
                switch status {
                case .running: fnvMixByte(&h, 1)
                case .completed: fnvMixByte(&h, 2)
                case .failed: fnvMixByte(&h, 3)
                case .denied: fnvMixByte(&h, 4)
                }
                fnvMixString(&h, summaryTitle)
                fnvMixOptionalString(&h, previewBody)
                fnvMixToolCallDetail(&h, detail)
                if let desc = stepDescriptor {
                    fnvMixByte(&h, 1)
                    fnvMixString(&h, desc.verb)
                    fnvMixString(&h, desc.target)
                    fnvMixOptionalString(&h, desc.secondaryMeta)
                    fnvMixUInt64(&h, UInt64(desc.additions))
                    fnvMixUInt64(&h, UInt64(desc.deletions))
                    var descFlags: UInt8 = 0
                    if desc.isRunning { descFlags |= 1 << 0 }
                    if desc.isFailed { descFlags |= 1 << 1 }
                    if desc.isDenied { descFlags |= 1 << 2 }
                    if desc.hasExpandableDetail { descFlags |= 1 << 3 }
                    fnvMixByte(&h, descFlags)
                } else {
                    fnvMixByte(&h, 0)
                }
                fnvMixUInt64(&h, UInt64(diffs.count))
                for diff in diffs {
                    fnvMixString(&h, diff.path)
                    fnvMixUInt64(&h, UInt64(diff.additions))
                    fnvMixUInt64(&h, UInt64(diff.deletions))
                }
                fnvMixUInt64(&h, UInt64(bitPattern: ts ?? -1))
            case let .notice(seq, level, msg, retry, ts):
                fnvMixByte(&h, 3)
                fnvMixUInt64(&h, seq)
                fnvMixString(&h, level)
                fnvMixString(&h, msg)
                fnvMixRetryNotice(&h, retry)
                fnvMixUInt64(&h, UInt64(bitPattern: ts ?? -1))
            case let .permissionRequest(seq, id, title, cmdOrPath, detail, _, resolvedDecision, _, _, _, ts):
                fnvMixByte(&h, 4)
                fnvMixUInt64(&h, seq)
                fnvMixString(&h, id)
                fnvMixString(&h, title)
                fnvMixString(&h, cmdOrPath)
                fnvMixToolCallDetail(&h, detail)
                fnvMixOptionalString(&h, resolvedDecision)
                fnvMixUInt64(&h, UInt64(bitPattern: ts ?? -1))
            case let .questionRequest(seq, id, _, resolvedAnswers, ts):
                fnvMixByte(&h, 5)
                fnvMixUInt64(&h, seq)
                fnvMixString(&h, id)
                if let resolvedAnswers {
                    fnvMixByte(&h, 1)
                    fnvMixUInt64(&h, UInt64(resolvedAnswers.count))
                    for group in resolvedAnswers {
                        fnvMixUInt64(&h, UInt64(group.count))
                        for answer in group {
                            fnvMixString(&h, answer)
                        }
                    }
                } else {
                    fnvMixByte(&h, 0)
                }
                fnvMixUInt64(&h, UInt64(bitPattern: ts ?? -1))
            case let .assistantMessage(seq, id, text, isStreaming, blocks, ts):
                fnvMixByte(&h, 6)
                fnvMixUInt64(&h, seq)
                fnvMixString(&h, id)
                fnvMixByte(&h, isStreaming ? 1 : 0)
                fnvMixUInt64(&h, UInt64(blocks.count))
                fnvMixString(&h, text)
                fnvMixUInt64(&h, UInt64(bitPattern: ts ?? -1))
            case let .agentMessage(seq, id, _, _, _, _, _, _, _, _, _, text, permCtx, status, _, _, _, _, settledAtMs, visibility, cleanText, blocks, ts):
                fnvMixByte(&h, 7)
                fnvMixUInt64(&h, seq)
                fnvMixString(&h, id)
                fnvMixString(&h, cleanText ?? text)
                fnvMixUInt64(&h, UInt64(blocks.count))
                fnvMixString(&h, "\(String(describing: status))")
                fnvMixString(&h, "\(String(describing: visibility))")
                fnvMixUInt64(&h, UInt64(bitPattern: settledAtMs ?? -1))
                if let permCtx {
                    fnvMixByte(&h, 1)
                    fnvMixString(&h, permCtx.permissionRequestId)
                    fnvMixString(&h, permCtx.childAgentId)
                    fnvMixOptionalString(&h, permCtx.childHostId)
                } else {
                    fnvMixByte(&h, 0)
                }
                fnvMixUInt64(&h, UInt64(bitPattern: ts ?? -1))
            case let .userPrompt(seq, id, text, displayText, _, _, _, _, ts):
                fnvMixByte(&h, 8)
                fnvMixUInt64(&h, seq)
                fnvMixString(&h, id)
                fnvMixString(&h, displayText.isEmpty ? text : displayText)
                fnvMixUInt64(&h, UInt64(bitPattern: ts ?? -1))
            }
        }
        return h == 0 ? 1 : h
    }

    static func blockChunkVersion(_ blocks: [FfiRichBlock]) -> String {
        if blocks.count == 1, let sole = blocks.first {
            switch sole {
            case let .codeBlock(language, _, _, diagramKind, contentHash) where !contentHash.isEmpty:
                return "cb:\(language):\(diagramKind ?? ""):\(contentHash)"
            case let .mathBlock(_, _, _, contentHash) where !contentHash.isEmpty:
                return "mb:\(contentHash)"
            case let .media(_, _, mediaKind, contentHash) where !contentHash.isEmpty:
                return "md:\(mediaKind):\(contentHash)"
            default:
                break
            }
        }
        var h = fnv64OffsetBasis
        var totalBytes = 0
        fnvMixUInt64(&h, UInt64(blocks.count))
        for block in blocks {
            switch block {
            case let .heading(level, spans):
                fnvMixByte(&h, 1)
                fnvMixByte(&h, level)
                fnvMixSpans(&h, spans, totalBytes: &totalBytes)
            case let .paragraph(spans):
                fnvMixByte(&h, 2)
                fnvMixSpans(&h, spans, totalBytes: &totalBytes)
            case let .codeBlock(language, rawCode, lines, diagramKind, contentHash):
                fnvMixByte(&h, 3)
                fnvMixString(&h, language)
                fnvMixString(&h, diagramKind ?? "")
                if !contentHash.isEmpty {
                    totalBytes &+= rawCode.utf8.count
                    fnvMixString(&h, contentHash)
                } else {
                    totalBytes &+= rawCode.utf8.count
                    fnvMixString(&h, rawCode)
                    fnvMixUInt64(&h, UInt64(lines.count))
                }
            case let .blockQuote(spans):
                fnvMixByte(&h, 4)
                fnvMixSpans(&h, spans, totalBytes: &totalBytes)
            case let .listItem(ordered, index, checked, depth, spans):
                fnvMixByte(&h, 5)
                fnvMixByte(&h, ordered ? 1 : 0)
                fnvMixUInt64(&h, UInt64(index))
                fnvMixByte(&h, checked == nil ? 0 : (checked == true ? 2 : 1))
                fnvMixByte(&h, depth)
                fnvMixSpans(&h, spans, totalBytes: &totalBytes)
            case .horizontalRule:
                fnvMixByte(&h, 6)
            case let .table(alignments, headers, rows):
                fnvMixByte(&h, 7)
                fnvMixUInt64(&h, UInt64(alignments.count))
                for align in alignments {
                    switch align {
                    case .none: fnvMixByte(&h, 0)
                    case .left: fnvMixByte(&h, 1)
                    case .center: fnvMixByte(&h, 2)
                    case .right: fnvMixByte(&h, 3)
                    }
                }
                fnvMixUInt64(&h, UInt64(headers.count))
                for cell in headers {
                    fnvMixSpans(&h, cell.spans, totalBytes: &totalBytes)
                }
                fnvMixUInt64(&h, UInt64(rows.count))
                for row in rows {
                    fnvMixUInt64(&h, UInt64(row.cells.count))
                    for cell in row.cells {
                        fnvMixSpans(&h, cell.spans, totalBytes: &totalBytes)
                    }
                }
            case let .mathBlock(tex, mathMl, unicodeFallback, contentHash):
                fnvMixByte(&h, 8)
                totalBytes &+= tex.utf8.count
                if !contentHash.isEmpty {
                    fnvMixString(&h, contentHash)
                } else {
                    fnvMixString(&h, tex)
                    fnvMixString(&h, mathMl)
                    fnvMixString(&h, unicodeFallback ?? "")
                }
            case let .media(url, alt, mediaKind, contentHash):
                fnvMixByte(&h, 9)
                totalBytes &+= url.utf8.count
                fnvMixString(&h, mediaKind)
                if !contentHash.isEmpty {
                    fnvMixString(&h, contentHash)
                } else {
                    fnvMixString(&h, url)
                    fnvMixString(&h, alt)
                }
            }
        }
        return "fnv:\(blocks.count):\(totalBytes):\(String(h, radix: 16))"
    }
}
