import AppKit
import Foundation
import OrbitAppleLogic

#if canImport(GhosttyKit)
import GhosttyKit
#endif

// MARK: - Sendable Reader Thread Context Box (Swift 6 Concurrency Safety)

private final class OrbitTerminalReaderContextBox: @unchecked Sendable {
    weak var view: OrbitTerminalHostNSView?
    let desktop: OrbitDesktopCore
    let hostId: String
    let remoteTerminalId: String
    let slotFallback: UInt8?
    let generation: UInt64
    let handle: OrbitTerminalLifecycleHandle

    init(
        view: OrbitTerminalHostNSView,
        desktop: OrbitDesktopCore,
        hostId: String,
        remoteTerminalId: String,
        slotFallback: UInt8?,
        generation: UInt64,
        handle: OrbitTerminalLifecycleHandle
    ) {
        self.view = view
        self.desktop = desktop
        self.hostId = hostId
        self.remoteTerminalId = remoteTerminalId
        self.slotFallback = slotFallback
        self.generation = generation
        self.handle = handle
    }
}

private final class OrbitTerminalWeakViewBox: @unchecked Sendable {
    weak var view: OrbitTerminalHostNSView?

    init(view: OrbitTerminalHostNSView) {
        self.view = view
    }
}

// MARK: - Input, Reader, Background Link Scanner & VT100 Storage Pipeline

extension OrbitTerminalHostNSView {
    func startInputPipeline() {
        guard let desktop else { return }
        let hostId = self.hostId
        let remoteTerminalId = Self.effectiveRemoteTerminalId(self.terminalId)
        let slotFallback = self.slotFallback
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        let writerTask = Task(priority: .userInitiated) {
            for await data in stream {
                if Task.isCancelled { break }
                await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                    var delivered = false
                    if !remoteTerminalId.isEmpty {
                        delivered = (try? desktop.writeTerminalInputByIdBytes(
                            hostId: hostId,
                            terminalId: remoteTerminalId,
                            bytes: data
                        )) != nil
                    }
                    if !delivered, let slot = slotFallback {
                        try? desktop.writeTerminalInputBytes(hostId: hostId, slot: slot, bytes: data)
                    }
                }
            }
        }
        lifecycle.setInputPipeline(continuation: continuation, writerTask: writerTask)
    }

    func startBridge() {
        guard let desktop else { return }

        #if canImport(GhosttyKit)
        if startGhosttyMetalSurface(desktop: desktop) {
            engineKind = .ghosttyMetal
            return
        }
        #endif

        engineKind = .nativePtyFallback
        startReaderThread(generation: lifecycle.currentGeneration())
    }

    func startReaderThread(generation: UInt64) {
        guard let desktop else { return }
        let ctx = OrbitTerminalReaderContextBox(
            view: self,
            desktop: desktop,
            hostId: hostId,
            remoteTerminalId: Self.effectiveRemoteTerminalId(terminalId),
            slotFallback: slotFallback,
            generation: generation,
            handle: lifecycle
        )
        let readerThread = Thread {
            Self.runReaderLoop(ctx)
        }
        readerThread.name = "orbit.terminal.reader.\(terminalId)"
        readerThread.qualityOfService = .userInitiated
        readerThread.start()
    }

    private nonisolated static func runReaderLoop(_ ctx: OrbitTerminalReaderContextBox) {
        let handle = ctx.handle
        let generation = ctx.generation
        guard handle.isValid(generation: generation) else { return }

        let stream: FfiTerminalByteStream
        do {
            stream = try ctx.desktop.openTerminalByteStream(
                hostId: ctx.hostId,
                terminalId: ctx.remoteTerminalId,
                slotFallback: ctx.slotFallback
            )
        } catch {
            let message = error.localizedDescription
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    ctx.view?.surfaceState.streamStatus = .disconnected(message)
                }
            }
            return
        }

        guard handle.setStream(stream, expectedGeneration: generation) else {
            stream.close()
            return
        }

        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let view = ctx.view, !view.isTornDown else { return }
                view.surfaceState.streamStatus = .live
            }
        }

        var decoder = OrbitTerminalRichStreamDecoder()
        var pendingOps: [OrbitTerminalOutputOp] = []
        var pendingBytesCount = 0
        var pendingResync = false
        var lastFlushNs = DispatchTime.now().uptimeNanoseconds
        let visibleFlushIntervalNs: UInt64 = 16_000_000
        let hiddenFlushIntervalNs: UInt64 = 250_000_000
        let maxBatchBytes = 16_384

        func flushIfNeeded() -> Bool {
            guard !pendingOps.isEmpty || pendingResync else {
                return handle.isValid(generation: generation)
            }
            let batch = pendingOps
            let resync = pendingResync
            pendingOps = []
            pendingBytesCount = 0
            pendingResync = false
            lastFlushNs = DispatchTime.now().uptimeNanoseconds
            if !handle.isValid(generation: generation) { return false }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let view = ctx.view, !view.isTornDown else {
                        _ = handle.stopAndExtractCloseBox()
                        return
                    }
                    view.appendRichOps(batch, isResync: resync)
                }
            }
            return handle.isValid(generation: generation)
        }

        var disconnectReason: String? = nil

        while handle.isValid(generation: generation) {
            let isVisible = handle.isEffectivelyVisible
            let hasBuffered = !pendingOps.isEmpty || pendingResync
            let pollTimeoutMs = OrbitTerminalPollingPolicy.pollTimeoutMs(
                isVisible: isVisible,
                hasBufferedOutput: hasBuffered
            )
            let maybeChunk: FfiTerminalByteChunk?
            do {
                maybeChunk = try stream.nextChunk(timeoutMs: pollTimeoutMs)
            } catch {
                disconnectReason = error.localizedDescription
                break
            }
            guard handle.isValid(generation: generation) else { break }
            guard let chunk = maybeChunk else {
                if hasBuffered && (isVisible || pendingBytesCount >= maxBatchBytes) {
                    if !flushIfNeeded() {
                        break
                    }
                }
                if !handle.isEffectivelyVisible {
                    handle.waitWhileHidden(
                        generation: generation,
                        maxSeconds: OrbitTerminalPollingPolicy.hiddenIdleSleepSeconds
                    )
                }
                continue
            }
            if chunk.closed {
                _ = flushIfNeeded()
                disconnectReason = OrbitL10n.tr("Terminal session ended")
                break
            }
            if chunk.isResync {
                decoder.reset()
                pendingOps.removeAll(keepingCapacity: true)
                pendingBytesCount = 0
                pendingResync = true
            }
            if !chunk.bytes.isEmpty {
                let decodedOps = decoder.decode(chunk.bytes)
                if !decodedOps.isEmpty {
                    pendingOps.append(contentsOf: decodedOps)
                    pendingBytesCount += chunk.bytes.count
                    if pendingOps.count > OrbitTerminalHostNSView.maxHiddenOpsCount {
                        // Overflow while hidden or backed up: avoid slicing mid-stream ops with `resetAll()`.
                        // Instead, drop the partial queue and request a clean daemon resync when visible.
                        pendingOps.removeAll(keepingCapacity: true)
                        pendingBytesCount = 0
                        pendingResync = false
                        decoder.reset()
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                ctx.view?.handleHiddenOverflowResyncRequest()
                            }
                        }
                        continue
                    }
                }
            }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let intervalNs = handle.isEffectivelyVisible ? visibleFlushIntervalNs : hiddenFlushIntervalNs
            if nowNs &- lastFlushNs >= intervalNs || pendingBytesCount >= maxBatchBytes {
                if !flushIfNeeded() { break }
            }
        }
        stream.close()
        if handle.isValid(generation: generation) {
            let reason = disconnectReason
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let view = ctx.view, !view.isTornDown else { return }
                    view.surfaceState.streamStatus = .disconnected(reason)
                }
            }
        }
    }

    #if canImport(GhosttyKit)
    private func startGhosttyMetalSurface(desktop: OrbitDesktopCore) -> Bool {
        _ = desktop
        return false
    }
    #endif

    func handleHiddenOverflowResyncRequest() {
        guard !isTornDown else { return }
        pendingHiddenOps.removeAll(keepingCapacity: true)
        pendingHiddenResync = false
        if isSurfaceVisiblyMounted && OrbitMacAppVisibilityState.shared.isVisible {
            needsCleanDaemonResyncOnVisible = false
            reconnectStream()
        } else {
            needsCleanDaemonResyncOnVisible = true
        }
    }

    func flushPendingHiddenOutputIfVisible() {
        guard !isTornDown, isSurfaceVisiblyMounted else { return }
        if needsCleanDaemonResyncOnVisible {
            needsCleanDaemonResyncOnVisible = false
            pendingHiddenOps.removeAll(keepingCapacity: true)
            pendingHiddenResync = false
            reconnectStream()
            return
        }
        guard !pendingHiddenOps.isEmpty || pendingHiddenResync else { return }
        let ops = pendingHiddenOps
        let resync = pendingHiddenResync
        pendingHiddenOps.removeAll(keepingCapacity: true)
        pendingHiddenResync = false
        applyRichOpsToStorage(ops, isResync: resync)
    }

    func appendRichOps(_ ops: [OrbitTerminalOutputOp], isResync: Bool) {
        guard !isTornDown else { return }
        if !isSurfaceVisiblyMounted || !OrbitMacAppVisibilityState.shared.isVisible {
            if needsCleanDaemonResyncOnVisible {
                if isResync {
                    needsCleanDaemonResyncOnVisible = false
                    pendingHiddenOps = ops
                    pendingHiddenResync = true
                }
                return
            }
            if isResync {
                pendingHiddenOps.removeAll(keepingCapacity: true)
                pendingHiddenResync = true
            }
            if !ops.isEmpty {
                if pendingHiddenOps.count + ops.count > Self.maxHiddenOpsCount {
                    pendingHiddenOps.removeAll(keepingCapacity: true)
                    pendingHiddenResync = false
                    needsCleanDaemonResyncOnVisible = true
                    return
                }
                pendingHiddenOps.append(contentsOf: ops)
            }
            return
        }
        applyRichOpsToStorage(ops, isResync: isResync)
    }

    // MARK: - Debounced Background Link Scanning

    private func recordLinkScanDirty(virtualRange: Range<Int>?, mutatedExisting: Bool) {
        if vt100.isAlternateScreen {
            cancelPendingLinkScan()
            pendingLinkScanVirtualRange = nil
            pendingLinkScanHadExistingMutation = false
            if mutatedExisting {
                linkScanGeneration &+= 1
            }
            return
        }
        if mutatedExisting {
            linkScanGeneration &+= 1
            pendingLinkScanHadExistingMutation = true
        }
        if let virtualRange, virtualRange.upperBound > virtualRange.lowerBound {
            if let existing = pendingLinkScanVirtualRange {
                pendingLinkScanVirtualRange = min(existing.lowerBound, virtualRange.lowerBound)..<max(existing.upperBound, virtualRange.upperBound)
            } else {
                pendingLinkScanVirtualRange = virtualRange
            }
            scheduleDebouncedLinkScan()
        } else if mutatedExisting, let storage = textView.textStorage, storage.length > 0 {
            let base = vt100.lineIndex.baseOffset
            let start = max(0, storage.length - Self.maxLinkScanWindowUtf16)
            pendingLinkScanVirtualRange = (base + start)..<(base + storage.length)
            scheduleDebouncedLinkScan()
        }
    }

    func cancelPendingLinkScan() {
        linkScanDebounceTask?.cancel()
        linkScanDebounceTask = nil
        linkScanPendingSinceNs = nil
    }

    func scheduleDebouncedLinkScan() {
        guard !isTornDown, !vt100.isAlternateScreen else { return }
        guard isSurfaceVisiblyMounted && OrbitMacAppVisibilityState.shared.isVisible else { return }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        if linkScanPendingSinceNs == nil {
            linkScanPendingSinceNs = nowNs
        }
        if let since = linkScanPendingSinceNs, nowNs &- since >= Self.linkScanMaxDelayNs {
            cancelPendingLinkScan()
            dispatchBackgroundLinkScan()
            return
        }
        linkScanDebounceTask?.cancel()
        linkScanDebounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.linkScanDebounceNs)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.linkScanDebounceTask = nil
            self.linkScanPendingSinceNs = nil
            self.dispatchBackgroundLinkScan()
        }
    }

    private func dispatchBackgroundLinkScan() {
        guard !isTornDown,
              !vt100.isAlternateScreen,
              let storage = textView.textStorage,
              storage.length >= 4,
              let dirtyVirtual = pendingLinkScanVirtualRange else {
            pendingLinkScanVirtualRange = nil
            return
        }
        pendingLinkScanVirtualRange = nil
        let hadExistingMutation = pendingLinkScanHadExistingMutation
        pendingLinkScanHadExistingMutation = false

        let hadMarked = textView.hasMarkedText()
        if hadMarked {
            textView.detachMarkedTextOverlayFromStorage()
        }
        let baseOffset = vt100.lineIndex.baseOffset
        let validLower = baseOffset
        let validUpper = baseOffset + storage.length
        let clampedLower = max(validLower, dirtyVirtual.lowerBound)
        let clampedUpper = min(validUpper, dirtyVirtual.upperBound)
        let finalLower: Int
        let finalUpper: Int
        if clampedUpper > clampedLower {
            if clampedUpper - clampedLower > Self.maxLinkScanWindowUtf16 {
                finalLower = clampedUpper - Self.maxLinkScanWindowUtf16
            } else {
                finalLower = clampedLower
            }
            finalUpper = clampedUpper
        } else {
            if hadMarked { reattachImeOverlayIfNeeded() }
            return
        }

        let localStartRaw = max(0, finalLower - baseOffset)
        let localEndRaw = min(storage.length, finalUpper - baseOffset)
        let startRow = vt100.lineIndex.lineIndex(forUtf16Offset: localStartRaw)
        let endRow = vt100.lineIndex.lineIndex(forUtf16Offset: max(localStartRaw, localEndRaw - 1))
        let alignedStart = vt100.lineIndex.lineRange(at: startRow)?.location ?? localStartRaw
        let alignedEnd: Int
        if let endLineRange = vt100.lineIndex.lineRange(at: endRow) {
            alignedEnd = min(storage.length, NSMaxRange(endLineRange))
        } else {
            alignedEnd = localEndRaw
        }
        guard alignedEnd > alignedStart else {
            if hadMarked { reattachImeOverlayIfNeeded() }
            return
        }
        let scanLen = min(alignedEnd - alignedStart, Self.maxLinkScanWindowUtf16)
        let scanStart = alignedEnd - scanLen
        let nsStorage = storage.string as NSString
        let sliceText = nsStorage.substring(with: NSRange(location: scanStart, length: scanLen))

        let mightHaveLinks = sliceText.contains("://") || (sliceText.contains("/") && sliceText.contains("."))
        if !mightHaveLinks {
            // Always clear stale `.link` attributes on mutated existing ranges even when zero new links match.
            if hadExistingMutation {
                storage.beginEditing()
                storage.removeAttribute(.link, range: NSRange(location: scanStart, length: scanLen))
                storage.endEditing()
            }
            if hadMarked {
                reattachImeOverlayIfNeeded()
            }
            return
        }
        if hadMarked {
            reattachImeOverlayIfNeeded()
        }

        let expectedGeneration = linkScanGeneration
        let sliceVirtualStart = baseOffset + scanStart
        let weakBox = OrbitTerminalWeakViewBox(view: self)

        Self.linkScanQueue.async {
            let matches = OrbitTerminalLinkScanner.scan(text: sliceText)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    weakBox.view?.applyScannedLinks(
                        matches,
                        sliceVirtualStart: sliceVirtualStart,
                        sliceUtf16Length: scanLen,
                        expectedGeneration: expectedGeneration
                    )
                }
            }
        }
    }

    private func applyScannedLinks(
        _ matches: [OrbitTerminalLinkMatch],
        sliceVirtualStart: Int,
        sliceUtf16Length: Int,
        expectedGeneration: UInt64
    ) {
        guard !isTornDown,
              !vt100.isAlternateScreen,
              linkScanGeneration == expectedGeneration,
              let storage = textView.textStorage,
              storage.length > 0 else {
            return
        }

        let hadMarked = textView.hasMarkedText()
        if hadMarked {
            textView.detachMarkedTextOverlayFromStorage()
        }
        defer {
            if hadMarked {
                reattachImeOverlayIfNeeded()
            }
        }

        let localBase = sliceVirtualStart - vt100.lineIndex.baseOffset
        let clearStart = max(0, localBase)
        let clearEnd = min(storage.length, localBase + sliceUtf16Length)
        guard clearEnd > clearStart else { return }

        storage.beginEditing()
        storage.removeAttribute(.link, range: NSRange(location: clearStart, length: clearEnd - clearStart))
        for match in matches {
            let loc = localBase + match.range.location
            let end = loc + match.range.length
            guard loc >= 0, end <= storage.length, match.range.length > 0 else { continue }
            storage.addAttribute(.link, value: match.url, range: NSRange(location: loc, length: match.range.length))
        }
        storage.endEditing()
    }

    // MARK: - VT100 Storage Pipeline

    func applyRichOpsToStorage(_ ops: [OrbitTerminalOutputOp], isResync: Bool) {
        guard !isTornDown, let storage = textView.textStorage else { return }
        guard isResync || !ops.isEmpty else { return }

        let clipBounds = scrollView.contentView.bounds
        let docHeight = textView.bounds.height
        let wasNearBottom = docHeight <= clipBounds.height + 24
            || clipBounds.maxY >= docHeight - 36

        let hadMarked = textView.hasMarkedText()
        if hadMarked {
            textView.detachMarkedTextOverlayFromStorage()
        }

        var oscBlocksUpdated: [OrbitOsc133CommandBlock]? = nil
        var updatedTitle: String? = nil
        var effect = OrbitTerminalVt100ApplyEffect()
        var backing = OrbitTerminalTextStorageBacking(storage: storage, theme: makeThemeStyleContext())

        storage.beginEditing()
        if isResync {
            vt100.resetAll(backing: &backing)
            osc133Tracker.reset()
            oscBlocksUpdated = []
            effect.didMutateExistingRange = true
        }

        for op in ops {
            switch op {
            case let .osc133(payload):
                guard !vt100.isAlternateScreen else { continue }
                let lineOffset = vt100.trimmedLineOffset
                let currentRow = vt100.cursorRow + lineOffset
                let currentCol = vt100.cursorCol
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                if let nextBlocks = osc133Tracker.handleOsc(
                    data: payload,
                    row: currentRow,
                    col: currentCol,
                    nowMs: nowMs,
                    readLine: { absIdx in
                        self.vt100.readLine(at: absIdx - lineOffset, in: backing)
                    }
                ) {
                    oscBlocksUpdated = shiftedOscBlocks(from: nextBlocks)
                }

            case let .windowTitle(title):
                updatedTitle = title

            default:
                effect.didResetPrimary = false
                vt100.apply(op, backing: &backing, effect: &effect)
                if effect.didResetPrimary {
                    osc133Tracker.reset()
                    oscBlocksUpdated = []
                    effect.didResetPrimary = false
                }
            }
        }

        vt100.trimFrontIfNeeded(backing: &backing, effect: &effect)
        if effect.trimmedNewlines > 0 && !osc133Tracker.blocks.isEmpty {
            oscBlocksUpdated = shiftedOscBlocks(from: osc133Tracker.blocks)
        }
        storage.endEditing()

        if hadMarked {
            reattachImeOverlayIfNeeded()
        }

        recordLinkScanDirty(
            virtualRange: effect.dirtyVirtualRange,
            mutatedExisting: effect.didMutateExistingRange
        )

        if let oscBlocksUpdated, surfaceState.oscBlocks != oscBlocksUpdated {
            surfaceState.oscBlocks = oscBlocksUpdated
            if let selectedId = surfaceState.selectedOscBlockId,
               !oscBlocksUpdated.contains(where: { $0.id == selectedId }) {
                surfaceState.selectedOscBlockId = nil
            }
        }
        if let updatedTitle, surfaceState.windowTitle != updatedTitle {
            surfaceState.windowTitle = updatedTitle
        }
        if !searchQuery.isEmpty {
            scheduleDebouncedLiveSearchRecompute()
        }
        if wasNearBottom && !vt100.isAlternateScreen {
            textView.scrollToEndOfDocument(nil)
        }
        textView.needsDisplay = true
    }

    private func shiftedOscBlocks(from rawBlocks: [OrbitOsc133CommandBlock]) -> [OrbitOsc133CommandBlock] {
        let offset = vt100.trimmedLineOffset
        guard offset > 0 else { return rawBlocks }
        return rawBlocks.compactMap { block in
            if let endRow = block.endRow, endRow < offset {
                return nil
            }
            if block.finishedAtMs != nil && block.promptRow < offset && (block.endRow ?? block.promptRow) < offset {
                return nil
            }
            return OrbitOsc133CommandBlock(
                id: block.id,
                commandLine: block.commandLine,
                promptRow: max(0, block.promptRow - offset),
                commandStartRow: block.commandStartRow.map { max(0, $0 - offset) },
                commandStartCol: block.commandStartCol,
                outputStartRow: block.outputStartRow.map { max(0, $0 - offset) },
                endRow: block.endRow.map { max(0, $0 - offset) },
                exitCode: block.exitCode,
                startedAtMs: block.startedAtMs,
                finishedAtMs: block.finishedAtMs
            )
        }
    }

    /// Incremental `NSTextStorage` append + UTF-16-safe front-trim (preserved public API for tests).
    public func appendCleanedTextToStorage(_ cleaned: String, isResync: Bool) {
        guard !isTornDown, let storage = textView.textStorage else { return }
        guard isResync || !cleaned.isEmpty else { return }

        let clipBounds = scrollView.contentView.bounds
        let docHeight = textView.bounds.height
        let wasNearBottom = docHeight <= clipBounds.height + 24
            || clipBounds.maxY >= docHeight - 36

        let hadMarked = textView.hasMarkedText()
        if hadMarked {
            textView.detachMarkedTextOverlayFromStorage()
        }

        var effect = OrbitTerminalVt100ApplyEffect()
        var backing = OrbitTerminalTextStorageBacking(storage: storage, theme: makeThemeStyleContext())

        storage.beginEditing()
        if isResync {
            vt100.resetAll(backing: &backing)
            osc133Tracker.reset()
            surfaceState.oscBlocks = []
            surfaceState.selectedOscBlockId = nil
            effect.didMutateExistingRange = true
        }
        if !cleaned.isEmpty {
            vt100.apply(.text(cleaned, OrbitTerminalRichStyle()), backing: &backing, effect: &effect)
        }
        vt100.trimFrontIfNeeded(backing: &backing, effect: &effect)
        storage.endEditing()

        if hadMarked {
            reattachImeOverlayIfNeeded()
        }

        if effect.trimmedNewlines > 0 && !osc133Tracker.blocks.isEmpty {
            let shifted = shiftedOscBlocks(from: osc133Tracker.blocks)
            if surfaceState.oscBlocks != shifted {
                surfaceState.oscBlocks = shifted
            }
            if let selectedId = surfaceState.selectedOscBlockId,
               !shifted.contains(where: { $0.id == selectedId }) {
                surfaceState.selectedOscBlockId = nil
            }
        }

        if wasNearBottom {
            textView.scrollToEndOfDocument(nil)
        }
        textView.needsDisplay = true
    }
}

// MARK: - In-Terminal Search (`⌘F`, `⌘G` / `⌘⇧G`, Case, Regex, 120ms Live Debounce)

extension OrbitTerminalHostNSView {
    public func updateSearch(query: String, caseSensitive: Bool, isRegex: Bool) {
        liveOutputSearchDebounceTask?.cancel()
        liveOutputSearchDebounceTask = nil
        searchQuery = query
        searchCaseSensitive = caseSensitive
        searchRegex = isRegex
        recomputeSearchMatches(scrollToActive: true)
    }

    public func stepSearchMatch(delta: Int) {
        guard !searchMatchRanges.isEmpty else { return }
        let count = searchMatchRanges.count
        searchActiveMatchIdx = ((searchActiveMatchIdx + delta) % count + count) % count
        surfaceState.searchActiveIndex = searchActiveMatchIdx + 1
        applySearchHighlights(scrollToActive: true)
    }

    public func clearSearch() {
        liveOutputSearchDebounceTask?.cancel()
        liveOutputSearchDebounceTask = nil
        searchGeneration &+= 1
        searchQuery = ""
        searchMatchRanges = []
        searchActiveMatchIdx = 0
        surfaceState.searchMatchCount = 0
        surfaceState.searchActiveIndex = 0
        surfaceState.searchRegexError = nil
        clearSearchHighlights()
    }

    func scheduleDebouncedLiveSearchRecompute() {
        guard !searchQuery.isEmpty, !isTornDown else { return }
        guard liveOutputSearchDebounceTask == nil else { return }
        liveOutputSearchDebounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.liveSearchDebounceNs)
            } catch {
                return
            }
            guard let self, !self.isTornDown, !Task.isCancelled else { return }
            self.liveOutputSearchDebounceTask = nil
            if !self.searchQuery.isEmpty {
                self.recomputeSearchMatches(scrollToActive: false)
            }
        }
    }

    func recomputeSearchMatches(scrollToActive: Bool) {
        searchGeneration &+= 1
        let expectedGen = searchGeneration
        clearSearchHighlights()
        searchMatchRanges = []
        surfaceState.searchRegexError = nil

        let query = searchQuery
        guard !query.isEmpty else {
            surfaceState.searchMatchCount = 0
            surfaceState.searchActiveIndex = 0
            return
        }

        let textSnapshot = textView.plainTextExcludingMarkedOverlay()
        guard !textSnapshot.isEmpty else {
            surfaceState.searchMatchCount = 0
            surfaceState.searchActiveIndex = 0
            return
        }

        let caseSensitive = searchCaseSensitive
        let isRegex = searchRegex
        let weakBox = OrbitTerminalWeakViewBox(view: self)

        Self.searchQueue.async {
            let maxMatches = 1_500
            let nsText = textSnapshot as NSString
            var foundRanges: [NSRange] = []
            var regexError: String? = nil

            if isRegex {
                var options: NSRegularExpression.Options = []
                if !caseSensitive { options.insert(.caseInsensitive) }
                do {
                    let regex = try NSRegularExpression(pattern: query, options: options)
                    let fullRange = NSRange(location: 0, length: nsText.length)
                    regex.enumerateMatches(in: textSnapshot, options: [], range: fullRange) { match, _, stop in
                        guard let match, match.range.length > 0 else { return }
                        foundRanges.append(match.range)
                        if foundRanges.count >= maxMatches {
                            stop.pointee = true
                        }
                    }
                } catch {
                    regexError = error.localizedDescription
                }
            } else {
                var options: NSString.CompareOptions = []
                if !caseSensitive { options.insert(.caseInsensitive) }
                var searchStart = 0
                while searchStart < nsText.length && foundRanges.count < maxMatches {
                    let remaining = NSRange(location: searchStart, length: nsText.length - searchStart)
                    let found = nsText.range(of: query, options: options, range: remaining)
                    if found.location == NSNotFound || found.length == 0 {
                        break
                    }
                    foundRanges.append(found)
                    searchStart = NSMaxRange(found)
                }
            }

            let rangesToApply = foundRanges
            let errorToApply = regexError
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let view = weakBox.view,
                          !view.isTornDown,
                          view.searchGeneration == expectedGen else {
                        return
                    }
                    view.surfaceState.searchRegexError = errorToApply
                    if errorToApply != nil {
                        view.searchMatchRanges = []
                        view.searchActiveMatchIdx = 0
                        view.surfaceState.searchMatchCount = 0
                        view.surfaceState.searchActiveIndex = 0
                        return
                    }
                    view.searchMatchRanges = rangesToApply
                    view.surfaceState.searchMatchCount = rangesToApply.count
                    if rangesToApply.isEmpty {
                        view.searchActiveMatchIdx = 0
                        view.surfaceState.searchActiveIndex = 0
                    } else {
                        view.searchActiveMatchIdx = min(view.searchActiveMatchIdx, rangesToApply.count - 1)
                        view.surfaceState.searchActiveIndex = view.searchActiveMatchIdx + 1
                        view.applySearchHighlights(scrollToActive: scrollToActive)
                    }
                }
            }
        }
    }

    func clearSearchHighlights() {
        guard let lm = textView.layoutManager, let storage = textView.textStorage, storage.length > 0 else { return }
        let fullRange = NSRange(location: 0, length: storage.length)
        lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
    }

    func applySearchHighlights(scrollToActive: Bool) {
        guard let lm = textView.layoutManager, let storage = textView.textStorage, storage.length > 0 else { return }
        let fullLen = storage.length
        lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: fullLen))
        let inactiveHighlight = NSColor(activePalette.warning).withAlphaComponent(0.28)
        let activeHighlight = NSColor(activePalette.warning).withAlphaComponent(0.58)
        for (idx, range) in searchMatchRanges.enumerated() {
            guard range.location >= 0, NSMaxRange(range) <= fullLen else { continue }
            lm.addTemporaryAttribute(
                .backgroundColor,
                value: idx == searchActiveMatchIdx ? activeHighlight : inactiveHighlight,
                forCharacterRange: range
            )
        }
        if scrollToActive, searchActiveMatchIdx < searchMatchRanges.count {
            let target = searchMatchRanges[searchActiveMatchIdx]
            if NSMaxRange(target) <= fullLen {
                textView.scrollRangeToVisible(target)
            }
        }
    }
}
