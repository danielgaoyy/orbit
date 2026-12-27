import Foundation

// MARK: - FFI-Free 120Hz Stage Turn-Buffer, Aux-Revision & Index Reducer

/// Result of applying an incremental tail turn delta in-place onto a uniquely referenced `[Turn]` buffer.
public struct OrbitTailSliceMutationResult: Equatable, Sendable {
    public let turnsChanged: Bool
    public let keysChanged: Bool
    public let itemChanged: [Bool]

    public init(turnsChanged: Bool, keysChanged: Bool, itemChanged: [Bool]) {
        self.turnsChanged = turnsChanged
        self.keysChanged = keysChanged
        self.itemChanged = itemChanged
    }
}

/// Resolution of auxiliary payload & `auxRevision` advancement during `applyPrependDelta`.
public struct OrbitPrependAuxResolution: Equatable, Sendable {
    public let reuseAux: Bool
    public let diffsWereOmitted: Bool
    public let nextAuxRevision: UInt64
    public let auxRevisionAdvanced: Bool

    public init(
        reuseAux: Bool,
        diffsWereOmitted: Bool,
        nextAuxRevision: UInt64,
        auxRevisionAdvanced: Bool
    ) {
        self.reuseAux = reuseAux
        self.diffsWereOmitted = diffsWereOmitted
        self.nextAuxRevision = nextAuxRevision
        self.auxRevisionAdvanced = auxRevisionAdvanced
    }
}

/// Pure, O(1)-tail-capable turn index & version tracker shared by `OrbitStageStore` and unit tests.
public struct OrbitStageTurnIndexMaps: Equatable, Sendable {
    public private(set) var turnVersionCounter: UInt64 = 0
    public private(set) var turnVersionByKey: [String: UInt64] = [:]
    public private(set) var cachedOrderedTurnKeys: [String] = []
    public private(set) var turnIndexByKey: [String: Int] = [:]
    public private(set) var turnsOrderVersion: UInt64 = 0
    public private(set) var subagentBearingTurnKeys: Set<String> = []
    public private(set) var inlineAgentEmbedTurnKeys: Set<String> = []
    public private(set) var outlineSignatureByTurnKey: [String: Int] = [:]
    public var turnSearchIndexByKey: [String: String] = [:]
    public var dirtySearchTurnKeys: Set<String> = []
    public private(set) var lastOutlineSignature: Int?
    public private(set) var outlineVersion: UInt64 = 0

    public init() {}

    public func turnVersion(for turnKey: String) -> UInt64 {
        turnVersionByKey[turnKey] ?? 0
    }

    public func turnIndex(for turnKey: String) -> Int? {
        turnIndexByKey[turnKey]
    }

    public mutating func pruneDeadKeys(keeping liveKeys: Set<String>) {
        if turnVersionByKey.keys.contains(where: { !liveKeys.contains($0) }) {
            turnVersionByKey = turnVersionByKey.filter { liveKeys.contains($0.key) }
        }
        if turnIndexByKey.keys.contains(where: { !liveKeys.contains($0) }) {
            turnIndexByKey = turnIndexByKey.filter { liveKeys.contains($0.key) }
        }
        if subagentBearingTurnKeys.contains(where: { !liveKeys.contains($0) }) {
            subagentBearingTurnKeys = subagentBearingTurnKeys.filter { liveKeys.contains($0) }
        }
        if inlineAgentEmbedTurnKeys.contains(where: { !liveKeys.contains($0) }) {
            inlineAgentEmbedTurnKeys = inlineAgentEmbedTurnKeys.filter { liveKeys.contains($0) }
        }
        if outlineSignatureByTurnKey.keys.contains(where: { !liveKeys.contains($0) }) {
            outlineSignatureByTurnKey = outlineSignatureByTurnKey.filter { liveKeys.contains($0.key) }
        }
        if turnSearchIndexByKey.keys.contains(where: { !liveKeys.contains($0) }) {
            turnSearchIndexByKey = turnSearchIndexByKey.filter { liveKeys.contains($0.key) }
        }
        if dirtySearchTurnKeys.contains(where: { !liveKeys.contains($0) }) {
            dirtySearchTurnKeys = dirtySearchTurnKeys.filter { liveKeys.contains($0) }
        }
    }

    /// Reconciles turn versions on a full/reset stage snapshot: preserves existing `turnVersion`,
    /// `subagentBearingTurnKeys`, and `outlineSignatureByTurnKey` for unchanged historical turns,
    /// bumps versions only for new or mutated turns, and prunes all removed turn keys across every
    /// index dictionary/set. Returns `true` if the turn list differed in count, order, or content.
    @discardableResult
    public mutating func applyFullOrReset<Turn: Equatable>(
        previousTurns: [Turn],
        nextTurns: [Turn],
        keyOf: (Turn) -> String,
        areEqual: (Turn, Turn) -> Bool = (==),
        needsLiveSubagents: (Turn) -> Bool,
        hasInlineAgentEmbed: (Turn) -> Bool = { _ in false },
        outlineSignature: (Turn) -> Int
    ) -> Bool {
        var previousByKey: [String: Turn]? = nil
        func lookupPrevious(at idx: Int, key: String) -> Turn? {
            if previousByKey == nil, idx < previousTurns.count, keyOf(previousTurns[idx]) == key {
                return previousTurns[idx]
            }
            if previousByKey == nil {
                previousByKey = Dictionary(
                    previousTurns.map { (keyOf($0), $0) },
                    uniquingKeysWith: { _, latest in latest }
                )
            }
            return previousByKey?[key]
        }

        var turnsChanged = previousTurns.count != nextTurns.count
        var nextVersions: [String: UInt64] = Dictionary(minimumCapacity: nextTurns.count)
        var nextOrderedKeys: [String] = []
        nextOrderedKeys.reserveCapacity(nextTurns.count)
        var nextIndexByKey: [String: Int] = Dictionary(minimumCapacity: nextTurns.count)
        var nextSubagentKeys = Set<String>()
        var nextInlineEmbedKeys = Set<String>()
        var nextOutlineSigs: [String: Int] = Dictionary(minimumCapacity: nextTurns.count)
        var overallOutlineHasher = Hasher()
        overallOutlineHasher.combine(nextTurns.count)

        for (idx, turn) in nextTurns.enumerated() {
            let key = keyOf(turn)
            nextOrderedKeys.append(key)
            nextIndexByKey[key] = idx

            if !turnsChanged, (idx >= previousTurns.count || keyOf(previousTurns[idx]) != key) {
                turnsChanged = true
            }

            if let prev = lookupPrevious(at: idx, key: key), areEqual(prev, turn), let ver = turnVersionByKey[key] {
                nextVersions[key] = ver
                if subagentBearingTurnKeys.contains(key) {
                    nextSubagentKeys.insert(key)
                }
                if inlineAgentEmbedTurnKeys.contains(key) {
                    nextInlineEmbedKeys.insert(key)
                }
                let sig = outlineSignatureByTurnKey[key] ?? outlineSignature(turn)
                nextOutlineSigs[key] = sig
                overallOutlineHasher.combine(sig)
            } else {
                turnsChanged = true
                turnVersionCounter &+= 1
                nextVersions[key] = turnVersionCounter
                turnSearchIndexByKey.removeValue(forKey: key)
                if !key.isEmpty {
                    dirtySearchTurnKeys.insert(key)
                }
                if needsLiveSubagents(turn) {
                    nextSubagentKeys.insert(key)
                }
                if hasInlineAgentEmbed(turn) {
                    nextInlineEmbedKeys.insert(key)
                }
                let sig = outlineSignature(turn)
                nextOutlineSigs[key] = sig
                overallOutlineHasher.combine(sig)
            }
        }

        if turnSearchIndexByKey.keys.contains(where: { nextIndexByKey[$0] == nil }) {
            turnSearchIndexByKey = turnSearchIndexByKey.filter { nextIndexByKey[$0.key] != nil }
        }
        if dirtySearchTurnKeys.contains(where: { nextIndexByKey[$0] == nil }) {
            dirtySearchTurnKeys = dirtySearchTurnKeys.filter { nextIndexByKey[$0] != nil }
        }

        if nextOrderedKeys != cachedOrderedTurnKeys {
            turnsOrderVersion &+= 1
        }
        turnVersionByKey = nextVersions
        cachedOrderedTurnKeys = nextOrderedKeys
        turnIndexByKey = nextIndexByKey
        subagentBearingTurnKeys = nextSubagentKeys
        inlineAgentEmbedTurnKeys = nextInlineEmbedKeys
        outlineSignatureByTurnKey = nextOutlineSigs
        recomputeOverallOutline(with: overallOutlineHasher.finalize())
        return turnsChanged
    }

    /// Updates indices incrementally after `OrbitStageStoreReducer.applyTailSliceInPlace` without
    /// scanning unchanged historical turns when `mutation.keysChanged == false`.
    public mutating func applyIncrementalTail<Turn>(
        mergedTurns: [Turn],
        changedTurns: [Turn],
        mutation: OrbitTailSliceMutationResult,
        keyOf: (Turn) -> String,
        needsLiveSubagents: (Turn) -> Bool,
        hasInlineAgentEmbed: (Turn) -> Bool = { _ in false },
        outlineSignature: (Turn) -> Int
    ) {
        if mutation.keysChanged {
            var nextOrderedKeys: [String] = []
            nextOrderedKeys.reserveCapacity(mergedTurns.count)
            var nextIndexByKey: [String: Int] = Dictionary(minimumCapacity: mergedTurns.count)
            var liveKeys = Set<String>(minimumCapacity: mergedTurns.count)
            for (idx, turn) in mergedTurns.enumerated() {
                let key = keyOf(turn)
                nextOrderedKeys.append(key)
                nextIndexByKey[key] = idx
                liveKeys.insert(key)
            }
            pruneDeadKeys(keeping: liveKeys)
            if nextOrderedKeys != cachedOrderedTurnKeys {
                turnsOrderVersion &+= 1
            }
            cachedOrderedTurnKeys = nextOrderedKeys
            turnIndexByKey = nextIndexByKey
        } else if turnIndexByKey.isEmpty && !mergedTurns.isEmpty {
            var nextIndexByKey: [String: Int] = Dictionary(minimumCapacity: mergedTurns.count)
            for (idx, turn) in mergedTurns.enumerated() {
                nextIndexByKey[keyOf(turn)] = idx
            }
            turnIndexByKey = nextIndexByKey
        }

        var outlineAffected = mutation.keysChanged
        for i in 0..<changedTurns.count where i < mutation.itemChanged.count && mutation.itemChanged[i] {
            let turn = changedTurns[i]
            let key = keyOf(turn)
            turnVersionCounter &+= 1
            turnVersionByKey[key] = turnVersionCounter
            turnSearchIndexByKey.removeValue(forKey: key)
            if !key.isEmpty {
                dirtySearchTurnKeys.insert(key)
            }
            if needsLiveSubagents(turn) {
                subagentBearingTurnKeys.insert(key)
            } else {
                subagentBearingTurnKeys.remove(key)
            }
            if hasInlineAgentEmbed(turn) {
                inlineAgentEmbedTurnKeys.insert(key)
            } else {
                inlineAgentEmbedTurnKeys.remove(key)
            }
            let turnSig = outlineSignature(turn)
            if outlineSignatureByTurnKey[key] != turnSig {
                outlineSignatureByTurnKey[key] = turnSig
                outlineAffected = true
            }
        }

        if outlineAffected {
            recomputeOverallOutline(mergedTurns: mergedTurns, keyOf: keyOf, outlineSignature: outlineSignature)
        }
    }

    /// Updates indices after a prepend or head/tail slice replacement, pruning any replaced/removed
    /// turn keys across all index maps/sets.
    public mutating func applyPrependedOrReplaced<Turn>(
        mutatedTurns: [Turn],
        mergedTurns: [Turn],
        keyOf: (Turn) -> String,
        needsLiveSubagents: (Turn) -> Bool,
        hasInlineAgentEmbed: (Turn) -> Bool = { _ in false },
        outlineSignature: (Turn) -> Int
    ) {
        var nextOrderedKeys: [String] = []
        nextOrderedKeys.reserveCapacity(mergedTurns.count)
        var nextIndexByKey: [String: Int] = Dictionary(minimumCapacity: mergedTurns.count)
        var liveKeys = Set<String>(minimumCapacity: mergedTurns.count)
        for (idx, turn) in mergedTurns.enumerated() {
            let key = keyOf(turn)
            nextOrderedKeys.append(key)
            nextIndexByKey[key] = idx
            liveKeys.insert(key)
        }
        pruneDeadKeys(keeping: liveKeys)

        for turn in mutatedTurns {
            let key = keyOf(turn)
            guard liveKeys.contains(key) else { continue }
            turnVersionCounter &+= 1
            turnVersionByKey[key] = turnVersionCounter
            turnSearchIndexByKey.removeValue(forKey: key)
            if !key.isEmpty {
                dirtySearchTurnKeys.insert(key)
            }
            if needsLiveSubagents(turn) {
                subagentBearingTurnKeys.insert(key)
            } else {
                subagentBearingTurnKeys.remove(key)
            }
            if hasInlineAgentEmbed(turn) {
                inlineAgentEmbedTurnKeys.insert(key)
            } else {
                inlineAgentEmbedTurnKeys.remove(key)
            }
            outlineSignatureByTurnKey[key] = outlineSignature(turn)
        }

        if nextOrderedKeys != cachedOrderedTurnKeys {
            turnsOrderVersion &+= 1
        }
        cachedOrderedTurnKeys = nextOrderedKeys
        turnIndexByKey = nextIndexByKey
        recomputeOverallOutline(mergedTurns: mergedTurns, keyOf: keyOf, outlineSignature: outlineSignature)
    }

    private mutating func recomputeOverallOutline<Turn>(
        mergedTurns: [Turn],
        keyOf: (Turn) -> String,
        outlineSignature: (Turn) -> Int
    ) {
        var hasher = Hasher()
        hasher.combine(mergedTurns.count)
        for turn in mergedTurns {
            let key = keyOf(turn)
            if let cached = outlineSignatureByTurnKey[key] {
                hasher.combine(cached)
            } else {
                let computed = outlineSignature(turn)
                outlineSignatureByTurnKey[key] = computed
                hasher.combine(computed)
            }
        }
        recomputeOverallOutline(with: hasher.finalize())
    }

    private mutating func recomputeOverallOutline(with nextSignature: Int) {
        if nextSignature != lastOutlineSignature {
            lastOutlineSignature = nextSignature
            outlineVersion &+= 1
        }
    }
}

public enum OrbitStageStoreReducer {
    /// Mutates `turns` strictly in-place (`turns[replaceFrom + i] = changedTurns[i]`) without
    /// binding any secondary copy of `turns`, keeping `turns` uniquely referenced (`refcount == 1`)
    /// so 30Hz streaming token deltas avoid O(N) COW array copies.
    public static func applyTailSliceInPlace<Turn: Equatable>(
        turns: inout [Turn],
        replaceFrom: Int,
        changedTurns: [Turn],
        keyOf: (Turn) -> String,
        areEqual: (Turn, Turn) -> Bool = (==)
    ) -> OrbitTailSliceMutationResult {
        if changedTurns.isEmpty && replaceFrom == turns.count {
            return OrbitTailSliceMutationResult(turnsChanged: false, keysChanged: false, itemChanged: [])
        }

        let oldTailCount = turns.count - replaceFrom
        let overlapCount = min(max(0, oldTailCount), changedTurns.count)
        var keysChanged = (oldTailCount != changedTurns.count)
        var itemChanged = Array(repeating: true, count: changedTurns.count)
        var anyDiffers = (oldTailCount != changedTurns.count)

        for i in 0..<overlapCount {
            let existingIdx = replaceFrom + i
            if !keysChanged && keyOf(turns[existingIdx]) != keyOf(changedTurns[i]) {
                keysChanged = true
            }
            let differs = !areEqual(turns[existingIdx], changedTurns[i])
            itemChanged[i] = differs
            if differs {
                anyDiffers = true
            }
        }

        guard anyDiffers else {
            return OrbitTailSliceMutationResult(
                turnsChanged: false,
                keysChanged: false,
                itemChanged: itemChanged
            )
        }

        for i in 0..<overlapCount where itemChanged[i] {
            turns[replaceFrom + i] = changedTurns[i]
        }
        if changedTurns.count > overlapCount {
            turns.append(contentsOf: changedTurns.dropFirst(overlapCount))
        } else if oldTailCount > overlapCount {
            turns.removeLast(oldTailCount - overlapCount)
        }

        return OrbitTailSliceMutationResult(
            turnsChanged: true,
            keysChanged: keysChanged,
            itemChanged: itemChanged
        )
    }

    /// Resolves `auxRevision` advancement for `applyPrependDelta`.
    /// When `omitSessionDiffs == true` and `!auxUnchanged` with an empty `sessionTurnDiffs` payload,
    /// keeps `auxRevision` at `currentAuxRevision` so the next `refreshDelta` fetches authoritative
    /// `sessionTurnDiffs` instead of freezing stale diffs forever.
    public static func resolvePrependAux(
        currentAuxRevision: UInt64,
        deltaAuxRevision: UInt64,
        auxUnchanged: Bool,
        omitSessionDiffs: Bool,
        incomingDiffsEmpty: Bool
    ) -> OrbitPrependAuxResolution {
        let reuseAux = auxUnchanged && deltaAuxRevision == currentAuxRevision
        if reuseAux {
            return OrbitPrependAuxResolution(
                reuseAux: true,
                diffsWereOmitted: false,
                nextAuxRevision: currentAuxRevision,
                auxRevisionAdvanced: false
            )
        }
        let diffsWereOmitted = omitSessionDiffs && incomingDiffsEmpty
        if diffsWereOmitted {
            return OrbitPrependAuxResolution(
                reuseAux: false,
                diffsWereOmitted: true,
                nextAuxRevision: currentAuxRevision,
                auxRevisionAdvanced: false
            )
        }
        return OrbitPrependAuxResolution(
            reuseAux: false,
            diffsWereOmitted: false,
            nextAuxRevision: deltaAuxRevision,
            auxRevisionAdvanced: deltaAuxRevision != currentAuxRevision
        )
    }

    /// Bounds `resolvedTurnLimit` to `max(loadedTurnCount, defaultTurnLimit)` even when
    /// `windowStartTurnIndex == 0` after upward pagination, preventing unbounded `nil` full-stage
    /// pulls during prepend drift recovery.
    public static func resolvedTurnLimit(
        explicit: UInt32? = nil,
        defaultTurnLimit: UInt32?,
        hasExpandedWindow: Bool,
        loadedTurnCount: Int
    ) -> UInt32? {
        if let explicit { return explicit }
        guard let configured = defaultTurnLimit, configured > 0 else { return nil }
        if hasExpandedWindow || loadedTurnCount > Int(configured) {
            return UInt32(max(Int(configured), loadedTurnCount))
        }
        return configured
    }
}
