#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

public struct OrbitDockBudgetAllocation: Equatable, Sendable {
    public let decisionBudget: CGFloat
    public let planShelfBudget: CGFloat
    public let autocompleteBudget: CGFloat

    public init(decisionBudget: CGFloat, planShelfBudget: CGFloat, autocompleteBudget: CGFloat) {
        self.decisionBudget = decisionBudget
        self.planShelfBudget = planShelfBudget
        self.autocompleteBudget = autocompleteBudget
    }
}

public enum OrbitDockLayoutLogic {
    public static func allocateDockBudgets(
        viewportHeight: CGFloat, composerHeight: CGFloat, veilHeight: CGFloat,
        hasDecisions: Bool, hasPlanShelf: Bool, isAutocompleteActive: Bool = false
    ) -> OrbitDockBudgetAllocation {
        let height = max(0, viewportHeight)
        let reservedStage = min(80, height * 0.25)
        let rawAvailable = max(0, height - max(0, composerHeight) - max(0, veilHeight))
        let availableWithStage = max(0, rawAvailable - reservedStage)
        let decision: CGFloat
        let shelf: CGFloat
        let autocomplete: CGFloat
        if isAutocompleteActive {
            let decisionFloor = hasDecisions ? min(rawAvailable * 0.5, 72) : 0
            let maxForAutocomplete = max(0, rawAvailable - decisionFloor)
            autocomplete = min(maxForAutocomplete, min(176, max(min(96, maxForAutocomplete), height * 0.28)))
            let remainingRaw = max(0, rawAvailable - autocomplete)
            let remainingWithStage = max(0, availableWithStage - autocomplete)
            if hasDecisions {
                decision = min(remainingRaw, max(decisionFloor, min(height * 0.36, remainingWithStage)))
                shelf = hasPlanShelf ? max(0, min(height * 0.18, remainingWithStage - decision)) : 0
            } else {
                decision = 0
                shelf = hasPlanShelf ? max(0, min(height * 0.20, remainingWithStage)) : 0
            }
        } else {
            autocomplete = 0
            switch (hasDecisions, hasPlanShelf) {
            case (true, true):
                let decisionFloor = min(rawAvailable, 72)
                let shelfThreshold: CGFloat = 44
                let minComfortableDecision: CGFloat = 200
                if availableWithStage >= minComfortableDecision + shelfThreshold {
                    let preferredDecision = max(minComfortableDecision, availableWithStage * 0.72)
                    let maxDecisionForShelf = availableWithStage - shelfThreshold
                    decision = min(rawAvailable, min(maxDecisionForShelf, max(decisionFloor, preferredDecision)))
                } else {
                    let preferredDecision = max(min(224, rawAvailable), availableWithStage * 0.72)
                    let decisionCap = max(availableWithStage, min(224, rawAvailable))
                    decision = min(rawAvailable, max(decisionFloor, min(decisionCap, preferredDecision)))
                }
                shelf = max(0, min(height * 0.20, availableWithStage - decision))
            case (true, false):
                let decisionFloor = min(rawAvailable, 72)
                let preferredDecision = max(min(224, rawAvailable), min(height * 0.46, availableWithStage))
                let decisionCap = max(availableWithStage, min(224, rawAvailable))
                decision = min(rawAvailable, max(decisionFloor, min(decisionCap, preferredDecision)))
                shelf = 0
            case (false, true):
                decision = 0
                shelf = min(height * 0.22, availableWithStage)
            case (false, false):
                decision = 0
                shelf = 0
            }
        }
        return .init(decisionBudget: decision, planShelfBudget: shelf, autocompleteBudget: autocomplete)
    }

    public static func computeTrailingDockClearance(dockHeight: CGFloat, veilHeight: CGFloat) -> CGFloat {
        max(0, dockHeight) + max(0, veilHeight)
    }

    public static func shouldRestoreBottomAnchorAfterDockGrowth(
        wasPinnedToBottom: Bool, oldDockHeight: CGFloat, newDockHeight: CGFloat
    ) -> Bool {
        wasPinnedToBottom && newDockHeight > oldDockHeight
    }

    public static func computeUnobscuredStageViewportHeight(totalHeight: CGFloat, dockHeight: CGFloat) -> CGFloat {
        max(0, totalHeight - max(0, dockHeight))
    }

    public static func computeScrollToBottomPillVisibility(
        hasRows: Bool, isBottomAnchorMounted: Bool,
        unobscuredViewportHeight: CGFloat, minimumViewportHeight: CGFloat
    ) -> Bool {
        hasRows && !isBottomAnchorMounted && unobscuredViewportHeight >= minimumViewportHeight
    }

    public static func computeAutocompleteListHeight(
        rowCount: Int, rowHeight: CGFloat, padding: CGFloat, maxHeight: CGFloat
    ) -> (height: CGFloat, scrollEnabled: Bool) {
        guard rowCount > 0 else { return (0, false) }
        let contentHeight = CGFloat(rowCount) * max(0, rowHeight) + max(0, padding)
        let cap = max(0, maxHeight)
        return (min(contentHeight, cap), contentHeight > cap)
    }
}

public enum OrbitAttachmentReadinessLogic {
    public enum Attachment: Equatable {
        case uploading, failed, ready
    }

    public struct Readiness: Equatable {
        public let hasUploading: Bool
        public let hasFailed: Bool
        public var canSubmit: Bool { !hasUploading && !hasFailed }
    }

    public static func evaluateReadiness(attachments: [Attachment]) -> Readiness {
        Readiness(hasUploading: attachments.contains(.uploading), hasFailed: attachments.contains(.failed))
    }
}

public enum OrbitDraftMutationOrderLogic {
    public static func isCurrent(generation: UInt64, latestGeneration: UInt64?) -> Bool {
        generation == latestGeneration
    }
}

public enum OrbitTokenReplacementLogic {
    /// A UIKit-compatible UTF-16 range covering the complete mention around the caret.
    public static func mentionRange(in text: String, caretUTF16Offset: Int) -> NSRange? {
        guard caretUTF16Offset >= 0, caretUTF16Offset <= text.utf16.count,
              let trigger = OrbitComposerLogic.findActiveTrigger(in: text, cursorUtf16Offset: caretUTF16Offset),
              trigger.kind == .mention else { return nil }
        let utf16 = text.utf16
        let offset = utf16.index(utf16.startIndex, offsetBy: caretUTF16Offset)
        guard let caret = String.Index(offset, within: text) else { return nil }
        let delimiters = "[]{}()<>\"'`,;!?"
        guard !trigger.query.contains(where: { delimiters.contains($0) }) else { return nil }

        var end = caret
        while end < text.endIndex, !text[end].isWhitespace, !delimiters.contains(text[end]) {
            end = text.index(after: end)
        }
        let endOffset = end.utf16Offset(in: text)
        return NSRange(location: trigger.rangeLocationUtf16, length: endOffset - trigger.rangeLocationUtf16)
    }
}

// MARK: - Unified Mobile Header Display Model (Silent-When-Healthy Parity Across iOS / Android / HarmonyOS)

public enum OrbitHeaderMode: Equatable, Sendable {
    case unpaired
    case overview
    case paSetup
    case draft
    case subagent
    case personalAgent
    case activeSession
}

public enum OrbitHeaderTitleKind: Equatable, Sendable {
    case orbit
    case overview
    case personalAgent
    case newConversation
    case text
}

public enum OrbitHeaderSubtitleKind: Equatable, Sendable {
    case none
    case hostsCount
    case networkOffline
    case connecting
    case offline
    case subagentParent
    case worktreeBranch
    case hostWorktree
    case hostRepo
    case repoBranch
    case repo
    case hostSelectProject
    case selectProject
}

public enum OrbitHeaderDegradedTone: Equatable, Sendable {
    case none
    case warning
    case connecting
    case danger
}

public enum OrbitHeaderTitleAction: Equatable, Sendable {
    case none
    case pairHost
    case reconnect
    case workspaceMenu
}

public struct OrbitHeaderDisplayInput: Equatable, Sendable {
    public let hasPairedHosts: Bool
    public let isShowingGlobalOverview: Bool
    public let isShowingPaSetup: Bool
    public let isPersonalAgentSession: Bool
    public let isDraft: Bool
    public let isNetworkOffline: Bool
    public let agentTitle: String
    public let parentAgentTitle: String?
    public let activeCwd: String
    public let hostName: String
    public let hostCount: Int
    public let isConnectionHealthy: Bool
    public let isConnecting: Bool
    public let gitBranch: String
    public let isWorktree: Bool

    public init(
        hasPairedHosts: Bool,
        isShowingGlobalOverview: Bool = false,
        isShowingPaSetup: Bool = false,
        isPersonalAgentSession: Bool = false,
        isDraft: Bool = false,
        isNetworkOffline: Bool = false,
        agentTitle: String = "",
        parentAgentTitle: String? = nil,
        activeCwd: String = "",
        hostName: String = "",
        hostCount: Int = 0,
        isConnectionHealthy: Bool = true,
        isConnecting: Bool = false,
        gitBranch: String = "",
        isWorktree: Bool = false
    ) {
        self.hasPairedHosts = hasPairedHosts
        self.isShowingGlobalOverview = isShowingGlobalOverview
        self.isShowingPaSetup = isShowingPaSetup
        self.isPersonalAgentSession = isPersonalAgentSession
        self.isDraft = isDraft
        self.isNetworkOffline = isNetworkOffline
        self.agentTitle = agentTitle
        self.parentAgentTitle = parentAgentTitle
        self.activeCwd = activeCwd
        self.hostName = hostName
        self.hostCount = hostCount
        self.isConnectionHealthy = isConnectionHealthy
        self.isConnecting = isConnecting
        self.gitBranch = gitBranch
        self.isWorktree = isWorktree
    }
}

public struct OrbitHeaderDisplayModel: Equatable, Sendable {
    public let mode: OrbitHeaderMode
    public let titleKind: OrbitHeaderTitleKind
    public let titleText: String
    public let subtitleKind: OrbitHeaderSubtitleKind
    public let subtitlePrimary: String
    public let subtitleSecondary: String
    public let degradedTone: OrbitHeaderDegradedTone
    public let showsLeadingBack: Bool
    public let showsTitleChevron: Bool
    public let titleAction: OrbitHeaderTitleAction
    public let allowsScrollDivider: Bool
    public let showsOverviewButton: Bool
    public let isCwdUnset: Bool
}

public enum OrbitHeaderDisplayLogic {
    public static func isWorkspaceCwdUnset(_ activeCwd: String) -> Bool {
        let clean = activeCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty || clean == "~"
    }

    public static func basenameOfCwd(_ activeCwd: String) -> String {
        let trimmed = activeCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "~" else { return "" }
        let normalized = trimmed.replacingOccurrences(of: "\\", with: "/")
        let stripped = normalized.reversed().drop(while: { $0 == "/" }).reversed()
        let str = String(stripped)
        if str.isEmpty { return "/" }
        if let idx = str.lastIndex(of: "/") {
            let tail = String(str[str.index(after: idx)...])
            return tail.isEmpty ? str : tail
        }
        return str
    }

    public static func resolve(_ input: OrbitHeaderDisplayInput) -> OrbitHeaderDisplayModel {
        let hostName = input.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cwdUnset = isWorkspaceCwdUnset(input.activeCwd)
        let repo = basenameOfCwd(input.activeCwd)
        let branch = input.gitBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = input.agentTitle.trimmingCharacters(in: .whitespacesAndNewlines)

        if !input.hasPairedHosts {
            return OrbitHeaderDisplayModel(
                mode: .unpaired,
                titleKind: .orbit,
                titleText: "Orbit",
                subtitleKind: .none,
                subtitlePrimary: "",
                subtitleSecondary: "",
                degradedTone: .none,
                showsLeadingBack: false,
                showsTitleChevron: false,
                titleAction: .pairHost,
                allowsScrollDivider: false,
                showsOverviewButton: false,
                isCwdUnset: cwdUnset
            )
        }

        if input.isShowingGlobalOverview {
            return OrbitHeaderDisplayModel(
                mode: .overview,
                titleKind: .overview,
                titleText: "",
                subtitleKind: .none,
                subtitlePrimary: "",
                subtitleSecondary: "",
                degradedTone: .none,
                showsLeadingBack: false,
                showsTitleChevron: false,
                titleAction: .none,
                allowsScrollDivider: true,
                showsOverviewButton: false,
                isCwdUnset: cwdUnset
            )
        }

        if input.isShowingPaSetup {
            return OrbitHeaderDisplayModel(
                mode: .paSetup,
                titleKind: .personalAgent,
                titleText: "",
                subtitleKind: input.hostCount > 1 ? .hostsCount : .none,
                subtitlePrimary: hostName,
                subtitleSecondary: "",
                degradedTone: .none,
                showsLeadingBack: false,
                showsTitleChevron: false,
                titleAction: .none,
                allowsScrollDivider: false,
                showsOverviewButton: false,
                isCwdUnset: cwdUnset
            )
        }

        if input.isDraft {
            return OrbitHeaderDisplayModel(
                mode: .draft,
                titleKind: .newConversation,
                titleText: "",
                subtitleKind: .none,
                subtitlePrimary: "",
                subtitleSecondary: "",
                degradedTone: .none,
                showsLeadingBack: false,
                showsTitleChevron: false,
                titleAction: .none,
                allowsScrollDivider: false,
                showsOverviewButton: false,
                isCwdUnset: cwdUnset
            )
        }

        if let rawParent = input.parentAgentTitle {
            let cleanParent = rawParent.trimmingCharacters(in: .whitespacesAndNewlines)
            let titleKind: OrbitHeaderTitleKind = cleanTitle.isEmpty ? .newConversation : .text
            if input.isNetworkOffline {
                return OrbitHeaderDisplayModel(
                    mode: .subagent,
                    titleKind: titleKind,
                    titleText: cleanTitle,
                    subtitleKind: .networkOffline,
                    subtitlePrimary: "",
                    subtitleSecondary: "",
                    degradedTone: .warning,
                    showsLeadingBack: true,
                    showsTitleChevron: false,
                    titleAction: .none,
                    allowsScrollDivider: true,
                    showsOverviewButton: false,
                    isCwdUnset: cwdUnset
                )
            }
            if !input.isConnectionHealthy {
                return OrbitHeaderDisplayModel(
                    mode: .subagent,
                    titleKind: titleKind,
                    titleText: cleanTitle,
                    subtitleKind: input.isConnecting ? .connecting : .offline,
                    subtitlePrimary: hostName,
                    subtitleSecondary: "",
                    degradedTone: input.isConnecting ? .connecting : .danger,
                    showsLeadingBack: true,
                    showsTitleChevron: false,
                    titleAction: input.isConnecting ? .none : .reconnect,
                    allowsScrollDivider: true,
                    showsOverviewButton: false,
                    isCwdUnset: cwdUnset
                )
            }
            return OrbitHeaderDisplayModel(
                mode: .subagent,
                titleKind: titleKind,
                titleText: cleanTitle,
                subtitleKind: .subagentParent,
                subtitlePrimary: cleanParent,
                subtitleSecondary: "",
                degradedTone: .none,
                showsLeadingBack: true,
                showsTitleChevron: false,
                titleAction: .none,
                allowsScrollDivider: true,
                showsOverviewButton: false,
                isCwdUnset: cwdUnset
            )
        }

        if input.isPersonalAgentSession {
            if input.isNetworkOffline {
                return OrbitHeaderDisplayModel(
                    mode: .personalAgent,
                    titleKind: .personalAgent,
                    titleText: "",
                    subtitleKind: .networkOffline,
                    subtitlePrimary: "",
                    subtitleSecondary: "",
                    degradedTone: .warning,
                    showsLeadingBack: false,
                    showsTitleChevron: false,
                    titleAction: .none,
                    allowsScrollDivider: true,
                    showsOverviewButton: true,
                    isCwdUnset: cwdUnset
                )
            }
            if !input.isConnectionHealthy {
                return OrbitHeaderDisplayModel(
                    mode: .personalAgent,
                    titleKind: .personalAgent,
                    titleText: "",
                    subtitleKind: input.isConnecting ? .connecting : .offline,
                    subtitlePrimary: hostName,
                    subtitleSecondary: "",
                    degradedTone: input.isConnecting ? .connecting : .danger,
                    showsLeadingBack: false,
                    showsTitleChevron: false,
                    titleAction: input.isConnecting ? .none : .reconnect,
                    allowsScrollDivider: true,
                    showsOverviewButton: true,
                    isCwdUnset: cwdUnset
                )
            }
            return OrbitHeaderDisplayModel(
                mode: .personalAgent,
                titleKind: .personalAgent,
                titleText: "",
                subtitleKind: input.hostCount > 1 ? .hostsCount : .none,
                subtitlePrimary: hostName,
                subtitleSecondary: "",
                degradedTone: .none,
                showsLeadingBack: false,
                showsTitleChevron: false,
                titleAction: .none,
                allowsScrollDivider: true,
                showsOverviewButton: true,
                isCwdUnset: cwdUnset
            )
        }

        let titleKind: OrbitHeaderTitleKind = cleanTitle.isEmpty ? .newConversation : .text
        if input.isNetworkOffline {
            return OrbitHeaderDisplayModel(
                mode: .activeSession,
                titleKind: titleKind,
                titleText: cleanTitle,
                subtitleKind: .networkOffline,
                subtitlePrimary: "",
                subtitleSecondary: "",
                degradedTone: .warning,
                showsLeadingBack: false,
                showsTitleChevron: false,
                titleAction: .none,
                allowsScrollDivider: true,
                showsOverviewButton: true,
                isCwdUnset: cwdUnset
            )
        }
        if !input.isConnectionHealthy {
            return OrbitHeaderDisplayModel(
                mode: .activeSession,
                titleKind: titleKind,
                titleText: cleanTitle,
                subtitleKind: input.isConnecting ? .connecting : .offline,
                subtitlePrimary: hostName,
                subtitleSecondary: "",
                degradedTone: input.isConnecting ? .connecting : .danger,
                showsLeadingBack: false,
                showsTitleChevron: false,
                titleAction: input.isConnecting ? .none : .reconnect,
                allowsScrollDivider: true,
                showsOverviewButton: true,
                isCwdUnset: cwdUnset
            )
        }

        let isMultiHost = input.hostCount > 1
        if cwdUnset {
            return OrbitHeaderDisplayModel(
                mode: .activeSession,
                titleKind: titleKind,
                titleText: cleanTitle,
                subtitleKind: (!hostName.isEmpty) ? .hostSelectProject : .selectProject,
                subtitlePrimary: hostName,
                subtitleSecondary: "",
                degradedTone: .none,
                showsLeadingBack: false,
                showsTitleChevron: true,
                titleAction: .workspaceMenu,
                allowsScrollDivider: true,
                showsOverviewButton: true,
                isCwdUnset: true
            )
        }

        if input.isWorktree && !branch.isEmpty {
            return OrbitHeaderDisplayModel(
                mode: .activeSession,
                titleKind: titleKind,
                titleText: cleanTitle,
                subtitleKind: (isMultiHost && !hostName.isEmpty) ? .hostWorktree : .worktreeBranch,
                subtitlePrimary: (isMultiHost && !hostName.isEmpty) ? hostName : branch,
                subtitleSecondary: (isMultiHost && !hostName.isEmpty) ? branch : "",
                degradedTone: .none,
                showsLeadingBack: false,
                showsTitleChevron: true,
                titleAction: .workspaceMenu,
                allowsScrollDivider: true,
                showsOverviewButton: true,
                isCwdUnset: false
            )
        }

        if isMultiHost && !hostName.isEmpty {
            return OrbitHeaderDisplayModel(
                mode: .activeSession,
                titleKind: titleKind,
                titleText: cleanTitle,
                subtitleKind: .hostRepo,
                subtitlePrimary: hostName,
                subtitleSecondary: repo,
                degradedTone: .none,
                showsLeadingBack: false,
                showsTitleChevron: true,
                titleAction: .workspaceMenu,
                allowsScrollDivider: true,
                showsOverviewButton: true,
                isCwdUnset: false
            )
        }

        if !branch.isEmpty {
            return OrbitHeaderDisplayModel(
                mode: .activeSession,
                titleKind: titleKind,
                titleText: cleanTitle,
                subtitleKind: .repoBranch,
                subtitlePrimary: repo,
                subtitleSecondary: branch,
                degradedTone: .none,
                showsLeadingBack: false,
                showsTitleChevron: true,
                titleAction: .workspaceMenu,
                allowsScrollDivider: true,
                showsOverviewButton: true,
                isCwdUnset: false
            )
        }

        return OrbitHeaderDisplayModel(
            mode: .activeSession,
            titleKind: titleKind,
            titleText: cleanTitle,
            subtitleKind: .repo,
            subtitlePrimary: repo,
            subtitleSecondary: "",
            degradedTone: .none,
            showsLeadingBack: false,
            showsTitleChevron: true,
            titleAction: .workspaceMenu,
            allowsScrollDivider: true,
            showsOverviewButton: true,
            isCwdUnset: false
        )
    }
}

// MARK: - Compact Host Label & Collision-Safe Disambiguation (Parity-4/5)

public struct OrbitHostLabelInput: Equatable, Hashable, Sendable {
    public let hostId: String
    public let displayName: String
    public let hostname: String
    public let fallbackEndpoint: String?

    public init(
        hostId: String,
        displayName: String,
        hostname: String = "",
        fallbackEndpoint: String? = nil
    ) {
        self.hostId = hostId
        self.displayName = displayName
        self.hostname = hostname
        self.fallbackEndpoint = fallbackEndpoint
    }
}

public enum OrbitHostLabelLogic {
    private static let maxFullFqdnLength = 24
    private static let minFqdnLabelCount = 3
    private static let minKeptPrefixLength = 2
    private static let localSuffix = ".local"

    /// Compacts a single host label by preferring trimmed `displayName` over `hostname`,
    /// stripping trailing case-insensitive `.local` when the prefix has at least 2 characters,
    /// and conservatively shortening multi-label FQDNs longer than 24 characters with >= 3 dot labels.
    /// Raw IPv4/IPv6 addresses and names containing `:` or whitespace are returned verbatim (trimmed).
    public static func compactLabel(displayName: String, hostname: String = "") -> String {
        let trimmedDisplay = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = !trimmedDisplay.isEmpty
            ? trimmedDisplay
            : hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        return compactSingle(raw)
    }

    /// Computes collision-safe compact labels keyed by `hostId` across a fleet of paired hosts.
    /// When distinct hosts collapse to the same compacted label (case-insensitively), keeps the
    /// minimal distinguishing DNS labels (stripping shared trailing domain labels) or falls back
    /// to a unique endpoint suffix (`OrbitEndpointLogic.disambiguationSuffix`) / short `#hostId` tag.
    public static func disambiguatedLabels(for hosts: [OrbitHostLabelInput]) -> [String: String] {
        guard !hosts.isEmpty else { return [:] }

        var uniqueHosts: [OrbitHostLabelInput] = []
        uniqueHosts.reserveCapacity(hosts.count)
        var seenHostIds: Set<String> = []
        seenHostIds.reserveCapacity(hosts.count)
        for host in hosts {
            if seenHostIds.insert(host.hostId).inserted {
                uniqueHosts.append(host)
            }
        }

        let rawNames = uniqueHosts.map(rawPrimaryName(for:))
        let baseLabels = rawNames.map(compactSingle(_:))

        if uniqueHosts.count == 1 {
            return [uniqueHosts[0].hostId: baseLabels[0]]
        }

        var labels = baseLabels

        // Pass 1: Resolve collisions introduced by `.local` stripping or FQDN compaction via DNS labels.
        var baseBuckets: [String: [Int]] = [:]
        baseBuckets.reserveCapacity(uniqueHosts.count)
        for index in uniqueHosts.indices {
            baseBuckets[baseLabels[index].lowercased(), default: []].append(index)
        }

        for key in baseBuckets.keys.sorted() {
            guard let indices = baseBuckets[key], indices.count > 1 else { continue }
            let bucketSet = Set(indices)
            var outsideLower: Set<String> = []
            for idx in uniqueHosts.indices where !bucketSet.contains(idx) {
                outsideLower.insert(labels[idx].lowercased())
                outsideLower.insert(rawNames[idx].lowercased())
            }

            var proposed: [Int: String] = [:]
            proposed.reserveCapacity(indices.count)
            for idx in indices {
                let raw = rawNames[idx]
                let base = baseLabels[idx]
                guard raw != base, isCompactableHostname(raw) else {
                    proposed[idx] = base
                    continue
                }
                let rawLower = raw.lowercased()
                let distinctPeers = indices.compactMap { peerIdx -> String? in
                    guard peerIdx != idx else { return nil }
                    let peerRaw = rawNames[peerIdx]
                    guard !peerRaw.isEmpty, peerRaw.lowercased() != rawLower else { return nil }
                    return peerRaw
                }
                guard !distinctPeers.isEmpty else {
                    proposed[idx] = base
                    continue
                }
                proposed[idx] = stripSharedTrailingDomainLabels(raw, peers: distinctPeers)
            }

            for idx in indices {
                let candidate = proposed[idx] ?? baseLabels[idx]
                let lower = candidate.lowercased()
                let hasDistinctRawCollision = indices.contains { peerIdx in
                    peerIdx != idx
                        && rawNames[peerIdx].lowercased() != rawNames[idx].lowercased()
                        && (proposed[peerIdx] ?? baseLabels[peerIdx]).lowercased() == lower
                }
                if outsideLower.contains(lower) || hasDistinctRawCollision {
                    labels[idx] = rawNames[idx]
                } else {
                    labels[idx] = candidate
                }
            }
        }

        // Pass 2: Resolve any remaining collisions (identical display names or raw names) via endpoint or `#hostId`.
        var finalBuckets: [String: [Int]] = [:]
        finalBuckets.reserveCapacity(uniqueHosts.count)
        for index in uniqueHosts.indices {
            let key = labels[index].lowercased()
            if !key.isEmpty {
                finalBuckets[key, default: []].append(index)
            }
        }

        for key in finalBuckets.keys.sorted() {
            guard let indices = finalBuckets[key], indices.count > 1 else { continue }
            let bucketSet = Set(indices)
            var outsideLower: Set<String> = []
            for idx in uniqueHosts.indices where !bucketSet.contains(idx) {
                outsideLower.insert(labels[idx].lowercased())
            }

            let endpointCandidates = indices.compactMap { idx -> (Int, String)? in
                guard let suffix = endpointDisambiguationLabel(for: uniqueHosts[idx]) else {
                    return nil
                }
                return (idx, "\(labels[idx]) · \(suffix)")
            }

            if endpointCandidates.count == indices.count {
                let lowered = endpointCandidates.map { $0.1.lowercased() }
                let uniqueInBucket = Set(lowered).count == lowered.count
                let clashesOutside = lowered.contains(where: { outsideLower.contains($0) })
                if uniqueInBucket && !clashesOutside {
                    for (idx, value) in endpointCandidates {
                        labels[idx] = value
                    }
                    continue
                }
            }

            let tags = uniqueShortHostIdTags(
                for: indices.map { uniqueHosts[$0].hostId },
                baseLabels: indices.map { labels[$0] },
                forbiddenLower: outsideLower
            )
            for (offset, idx) in indices.enumerated() {
                let tag = tags[offset]
                if !tag.isEmpty {
                    labels[idx] = "\(labels[idx]) #\(tag)"
                }
            }
        }

        var result: [String: String] = [:]
        result.reserveCapacity(uniqueHosts.count)
        for idx in uniqueHosts.indices {
            result[uniqueHosts[idx].hostId] = labels[idx]
        }
        return result
    }

    /// Returns the compact, collision-safe display label for `host` within `allHosts`.
    public static func label(for host: OrbitHostLabelInput, among allHosts: [OrbitHostLabelInput]) -> String {
        if allHosts.isEmpty {
            return compactSingle(rawPrimaryName(for: host))
        }
        if allHosts.count == 1 && allHosts[0].hostId == host.hostId {
            return compactSingle(rawPrimaryName(for: host))
        }
        if let existingIndex = allHosts.firstIndex(where: { $0.hostId == host.hostId }) {
            if allHosts[existingIndex] == host {
                return disambiguatedLabels(for: allHosts)[host.hostId] ?? compactSingle(rawPrimaryName(for: host))
            }
            var adjusted = allHosts
            adjusted[existingIndex] = host
            return disambiguatedLabels(for: adjusted)[host.hostId] ?? compactSingle(rawPrimaryName(for: host))
        }
        var combined = allHosts
        combined.append(host)
        return disambiguatedLabels(for: combined)[host.hostId] ?? compactSingle(rawPrimaryName(for: host))
    }

    private static func rawPrimaryName(for host: OrbitHostLabelInput) -> String {
        let display = host.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !display.isEmpty { return display }
        let name = host.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        return host.hostId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isCompactableHostname(_ clean: String) -> Bool {
        guard !clean.isEmpty else { return false }
        if clean.contains(":") || clean.contains(where: { $0.isWhitespace }) {
            return false
        }
        return !isIPv4Address(clean)
    }

    private static func compactSingle(_ clean: String) -> String {
        guard isCompactableHostname(clean) else { return clean }

        var working = clean
        if let localRange = working.range(of: localSuffix, options: [.caseInsensitive, .anchored, .backwards]) {
            let prefix = working[..<localRange.lowerBound]
            if prefix.count >= minKeptPrefixLength && !prefix.hasSuffix(".") {
                working = String(prefix)
            }
        }

        if working.count > maxFullFqdnLength {
            let parts = working.split(separator: ".", omittingEmptySubsequences: false)
            if parts.count >= minFqdnLabelCount,
               parts.allSatisfy({ !$0.isEmpty }),
               let first = parts.first,
               first.count >= minKeptPrefixLength {
                return String(first)
            }
        }
        return working
    }

    private static func stripSharedTrailingDomainLabels(_ target: String, peers: [String]) -> String {
        let targetParts = target.split(separator: ".", omittingEmptySubsequences: false)
        guard targetParts.count > 1, targetParts.allSatisfy({ !$0.isEmpty }) else {
            return target
        }
        var sharedSuffixCount = targetParts.count - 1
        for peer in peers {
            let peerParts = peer.split(separator: ".", omittingEmptySubsequences: false)
            guard peerParts.count > 1, peerParts.allSatisfy({ !$0.isEmpty }) else {
                return target
            }
            let maxComparable = min(sharedSuffixCount, peerParts.count - 1)
            var matched = 0
            while matched < maxComparable,
                  targetParts[targetParts.count - 1 - matched].lowercased()
                    == peerParts[peerParts.count - 1 - matched].lowercased() {
                matched += 1
            }
            sharedSuffixCount = matched
            if sharedSuffixCount == 0 {
                return target
            }
        }
        let kept = targetParts.prefix(targetParts.count - sharedSuffixCount).joined(separator: ".")
        return kept.count >= minKeptPrefixLength ? kept : target
    }

    private static func endpointDisambiguationLabel(for host: OrbitHostLabelInput) -> String? {
        guard let raw = host.fallbackEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let normalized = raw.contains("://") ? raw : "http://\(raw)"
        guard let url = URL(string: normalized),
              let parsedHost = url.host,
              !parsedHost.isEmpty else {
            return nil
        }
        if let port = url.port, (1...Int(UInt16.max)).contains(port) {
            return OrbitEndpointLogic.disambiguationSuffix(
                hostId: host.hostId,
                remotePort: UInt16(port),
                directEndpoints: [normalized]
            )
        }
        return parsedHost
    }

    private static func uniqueShortHostIdTags(
        for hostIds: [String],
        baseLabels: [String],
        forbiddenLower: Set<String>
    ) -> [String] {
        let cleaned = hostIds.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        func isValid(_ tags: [String]) -> Bool {
            guard tags.allSatisfy({ !$0.isEmpty }) else { return false }
            var seen: Set<String> = []
            seen.reserveCapacity(tags.count)
            for (index, tag) in tags.enumerated() {
                let fullLower = "\(baseLabels[index]) #\(tag)".lowercased()
                if forbiddenLower.contains(fullLower) || !seen.insert(fullLower).inserted {
                    return false
                }
            }
            return true
        }

        let prefix4 = cleaned.map { String($0.prefix(4)) }
        if isValid(prefix4) { return prefix4 }

        if cleaned.allSatisfy({ $0.count >= 4 }) {
            let suffix4 = cleaned.map { String($0.suffix(4)) }
            if isValid(suffix4) { return suffix4 }
        }

        let maxLen = cleaned.map(\.count).max() ?? 0
        for length in [6, 8, 12, 16, maxLen] where length > 4 {
            let candidate = cleaned.map { String($0.prefix(length)) }
            if isValid(candidate) { return candidate }
        }

        return cleaned
    }

    private static func isIPv4Address(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        for part in parts {
            guard !part.isEmpty,
                  part.count <= 3,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let val = Int(part),
                  (0...255).contains(val) else {
                return false
            }
        }
        return true
    }
}
