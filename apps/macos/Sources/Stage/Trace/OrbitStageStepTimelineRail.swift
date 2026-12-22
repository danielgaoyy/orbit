import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Vertical Step Timeline Rail (Long-List Folding + Search Match Auto-Reveal)

struct OrbitMacStepTimelineRail: View {
    let items: [FfiTimelineItem]
    let cwd: String
    let density: OrbitPlatformDensity
    let isLiveActive: Bool
    let autoExpandErrors: Bool
    let foldHint: FfiTurnFoldHint?
    let highlightQuery: String
    let router: OrbitMacStageActionRouter
    var groupThoughtDurationMs: Int64? = nil
    var scopeKey: String = ""
    var anchorSeq: Int64 = 0
    var liveSubagents: [OrbitOverviewSubagentItem] = []
    var subagentEntries: [FfiSessionSubagentEntry] = []
    var onAskSideQuestion: ((String) -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealedEarlierScope: (scopeKey: String, anchorSeq: Int64)? = nil

    private var isRevealedEarlierForCurrentScope: Bool {
        guard let state = revealedEarlierScope else { return false }
        let transition = OrbitMacStageLogic.resolveDisclosureScopeTransition(
            previousStructuralKey: state.scopeKey,
            previousConfirmedAnchorSeq: state.anchorSeq,
            nextStructuralKey: scopeKey,
            nextAnchorSeq: anchorSeq
        )
        return transition.isSameScope
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let initialVisibility = OrbitMacStageLogic.resolveStepListVisibility(
            totalCount: items.count,
            revealedEarlier: isRevealedEarlierForCurrentScope,
            foldHint: foldHint
        )
        let forceRevealForSearch: Bool = {
            guard initialVisibility.hiddenCount > 0,
                  !highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
            return items.prefix(initialVisibility.visibleStartIndex).contains {
                OrbitStageTraceSearchHelper.itemMatchesQuery($0, query: highlightQuery, cwd: cwd)
            }
        }()
        let visibility = forceRevealForSearch
            ? OrbitMacStageLogic.resolveStepListVisibility(
                totalCount: items.count,
                revealedEarlier: true,
                foldHint: foldHint
            )
            : initialVisibility
        let visibleItems = visibility.hiddenCount > 0
            ? Array(items.dropFirst(visibility.visibleStartIndex))
            : items
        let trailingFailureStartIdx = autoExpandErrors
            ? OrbitMacStageLogic.findTrailingUnrecoveredFailureStartIndex(items: items, foldHint: foldHint)
            : items.count

        VStack(alignment: .leading, spacing: 4) {
            if visibility.hiddenCount > 0 {
                Button {
                    if visibility.hiddenCount > 12 {
                        revealedEarlierScope = (scopeKey, anchorSeq)
                    } else {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            revealedEarlierScope = (scopeKey, anchorSeq)
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 12, weight: .medium))
                            .frame(width: 16, height: 16)
                        Text(
                            visibility.hiddenCount == 1
                                ? OrbitL10n.tr("Show 1 earlier step")
                                : OrbitL10n.fmt("Show %d earlier steps", visibility.hiddenCount)
                        )
                        .font(.system(size: 13, weight: .regular))
                    }
                    .foregroundStyle(palette.fgMuted)
                    .frame(minHeight: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
            }

            let keyedVisibleItems: [(id: String, absoluteIdx: Int, item: FfiTimelineItem)] = {
                var counts: [String: Int] = Dictionary(minimumCapacity: visibleItems.count)
                return visibleItems.enumerated().map { idx, item in
                    let absIdx = visibility.visibleStartIndex + idx
                    let baseKey = Self.stableKey(item: item, index: absIdx)
                    let occ = counts[baseKey, default: 0]
                    counts[baseKey] = occ + 1
                    let uniqueKey = occ == 0 ? baseKey : "\(baseKey)#\(occ)"
                    return (id: uniqueKey, absoluteIdx: absIdx, item: item)
                }
            }()
            ForEach(keyedVisibleItems, id: \.id) { entry in
                let isThinkingItem: Bool = {
                    if case .assistantThinking = entry.item { return true }
                    return false
                }()
                let isTrailingLiveThinking = isThinkingItem && isLiveActive && entry.absoluteIdx == items.count - 1
                let rowNeedsSubagentLiveStatus = Self.itemNeedsLiveSubagents(entry.item)
                let rowNeedsSubagentEntries = rowNeedsSubagentLiveStatus || Self.itemNeedsSubagentEntries(entry.item)
                let shouldAutoExpandFailure = autoExpandErrors && entry.absoluteIdx >= trailingFailureStartIdx
                let itemThoughtDurationMs = isThinkingItem
                    ? OrbitMacStageLogic.resolveThinkingDurationMs(
                        in: items,
                        at: entry.absoluteIdx,
                        groupThoughtDurationMs: groupThoughtDurationMs
                    )
                    : nil
                OrbitMacStepItemRow(
                    item: entry.item,
                    cwd: cwd,
                    density: density,
                    isActivelyThinking: isTrailingLiveThinking,
                    thoughtDurationMs: itemThoughtDurationMs,
                    autoExpandError: shouldAutoExpandFailure,
                    highlightQuery: highlightQuery,
                    router: router,
                    liveSubagents: rowNeedsSubagentLiveStatus ? liveSubagents : [],
                    subagentEntries: rowNeedsSubagentEntries ? subagentEntries : [],
                    onAskSideQuestion: onAskSideQuestion
                )
                .equatable()
            }
        }
        .onChange(of: "\(scopeKey)::\(anchorSeq)") { _, _ in
            guard let state = revealedEarlierScope else { return }
            let transition = OrbitMacStageLogic.resolveDisclosureScopeTransition(
                previousStructuralKey: state.scopeKey,
                previousConfirmedAnchorSeq: state.anchorSeq,
                nextStructuralKey: scopeKey,
                nextAnchorSeq: anchorSeq
            )
            if transition.isSameScope {
                if state.anchorSeq != transition.nextConfirmedAnchorSeq {
                    revealedEarlierScope = (scopeKey, transition.nextConfirmedAnchorSeq)
                }
            } else {
                revealedEarlierScope = nil
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 24)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(palette.hairline)
                .frame(width: 1)
                .padding(.leading, 7)
                .padding(.vertical, 2)
                .allowsHitTesting(false)
        }
    }

    private static func stableKey(item: FfiTimelineItem, index: Int) -> String {
        switch item {
        case let .toolCall(seq, callId, _, _, _, _, _, _, _):
            return callId.isEmpty ? "tool:\(seq):\(index)" : "tool:\(callId)"
        case let .assistantThinking(seq, itemId, _, _, _):
            return itemId.isEmpty ? "think:\(seq):\(index)" : "think:\(itemId)"
        case let .assistantMessage(seq, itemId, _, _, _, _):
            return itemId.isEmpty ? "msg:\(seq):\(index)" : "msg:\(itemId)"
        default:
            return "step:\(OrbitMacStageLogic.timelineItemSeq(item)):\(index)"
        }
    }

    static func itemNeedsLiveSubagents(_ item: FfiTimelineItem) -> Bool {
        switch item {
        case .agentMessage:
            return true
        case let .assistantMessage(_, _, text, _, _, _):
            return text.contains("<") && text.range(of: "<agent-embed", options: .caseInsensitive) != nil
        case let .toolCall(_, _, _, _, _, detail, stepDescriptor, _, _):
            if case .subagent = detail { return true }
            if stepDescriptor?.iconKind == .subagent { return true }
            if case let .generic(toolName, argumentsJson) = detail {
                return OrbitStageParityLogic.parseWaitAgentsToolCall(
                    toolName: toolName,
                    argumentsJson: argumentsJson
                ) != nil || OrbitStageParityLogic.classifyGenericSubagentTool(toolName) != nil
            }
            return false
        default:
            return false
        }
    }

    static func itemNeedsSubagentEntries(_ item: FfiTimelineItem) -> Bool {
        switch item {
        case .assistantMessage:
            return true
        case let .toolCall(_, _, _, _, _, detail, stepDescriptor, _, _):
            if case .subagent = detail { return true }
            return stepDescriptor?.iconKind == .subagent
        default:
            return false
        }
    }
}
