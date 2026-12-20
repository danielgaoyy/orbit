import ImageIO
import SwiftUI
import UIKit

// MARK: - Flattened Stage Row Renderer (`StageDisplayRowView`)

struct StageDisplayRowView: View, Equatable {
    let row: StageDisplayRow
    let activeCwd: String
    let selectedHostId: String?
    let isHostOnline: Bool
    let isActiveAgentTurnBusy: Bool
    let expandAllWorkGroupsByDefault: Bool
    let expandFirstStepByDefault: Bool
    let expandFirstTurnByDefault: Bool
    let isPermissionLive: Bool
    let hostName: String?
    var delegatedPromptContext: StageDelegatedPromptContext = .none
    var livePendingPermissionIds: Set<String>? = nil
    let actions: StageTurnActions
    let expansionStore: StageRowExpansionStore
    let onRequestRewind: (UInt64, String) -> Void
    let onOpenImageGallery: (PromptImageGalleryPresentation) -> Void

    static func == (lhs: StageDisplayRowView, rhs: StageDisplayRowView) -> Bool {
        guard lhs.actions === rhs.actions, lhs.row == rhs.row else { return false }
        switch lhs.row.kind {
        case .prompt:
            return lhs.activeCwd == rhs.activeCwd
                && lhs.selectedHostId == rhs.selectedHostId
                && lhs.isActiveAgentTurnBusy == rhs.isActiveAgentTurnBusy
                && lhs.delegatedPromptContext == rhs.delegatedPromptContext
                && lhs.actions.allowRewind == rhs.actions.allowRewind
        case .stepGroup:
            return lhs.activeCwd == rhs.activeCwd
                && lhs.selectedHostId == rhs.selectedHostId
                && lhs.isHostOnline == rhs.isHostOnline
                && lhs.expansionStore === rhs.expansionStore
                && lhs.expandAllWorkGroupsByDefault == rhs.expandAllWorkGroupsByDefault
                && lhs.expandFirstStepByDefault == rhs.expandFirstStepByDefault
                && lhs.expandFirstTurnByDefault == rhs.expandFirstTurnByDefault
                && lhs.livePendingPermissionIds == rhs.livePendingPermissionIds
        case .tool:
            return lhs.selectedHostId == rhs.selectedHostId && lhs.activeCwd == rhs.activeCwd
        case .thinking, .personalAgentReportDetail:
            return lhs.selectedHostId == rhs.selectedHostId
        case .markdownBlock:
            return lhs.activeCwd == rhs.activeCwd && lhs.selectedHostId == rhs.selectedHostId
        case .changesBar:
            return lhs.activeCwd == rhs.activeCwd
        case .agentMessage(_, true):
            return lhs.selectedHostId == rhs.selectedHostId && lhs.hostName == rhs.hostName
        case .agentMessage(_, false):
            return lhs.selectedHostId == rhs.selectedHostId && lhs.activeCwd == rhs.activeCwd
                && lhs.isActiveAgentTurnBusy == rhs.isActiveAgentTurnBusy
                && lhs.isPermissionLive == rhs.isPermissionLive
        case .turnFooter:
            return lhs.isHostOnline == rhs.isHostOnline
                && lhs.activeCwd == rhs.activeCwd
                && lhs.selectedHostId == rhs.selectedHostId
                && lhs.isActiveAgentTurnBusy == rhs.isActiveAgentTurnBusy
        case .trailingActivity, .liveCompaction:
            return lhs.isHostOnline == rhs.isHostOnline
        case .diagram, .notice, .wakeup, .compaction:
            return true
        }
    }

    var body: some View {
        rowContent
            .padding(.top, row.spacing.topPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var rowContent: some View {
        switch row.kind {
        case let .prompt(turnIndex, seq, text, displayText, slashDirective, badges, inferredBadges, blocks, timestampMs):
            let resolvedCopyText = OrbitAgentLogic.resolvedUserPromptText(
                displayText: displayText,
                slashDirective: slashDirective,
                rawText: text
            )
            if OrbitSubagentDisplayLogic.shouldRenderUserPromptAsDelegatedDirective(
                isProviderSubagent: delegatedPromptContext.isProviderSubagent,
                turnIndex: Int(turnIndex),
                parentAgentId: delegatedPromptContext.parentAgentId,
                badgeCount: badges.count
            ) {
                let cleanDisplay = displayText.trimmingCharacters(in: .whitespacesAndNewlines)
                let hasSlash = !(slashDirective?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                let bubbleText = cleanDisplay.isEmpty ? (hasSlash ? "" : resolvedCopyText) : cleanDisplay
                DelegatedDirectiveCardView(
                    selectedHostId: selectedHostId,
                    actions: actions,
                    sourceHostId: delegatedPromptContext.parentHostId,
                    sourceAgentId: delegatedPromptContext.parentAgentId,
                    sourceTitle: delegatedPromptContext.parentTitle,
                    text: bubbleText,
                    rawText: text,
                    copyText: resolvedCopyText,
                    slashDirective: slashDirective,
                    badges: badges,
                    inferredBadges: inferredBadges,
                    blocks: hasSlash ? [] : blocks,
                    timestampMs: timestampMs,
                    onOpenImageGallery: onOpenImageGallery
                )
            } else {
                UserPromptBubbleView(
                    text: text,
                    badges: badges,
                    displayText: displayText,
                    slashDirective: slashDirective,
                    inferredBadges: inferredBadges,
                    blocks: blocks,
                    timestampMs: timestampMs,
                    hostId: selectedHostId,
                    cwd: activeCwd,
                    isBusy: isActiveAgentTurnBusy,
                    onCopy: {
                        actions.copyPromptText(resolvedCopyText)
                    },
                    onRewind: (actions.allowRewind && !isActiveAgentTurnBusy) ? {
                        onRequestRewind(seq, resolvedCopyText)
                    } : nil,
                    onOpenFileLink: { path, line, endLine in
                        actions.openWorkspaceFiles(initialPath: path, line: line, endLine: endLine)
                    },
                    onOpenImageGallery: onOpenImageGallery,
                    imageReader: { hostId, cwd, path in
                        await actions.readWorkspaceFile(hostId: hostId, cwd: cwd, path: path)
                    }
                )
            }

        case let .stepGroup(
            groupId,
            items,
            summary,
            settledLabel,
            settledDurationMs,
            labelIncludesDuration,
            unrecoveredFailureCount,
            fallbackLiveLabel,
            fallbackLiveDetail,
            startedAtMs,
            latestActivityMs,
            stepDisplayMode,
            keepOpenForTrailingFailure,
            isAutoExpandCandidate,
            isLiveActive,
            showInlineDiffStat,
            isFirstStepBearingTurn,
            isFirstTurn,
            foldHint,
            _
        ):
            StageRowStepGroupHostView(
                groupId: groupId,
                selectedHostId: selectedHostId,
                activeCwd: activeCwd,
                expandAllWorkGroupsByDefault: expandAllWorkGroupsByDefault,
                expandFirstStepByDefault: expandFirstStepByDefault,
                expandFirstTurnByDefault: expandFirstTurnByDefault,
                isFirstStepBearingTurn: isFirstStepBearingTurn,
                isFirstTurn: isFirstTurn,
                actions: actions,
                expansion: expansionStore.group(for: groupId),
                items: items,
                summary: summary,
                settledLabel: settledLabel,
                settledDurationMs: settledDurationMs,
                labelIncludesDuration: labelIncludesDuration,
                unrecoveredFailureCount: unrecoveredFailureCount,
                fallbackLiveLabel: fallbackLiveLabel,
                fallbackLiveDetail: fallbackLiveDetail,
                startedAtMs: startedAtMs,
                latestActivityMs: latestActivityMs,
                isHostOnline: isHostOnline,
                stepDisplayMode: stepDisplayMode,
                keepOpenForTrailingFailure: keepOpenForTrailingFailure,
                isAutoExpandCandidate: isAutoExpandCandidate,
                isLiveActive: isLiveActive,
                showInlineDiffStat: showInlineDiffStat,
                foldHint: foldHint,
                livePendingPermissionIds: livePendingPermissionIds
            )

        case let .thinking(item, isActivelyThinking):
            StepRowView(
                selectedHostId: selectedHostId,
                activeCwd: activeCwd,
                actions: actions,
                item: item,
                autoExpandOnAppear: false,
                autoExpandError: false,
                isActivelyThinking: isActivelyThinking
            )
            .equatable()

        case let .tool(item, autoExpandOnAppear, autoExpandError):
            StepRowView(
                selectedHostId: selectedHostId,
                activeCwd: activeCwd,
                actions: actions,
                item: item,
                autoExpandOnAppear: autoExpandOnAppear,
                autoExpandError: autoExpandError,
                isActivelyThinking: false
            )
            .equatable()

        case let .markdownBlock(blocks, fallbackText, isStreaming, blockVersion):
            RichMarkdownView(
                blocks: blocks,
                fallbackText: fallbackText,
                isStreaming: isStreaming,
                workspaceCwd: activeCwd,
                mediaHostId: selectedHostId ?? actions.currentHostId,
                rowKey: row.id,
                blockVersion: blockVersion,
                onQuoteSelection: { selected in
                    actions.quoteAssistantReply(turnKey: row.turnKey, text: selected)
                },
                onOpenFileLink: { target in
                    actions.openWorkspaceFiles(
                        initialPath: target.path,
                        line: target.line,
                        endLine: target.endLine
                    )
                }
            )
            .equatable()

        case let .diagram(kind, language, rawCode, lines, isStreaming, contentHash):
            DiagramBlockView(
                kind: kind,
                language: language,
                rawCode: rawCode,
                lines: lines,
                isStreaming: isStreaming,
                contentHash: contentHash
            )
            .equatable()

        case let .agentMessage(item, isPersonalAgentReport):
            if case let .agentMessage(_, _, kind, sourceAgentId, sourceHostId, sourceTitle, event, displaySourceAgentId, displaySourceHostId, displaySourceTitle, displayEvent, text, permissionContext, deliveryStatus, _, _, queuedAtMs, dispatchedAtMs, settledAtMs, visibility, cleanText, blocks, timestampMs) = item {
                let resolvedSourceAgentId = displaySourceAgentId ?? sourceAgentId
                let resolvedSourceHostId = displaySourceHostId ?? sourceHostId
                let resolvedSourceTitle = displaySourceTitle ?? sourceTitle
                let resolvedEvent = displayEvent ?? event
                let resolvedBody = cleanText ?? text
                if isPersonalAgentReport {
                    PersonalAgentReportHeaderView(
                        selectedHostId: selectedHostId,
                        sourceHostId: resolvedSourceHostId,
                        sourceAgentId: resolvedSourceAgentId,
                        sourceTitle: resolvedSourceTitle,
                        event: resolvedEvent,
                        text: resolvedBody,
                        hostName: hostName,
                        actions: actions
                    )
                } else if visibility == .directPromptBubble && permissionContext == nil {
                    DelegatedDirectiveCardView(
                        selectedHostId: selectedHostId,
                        actions: actions,
                        sourceHostId: resolvedSourceHostId,
                        sourceAgentId: resolvedSourceAgentId,
                        sourceTitle: resolvedSourceTitle,
                        text: resolvedBody,
                        rawText: text,
                        blocks: blocks,
                        timestampMs: timestampMs,
                        deliveryStatus: deliveryStatus,
                        onOpenImageGallery: onOpenImageGallery
                    )
                } else if visibility != .hidden {
                    AgentMessageCardView(
                        selectedHostId: selectedHostId,
                        actions: actions,
                        kind: kind,
                        sourceAgentId: resolvedSourceAgentId,
                        sourceHostId: resolvedSourceHostId,
                        sourceTitle: resolvedSourceTitle,
                        event: resolvedEvent,
                        text: resolvedBody,
                        permissionContext: permissionContext,
                        isPermissionStillLive: isPermissionLive,
                        deliveryStatus: deliveryStatus,
                        queuedAtMs: queuedAtMs,
                        dispatchedAtMs: dispatchedAtMs,
                        settledAtMs: settledAtMs,
                        blocks: blocks,
                        timestampMs: timestampMs
                    )
                }
            }

        case let .personalAgentReportDetail(sourceHostId, sourceAgentId, sourceTitle, text):
            PersonalAgentReportDetailDisclosure(
                selectedHostId: selectedHostId,
                sourceHostId: sourceHostId,
                sourceAgentId: sourceAgentId,
                sourceTitle: sourceTitle,
                text: text,
                actions: actions
            )

        case let .notice(level, message, retry):
            TurnNoticeRow(level: level, message: message, retry: retry)
                .equatable()

        case let .changesBar(diffs):
            TurnChangesBarView(
                diffs: diffs,
                cwd: activeCwd,
                onOpenDiff: { path in
                    actions.hapticLight()
                    actions.openGitDiff(focusFilePath: path)
                }
            )
            .equatable()

        case let .turnFooter(isTurnActive, startedAtMs, completedAtMs, turnDurationMs, workDurationMs, thoughtDurationMs, replyText, forkUpToSeq, isLastTurn):
            let canShowFork = isHostOnline && actions.canFork && (isLastTurn || forkUpToSeq != nil)
            TurnFooterView(
                isTurnActive: isTurnActive,
                startedAtMs: startedAtMs,
                completedAtMs: completedAtMs,
                turnDurationMs: turnDurationMs,
                workDurationMs: workDurationMs,
                thoughtDurationMs: thoughtDurationMs,
                replyText: replyText,
                isGitRepo: canShowFork ? actions.isActiveCwdGitRepo : false,
                isForkFromEarlierTurn: !isLastTurn,
                onCopy: { reply in
                    actions.copyAssistantReply(reply)
                },
                onQuote: { reply in
                    actions.quoteAssistantReply(turnKey: row.turnKey, text: reply)
                },
                onFork: canShowFork ? { worktree in
                    actions.forkConversation(upToSeq: isLastTurn ? nil : forkUpToSeq, worktree: worktree)
                } : nil
            )

        case let .wakeup(label):
            CompactionDividerView(
                label: OrbitStageLocalization.localizeWakeupLabel(label),
                icon: OrbitStageParityLogic.wakeupSymbol
            )
            .equatable()

        case let .compaction(label):
            CompactionDividerView(
                label: OrbitStageLocalization.localizeCompactionLabel(label),
                icon: OrbitStageParityLogic.compactionSymbol
            )
            .equatable()

        case let .liveCompaction(startedAtMs):
            InlineCompactingActivityView(
                startedAtMs: startedAtMs,
                isHostOnline: isHostOnline
            )

        case let .trailingActivity(label, startedAtMs):
            InlineTrailingActivityView(
                label: label,
                startedAtMs: startedAtMs,
                isHostOnline: isHostOnline
            )
        }
    }
}

// MARK: - Step Group Host Connecting ExpansionStore + Single-Thought 1-Tap Expand (H-17)

private struct StageRowStepGroupHostView: View {
    let groupId: String
    let selectedHostId: String?
    let activeCwd: String
    let expandAllWorkGroupsByDefault: Bool
    let expandFirstStepByDefault: Bool
    let expandFirstTurnByDefault: Bool
    let isFirstStepBearingTurn: Bool
    let isFirstTurn: Bool
    let actions: StageTurnActions
    @ObservedObject var expansion: StageGroupExpansion
    let items: [FfiTimelineItem]
    let summary: FfiWorkSummaryResult
    let settledLabel: String
    let settledDurationMs: Int64?
    let labelIncludesDuration: Bool
    let unrecoveredFailureCount: UInt32
    let fallbackLiveLabel: String
    let fallbackLiveDetail: String?
    let startedAtMs: Int64?
    let latestActivityMs: Int64?
    let isHostOnline: Bool
    let stepDisplayMode: OrbitStepDisplayMode
    let keepOpenForTrailingFailure: Bool
    let isAutoExpandCandidate: Bool
    let isLiveActive: Bool
    let showInlineDiffStat: Bool
    let foldHint: FfiTurnFoldHint?
    var livePendingPermissionIds: Set<String>? = nil

    private var shouldDefaultExpand: Bool {
        if expandAllWorkGroupsByDefault { return true }
        if expandFirstStepByDefault && isFirstStepBearingTurn { return true }
        if expandFirstTurnByDefault && (isFirstTurn || isFirstStepBearingTurn) { return true }
        return false
    }

    var body: some View {
        LiveStepGroupView(
            selectedHostId: selectedHostId,
            activeCwd: activeCwd,
            expandAllWorkGroupsByDefault: expandAllWorkGroupsByDefault,
            expandFirstStepByDefault: expandFirstStepByDefault && isFirstStepBearingTurn,
            actions: actions,
            segmentKey: groupId,
            items: items,
            summary: summary,
            settledLabel: settledLabel,
            settledDurationMs: settledDurationMs,
            labelIncludesDuration: labelIncludesDuration,
            unrecoveredFailureCountOverride: unrecoveredFailureCount,
            fallbackLiveLabel: fallbackLiveLabel,
            fallbackLiveDetail: fallbackLiveDetail,
            startedAtMs: startedAtMs,
            latestActivityMs: latestActivityMs,
            isHostOnline: isHostOnline,
            stepDisplayMode: stepDisplayMode,
            keepOpenForTrailingFailure: keepOpenForTrailingFailure,
            isAutoExpandCandidate: isAutoExpandCandidate,
            isLiveActive: isLiveActive,
            showInlineDiffStat: showInlineDiffStat,
            foldHint: foldHint,
            livePendingPermissionIds: livePendingPermissionIds,
            userExpanded: $expansion.userExpanded
        )
        .equatable()
        .onAppear { expansion.expandByDefaultIfNeeded(shouldDefaultExpand) }
        .onChange(of: shouldDefaultExpand) { _, next in
            expansion.expandByDefaultIfNeeded(next)
        }
    }
}

// MARK: - Scoped In-Sheet File Preview (Uses Shared OrbitCodeTableView)

struct ScopedStageFilePreviewRequest: Identifiable, Equatable {
    let id = UUID()
    let hostId: String
    let cwd: String
    let path: String
    let line: Int?
    let endLine: Int?
}

/// Read-only in-sheet file preview used by `StageScopedConversationView` so tapping a file link or
/// diff path inside a subagent never mutates the main Stage's `selectedHostId` or `activeCwd`,
/// and never re-renders on unrelated monolithic store ticks.
struct ScopedStageFilePreviewSheet: View {
    let request: ScopedStageFilePreviewRequest
    let readFile: @MainActor (_ hostId: String, _ cwd: String, _ path: String) async -> OrbitScopedOutcome<FfiWorkspaceFile>
    let highlightCode: @MainActor (_ language: String, _ code: String) async -> FfiHighlightedCode?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var file: FfiWorkspaceFile? = nil
    @State private var decodedImage: UIImage? = nil
    @State private var isDecodingImage: Bool = false
    @State private var codeModel = OrbitVirtualCodeModel()
    @State private var codeModelVersion: UInt64 = 0
    @State private var highlightGeneration: UInt64 = 0
    @State private var errorMessage: String? = nil
    @State private var isLoading: Bool = true

    private var targetLineRange: ClosedRange<Int>? {
        guard let start = request.line, start > 0 else { return nil }
        let end = max(start, request.endLine ?? start)
        return start...end
    }

    private static func formatBytes(_ bytes: UInt64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
        return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    nonisolated private static func decodeBoundedBase64Image(_ base64: String, maxPixelSize: Int = 2560) async -> UIImage? {
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else {
            return nil
        }
        let rawImage: UIImage? = {
            if let source = CGImageSourceCreateWithData(data as CFData, nil) {
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
                ]
                if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                    return UIImage(cgImage: cgImage)
                }
            }
            return UIImage(data: data)
        }()
        guard let rawImage else { return nil }
        return await rawImage.byPreparingForDisplay() ?? rawImage
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    VStack(spacing: OrbitSpacing.sm) {
                        OrbitSpinnerRingView(color: palette.fgMuted, size: 20)
                        Text(OrbitL10n.tr("Loading file…"))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage {
                    VStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(palette.warning)
                            .accessibilityHidden(true)
                        Text(errorMessage)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgSecondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, OrbitSpacing.lg)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let file {
                    if file.contentKind == "image" {
                        if let decodedImage {
                            ScrollView(.vertical, showsIndicators: true) {
                                Image(uiImage: decodedImage)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(maxWidth: .infinity)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                                    )
                                    .padding(OrbitSpacing.lg)
                                    .accessibilityLabel(OrbitPathLogic.basename(file.path))
                            }
                        } else if isDecodingImage {
                            VStack(spacing: OrbitSpacing.sm) {
                                OrbitSpinnerRingView(color: palette.fgMuted, size: 18)
                                Text(OrbitL10n.tr("Loading file…"))
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            VStack(spacing: OrbitSpacing.sm) {
                                Image(systemName: "photo")
                                    .font(.system(size: 28, weight: .medium))
                                    .foregroundStyle(palette.fgMuted)
                                    .accessibilityHidden(true)
                                Text(OrbitL10n.tr("Image preview unavailable"))
                                    .font(OrbitTypography.subhead(.semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                Text("\(OrbitPathLogic.basename(file.path)) · \(Self.formatBytes(file.sizeBytes))")
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                                    .monospacedDigit()
                            }
                            .padding(OrbitSpacing.xl)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    } else if file.contentKind != "text" {
                        VStack(spacing: OrbitSpacing.sm) {
                            Image(systemName: "doc.zipper")
                                .font(.system(size: 28, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.tr("Binary file preview unavailable"))
                                .font(OrbitTypography.subhead(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                            Text("\(OrbitPathLogic.basename(file.path)) · \(Self.formatBytes(file.sizeBytes))")
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .monospacedDigit()
                        }
                        .padding(OrbitSpacing.xl)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        VStack(spacing: 0) {
                            if file.truncated || targetLineRange != nil {
                                HStack(spacing: OrbitSpacing.sm) {
                                    Text(Self.formatBytes(file.sizeBytes))
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                        .monospacedDigit()
                                    if codeModel.lineCount > 0 {
                                        Text("· \(OrbitL10n.fmt("%d lines", codeModel.lineCount))")
                                            .font(OrbitTypography.meta(.regular))
                                            .foregroundStyle(palette.fgMuted)
                                            .monospacedDigit()
                                    }
                                    if let range = targetLineRange {
                                        let badge = range.lowerBound == range.upperBound
                                            ? "L\(range.lowerBound)"
                                            : "L\(range.lowerBound)–L\(range.upperBound)"
                                        Text("· \(badge)")
                                            .font(OrbitTypography.meta(.medium))
                                            .foregroundStyle(palette.fgSecondary)
                                            .monospacedDigit()
                                    }
                                    Spacer(minLength: 0)
                                    if let target = request.line, target > codeModel.lineCount {
                                        Text(OrbitL10n.fmt("Line %d is outside the loaded preview.", target))
                                            .font(OrbitTypography.meta(.regular))
                                            .foregroundStyle(palette.warning)
                                            .lineLimit(1)
                                    }
                                }
                                .padding(.horizontal, OrbitSpacing.md)
                                .padding(.vertical, OrbitSpacing.xs + 2)
                                .background(palette.drawer)
                                OrbitHairline()
                            }

                            OrbitCodeTableView(
                                model: codeModel,
                                modelVersion: codeModelVersion,
                                path: file.path,
                                language: file.language,
                                targetStartLine: targetLineRange?.lowerBound,
                                targetEndLine: targetLineRange?.upperBound,
                                isLoadingNextChunk: false,
                                canLoadNextChunk: false,
                                hasTerminalPreview: false,
                                palette: palette,
                                dynamicTypeSize: dynamicTypeSize,
                                onRequestHighlightPage: { pageIdx, codeSlice, expectedGen in
                                    let lang = file.language
                                    let lowerLang = lang.lowercased()
                                    guard lowerLang != "text", lowerLang != "plaintext", !codeSlice.isEmpty else {
                                        codeModel.markPageHighlighted(pageIdx)
                                        return
                                    }
                                    Task { @MainActor in
                                        let result = await highlightCode(lang, codeSlice)
                                        guard expectedGen == highlightGeneration else { return }
                                        if let result, !result.lines.isEmpty {
                                            codeModel.applyHighlightedPage(pageIndex: pageIdx, lines: result.lines)
                                        } else {
                                            codeModel.markPageHighlighted(pageIdx)
                                        }
                                        codeModelVersion &+= 1
                                    }
                                },
                                onRequestNextChunk: {},
                                highlightGeneration: highlightGeneration
                            )
                            .background(palette.code)
                        }
                    }
                } else {
                    Text(OrbitL10n.tr("File unavailable"))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle(OrbitPathLogic.basename(request.path))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Done")) { dismiss() }
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.primary)
                }
            }
            .task(id: request.id) {
                isLoading = true
                errorMessage = nil
                file = nil
                decodedImage = nil
                isDecodingImage = false
                highlightGeneration &+= 1

                let outcome = await readFile(request.hostId, request.cwd, request.path)
                guard !Task.isCancelled else { return }
                switch outcome {
                case .stale:
                    return
                case let .failure(message):
                    errorMessage = message.isEmpty ? OrbitL10n.tr("Unable to load file") : message
                    isLoading = false
                case let .success(loaded):
                    file = loaded
                    if loaded.contentKind == "text" {
                        let freshModel = OrbitVirtualCodeModel()
                        freshModel.reset(
                            content: loaded.content,
                            initialHighlighted: loaded.highlightedLines
                        )
                        codeModel = freshModel
                        codeModelVersion &+= 1
                        isLoading = false
                    } else if loaded.contentKind == "image" {
                        isLoading = false
                        isDecodingImage = true
                        let base64 = loaded.content
                        let img = await Task.detached(priority: .userInitiated) {
                            await Self.decodeBoundedBase64Image(base64)
                        }.value
                        guard !Task.isCancelled else { return }
                        decodedImage = img
                        isDecodingImage = false
                    } else {
                        isLoading = false
                    }
                }
            }
        }
    }
}

// MARK: - Stage Live Activity Wave (Desktop `StageActivityWave` Parity)

private struct OrbitActivityWaveButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.58 : 1.0)
            .animation(
                OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}

/// Quiet bottom-of-stream status line summarizing live background dependencies once the foreground
/// turn is idle (or immediately when a subagent is awaiting approval), mirroring Desktop
/// `StageActivityWave` with text-only GPU opacity shimmer and zero pill/border/dot chrome.
struct StageActivityWaveView: View, Equatable {
    let summary: OrbitStageActivitySummary
    let isInteractive: Bool
    var onTap: (() -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    static func == (lhs: StageActivityWaveView, rhs: StageActivityWaveView) -> Bool {
        lhs.summary == rhs.summary && lhs.isInteractive == rhs.isInteractive
    }

    static func localizedText(for part: OrbitStageActivityPart) -> String {
        switch part.kind {
        case .awaitingSubagents:
            return part.count == 1
                ? OrbitL10n.tr("1 subagent awaiting approval")
                : OrbitL10n.fmt("%d subagents awaiting approval", part.count)
        case .runningSubagents:
            return part.count == 1
                ? OrbitL10n.tr("1 subagent running")
                : OrbitL10n.fmt("%d subagents running", part.count)
        case .backgroundTasks:
            return part.count == 1
                ? OrbitL10n.tr("1 background task running")
                : OrbitL10n.fmt("%d background tasks running", part.count)
        case .timers:
            return part.count == 1
                ? OrbitL10n.tr("1 timer waiting")
                : OrbitL10n.fmt("%d timers waiting", part.count)
        case .goal:
            return OrbitL10n.tr("Goal active")
        }
    }

    private var accessibleLabelText: String {
        let primary = summary.parts.map(Self.localizedText(for:)).joined(separator: " · ")
        if let hint = summary.secondaryHint, !hint.isEmpty {
            return "\(primary) · \(hint)"
        }
        return primary
    }

    private var wrappedAccessibilityText: Text {
        var result = Text("")
        for (idx, part) in summary.parts.enumerated() {
            if idx > 0 {
                result = result + Text(" · ")
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgMuted)
            }
            if part.tone == .warning {
                result = result + Text(Self.localizedText(for: part))
                    .font(OrbitTypography.subhead(.medium).monospacedDigit())
                    .foregroundStyle(palette.warning)
            } else {
                result = result + Text(Self.localizedText(for: part))
                    .font(OrbitTypography.subhead(.regular).monospacedDigit())
                    .foregroundStyle(palette.fgPrimary)
            }
        }
        if let hint = summary.secondaryHint, !hint.isEmpty {
            result = result + Text(" · ")
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgMuted)
                + Text(hint)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgMuted)
        }
        return result
    }

    @ViewBuilder
    private var rowLabel: some View {
        let warningParts = summary.parts.filter { $0.tone == .warning }
        let normalParts = summary.parts.filter { $0.tone == .normal }

        wrappedAccessibilityText
            .multilineTextAlignment(.leading)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            .fixedSize(horizontal: false, vertical: true)
            .orbitStatusPulse(isActive: warningParts.isEmpty && !normalParts.isEmpty)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: isInteractive ? OrbitSpacing.hitTarget : 30, alignment: .leading)
            .contentShape(Rectangle())
    }

    var body: some View {
        Group {
            if isInteractive, let onTap {
                Button(action: onTap) {
                    rowLabel
                }
                .buttonStyle(OrbitActivityWaveButtonStyle())
            } else {
                rowLabel
            }
        }
        .padding(.top, 6)
        .transaction { $0.animation = nil }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibleLabelText)
        .accessibilityAddTraits(isInteractive && onTap != nil ? .isButton : .updatesFrequently)
        .accessibilityIdentifier("orbit.stage.activityWave")
    }
}
